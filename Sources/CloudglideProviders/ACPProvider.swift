import Foundation
import os
import CloudglideCore

private struct ACPObjectBox: @unchecked Sendable {
    let value: [String: Any]
}

private final class ACPProcessHandle: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutSource: DispatchSourceRead?

    func attach(process: Process, stdin: FileHandle, readSource: DispatchSourceRead) {
        lock.withLock {
            self.process = process
            self.stdinHandle = stdin
            self.stdoutSource = readSource
        }
    }

    var isRunning: Bool {
        lock.withLock { process?.isRunning ?? false }
    }

    func write(_ data: Data) throws {
        let h = lock.withLock { stdinHandle }
        guard let h else { throw ProviderError.invalidResponse("ACP stdin closed") }
        try h.write(contentsOf: data)
    }

    func tearDown() {
        let (proc, src, stdin) = lock.withLock {
            let r = (process, stdoutSource, stdinHandle)
            process = nil
            stdoutSource = nil
            stdinHandle = nil
            return r
        }
        src?.cancel()
        try? stdin?.close()
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    deinit {
        tearDown()
    }
}

/// Persistent warm Agent Client Protocol (ACP) stdio JSON-RPC 2.0 session.
/// Keeps `initialize` + optional `authenticate` + `session/new` + model/mode configuration alive
/// across consecutive turns so ANY ACP-compatible subscription agent (OpenCode, Antigravity,
/// Cursor, Devin, Gemini CLI, Claude ACP, etc.) avoids cold-start overhead, filters out internal
/// reasoning (`agent_thought_chunk`), parses real token usage, and supports instant `session/cancel`.
public actor ACPPersistentSession {
    public struct PromptResult: Sendable {
        public let text: String
        public let usage: TokenUsage?
    }

    private let commandPath: String
    private let commandArgs: [String]
    private let modelID: String?
    private let preferredMode: String?
    private let authenticateMethodID: String?

    private let handle = ACPProcessHandle()
    private var stdoutBuffer = Data()
    private var sessionID: String?
    private var supportsImages: Bool = true
    private var processGeneration = 0
    private var nextRequestID: Int = 1
    private var turnsOnCurrentSession: Int = 0
    private let maxTurnsPerSession: Int = 14

    private var pendingRPC: [Int: CheckedContinuation<ACPObjectBox, Error>] = [:]
    private var activePromptRequestID: Int?
    private var activeCollectedText: String = ""
    private var activeOnDelta: (@Sendable (String) -> Void)?

    public init(
        commandPath: String,
        commandArgs: [String] = [],
        modelID: String? = nil,
        preferredMode: String? = nil,
        authenticateMethodID: String? = nil
    ) {
        self.commandPath = commandPath
        self.commandArgs = commandArgs
        self.modelID = modelID
        self.preferredMode = preferredMode
        self.authenticateMethodID = authenticateMethodID
    }

    deinit {
        handle.tearDown()
    }

    public func warmUp() async {
        do {
            try await ensureReady()
        } catch {
            // Best-effort warmup; `prompt()` handles errors cleanly on real requests.
        }
    }

    public func shutdown() {
        processGeneration &+= 1
        failAllPending(ProviderError.cancelled)
        handle.tearDown()
        stdoutBuffer = Data()
        sessionID = nil
        activePromptRequestID = nil
        activeCollectedText = ""
        turnsOnCurrentSession = 0
    }

    public func cancelActivePrompt() {
        if let sid = sessionID {
            try? writeJSONLine([
                "jsonrpc": "2.0",
                "method": "session/cancel",
                "params": ["sessionId": sid]
            ])
        }
        if let reqID = activePromptRequestID, let cont = pendingRPC.removeValue(forKey: reqID) {
            activePromptRequestID = nil
            cont.resume(throwing: CancellationError())
        }
    }

    public func prompt(
        systemInstructions: String,
        userPrompt: String,
        imageBase64: String,
        timeoutSeconds: Double = 40.0
    ) async throws -> String {
        try await promptWithUsage(
            systemInstructions: systemInstructions,
            userPrompt: userPrompt,
            imageBase64: imageBase64,
            timeoutSeconds: timeoutSeconds
        ).text
    }

    public func promptWithUsage(
        systemInstructions: String,
        userPrompt: String,
        imageBase64: String,
        timeoutSeconds: Double = 40.0,
        onDelta: (@Sendable (String) -> Void)? = nil
    ) async throws -> PromptResult {
        try Task.checkCancellation()
        try await ensureReady()

        if turnsOnCurrentSession >= maxTurnsPerSession {
            try await startFreshSession()
        }
        guard let sid = sessionID else {
            throw ProviderError.invalidResponse("ACP session not initialized")
        }

        let promptText: String
        if turnsOnCurrentSession == 0 {
            promptText = """
            \(systemInstructions)

            \(userPrompt)
            """
        } else {
            promptText = """
            Respond with ONLY one raw JSON object matching the Cloudglide schema (actions first, then annotations, statusLabel, spokenReply, taskTitle, memoryUpdates, needsVerification, done).
            \(userPrompt)
            """
        }

        activeCollectedText = ""
        activeOnDelta = onDelta
        defer { activeOnDelta = nil }
        let reqID = allocateRequestID()
        activePromptRequestID = reqID

        var promptBlocks: [[String: Any]] = [
            ["type": "text", "text": promptText]
        ]
        if supportsImages && !imageBase64.isEmpty {
            promptBlocks.append([
                "type": "image",
                "mimeType": "image/jpeg",
                "data": imageBase64
            ])
        }

        let req: [String: Any] = [
            "jsonrpc": "2.0",
            "id": reqID,
            "method": "session/prompt",
            "params": [
                "sessionId": sid,
                "prompt": promptBlocks
            ]
        ]

        defer { if activePromptRequestID == reqID { activePromptRequestID = nil } }
        LatencyTrace.current?.mark(.modelRequestSent)
        let resultBox = try await sendPreparedRequest(
            id: reqID, method: "session/prompt", request: req, timeoutSeconds: timeoutSeconds
        )
        try Task.checkCancellation()
        turnsOnCurrentSession += 1
        let usage = Self.parseUsage(from: resultBox.value)
        return PromptResult(text: activeCollectedText, usage: usage)
    }

    private static func parseUsage(from result: [String: Any]) -> TokenUsage? {
        guard let u = result["usage"] as? [String: Any] else { return nil }
        let input = (u["inputTokens"] as? Int) ?? (u["input_tokens"] as? Int) ?? 0
        let cached = (u["cachedReadTokens"] as? Int) ?? (u["cached_input_tokens"] as? Int) ?? 0
        let output = (u["outputTokens"] as? Int) ?? (u["output_tokens"] as? Int) ?? 0
        if input == 0 && output == 0 { return nil }
        return TokenUsage(inputTokens: input, cachedInputTokens: cached, outputTokens: output)
    }

    private func ensureReady() async throws {
        if handle.isRunning, sessionID != nil {
            return
        }
        shutdown()

        guard FileManager.default.isExecutableFile(atPath: commandPath) else {
            throw ProviderError.binaryNotFound(commandPath)
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: commandPath)
        proc.arguments = commandArgs

        var env = ProcessInfo.processInfo.environment
        let requiredPaths = CancellableProcess.standardSearchPaths()
        let existing = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        env["PATH"] = (requiredPaths + existing).reduce(into: [String]()) { acc, item in
            if !item.isEmpty && !acc.contains(item) { acc.append(item) }
        }.joined(separator: ":")
        proc.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        try Task.checkCancellation()
        try CancellableProcess.prepareInput(stdinPipe)
        try proc.run()
        stdoutBuffer = Data()

        stderrPipe.fileHandleForReading.readabilityHandler = { h in
            _ = h.availableData
        }

        let outFD = stdoutPipe.fileHandleForReading.fileDescriptor
        let source = DispatchSource.makeReadSource(fileDescriptor: outFD, queue: DispatchQueue.global(qos: .userInitiated))
        let generation = processGeneration
        source.setEventHandler { [weak self] in
            let chunk = stdoutPipe.fileHandleForReading.availableData
            Task { [weak self] in
                await self?.handleStdoutChunk(chunk, generation: generation)
            }
        }
        source.setCancelHandler {
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
        }
        handle.attach(process: proc, stdin: stdinPipe.fileHandleForWriting, readSource: source)
        source.resume()

        // 1. initialize
        let initID = allocateRequestID()
        let initBox = try await sendPreparedRequest(
            id: initID,
            method: "initialize",
            request: [
                "jsonrpc": "2.0",
                "id": initID,
                "method": "initialize",
                "params": [
                    "protocolVersion": 1,
                    "clientCapabilities": [
                        "fs": ["readTextFile": false, "writeTextFile": false],
                        "terminal": false
                    ],
                    "clientInfo": ["name": "cloudglide", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"]
                ]
            ],
            timeoutSeconds: 12.0
        )

        if let agentCaps = initBox.value["agentCapabilities"] as? [String: Any],
           let promptCaps = agentCaps["promptCapabilities"] as? [String: Any],
           let imgFlag = promptCaps["image"] as? Bool {
            self.supportsImages = imgFlag
        } else {
            self.supportsImages = true
        }

        // 2. Optional authenticate (e.g. Cursor ACP requires `authenticate` with methodId "cursor_login")
        if let authMethod = authenticateMethodID, !authMethod.isEmpty {
            let authID = allocateRequestID()
            _ = try await sendPreparedRequest(
                id: authID,
                method: "authenticate",
                request: [
                    "jsonrpc": "2.0",
                    "id": authID,
                    "method": "authenticate",
                    "params": ["methodId": authMethod]
                ],
                timeoutSeconds: 12.0
            )
        }

        // 3. session/new + optional mode & model selection
        try await startFreshSession()
    }

    private func startFreshSession() async throws {
        let reqID = allocateRequestID()
        let cwd = FileManager.default.currentDirectoryPath
        let box = try await sendPreparedRequest(
            id: reqID,
            method: "session/new",
            request: [
                "jsonrpc": "2.0",
                "id": reqID,
                "method": "session/new",
                "params": [
                    "cwd": cwd,
                    "mcpServers": []
                ]
            ],
            timeoutSeconds: 15.0
        )
        guard let sid = box.value["sessionId"] as? String, !sid.isEmpty else {
            throw ProviderError.invalidResponse("ACP session/new returned no sessionId")
        }
        self.sessionID = sid
        self.turnsOnCurrentSession = 0

        let configOptions = box.value["configOptions"] as? [[String: Any]] ?? []
        let hasConfigOption: (String) -> Bool = { targetID in
            configOptions.contains { ($0["id"] as? String) == targetID }
        }

        // Prefer read-only / plan mode on coding agents (such as OpenCode) so Cloudglide stays in pure desktop planner mode.
        if let mode = preferredMode, !mode.isEmpty, hasConfigOption("mode") {
            let modeID = allocateRequestID()
            _ = try? await sendPreparedRequest(
                id: modeID,
                method: "session/set_config_option",
                request: [
                    "jsonrpc": "2.0",
                    "id": modeID,
                    "method": "session/set_config_option",
                    "params": [
                        "sessionId": sid,
                        "configId": "mode",
                        "value": mode
                    ]
                ],
                timeoutSeconds: 8.0
            )
        }

        // Apply requested model via ACP config option (OpenCode) or session/set_model (Antigravity / Cursor / Devin).
        if let targetModel = modelID, !targetModel.isEmpty, targetModel != "default" {
            if hasConfigOption("model") {
                let modelReqID = allocateRequestID()
                _ = try? await sendPreparedRequest(
                    id: modelReqID,
                    method: "session/set_config_option",
                    request: [
                        "jsonrpc": "2.0",
                        "id": modelReqID,
                        "method": "session/set_config_option",
                        "params": [
                            "sessionId": sid,
                            "configId": "model",
                            "value": targetModel
                        ]
                    ],
                    timeoutSeconds: 8.0
                )
            } else {
                let modelReqID = allocateRequestID()
                _ = try? await sendPreparedRequest(
                    id: modelReqID,
                    method: "session/set_model",
                    request: [
                        "jsonrpc": "2.0",
                        "id": modelReqID,
                        "method": "session/set_model",
                        "params": [
                            "sessionId": sid,
                            "modelId": targetModel
                        ]
                    ],
                    timeoutSeconds: 8.0
                )
            }
        }
    }

    private func allocateRequestID() -> Int {
        let id = nextRequestID
        nextRequestID += 1
        return id
    }

    private func writeJSONLine(_ obj: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: obj)
        data.append(0x0A)
        try handle.write(data)
    }

    private func sendPreparedRequest(
        id: Int,
        method: String,
        request: [String: Any],
        timeoutSeconds: Double
    ) async throws -> ACPObjectBox {
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ACPObjectBox, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.pendingRPC[id] = continuation
                do {
                    try self.writeJSONLine(request)
                } catch {
                    self.pendingRPC.removeValue(forKey: id)
                    continuation.resume(throwing: error)
                    return
                }
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    await self?.timeoutRPCIfNeeded(id: id, method: method)
                }
            }
        } onCancel: {
            Task { await self.cancelPendingRequest(id) }
        }
    }

    private func cancelPendingRequest(_ id: Int) {
        guard pendingRPC[id] != nil else { return }
        if activePromptRequestID == id {
            cancelActivePrompt()
            return
        }
        // An interrupted handshake or unacknowledged turn cannot be reused.
        pendingRPC.removeValue(forKey: id)?.resume(throwing: CancellationError())
        shutdown()
    }

    private func timeoutRPCIfNeeded(id: Int, method: String) {
        if let cont = pendingRPC.removeValue(forKey: id) {
            if activePromptRequestID == id { activePromptRequestID = nil }
            cont.resume(throwing: ProviderError.processFailed(-1, "ACP \(method) timed out"))
        }
    }

    private func handleStdoutChunk(_ chunk: Data, generation: Int) {
        guard generation == processGeneration else { return }
        if chunk.isEmpty {
            failAllPending(ProviderError.processFailed(-1, "ACP agent disconnected"))
            handle.tearDown()
            sessionID = nil
            return
        }
        stdoutBuffer.append(chunk)
        while let nl = stdoutBuffer.firstIndex(of: 0x0A) {
            let lineData = stdoutBuffer.subdata(in: stdoutBuffer.startIndex..<nl)
            stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...nl)
            guard !lineData.isEmpty,
                  let msg = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }
            dispatchMessage(msg)
        }
    }

    private func dispatchMessage(_ msg: [String: Any]) {
        // Decline server-initiated permission requests immediately so read-only planning never stalls.
        if let reqID = msg["id"], let method = msg["method"] as? String,
           method == "session/request_permission" {
            try? writeJSONLine([
                "jsonrpc": "2.0",
                "id": reqID,
                "result": ["outcome": ["outcome": "cancelled"]]
            ])
            return
        }

        if (msg["method"] as? String) == "session/update",
           let params = msg["params"] as? [String: Any],
           let update = params["update"] as? [String: Any] {
            let updateKind = update["sessionUpdate"] as? String
            // Ignore internal thinking chunks (`agent_thought_chunk`), tool call notifications, and plan metadata
            // so reasoning text never leaks into JSON decision parsing.
            if let updateKind,
               updateKind != "agent_message_chunk",
               updateKind != "agent_message" {
                return
            }
            if let content = update["content"] as? [String: Any],
               let text = content["text"] as? String, !text.isEmpty {
                activeCollectedText += text
                activeOnDelta?(text)
            } else if let text = update["text"] as? String, !text.isEmpty {
                activeCollectedText += text
                activeOnDelta?(text)
            }
            return
        }

        if let id = msg["id"] as? Int, let cont = pendingRPC.removeValue(forKey: id) {
            if let err = msg["error"] as? [String: Any] {
                let dataMsg = (err["data"] as? [String: Any])?["message"] as? String
                let message = dataMsg ?? (err["message"] as? String) ?? "\(err)"
                cont.resume(throwing: ProviderError.processFailed(-1, message))
            } else {
                cont.resume(returning: ACPObjectBox(value: (msg["result"] as? [String: Any]) ?? [:]))
            }
        }
    }

    private func failAllPending(_ error: Error) {
        let all = pendingRPC
        pendingRPC.removeAll()
        activePromptRequestID = nil
        for (_, cont) in all {
            cont.resume(throwing: error)
        }
    }
}

/// Generic Agent Client Protocol (ACP) stdio JSON-RPC 2.0 adapter, compatible with the same ACP transport
/// used by T3 Code (`@agentclientprotocol/sdk`: `initialize` -> optional `authenticate` -> `session/new` -> `session/prompt` -> `session/cancel`).
///
/// Works with any ACP-compatible subscription agent binary (OpenCode, Antigravity, Cursor, Devin, Gemini CLI, Claude ACP, etc.)
/// using a persistent warm stdio session for low-latency consecutive visual turns.
public final class ACPProvider: ModelProvider, Sendable {
    public let agentID: String
    public let displayName: String
    public let commandPath: String
    public let commandArgs: [String]
    public let modelID: String
    public let configuredModels: [String]
    public let preferredMode: String?
    public let authenticateMethodID: String?
    private let persistentSession: ACPPersistentSession

    public var capabilities: ProviderCapabilities {
        ProviderCapabilities(
            providerID: "acp-\(agentID)",
            displayName: "\(displayName) (ACP)",
            authMode: .subscriptionCLI,
            streamingAudioInput: false,
            streamingAudioOutput: false,
            streamingVideoInput: false,
            supportsImages: true,
            supportsTools: true,
            supportsStructuredOutput: true,
            supportsCancellation: true,
            recommendedPipeline: .hybridProgressiveCascaded,
            defaultModel: modelID,
            availableModels: configuredModels.isEmpty ? [modelID] : configuredModels,
            notes: "Persistent warm Agent Client Protocol (ACP) stdio JSON-RPC 2.0 adapter (initialize / session/new / session/prompt / session/cancel)."
        )
    }

    public init(
        agentID: String,
        displayName: String,
        commandPath: String,
        commandArgs: [String] = [],
        modelID: String = "default",
        availableModels: [String] = [],
        preferredMode: String? = nil,
        authenticateMethodID: String? = nil
    ) {
        self.agentID = agentID
        self.displayName = displayName
        self.commandPath = commandPath
        self.commandArgs = commandArgs
        self.modelID = modelID
        let models = availableModels.isEmpty ? [modelID] : (availableModels.contains(modelID) ? availableModels : [modelID] + availableModels)
        self.configuredModels = models
        self.preferredMode = preferredMode
        self.authenticateMethodID = authenticateMethodID
        self.persistentSession = ACPPersistentSession(
            commandPath: commandPath,
            commandArgs: commandArgs,
            modelID: modelID,
            preferredMode: preferredMode,
            authenticateMethodID: authenticateMethodID
        )
    }

    /// Preconfigured OpenCode subscription provider (`opencode acp`, plan mode, dynamic model discovery).
    public static func openCode(model: String = "opencode/nemotron-3.5-super-vl-free", path: String? = nil) -> ACPProvider {
        let resolved = path ?? CancellableProcess.findExecutable("opencode") ?? "\(NSHomeDirectory())/.opencode/bin/opencode"
        return ACPProvider(
            agentID: "opencode",
            displayName: "OpenCode",
            commandPath: resolved,
            commandArgs: ["acp"],
            modelID: model,
            availableModels: [
                "opencode/nemotron-3.5-super-vl-free",
                "opencode/big-pickle",
                "opencode/deepseek-v4.1-flash-free",
                "opencode/mimo-v2.6-flash-free"
            ],
            preferredMode: "plan"
        )
    }

    /// Preconfigured Antigravity subscription provider (`agy acp`, Gemini 4 & Claude models).
    public static func antigravity(model: String = "gemini-4-neon-low", path: String? = nil) -> ACPProvider {
        let resolved = path ?? CancellableProcess.findExecutable("agy") ?? "\(NSHomeDirectory())/.local/bin/agy"
        return ACPProvider(
            agentID: "antigravity",
            displayName: "Antigravity",
            commandPath: resolved,
            commandArgs: ["acp"],
            modelID: model,
            availableModels: [
                "gemini-4-neon-low",
                "gemini-4-neon-medium",
                "gemini-4-neon-high",
                "gemini-4-carbon-medium",
                "claude-sonnet-5-5-low",
                "claude-sonnet-5-5-medium"
            ]
        )
    }

    /// Preconfigured Cursor subscription provider (`cursor-agent acp`, with `cursor_login` authentication).
    public static func cursor(model: String = "default", path: String? = nil) -> ACPProvider {
        let resolved = path ?? CancellableProcess.findExecutable("cursor-agent") ?? "\(NSHomeDirectory())/.local/bin/cursor-agent"
        return ACPProvider(
            agentID: "cursor",
            displayName: "Cursor",
            commandPath: resolved,
            commandArgs: ["acp"],
            modelID: model,
            availableModels: ["default", "auto", "sonnet-4.5", "gpt-5"],
            authenticateMethodID: "cursor_login"
        )
    }

    /// Preconfigured Devin subscription provider (`devin acp`).
    public static func devin(model: String = "default", path: String? = nil) -> ACPProvider {
        let resolved = path ?? CancellableProcess.findExecutable("devin") ?? "\(NSHomeDirectory())/.local/bin/devin"
        return ACPProvider(
            agentID: "devin",
            displayName: "Devin",
            commandPath: resolved,
            commandArgs: ["acp"],
            modelID: model,
            availableModels: ["default"]
        )
    }

    public func warmUp() async {
        await persistentSession.warmUp()
    }

    public func shutdown() async {
        await persistentSession.shutdown()
    }

    public func healthCheck() async -> ProviderHealth {
        guard FileManager.default.isExecutableFile(atPath: commandPath) else {
            return ProviderHealth(
                providerID: capabilities.providerID,
                available: false,
                reason: "\(displayName) CLI not found at \(commandPath)",
                capabilities: capabilities
            )
        }

        if agentID == "opencode" {
            return await openCodeHealthCheck()
        }
        if agentID == "antigravity" {
            return await antigravityHealthCheck()
        }
        if agentID == "cursor" {
            return await cursorHealthCheck()
        }
        if agentID == "devin" {
            return await devinHealthCheck()
        }

        return ProviderHealth(
            providerID: capabilities.providerID,
            available: true,
            reason: "\(displayName) ACP ready at \(commandPath)",
            capabilities: capabilities
        )
    }

    private func openCodeHealthCheck() async -> ProviderHealth {
        do {
            let res = try await CancellableProcess.run(executablePath: commandPath, arguments: ["models"], timeoutSeconds: 8.0)
            let discovered = res.stdout
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0.contains("/") && !$0.hasPrefix("INFO") && !$0.hasPrefix("ERROR") }

            // Prioritize vision-capable models and user-connected subscriptions at the top of the list.
            let sorted = Self.sortOpenCodeModels(discovered)
            let models = sorted
            let caps = ProviderCapabilities(
                providerID: capabilities.providerID,
                displayName: capabilities.displayName,
                authMode: capabilities.authMode,
                streamingAudioInput: false,
                streamingAudioOutput: false,
                streamingVideoInput: false,
                supportsImages: true,
                supportsTools: true,
                supportsStructuredOutput: true,
                supportsCancellation: true,
                recommendedPipeline: .hybridProgressiveCascaded,
                defaultModel: models.contains(modelID) ? modelID : (models.first ?? modelID),
                availableModels: models,
                notes: capabilities.notes
            )
            let available = res.exitCode == 0 && !models.isEmpty
            let reason = available
                ? "OpenCode ACP ready (\(models.count) models available; connect extra subscriptions via opencode auth login)"
                : "OpenCode returned no models; run opencode auth login"
            return ProviderHealth(providerID: caps.providerID, available: available, reason: reason, capabilities: caps)
        } catch {
            return ProviderHealth(providerID: capabilities.providerID, available: false, reason: "Could not check OpenCode models.", capabilities: capabilities)
        }
    }

    private static func sortOpenCodeModels(_ models: [String]) -> [String] {
        var unique: [String] = []
        for m in models where !unique.contains(m) {
            unique.append(m)
        }
        return unique.sorted { lhs, rhs in
            let lScore = modelPriorityScore(lhs)
            let rScore = modelPriorityScore(rhs)
            if lScore != rScore { return lScore < rScore }
            return lhs < rhs
        }
    }

    private static func modelPriorityScore(_ slug: String) -> Int {
        let lower = slug.lowercased()
        let isPaidProvider = !lower.hasPrefix("opencode/")
        let isVision = lower.contains("-vl") || lower.contains("vision") || lower.contains("claude") || lower.contains("gpt-") || lower.contains("gemini")
        if isPaidProvider && isVision { return 0 }
        if isPaidProvider { return 1 }
        if isVision { return 2 }
        return 3
    }

    private func antigravityHealthCheck() async -> ProviderHealth {
        do {
            let res = try await CancellableProcess.run(executablePath: commandPath, arguments: ["login", "--status"], timeoutSeconds: 8.0)
            let loggedIn = res.exitCode == 0
            return ProviderHealth(
                providerID: capabilities.providerID,
                available: loggedIn,
                reason: loggedIn
                    ? "Antigravity signed in; persistent ACP ready"
                    : "Antigravity needs sign-in (click Connect or run agy login)",
                capabilities: capabilities
            )
        } catch {
            return ProviderHealth(providerID: capabilities.providerID, available: false, reason: error.localizedDescription, capabilities: capabilities)
        }
    }

    private func devinHealthCheck() async -> ProviderHealth {
        do {
            let res = try await CancellableProcess.run(executablePath: commandPath, arguments: ["auth", "status"], timeoutSeconds: 8.0)
            let combined = (res.stdout + "\n" + res.stderr).lowercased()
            let loggedIn = res.exitCode == 0 && !combined.contains("not logged in") && !combined.contains("unauthenticated")
            return ProviderHealth(
                providerID: capabilities.providerID,
                available: loggedIn,
                reason: loggedIn
                    ? "Devin signed in; persistent ACP ready"
                    : "Devin needs sign-in (click Connect or run devin auth login)",
                capabilities: capabilities
            )
        } catch {
            return ProviderHealth(providerID: capabilities.providerID, available: false, reason: error.localizedDescription, capabilities: capabilities)
        }
    }

    private func cursorHealthCheck() async -> ProviderHealth {
        do {
            let res = try await CancellableProcess.run(executablePath: commandPath, arguments: ["status"], timeoutSeconds: 8.0)
            let combined = (res.stdout + "\n" + res.stderr).lowercased()
            let unableDetails = combined.contains("unable to fetch user details") || combined.contains("not logged in") || combined.contains("authentication required")
            let loggedIn = res.exitCode == 0 && combined.contains("logged in") && !unableDetails
            return ProviderHealth(
                providerID: capabilities.providerID,
                available: loggedIn,
                reason: loggedIn
                    ? "Cursor Agent signed in; persistent ACP ready"
                    : "Cursor Agent needs sign-in (click Connect or run cursor-agent login)",
                capabilities: capabilities
            )
        } catch {
            return ProviderHealth(providerID: capabilities.providerID, available: false, reason: error.localizedDescription, capabilities: capabilities)
        }
    }

    public func decide(context: TurnContext) async throws -> ModelDecision {
        try await decideStreaming(context: context, onChunk: { _ in })
    }

    public func decideStreaming(
        context: TurnContext,
        onChunk: @escaping @Sendable (StreamingDecisionChunk) async -> Void
    ) async throws -> ModelDecision {
        guard FileManager.default.isExecutableFile(atPath: commandPath) else {
            throw ProviderError.binaryNotFound(commandPath)
        }
        let parserLock = OSAllocatedUnfairLock(initialState: StreamingDecisionParser())
        let trace = LatencyTrace.current
        let result = try await persistentSession.promptWithUsage(
            systemInstructions: DecisionPrompt.buildSystemInstructions(),
            userPrompt: DecisionPrompt.buildUserPrompt(context: context),
            imageBase64: context.frame.jpegData.base64EncodedString(),
            onDelta: { delta in
                trace?.mark(.firstToken)
                let chunks = parserLock.withLock { $0.feed(delta) }
                guard !chunks.isEmpty else { return }
                Task {
                    for chunk in chunks {
                        await onChunk(chunk)
                    }
                }
            }
        )
        return try DecisionPrompt.parseDecision(from: result.text, usage: result.usage)
    }
}
