import Foundation
import Darwin
import os
import CloudglideCore

/// Model adapter using the user's existing ChatGPT subscription via Codex CLI (`codex exec --json`).
/// Runs each turn inside an isolated ephemeral private directory without loading user MCP/config,
/// preserves `CODEX_HOME` authentication, enforces read-only sandboxing, and rejects tool use or empty decisions.
public final class CodexSubscriptionProvider: ModelProvider, Sendable {
    public let model: String
    public let reasoningEffort: String
    public let serviceTier: String
    public let timeoutSeconds: Double
    private let codexPath: String
    private let appServer: CodexAppServerSession?
    private let appServerFailedLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let flagSupportLock = OSAllocatedUnfairLock<ExecFlagSupport?>(initialState: nil)

    private struct ExecFlagSupport: Sendable {
        let ignoreUserConfig: Bool
        let ephemeral: Bool
        let changeDirectory: Bool
        let skipGitRepoCheck: Bool
        let color: Bool

        static let conservativeFallback = ExecFlagSupport(
            ignoreUserConfig: false,
            ephemeral: false,
            changeDirectory: false,
            skipGitRepoCheck: true,
            color: false
        )
    }

    private struct ParsedCodexStream: Sendable {
        var agentText: String = ""
        var usage: TokenUsage?
        var disallowedTools: [String] = []
        var streamError: String?
        var sawJSONEvent: Bool = false
    }

    private struct ProcessRunResult: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
        let wasCancelled: Bool
        let wasTimedOut: Bool
        let stream: ParsedCodexStream
    }

    private struct ProcessControlState: @unchecked Sendable {
        var process: Process?
        var pid: pid_t = 0
        var cancelled: Bool = false
        var timedOut: Bool = false
        var abortedForToolUse: Bool = false
        var finished: Bool = false
        var continuation: CheckedContinuation<ProcessRunResult, Error>?
    }

    private final class MutableProcessBuffers: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock()
        private var outData = Data()
        private var errData = Data()
        private var stream = ParsedCodexStream()

        func appendStdout(_ chunk: Data) {
            lock.withLock { outData.append(chunk) }
        }

        func appendStderr(_ chunk: Data) {
            lock.withLock { errData.append(chunk) }
        }

        func inspectJSONLLine(_ line: String) -> Bool {
            lock.withLock {
                CodexSubscriptionProvider.inspectJSONLLine(line, into: &stream)
            }
        }

        func snapshot() -> (stdout: String, stderr: String, stream: ParsedCodexStream) {
            lock.withLock {
                (
                    String(data: outData, encoding: .utf8) ?? "",
                    String(data: errData, encoding: .utf8) ?? "",
                    stream
                )
            }
        }
    }

    public var capabilities: ProviderCapabilities {
        ProviderCapabilities(
            providerID: "codex-subscription",
            displayName: "Codex (ChatGPT Subscription)",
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
            availableModels: ["gpt-6.2-sol", "gpt-6.3-astra", "gpt-6-luna", "gpt-6.1-sol", "gpt-5.6-sol"],
            notes: "Uses existing ChatGPT subscription via isolated ephemeral codex exec in read-only mode with low reasoning effort and optional on-demand frame attachment."
        )
    }

    public init(
        model: String = "gpt-6.2-sol",
        reasoningEffort: String = "low",
        serviceTier: String = "ultrafast",
        codexPath: String? = nil,
        timeoutSeconds: Double = 30.0,
        usePersistentServer: Bool = true
    ) {
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.serviceTier = serviceTier
        self.timeoutSeconds = max(5.0, timeoutSeconds)
        let resolvedPath = codexPath
            ?? CancellableProcess.findExecutable("codex")
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/bin/codex").path
        self.codexPath = resolvedPath
        self.appServer = usePersistentServer
            ? CodexAppServerSession(
                codexPath: resolvedPath,
                model: model,
                reasoningEffort: reasoningEffort,
                serviceTier: serviceTier
            )
            : nil
    }

    /// Pre-warms the persistent `codex app-server` thread so the first visual turn is near-instant.
    public func warmUp() async {
        guard let appServer, !appServerFailedLock.withLock({ $0 }) else { return }
        await appServer.warmUp()
    }

    public func shutdown() async {
        await appServer?.shutdown()
    }

    public func healthCheck() async -> ProviderHealth {
        if Task.isCancelled {
            return ProviderHealth(
                providerID: capabilities.providerID,
                available: false,
                reason: "Health check cancelled",
                capabilities: capabilities
            )
        }
        guard FileManager.default.isExecutableFile(atPath: codexPath) else {
            return ProviderHealth(
                providerID: capabilities.providerID,
                available: false,
                reason: "codex CLI not found",
                capabilities: capabilities
            )
        }
        do {
            let res = try await runCodexProcess(
                arguments: ["login", "status"],
                stdinData: nil,
                workingDirectory: nil,
                timeoutSeconds: 8.0,
                parseJSONLStream: false
            )
            let combined = (res.stdout + "\n" + res.stderr).lowercased()
            let ok = res.exitCode == 0 && combined.contains("logged in")
            return ProviderHealth(
                providerID: capabilities.providerID,
                available: ok,
                reason: ok ? "Logged in via Codex CLI" : "Not logged in to Codex CLI (exit \(res.exitCode))",
                capabilities: capabilities
            )
        } catch ProviderError.cancelled {
            return ProviderHealth(
                providerID: capabilities.providerID,
                available: false,
                reason: "Health check cancelled",
                capabilities: capabilities
            )
        } catch {
            return ProviderHealth(
                providerID: capabilities.providerID,
                available: false,
                reason: Self.sanitizeErrorText(error.localizedDescription),
                capabilities: capabilities
            )
        }
    }

    public func decide(context: TurnContext) async throws -> ModelDecision {
        try await decideStreaming(context: context, onChunk: { _ in })
    }

    public func decideStreaming(
        context: TurnContext,
        onChunk: @escaping @Sendable (StreamingDecisionChunk) async -> Void
    ) async throws -> ModelDecision {
        if Task.isCancelled {
            throw ProviderError.cancelled
        }
        guard FileManager.default.isExecutableFile(atPath: codexPath) else {
            throw ProviderError.binaryNotFound("codex")
        }

        let flags = try await resolveExecFlagSupport()
        if Task.isCancelled {
            throw ProviderError.cancelled
        }

        // Create an isolated private (0700) ephemeral directory for this turn and clean it up unconditionally.
        let fm = FileManager.default
        let turnDirURL = fm.temporaryDirectory
            .appendingPathComponent("cloudglide-codex-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(
            at: turnDirURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        defer { try? fm.removeItem(at: turnDirURL) }
        try fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o700))], ofItemAtPath: turnDirURL.path)

        let workspaceDirURL = turnDirURL.appendingPathComponent("workspace", isDirectory: true)
        try fm.createDirectory(
            at: workspaceDirURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        try fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o700))], ofItemAtPath: workspaceDirURL.path)

        // Materialize a temporary screenshot only when this turn supplies frame image bytes.
        var tempImageURL: URL?
        if !context.frame.jpegData.isEmpty {
            let imageURL = turnDirURL.appendingPathComponent("frame-\(context.frame.sequence).jpg")
            try context.frame.jpegData.write(to: imageURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: imageURL.path)
            tempImageURL = imageURL
        }

        // Fast path: persistent warm `codex app-server` JSON-RPC thread (KV cache + ultrafast tier + streaming action dispatch).
        // Automatically falls back to isolated `codex exec` if app-server is unavailable.
        if let appServer, !appServerFailedLock.withLock({ $0 }) {
            do {
                let userPrompt = DecisionPrompt.buildUserPrompt(context: context)
                let parserLock = OSAllocatedUnfairLock(initialState: StreamingDecisionParser())
                let trace = LatencyTrace.current
                let streamRes = try await appServer.decide(
                    promptText: userPrompt,
                    imageURL: tempImageURL,
                    timeoutSeconds: timeoutSeconds,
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
                let trimmed = streamRes.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    let decision = try DecisionPrompt.parseDecision(from: trimmed, usage: streamRes.usage)
                    try Self.validateNonEmptyDecision(decision, rawAgentText: trimmed, context: context)
                    return decision
                }
            } catch ProviderError.cancelled {
                throw ProviderError.cancelled
            } catch is CancellationError {
                throw ProviderError.cancelled
            } catch {
                // If the binary does not support app-server (e.g. legacy CLI or test double), fall back cleanly.
                let lower = error.localizedDescription.lowercased()
                if lower.contains("initialize") || lower.contains("disconnected") || lower.contains("not initialized") || lower.contains("timed out") {
                    await appServer.shutdown()
                    appServerFailedLock.withLock { $0 = true }
                }
            }
        }

        let prompt = """
        \(DecisionPrompt.buildSystemInstructions())

        \(DecisionPrompt.buildUserPrompt(context: context))
        """
        guard let promptData = prompt.data(using: .utf8) else {
            throw ProviderError.invalidResponse("Failed to encode decision prompt as UTF-8")
        }

        var args: [String] = ["exec"]
        if flags.changeDirectory {
            args.append(contentsOf: ["-C", workspaceDirURL.path])
        }
        if flags.ignoreUserConfig {
            args.append("--ignore-user-config")
        }
        if flags.ephemeral {
            args.append("--ephemeral")
        }
        if flags.skipGitRepoCheck {
            args.append("--skip-git-repo-check")
        }
        if flags.color {
            args.append(contentsOf: ["--color", "never"])
        }
        args.append(contentsOf: [
            "--json",
            "-s", "read-only",
            "-m", model
        ])
        if !reasoningEffort.isEmpty {
            args.append(contentsOf: ["-c", "model_reasoning_effort=\(reasoningEffort)"])
        }
        if let tempImageURL {
            args.append(contentsOf: ["-i", tempImageURL.path])
        }
        // Pass prompt strictly over stdin (never via shell interpolation).
        args.append("-")

        let result = try await runCodexProcess(
            arguments: args,
            stdinData: promptData,
            workingDirectory: workspaceDirURL,
            timeoutSeconds: timeoutSeconds,
            parseJSONLStream: true
        )

        if result.wasCancelled || Task.isCancelled {
            throw ProviderError.cancelled
        }

        if !result.stream.disallowedTools.isEmpty {
            let uniqueTools = Array(NSOrderedSet(array: result.stream.disallowedTools))
                .compactMap { $0 as? String }
                .joined(separator: ", ")
            throw ProviderError.invalidResponse("Rejected Codex output because disallowed tools were used: \(uniqueTools)")
        }

        if result.wasTimedOut {
            throw ProviderError.processFailed(-1, "Codex exec timed out after \(Int(timeoutSeconds))s")
        }

        if result.exitCode != 0 {
            let rawDetail = result.stream.streamError
                ?? (result.stderr.isEmpty ? result.stdout : result.stderr)
            throw ProviderError.processFailed(result.exitCode, Self.sanitizeErrorText(rawDetail))
        }

        let trimmedAgentText = result.stream.agentText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAgentText.isEmpty else {
            if let streamError = result.stream.streamError, !streamError.isEmpty {
                throw ProviderError.processFailed(result.exitCode, Self.sanitizeErrorText(streamError))
            }
            throw ProviderError.invalidResponse("Codex returned no agent_message item")
        }

        let decision = try DecisionPrompt.parseDecision(from: trimmedAgentText, usage: result.stream.usage)
        try Self.validateNonEmptyDecision(decision, rawAgentText: trimmedAgentText, context: context)
        return decision
    }

    // MARK: - CLI Flag Compatibility Detection

    private func resolveExecFlagSupport() async throws -> ExecFlagSupport {
        if let cached = flagSupportLock.withLock({ $0 }) {
            return cached
        }
        if Task.isCancelled {
            throw ProviderError.cancelled
        }

        do {
            let result = try await runCodexProcess(
                arguments: ["exec", "--help"],
                stdinData: nil,
                workingDirectory: nil,
                timeoutSeconds: 5.0,
                parseJSONLStream: false
            )
            if result.wasCancelled || Task.isCancelled {
                throw ProviderError.cancelled
            }
            let helpText = result.stdout + "\n" + result.stderr
            guard result.exitCode == 0, !helpText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .conservativeFallback
            }

            let detected = ExecFlagSupport(
                ignoreUserConfig: Self.helpSupportsFlag("--ignore-user-config", in: helpText),
                ephemeral: Self.helpSupportsFlag("--ephemeral", in: helpText),
                changeDirectory: Self.helpSupportsFlag("-C", in: helpText) || Self.helpSupportsFlag("--cd", in: helpText),
                skipGitRepoCheck: Self.helpSupportsFlag("--skip-git-repo-check", in: helpText),
                color: Self.helpSupportsFlag("--color", in: helpText)
            )
            flagSupportLock.withLock { $0 = detected }
            return detected
        } catch ProviderError.cancelled {
            throw ProviderError.cancelled
        } catch {
            return .conservativeFallback
        }
    }

    private static func helpSupportsFlag(_ flag: String, in helpText: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: flag)
        let pattern = "(?:^|[\\s,])" + escaped + "(?:$|[\\s,=])"
        return helpText.range(of: pattern, options: .regularExpression) != nil
    }

    // MARK: - Subprocess Runner (No Shell, Race-Free Cancellation, Live Tool-Use Guard)

    private func runCodexProcess(
        arguments: [String],
        stdinData: Data?,
        workingDirectory: URL?,
        timeoutSeconds: Double,
        parseJSONLStream: Bool
    ) async throws -> ProcessRunResult {
        if Task.isCancelled {
            throw ProviderError.cancelled
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: codexPath)
        proc.arguments = arguments
        if let workingDirectory {
            proc.currentDirectoryURL = workingDirectory
        }
        proc.environment = Self.buildSubprocessEnvironment()

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let inPipe: Pipe?
        if stdinData != nil {
            let pipe = Pipe()
            proc.standardInput = pipe
            inPipe = pipe
        } else {
            proc.standardInput = FileHandle.nullDevice
            inPipe = nil
        }

        let stateLock = OSAllocatedUnfairLock<ProcessControlState>(initialState: ProcessControlState())
        let buffers = MutableProcessBuffers()

        @Sendable func resumeOnce(_ outcome: Result<ProcessRunResult, Error>) {
            let continuation = stateLock.withLock { state -> CheckedContinuation<ProcessRunResult, Error>? in
                let cont = state.continuation
                state.continuation = nil
                state.finished = true
                return cont
            }
            continuation?.resume(with: outcome)
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ProcessRunResult, Error>) in
                let alreadyCancelled = stateLock.withLock { state -> Bool in
                    if state.cancelled {
                        return true
                    }
                    state.continuation = continuation
                    state.process = proc
                    return false
                }
                if alreadyCancelled {
                    try? outPipe.fileHandleForReading.close()
                    try? errPipe.fileHandleForReading.close()
                    if let inPipe {
                        try? inPipe.fileHandleForWriting.close()
                    }
                    continuation.resume(throwing: ProviderError.cancelled)
                    return
                }

                DispatchQueue.global(qos: .userInitiated).async {
                    let shouldLaunch = stateLock.withLock { !$0.cancelled }
                    guard shouldLaunch else {
                        try? outPipe.fileHandleForReading.close()
                        try? errPipe.fileHandleForReading.close()
                        if let inPipe {
                            try? inPipe.fileHandleForWriting.close()
                        }
                        resumeOnce(.failure(ProviderError.cancelled))
                        return
                    }

                    do {
                        try proc.run()
                    } catch {
                        try? outPipe.fileHandleForReading.close()
                        try? errPipe.fileHandleForReading.close()
                        if let inPipe {
                            try? inPipe.fileHandleForWriting.close()
                        }
                        resumeOnce(.failure(error))
                        return
                    }

                    let pid = proc.processIdentifier
                    let cancelledDuringLaunch = stateLock.withLock { state -> Bool in
                        state.pid = pid
                        return state.cancelled
                    }
                    if cancelledDuringLaunch {
                        Self.terminateProcess(proc, pid: pid, stateLock: stateLock)
                    }

                    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                    timer.schedule(deadline: .now() + timeoutSeconds)
                    timer.setEventHandler {
                        let target: (Process, pid_t)? = stateLock.withLock { state in
                            guard !state.finished else { return nil }
                            state.timedOut = true
                            guard let p = state.process else { return nil }
                            return (p, state.pid)
                        }
                        if let (p, pID) = target {
                            Self.terminateProcess(p, pid: pID, stateLock: stateLock)
                        }
                    }
                    timer.resume()

                    let ioGroup = DispatchGroup()

                    // Read stdout incrementally so disallowed tool events abort the subprocess immediately.
                    ioGroup.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer {
                            try? outPipe.fileHandleForReading.close()
                            ioGroup.leave()
                        }
                        let handle = outPipe.fileHandleForReading
                        var lineBuffer = Data()
                        while let chunk = try? handle.read(upToCount: 65536), !chunk.isEmpty {
                            buffers.appendStdout(chunk)
                            if parseJSONLStream {
                                lineBuffer.append(chunk)
                                while let nl = lineBuffer.firstIndex(of: 0x0A) {
                                    let lineData = lineBuffer.subdata(in: lineBuffer.startIndex..<nl)
                                    lineBuffer.removeSubrange(lineBuffer.startIndex...nl)
                                    if let line = String(data: lineData, encoding: .utf8),
                                       buffers.inspectJSONLLine(line) {
                                        let target: (Process, pid_t)? = stateLock.withLock { state in
                                            guard !state.finished else { return nil }
                                            state.abortedForToolUse = true
                                            guard let p = state.process else { return nil }
                                            return (p, state.pid)
                                        }
                                        if let (p, pID) = target {
                                            Self.terminateProcess(p, pid: pID, stateLock: stateLock)
                                        }
                                    }
                                }
                            }
                        }
                        if parseJSONLStream, !lineBuffer.isEmpty,
                           let trailingLine = String(data: lineBuffer, encoding: .utf8) {
                            _ = buffers.inspectJSONLLine(trailingLine)
                        }
                    }

                    // Read stderr concurrently to avoid pipe deadlocks.
                    ioGroup.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer {
                            try? errPipe.fileHandleForReading.close()
                            ioGroup.leave()
                        }
                        let handle = errPipe.fileHandleForReading
                        while let chunk = try? handle.read(upToCount: 65536), !chunk.isEmpty {
                            buffers.appendStderr(chunk)
                        }
                    }

                    // Write prompt to stdin asynchronously with SIGPIPE disabled on the write descriptor.
                    if let stdinData, let inPipe {
                        DispatchQueue.global(qos: .userInitiated).async {
                            let writer = inPipe.fileHandleForWriting
                            defer { try? writer.close() }
                            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
                            try? writer.write(contentsOf: stdinData)
                        }
                    }

                    proc.waitUntilExit()
                    timer.cancel()
                    ioGroup.wait()

                    let (wasCancelled, wasTimedOut) = stateLock.withLock { state -> (Bool, Bool) in
                        state.finished = true
                        return (state.cancelled, state.timedOut)
                    }

                    if wasCancelled || Task.isCancelled {
                        resumeOnce(.failure(ProviderError.cancelled))
                        return
                    }

                    let snap = buffers.snapshot()
                    resumeOnce(.success(ProcessRunResult(
                        exitCode: proc.terminationStatus,
                        stdout: snap.stdout,
                        stderr: snap.stderr,
                        wasCancelled: wasCancelled,
                        wasTimedOut: wasTimedOut,
                        stream: snap.stream
                    )))
                }
            }
        } onCancel: {
            let target: (Process, pid_t)? = stateLock.withLock { state in
                state.cancelled = true
                guard !state.finished, let p = state.process else { return nil }
                return (p, state.pid)
            }
            if let (p, pID) = target {
                Self.terminateProcess(p, pid: pID, stateLock: stateLock)
            }
        }
    }

    private static func terminateProcess(
        _ proc: Process,
        pid: pid_t,
        stateLock: OSAllocatedUnfairLock<ProcessControlState>
    ) {
        if proc.isRunning {
            proc.terminate()
        }
        guard pid > 0 else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.3) {
            let stillActive = stateLock.withLock { !$0.finished }
            if stillActive && proc.isRunning {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
    }

    private static func buildSubprocessEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        let requiredPaths = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ]
        let existingPath = env["PATH"] ?? ""
        let combinedPath = (requiredPaths + existingPath.split(separator: ":").map(String.init))
            .reduce(into: [String]()) { acc, item in
                if !item.isEmpty && !acc.contains(item) {
                    acc.append(item)
                }
            }
            .joined(separator: ":")
        env["PATH"] = combinedPath
        env["NO_COLOR"] = "1"
        return env
    }

    // MARK: - JSONL Stream Inspection & Tool-Use Detection

    private static func inspectJSONLLine(_ rawLine: String, into state: inout ParsedCodexStream) -> Bool {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }

        state.sawJSONEvent = true
        let eventType = ((obj["type"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        // Support legacy wrapped Codex event messages (`{"msg": {"type": ...}}`).
        if let msg = obj["msg"] as? [String: Any],
           let msgType = (msg["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !msgType.isEmpty {
            if isDisallowedToolEventType(msgType) {
                state.disallowedTools.append(msgType)
                return true
            }
            if msgType == "agent_message" {
                let text = (msg["message"] as? String) ?? (msg["text"] as? String) ?? ""
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    state.agentText = text
                }
            } else if msgType == "error" || msgType == "turn_aborted" {
                if let err = (msg["message"] as? String) ?? (msg["reason"] as? String), !err.isEmpty {
                    state.streamError = err
                }
            }
        }

        if eventType == "item.started" || eventType == "item.updated" || eventType == "item.completed" {
            let item = obj["item"] as? [String: Any]
            let itemType = ((item?["type"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()

            switch itemType {
            case "agent_message":
                if eventType == "item.completed" {
                    let text = extractAgentMessageText(from: item)
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        state.agentText = text
                    }
                }
            case "reasoning", "user_message":
                break
            case "error":
                if let err = (item?["message"] as? String) ?? (item?["text"] as? String), !err.isEmpty {
                    state.streamError = err
                }
            default:
                let label = itemType.isEmpty ? "unknown_item" : itemType
                state.disallowedTools.append(label)
                return true
            }
            return false
        }

        if eventType == "turn.completed" {
            if let u = obj["usage"] as? [String: Any] {
                state.usage = TokenUsage(
                    inputTokens: (u["input_tokens"] as? NSNumber)?.intValue ?? 0,
                    cachedInputTokens: (u["cached_input_tokens"] as? NSNumber)?.intValue ?? 0,
                    outputTokens: (u["output_tokens"] as? NSNumber)?.intValue ?? 0,
                    estimatedCostUSD: nil
                )
            }
            return false
        }

        if eventType == "turn.failed" || eventType == "error" {
            let errObj = obj["error"] as? [String: Any]
            if let err = (errObj?["message"] as? String) ?? (obj["message"] as? String), !err.isEmpty {
                state.streamError = err
            }
            return false
        }

        if !eventType.isEmpty && isDisallowedToolEventType(eventType) {
            state.disallowedTools.append(eventType)
            return true
        }

        return false
    }

    private static func isDisallowedToolEventType(_ type: String) -> Bool {
        let allowedLifecycle: Set<String> = [
            "thread.started",
            "turn.started",
            "turn.completed",
            "turn.failed",
            "error",
            "item.started",
            "item.updated",
            "item.completed",
            "session.configured",
            "task.started",
            "task.complete",
            "agent_message",
            "agent_reasoning",
            "reasoning",
            "token_count",
            "user_message"
        ]
        if allowedLifecycle.contains(type) {
            return false
        }
        let toolIndicators = [
            "tool",
            "command",
            "exec_",
            "patch",
            "file_change",
            "web_search",
            "function_call",
            "shell",
            "mcp",
            "computer_call",
            "code_interpreter",
            "image_generation",
            "subagent",
            "collab"
        ]
        return toolIndicators.contains { type.contains($0) }
    }

    private static func extractAgentMessageText(from item: [String: Any]?) -> String {
        guard let item else { return "" }
        if let text = item["text"] as? String, !text.isEmpty {
            return text
        }
        if let content = item["content"] as? [[String: Any]] {
            let pieces = content.compactMap { block -> String? in
                if let text = block["text"] as? String, !text.isEmpty {
                    return text
                }
                return nil
            }
            return pieces.joined(separator: "\n")
        }
        return ""
    }

    // MARK: - Decision Non-Empty Validation

    private static func validateNonEmptyDecision(
        _ decision: ModelDecision,
        rawAgentText: String,
        context: TurnContext
    ) throws {
        let rawJSON = extractJSONObjectDictionary(from: rawAgentText)

        // Reject when the model proposed actions but every entry had an unknown/dropped kind.
        if let rawActions = rawJSON?["actions"] as? [Any], !rawActions.isEmpty, decision.actions.isEmpty {
            throw ProviderError.invalidResponse("Codex returned actions with no valid desktop action kinds")
        }

        let hasActions = !decision.actions.isEmpty
        let hasAnnotations = !decision.annotations.isEmpty
        let hasSpokenReply = !decision.spokenReply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasMemoryUpdates = decision.memoryUpdates.contains {
            !$0.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        if hasActions || hasAnnotations || hasSpokenReply || hasMemoryUpdates {
            return
        }

        // Allow silent completion only on a follow-up verification step when `done: true` was explicitly returned.
        let explicitDone = (rawJSON?["done"] as? Bool) == true
        let isFollowUpVerification = context.stepIndex > 0 && !context.previousOutcomes.isEmpty
        if explicitDone && isFollowUpVerification {
            return
        }

        throw ProviderError.invalidResponse("Codex returned an empty decision with no actions or result")
    }

    private static func extractJSONObjectDictionary(from text: String) -> [String: Any]? {
        guard let start = text.firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var idx = start
        while idx < text.endIndex {
            let ch = text[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        let snippet = String(text[start...idx])
                        guard let data = snippet.data(using: .utf8) else { return nil }
                        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    }
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func sanitizeErrorText(_ raw: String) -> String {
        let home = NSHomeDirectory()
        var collapsed = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else {
            return "Unknown Codex CLI error"
        }
        if !home.isEmpty {
            collapsed = collapsed.replacingOccurrences(of: home, with: "~")
        }
        let redacted = collapsed.replacingOccurrences(
            of: "(?i)(bearer\\s+[^\\s,;]+|sk-[a-z0-9_-]+|token[=:\\s]+[^\\s,;]+)",
            with: "[redacted]",
            options: .regularExpression
        )
        if redacted.count > 240 {
            return String(redacted.prefix(240)) + "..."
        }
        return redacted
    }
}
