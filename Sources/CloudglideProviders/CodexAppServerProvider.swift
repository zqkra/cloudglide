import Foundation
import Darwin
import os
import CloudglideCore

private struct JSONObjectBox: @unchecked Sendable {
    let value: [String: Any]
}

private final class AppServerProcessHandle: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var process: Process?
    private var stdoutReadSource: DispatchSourceRead?
    private var stdinHandle: FileHandle?
    private var sessionWorkDir: URL?

    func attach(process: Process, stdin: FileHandle, readSource: DispatchSourceRead, workDir: URL) {
        lock.withLock {
            self.process = process
            self.stdinHandle = stdin
            self.stdoutReadSource = readSource
            self.sessionWorkDir = workDir
        }
    }

    var isRunning: Bool {
        lock.withLock { process?.isRunning ?? false }
    }

    var workDir: URL? {
        lock.withLock { sessionWorkDir }
    }

    func write(_ data: Data) throws {
        let handle = lock.withLock { stdinHandle }
        guard let handle else {
            throw ProviderError.invalidResponse("codex app-server stdin closed")
        }
        try handle.write(contentsOf: data)
    }

    func tearDown() {
        let (proc, source, stdin, dir) = lock.withLock {
            let result = (process, stdoutReadSource, stdinHandle, sessionWorkDir)
            process = nil
            stdoutReadSource = nil
            stdinHandle = nil
            sessionWorkDir = nil
            return result
        }
        source?.cancel()
        try? stdin?.close()
        if let proc, proc.isRunning {
            proc.terminate()
        }
        if let dir {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    deinit {
        tearDown()
    }
}

/// Persistent warm `codex app-server` JSON-RPC 2.0 session over stdio.
///
/// Eliminates cold CLI startup (~5-6s overhead per step) by keeping a single `codex app-server`
/// process and warm ephemeral thread alive across consecutive visual turns, enabling:
/// - `serviceTier: "ultrafast"` on supported models (`gpt-6.2-sol`)
/// - Server-side prompt KV-cache hits across multi-step desktop sessions (~850ms warm turns)
/// - Instant `turn/interrupt` over JSON-RPC on user barge-in / Escape cancellation
/// - Isolated ephemeral read-only workspace with zero unwanted tool execution
public actor CodexAppServerSession {
    private let codexPath: String
    private let overrideArguments: [String]?
    private let model: String
    private let reasoningEffort: String
    private let serviceTier: String

    private let handle = AppServerProcessHandle()
    private var stdoutBuffer = Data()
    private var threadID: String?
    private var activeTurnID: String?
    private var activeTurnGeneration: UInt64 = 0
    private var processGeneration = 0
    private var nextRequestID: Int = 1
    private var turnsOnCurrentThread: Int = 0
    private let maxTurnsPerThread: Int = 14

    // Pending JSON-RPC responses & active turn state
    private var pendingRPC: [Int: CheckedContinuation<JSONObjectBox, Error>] = [:]
    private var activeTurnContinuation: CheckedContinuation<TurnStreamResult, Error>?
    private var activeTurnCompletedResult: Result<TurnStreamResult, Error>?
    private var activeTurnAgentText: String = ""
    private var activeTurnUsage: TokenUsage?
    private var activeTurnDisallowedTool: String?
    private var activeTurnOnDelta: (@Sendable (String) -> Void)?

    public struct TurnStreamResult: Sendable {
        public let text: String
        public let usage: TokenUsage?
    }

    public init(
        codexPath: String,
        model: String,
        reasoningEffort: String = "low",
        serviceTier: String = "ultrafast",
        overrideArguments: [String]? = nil
    ) {
        self.codexPath = codexPath
        self.overrideArguments = overrideArguments
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.serviceTier = serviceTier
    }

    deinit {
        handle.tearDown()
    }

    /// Pre-warms the `codex app-server` daemon and ephemeral thread so even the first visual turn is fast.
    public func warmUp() async {
        do {
            try await ensureReady()
        } catch {
            // Best-effort warmup; `decide()` will surface or fall back cleanly on real requests.
        }
    }

    public func shutdown() {
        processGeneration &+= 1
        failAllPending(ProviderError.cancelled)
        handle.tearDown()
        stdoutBuffer = Data()
        threadID = nil
        activeTurnID = nil
        activeTurnCompletedResult = nil
        turnsOnCurrentThread = 0
    }

    public func interruptActiveTurn() async {
        let tid = threadID
        let turnID = activeTurnID
        if let tid, let turnID {
            let reqID = allocateRequestID()
            let payload: [String: Any] = [
                "jsonrpc": "2.0",
                "id": reqID,
                "method": "turn/interrupt",
                "params": [
                    "threadId": tid,
                    "turnId": turnID
                ]
            ]
            try? writeJSONLine(payload)
        }
        activeTurnID = nil
        activeTurnCompletedResult = nil
        activeTurnOnDelta = nil
        if let cont = activeTurnContinuation {
            activeTurnContinuation = nil
            cont.resume(throwing: CancellationError())
        }
    }

    public func decide(
        promptText: String,
        imageURL: URL?,
        timeoutSeconds: Double = 30.0,
        onDelta: (@Sendable (String) -> Void)? = nil
    ) async throws -> TurnStreamResult {
        try Task.checkCancellation()
        try await ensureReady()

        // Recycle thread periodically to keep context window lean & fast
        if turnsOnCurrentThread >= maxTurnsPerThread {
            try await startFreshThread()
        }
        guard let tid = threadID else {
            throw ProviderError.invalidResponse("codex app-server thread not initialized")
        }

        var inputs: [[String: Any]] = [
            ["type": "text", "text": promptText]
        ]
        if let imageURL {
            inputs.append(["type": "localImage", "path": imageURL.path])
        }

        activeTurnGeneration &+= 1
        let turnGen = activeTurnGeneration
        activeTurnAgentText = ""
        activeTurnUsage = nil
        activeTurnDisallowedTool = nil
        activeTurnID = nil
        activeTurnCompletedResult = nil
        activeTurnOnDelta = onDelta

        var params: [String: Any] = [
            "threadId": tid,
            "effort": reasoningEffort,
            "input": inputs
        ]
        if !effectiveServiceTier.isEmpty {
            params["serviceTier"] = effectiveServiceTier
        }

        LatencyTrace.current?.mark(.modelRequestSent)
        let startReplyBox = try await sendRequest(method: "turn/start", params: params, timeoutSeconds: 10.0)
        let startReply = startReplyBox.value
        if let turnObj = startReply["turn"] as? [String: Any], let id = turnObj["id"] as? String {
            activeTurnID = id
        } else if let id = startReply["turnId"] as? String {
            activeTurnID = id
        }

        let result: TurnStreamResult = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<TurnStreamResult, Error>) in
                if let alreadyDone = self.activeTurnCompletedResult {
                    self.activeTurnCompletedResult = nil
                    continuation.resume(with: alreadyDone)
                    return
                }
                if Task.isCancelled {
                    Task { [weak self] in await self?.interruptActiveTurn() }
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.activeTurnContinuation = continuation
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    await self?.timeoutActiveTurnIfNeeded(generation: turnGen)
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.interruptActiveTurn()
            }
        }

        turnsOnCurrentThread += 1
        return result
    }

    // MARK: - Lifecycle

    private var effectiveServiceTier: String {
        // `gpt-6.2-sol` supports "ultrafast"; other Codex models support "priority".
        if serviceTier == "ultrafast" && model != "gpt-6.2-sol" {
            return "priority"
        }
        return serviceTier
    }

    private func ensureReady() async throws {
        if handle.isRunning, threadID != nil {
            return
        }
        shutdown()

        guard FileManager.default.isExecutableFile(atPath: codexPath) else {
            throw ProviderError.binaryNotFound("codex")
        }

        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("cloudglide-appserver-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true, attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: codexPath)
        proc.arguments = overrideArguments ?? Self.leanServerArguments(reasoningEffort: reasoningEffort)
        proc.currentDirectoryURL = workDir

        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        let requiredPaths = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let existing = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        env["PATH"] = (requiredPaths + existing).reduce(into: [String]()) { acc, item in
            if !item.isEmpty && !acc.contains(item) { acc.append(item) }
        }.joined(separator: ":")
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try Task.checkCancellation()
            try CancellableProcess.prepareInput(inPipe)
            try proc.run()
        } catch {
            try? fm.removeItem(at: workDir)
            throw error
        }
        self.stdoutBuffer = Data()

        // Drain stderr passively so pipe never blocks
        errPipe.fileHandleForReading.readabilityHandler = { h in
            _ = h.availableData
        }

        // Async non-blocking DispatchSource reader for stdout JSONL lines
        let outFD = outPipe.fileHandleForReading.fileDescriptor
        let source = DispatchSource.makeReadSource(fileDescriptor: outFD, queue: DispatchQueue.global(qos: .userInitiated))
        let generation = processGeneration
        source.setEventHandler { [weak self] in
            let chunk = outPipe.fileHandleForReading.availableData
            Task { [weak self] in
                await self?.handleStdoutChunk(chunk, generation: generation)
            }
        }
        source.setCancelHandler {
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
        }
        handle.attach(process: proc, stdin: inPipe.fileHandleForWriting, readSource: source, workDir: workDir)
        source.resume()

        // 1. JSON-RPC initialize handshake
        _ = try await sendRequest(
            method: "initialize",
            params: [
                "clientInfo": ["name": "cloudglide", "version": "0.2.0"]
            ],
            timeoutSeconds: 8.0
        )
        try writeJSONLine([
            "jsonrpc": "2.0",
            "method": "initialized",
            "params": [:]
        ])

        // 2. Start warm ephemeral thread with system instructions loaded ONCE for KV-cache hits
        try await startFreshThread()
    }

    private static func leanServerArguments(reasoningEffort: String) -> [String] {
        // Strip unused coding harness plugins, MCP servers, notify hooks, project docs, and built-in tools
        // so Cloudglide saves ~60% input tokens per turn and maximizes prompt KV-cache reuse.
        [
            "app-server",
            "-c", "model_reasoning_effort=\(reasoningEffort)",
            "-c", "notify=[]",
            "-c", "mcp_servers={}",
            "-c", "plugins={}",
            "-c", "project_doc_max_bytes=0",
            "-c", "web_search=disabled",
            "-c", "features.shell_tool=false",
            "-c", "features.unified_exec=false",
            "-c", "features.multi_agent=false",
            "-c", "features.apps=false",
            "-c", "features.browser_use=false",
            "-c", "features.computer_use=false",
            "-c", "features.goals=false",
            "-c", "features.image_generation=false",
            "-c", "features.in_app_browser=false",
            "-c", "features.in_app_chat=false",
            "-c", "features.in_app_dictation=false",
            "-c", "features.in_app_local_automation=false",
            "-c", "features.in_app_voice=false",
            "-c", "features.model_catalog_in_context=false",
            "-c", "features.pets=false",
            "-c", "features.plugins=false",
            "-c", "features.remote_plugin=false",
            "-c", "features.sleep_tool=false",
            "-c", "features.view_image=false",
            "-c", "features.hooks=false",
            "-c", "features.code_mode_host=false",
            "-c", "features.tool_suggest=false"
        ]
    }

    private func startFreshThread() async throws {
        var params: [String: Any] = [
            "model": model,
            "sandbox": "read-only",
            "approvalPolicy": "never",
            "ephemeral": true,
            "baseInstructions": DecisionPrompt.buildSystemInstructions(),
            "developerInstructions": ""
        ]
        if !effectiveServiceTier.isEmpty {
            params["serviceTier"] = effectiveServiceTier
        }
        if let dir = handle.workDir {
            params["cwd"] = dir.path
        }

        let res = try await sendRequest(method: "thread/start", params: params, timeoutSeconds: 10.0).value
        let tid = (res["thread"] as? [String: Any])?["id"] as? String
            ?? (res["threadId"] as? String)
            ?? (res["id"] as? String)
        guard let tid, !tid.isEmpty else {
            throw ProviderError.invalidResponse("codex app-server thread/start did not return thread id")
        }
        self.threadID = tid
        self.turnsOnCurrentThread = 0
    }

    // MARK: - JSON-RPC Framing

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

    private func sendRequest(method: String, params: [String: Any], timeoutSeconds: Double) async throws -> JSONObjectBox {
        let id = allocateRequestID()
        let req: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        ]
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSONObjectBox, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.pendingRPC[id] = continuation
                do {
                    try self.writeJSONLine(req)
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
        // An interrupted handshake or unacknowledged turn cannot be reused.
        pendingRPC.removeValue(forKey: id)?.resume(throwing: CancellationError())
        shutdown()
    }

    private func timeoutRPCIfNeeded(id: Int, method: String) {
        if let cont = pendingRPC.removeValue(forKey: id) {
            cont.resume(throwing: ProviderError.processFailed(-1, "codex app-server \(method) timed out"))
        }
    }

    private func timeoutActiveTurnIfNeeded(generation: UInt64) {
        guard generation == activeTurnGeneration else { return }
        if let cont = activeTurnContinuation {
            activeTurnContinuation = nil
            Task { await interruptActiveTurn() }
            cont.resume(throwing: ProviderError.processFailed(-1, "codex app-server turn timed out"))
        }
    }

    private func handleStdoutChunk(_ chunk: Data, generation: Int) {
        guard generation == processGeneration else { return }
        if chunk.isEmpty {
            failAllPending(ProviderError.processFailed(-1, "codex app-server disconnected"))
            return
        }
        stdoutBuffer.append(chunk)
        while let newlineIdx = stdoutBuffer.firstIndex(of: 0x0A) {
            let lineData = stdoutBuffer.subdata(in: stdoutBuffer.startIndex..<newlineIdx)
            stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...newlineIdx)
            guard !lineData.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }
            dispatchJSONRPC(obj)
        }
    }

    private func finishActiveTurn(_ result: Result<TurnStreamResult, Error>) {
        activeTurnID = nil
        if let cont = activeTurnContinuation {
            activeTurnContinuation = nil
            cont.resume(with: result)
        } else {
            activeTurnCompletedResult = result
        }
    }

    private func dispatchJSONRPC(_ msg: [String: Any]) {
        // 1. Response to one of our requests
        if let id = msg["id"] as? Int, let cont = pendingRPC.removeValue(forKey: id) {
            if let err = msg["error"] as? [String: Any] {
                let message = (err["message"] as? String) ?? "\(err)"
                cont.resume(throwing: ProviderError.processFailed(-1, message))
            } else {
                cont.resume(returning: JSONObjectBox(value: (msg["result"] as? [String: Any]) ?? [:]))
            }
            return
        }

        // 2. Server-initiated approval request -> always decline (read-only planning mode)
        if let reqID = msg["id"], let method = msg["method"] as? String,
           method.contains("Approval") || method.contains("approval") {
            try? writeJSONLine([
                "jsonrpc": "2.0",
                "id": reqID,
                "result": ["decision": "decline"]
            ])
            return
        }

        // 3. Notifications during active turn
        guard let method = msg["method"] as? String else { return }
        let params = (msg["params"] as? [String: Any]) ?? [:]

        // Ignore stale notifications belonging to an already-interrupted turn
        if let currentTurnID = activeTurnID {
            let eventTurnID = (params["turnId"] as? String)
                ?? ((params["turn"] as? [String: Any])?["id"] as? String)
            if let eventTurnID, !eventTurnID.isEmpty, eventTurnID != currentTurnID {
                return
            }
        }

        switch method {
        case "item/agentMessage/delta":
            if let delta = params["delta"] as? String, !delta.isEmpty {
                activeTurnAgentText += delta
                activeTurnOnDelta?(delta)
            }

        case "item/started":
            if let item = params["item"] as? [String: Any],
               let type = item["type"] as? String,
               ["commandExecution", "fileChange", "mcpToolCall", "webSearch"].contains(type) {
                activeTurnDisallowedTool = type
            }

        case "item/completed":
            if let item = params["item"] as? [String: Any],
               let type = item["type"] as? String {
                if type == "agentMessage", let text = item["text"] as? String, !text.isEmpty {
                    activeTurnAgentText = text
                }
            }

        case "thread/tokenUsage/updated":
            if let usageObj = params["tokenUsage"] as? [String: Any],
               let last = usageObj["last"] as? [String: Any] {
                activeTurnUsage = TokenUsage(
                    inputTokens: (last["inputTokens"] as? Int) ?? 0,
                    cachedInputTokens: (last["cachedInputTokens"] as? Int) ?? 0,
                    outputTokens: (last["outputTokens"] as? Int) ?? 0,
                    estimatedCostUSD: nil
                )
            }

        case "turn/completed":
            if let disallowed = activeTurnDisallowedTool {
                finishActiveTurn(.failure(ProviderError.invalidResponse("Model attempted disallowed tool '\(disallowed)' during planning")))
            } else {
                finishActiveTurn(.success(TurnStreamResult(text: activeTurnAgentText, usage: activeTurnUsage)))
            }

        case "error":
            let errMsg = (params["message"] as? String) ?? ((params["error"] as? [String: Any])?["message"] as? String) ?? "codex app-server error"
            finishActiveTurn(.failure(ProviderError.processFailed(-1, errMsg)))

        default:
            break
        }
    }

    private func failAllPending(_ error: Error) {
        let rpcs = pendingRPC
        pendingRPC.removeAll()
        for (_, cont) in rpcs {
            cont.resume(throwing: error)
        }
        if let cont = activeTurnContinuation {
            activeTurnContinuation = nil
            cont.resume(throwing: error)
        }
    }
}
