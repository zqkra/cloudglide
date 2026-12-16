import Foundation
import os
import CloudglideCore

private final class ClaudeProcessHandle: @unchecked Sendable {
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
        guard let h else { throw ProviderError.invalidResponse("Claude stream-json stdin closed") }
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

/// Persistent warm `claude -p --input-format stream-json --output-format stream-json` session.
/// Keeps the Claude CLI process and system prompt warm across consecutive visual turns,
/// eliminating CLI startup overhead and maximizing Anthropic prompt-cache reuse.
public actor ClaudePersistentSession {
    public struct TurnResult: Sendable {
        public let text: String
        public let usage: TokenUsage?
    }

    private let claudePath: String
    private let model: String
    private let overrideArguments: [String]?
    private let handle = ClaudeProcessHandle()
    private var stdoutBuffer = Data()
    private var turnsOnCurrentProcess = 0
    private let maxTurnsPerProcess = 14
    private var turnGeneration: UInt64 = 0

    private var activeContinuation: CheckedContinuation<TurnResult, Error>?
    private var completedEarlyResult: Result<TurnResult, Error>?
    private var activeOnDelta: (@Sendable (String) -> Void)?

    public init(claudePath: String, model: String, overrideArguments: [String]? = nil) {
        self.claudePath = claudePath
        self.model = model
        self.overrideArguments = overrideArguments
    }

    deinit {
        handle.tearDown()
    }

    public func warmUp() async {
        do {
            try ensureRunning()
        } catch {
            // Best-effort warmup; `decide()` handles errors or falls back cleanly.
        }
    }

    public func shutdown() {
        failActive(ProviderError.cancelled)
        handle.tearDown()
        stdoutBuffer = Data()
        turnsOnCurrentProcess = 0
        completedEarlyResult = nil
    }

    public func sendTurn(
        userText: String,
        imageBase64: String,
        timeoutSeconds: Double = 35.0,
        onDelta: (@Sendable (String) -> Void)? = nil
    ) async throws -> TurnResult {
        try Task.checkCancellation()
        if turnsOnCurrentProcess >= maxTurnsPerProcess {
            shutdown()
        }
        try ensureRunning()

        turnGeneration &+= 1
        let gen = turnGeneration
        completedEarlyResult = nil
        activeOnDelta = onDelta
        defer { activeOnDelta = nil }

        let payload: [String: Any] = [
            "type": "user",
            "message": [
                "role": "user",
                "content": [
                    ["type": "text", "text": userText],
                    [
                        "type": "image",
                        "source": [
                            "type": "base64",
                            "media_type": "image/jpeg",
                            "data": imageBase64
                        ]
                    ]
                ]
            ]
        ]

        var lineData = try JSONSerialization.data(withJSONObject: payload)
        lineData.append(0x0A)
        try Task.checkCancellation()
        try handle.write(lineData)
        LatencyTrace.current?.mark(.modelRequestSent)

        let result: TurnResult = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<TurnResult, Error>) in
                if let early = self.completedEarlyResult {
                    self.completedEarlyResult = nil
                    continuation.resume(with: early)
                    return
                }
                if Task.isCancelled {
                    self.shutdown()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.activeContinuation = continuation
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    await self?.timeoutIfNeeded(generation: gen)
                }
            }
        } onCancel: {
            Task { [weak self] in
                // Interrupt immediately so no late turn result leaks into the next turn
                await self?.cancelActiveTurn()
            }
        }

        turnsOnCurrentProcess += 1
        return result
    }

    private func cancelActiveTurn() {
        let cont = activeContinuation
        activeContinuation = nil
        completedEarlyResult = nil
        handle.tearDown()
        stdoutBuffer = Data()
        turnsOnCurrentProcess = 0
        cont?.resume(throwing: CancellationError())
    }

    private func ensureRunning() throws {
        if handle.isRunning { return }
        handle.tearDown()

        guard FileManager.default.isExecutableFile(atPath: claudePath) else {
            throw ProviderError.binaryNotFound(claudePath)
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: claudePath)
        proc.arguments = overrideArguments ?? [
            "-p", "--verbose",
            "--include-partial-messages",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--tools", "",
            "--strict-mcp-config",
            "--effort", "low",
            "--no-session-persistence",
            "--disable-slash-commands",
            "--system-prompt", DecisionPrompt.buildSystemInstructions(),
            "--model", model
        ]

        var env = ProcessInfo.processInfo.environment
        let requiredPaths = CancellableProcess.standardSearchPaths()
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

        try Task.checkCancellation()
        try CancellableProcess.prepareInput(inPipe)
        try proc.run()
        self.stdoutBuffer = Data()
        self.turnsOnCurrentProcess = 0

        errPipe.fileHandleForReading.readabilityHandler = { h in
            _ = h.availableData
        }

        let outFD = outPipe.fileHandleForReading.fileDescriptor
        let source = DispatchSource.makeReadSource(fileDescriptor: outFD, queue: DispatchQueue.global(qos: .userInitiated))
        source.setEventHandler { [weak self] in
            let chunk = outPipe.fileHandleForReading.availableData
            Task { [weak self] in
                await self?.handleStdoutChunk(chunk)
            }
        }
        source.setCancelHandler {
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
        }
        handle.attach(process: proc, stdin: inPipe.fileHandleForWriting, readSource: source)
        source.resume()
    }

    private func handleStdoutChunk(_ chunk: Data) {
        if chunk.isEmpty {
            failActive(ProviderError.processFailed(-1, "Claude persistent session disconnected"))
            handle.tearDown()
            return
        }
        stdoutBuffer.append(chunk)
        while let nl = stdoutBuffer.firstIndex(of: 0x0A) {
            let line = stdoutBuffer.subdata(in: stdoutBuffer.startIndex..<nl)
            stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...nl)
            guard !line.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            if type == "stream_event",
               let event = obj["event"] as? [String: Any],
               (event["type"] as? String) == "content_block_delta",
               let delta = event["delta"] as? [String: Any],
               (delta["type"] as? String) == "text_delta",
               let text = delta["text"] as? String, !text.isEmpty {
                activeOnDelta?(text)
                continue
            }
            if type == "result" {
                if (obj["is_error"] as? Bool) == true {
                    let err = (obj["result"] as? String) ?? "Claude stream-json error"
                    finishActive(.failure(ProviderError.processFailed(1, err)))
                } else {
                    let resText = (obj["result"] as? String) ?? ""
                    var usage: TokenUsage?
                    if let u = obj["usage"] as? [String: Any] {
                        usage = TokenUsage(
                            inputTokens: (u["input_tokens"] as? Int) ?? 0,
                            cachedInputTokens: (u["cache_read_input_tokens"] as? Int) ?? 0,
                            outputTokens: (u["output_tokens"] as? Int) ?? 0,
                            estimatedCostUSD: obj["total_cost_usd"] as? Double
                        )
                    }
                    if resText.isEmpty {
                        finishActive(.failure(ProviderError.invalidResponse("Claude CLI returned empty result")))
                    } else {
                        finishActive(.success(TurnResult(text: resText, usage: usage)))
                    }
                }
            }
        }
    }

    private func finishActive(_ result: Result<TurnResult, Error>) {
        if let cont = activeContinuation {
            activeContinuation = nil
            cont.resume(with: result)
        } else {
            completedEarlyResult = result
        }
    }

    private func failActive(_ error: Error) {
        if let cont = activeContinuation {
            activeContinuation = nil
            cont.resume(throwing: error)
        }
    }

    private func timeoutIfNeeded(generation: UInt64) {
        guard generation == turnGeneration else { return }
        if let cont = activeContinuation {
            activeContinuation = nil
            handle.tearDown()
            cont.resume(throwing: ProviderError.processFailed(-1, "Claude persistent turn timed out"))
        }
    }
}

/// Model adapter using Claude Code CLI (`claude -p --input-format stream-json --output-format stream-json`)
/// with persistent warm session reuse, inline base64 JPEG vision, and `--tools ""` for pure desktop planning.
public final class ClaudeSubscriptionProvider: ModelProvider, Sendable {
    public let model: String
    private let claudePath: String
    private let persistentSession: ClaudePersistentSession

    public var capabilities: ProviderCapabilities {
        ProviderCapabilities(
            providerID: "claude-subscription",
            displayName: "Claude Code (claude.ai Subscription)",
            authMode: .subscriptionCLI,
            streamingAudioInput: false,
            streamingAudioOutput: false,
            streamingVideoInput: false,
            supportsImages: true,
            supportsTools: true,
            supportsStructuredOutput: true,
            supportsCancellation: true,
            recommendedPipeline: .hybridProgressiveCascaded,
            defaultModel: model,
            availableModels: ["sonnet", "haiku", "opus"],
            notes: "Persistent warm Claude Code CLI stream-json session with inline base64 JPEG vision, strict MCP exclusion, and prompt caching. Requires an active claude.ai subscription or Anthropic API key."
        )
    }

    public init(model: String = "sonnet", claudePath: String? = nil) {
        self.model = model
        let resolved = claudePath ?? CancellableProcess.findExecutable("claude") ?? "\(NSHomeDirectory())/.local/bin/claude"
        self.claudePath = resolved
        self.persistentSession = ClaudePersistentSession(claudePath: resolved, model: model)
    }

    public func warmUp() async {
        await persistentSession.warmUp()
    }

    public func shutdown() async {
        await persistentSession.shutdown()
    }

    public func healthCheck() async -> ProviderHealth {
        guard FileManager.default.isExecutableFile(atPath: claudePath) else {
            return ProviderHealth(providerID: capabilities.providerID, available: false, reason: "claude CLI not found", capabilities: capabilities)
        }
        do {
            let res = try await CancellableProcess.run(executablePath: claudePath, arguments: ["auth", "status"], timeoutSeconds: 8.0)
            guard let data = res.stdout.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let loggedIn = obj["loggedIn"] as? Bool, loggedIn else {
                return ProviderHealth(providerID: capabilities.providerID, available: false, reason: "Not logged in to Claude CLI", capabilities: capabilities)
            }
            let tier = (obj["planTier"] as? String) ?? (obj["subscriptionType"] as? String) ?? "unknown"
            return ProviderHealth(
                providerID: capabilities.providerID,
                available: true,
                reason: "CLI logged in (tier: \(tier)); persistent warm stream-json ready",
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
        guard FileManager.default.isExecutableFile(atPath: claudePath) else {
            throw ProviderError.binaryNotFound(claudePath)
        }
        let b64 = context.frame.jpegData.base64EncodedString()
        let userPrompt = DecisionPrompt.buildUserPrompt(context: context)

        // Primary path: persistent warm stream-json session with incremental action/annotation streaming
        do {
            let parserLock = OSAllocatedUnfairLock(initialState: StreamingDecisionParser())
            let trace = LatencyTrace.current
            let result = try await persistentSession.sendTurn(
                userText: userPrompt,
                imageBase64: b64,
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
        } catch is CancellationError {
            throw CancellationError()
        } catch ProviderError.cancelled {
            throw ProviderError.cancelled
        } catch {
            await persistentSession.shutdown()
            return try await decideOneShot(context: context, imageBase64: b64)
        }
    }

    private func decideOneShot(context: TurnContext, imageBase64: String) async throws -> ModelDecision {
        let fullText = """
        \(DecisionPrompt.buildSystemInstructions())

        \(DecisionPrompt.buildUserPrompt(context: context))
        """

        let payload: [String: Any] = [
            "type": "user",
            "message": [
                "role": "user",
                "content": [
                    ["type": "text", "text": fullText],
                    [
                        "type": "image",
                        "source": [
                            "type": "base64",
                            "media_type": "image/jpeg",
                            "data": imageBase64
                        ]
                    ]
                ]
            ]
        ]

        var stdinData = try JSONSerialization.data(withJSONObject: payload)
        stdinData.append(0x0A)

        let args = [
            "-p", "--verbose",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--tools", "",
            "--strict-mcp-config",
            "--effort", "low",
            "--no-session-persistence",
            "--disable-slash-commands",
            "--model", model
        ]

        let output = try await CancellableProcess.run(
            executablePath: claudePath,
            arguments: args,
            stdinData: stdinData
        )

        var textReply = ""
        var usage: TokenUsage?
        var errorDetail: String?

        for line in output.stdout.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            if type == "result" {
                if (obj["is_error"] as? Bool) == true, let err = obj["result"] as? String {
                    errorDetail = err
                } else if let resText = obj["result"] as? String, !resText.isEmpty {
                    textReply = resText
                }
                if let u = obj["usage"] as? [String: Any] {
                    usage = TokenUsage(
                        inputTokens: (u["input_tokens"] as? Int) ?? 0,
                        cachedInputTokens: (u["cache_read_input_tokens"] as? Int) ?? 0,
                        outputTokens: (u["output_tokens"] as? Int) ?? 0,
                        estimatedCostUSD: obj["total_cost_usd"] as? Double
                    )
                }
            }
        }

        if let errorDetail {
            throw ProviderError.processFailed(output.exitCode, errorDetail)
        }
        if output.exitCode != 0 {
            throw ProviderError.processFailed(output.exitCode, output.stderr.isEmpty ? output.stdout : output.stderr)
        }
        guard !textReply.isEmpty else {
            throw ProviderError.invalidResponse("Claude CLI returned empty result")
        }
        return try DecisionPrompt.parseDecision(from: textReply, usage: usage)
    }
}
