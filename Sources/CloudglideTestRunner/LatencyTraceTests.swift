import Foundation
import CloudglideCore
import CloudglideMacOS

/// Executor double that reports its first OS-visible input the way `MacOSInputController` does.
private actor TracingDesktopExecutor: DesktopToolExecutor {
    private(set) var sawTrace = false

    func execute(action: DesktopAction, frame: ScreenFrame, mapper: CoordinateMapper) async throws -> ActionOutcome {
        if let trace = LatencyTrace.current {
            sawTrace = true
            trace.mark(.inputDispatched)
        }
        try await Task.sleep(for: .milliseconds(5))
        return ActionOutcome(actionID: action.id, kind: action.kind, succeeded: true, detail: "ok", durationMs: 5)
    }

    func releaseAllHeldInputs() async {}
}

/// Streams the first action before the complete decision arrives, like a subscription provider.
private struct StreamingTestProvider: ModelProvider {
    let action: DesktopAction
    let tailMs: Int

    var capabilities: ProviderCapabilities {
        ProviderCapabilities(
            providerID: "streaming-test", displayName: "Streaming Test", authMode: .testDouble,
            streamingAudioInput: false, streamingAudioOutput: false, streamingVideoInput: false,
            supportsImages: true, supportsTools: true, supportsStructuredOutput: true, supportsCancellation: true,
            recommendedPipeline: .cascadedBatch, defaultModel: "t", availableModels: ["t"], notes: ""
        )
    }

    func healthCheck() async -> ProviderHealth {
        ProviderHealth(providerID: "streaming-test", available: true, reason: "ok", capabilities: capabilities)
    }

    func decide(context: TurnContext) async throws -> ModelDecision {
        ModelDecision(spokenReply: "", actions: [action], done: true)
    }

    func decideStreaming(context: TurnContext, onChunk: @escaping @Sendable (StreamingDecisionChunk) async -> Void) async throws -> ModelDecision {
        let trace = LatencyTrace.current
        trace?.mark(.modelRequestSent)
        try await Task.sleep(for: .milliseconds(10))
        trace?.mark(.firstToken)
        await onChunk(.action(action, index: 0))
        try await Task.sleep(for: .milliseconds(tailMs))
        return ModelDecision(spokenReply: "", actions: [action], done: true)
    }
}

enum LatencyTraceTests {
    static func runAll() async throws {
        try traceKeepsFirstMarksAndCloses()
        try reportResolvesFallbacksAndGroups()
        try waveDecodingAndGroundTruth()
        try committedCorpusRoutesAsLabelled()
        try await engineMarksStagesInOrder()
        try await streamedActionIsMarkedBeforeTheReplyCompletes()
        try await replayedAudioReachesTheDetectorOnTime()
    }

    static func traceKeepsFirstMarksAndCloses() throws {
        let trace = LatencyTrace(id: 7)
        trace.mark(.voiceEnd, at: 100)
        trace.mark(.voiceEnd, at: 150)
        trace.annotate("route", "model")
        trace.annotate("route", "local")
        try expectEqual(trace.timestamp(of: .voiceEnd), 100, "The first occurrence of a stage wins")
        try expectEqual(trace.attribute("route"), "local", "Later attributes replace earlier ones")
        guard let record = trace.finish(outcome: "succeeded", at: 900) else { throw TestFailure(message: "finish returned nil") }
        try expectEqual(record.timestamp(.finished), 900)
        try expect(trace.finish(outcome: "again") == nil, "A trace closes once")
        trace.mark(.inputDispatched, at: 950)
        try expect(trace.timestamp(of: .inputDispatched) == nil, "A closed trace ignores marks")
        let decoded = try JSONDecoder().decode(LatencyTraceRecord.self, from: JSONEncoder().encode(record))
        try expectEqual(decoded, record)
    }

    static func reportResolvesFallbacksAndGroups() throws {
        func record(_ id: UInt64, route: String, marks: [LatencyStage: Double]) -> LatencyTraceRecord {
            LatencyTraceRecord(id: id, outcome: "succeeded", marks: marks, attributes: ["route": route])
        }
        let model = record(1, route: "model", marks: [
            .audioSpeechEnd: 0, .voiceEnd: 20, .endpointDetected: 440, .transcriptFinal: 445, .routed: 446,
            .turnStarted: 447, .frameAcquired: 480, .modelCallStarted: 500, .actionDecided: 1300, .actionStarted: 1310,
            .inputDispatched: 1350
        ])
        let rejected = record(5, route: "model", marks: [.audioSpeechEnd: 0, .actionStarted: 900])
        let local = record(2, route: "local", marks: [
            .audioSpeechEnd: 0, .voiceEnd: 20, .endpointDetected: 440, .transcriptFinal: 441, .routed: 442,
            .actionStarted: 442, .inputDispatched: 470, .actionConfirmed: 520
        ])
        let e2e = LatencySegment.endToEnd[0]
        try expectEqual(e2e.value(in: model), 1350)
        try expectEqual(e2e.value(in: local), 470)
        try expect(e2e.value(in: rejected) == nil, "An attempt that posted no input has no first visible action")
        let groups = LatencyReport.groups([model, local])
        try expectEqual(groups.map(\.group), ["all", "local", "model"])
        let all = groups[0].endToEnd.first { $0.name == e2e.name }
        try expectEqual(all?.summary.count, 2)
        try expectEqual(all?.summary.p50Ms, 470, "Nearest-rank p50 of two samples is the lower one")
        try expectEqual(all?.summary.p95Ms, 1350)
        try expect(LatencyReport.markdown(groups).contains("| Spoken end -> first visible action | 2 | 470 | 1350 |"))
        let fallback = record(3, route: "local-then-model", marks: [.voiceEnd: 0, .routed: 400, .actionStarted: 401, .actionDecided: 2_000])
        try expect(LatencySegment.stageBreakdown.first { $0.name.hasPrefix("Action handoff") }?.value(in: fallback) == nil,
                   "Stages from a local attempt and the model fallback are not subtracted")
        let lag = LatencySegment.endToEnd.first { $0.name.hasPrefix("Capture lag") }
        try expectEqual(lag?.value(in: record(4, route: "model", marks: [.audioSpeechEnd: 50, .voiceEnd: 20])), -30, "Capture lag keeps its sign")
    }

    static func waveDecodingAndGroundTruth() throws {
        var samples = [Float](repeating: 0, count: 16_000)
        for i in 4_000..<12_000 { samples[i] = 0.4 * Float(sin(Double(i) * 0.12)) }
        let decoded = try PCMWave.decode(PCMWave.encode(samples))
        try expectEqual(decoded.count, samples.count)
        try expect(zip(decoded, samples).allSatisfy { abs($0 - $1) < 0.0002 }, "16-bit round trip")
        try expectEqual(PCMWave.voicedRange(decoded), 4_000..<12_000)
        try expect(PCMWave.voicedRange([Float](repeating: 0.0005, count: 8_000)) == nil, "Idle noise has no voiced range")

        // 48 kHz stereo float32, the format QuickTime and `say` can produce.
        var data = Data()
        func append(_ s: String) { data.append(contentsOf: Array(s.utf8)) }
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { data.append(contentsOf: $0) } }
        let frames = 4_800
        append("RIFF"); u32(36 + frames * 8); append("WAVE")
        append("fmt "); u32(16); u16(3); u16(2); u32(48_000); u32(48_000 * 8); u16(8); u16(32)
        append("data"); u32(frames * 8)
        for _ in 0..<frames {
            withUnsafeBytes(of: Float(0.5).bitPattern.littleEndian) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: Float(-0.1).bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        let mono = try PCMWave.decode(data)
        try expectEqual(mono.count, 1_600, "100 ms resampled to 16 kHz")
        try expectApprox(Double(mono[800]), 0.2, accuracy: 0.0001, "Channels are averaged")
        let truncatedHeader = Data(Array("RIFF".utf8) + [0, 0, 0, 0] + Array("WAVEfmt ".utf8) + [16, 0, 0, 0] + [0xFE, 0xFF, 1, 0])
        let extensibleWithoutSubformat = Data(Array("RIFF".utf8) + [0, 0, 0, 0] + Array("WAVEfmt ".utf8) + [16, 0, 0, 0]
            + [0xFE, 0xFF, 1, 0, 0x80, 0x3E, 0, 0, 0, 0x7D, 0, 0, 2, 0, 16, 0])
        for invalid in [Data("not a wave".utf8), truncatedHeader, extensibleWithoutSubformat, data.prefix(data.count - 3)] {
            do {
                _ = try PCMWave.decode(invalid)
                throw TestFailure(message: "A malformed or truncated file must not decode")
            } catch is PCMWave.Error {}
        }
    }

    static func committedCorpusRoutesAsLabelled() throws {
        let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("scripts/latency/corpus.json")
        let corpus = try LatencyCorpus.load(from: url)
        try expectEqual(corpus.items.count, 20)
        try expect(Set(corpus.items.map(\.language)) == ["es", "en"])
        try expect(corpus.items.filter { $0.expectedRoute == "local" }.count >= 6)
        for action in ["openApp", "openSite", "click", "type", "drag"] {
            try expect(corpus.items.contains { $0.action == action }, "Corpus covers \(action)")
        }
        for item in corpus.items {
            let local: Bool
            switch DesktopRequest.parse(item.text) {
            case .findInPage?, .shortcut?: local = true
            default: local = false
            }
            try expectEqual(local ? "local" : "model", item.expectedRoute, item.id)
            for step in item.prepare ?? [] {
                try expect(["activate", "openURL", "openNewFile", "stageFile"].contains(step.kind), "\(item.id): \(step.kind)")
            }
        }
    }

    static func engineMarksStagesInOrder() async throws {
        let desktop = TracingDesktopExecutor()
        let provider = ScriptedModelProvider(decisions: [ModelDecision(spokenReply: "", actions: [DesktopAction(kind: .scroll, deltaY: -300, reason: "Scroll down")], done: true)])
        let engine = TurnEngine(provider: provider, screen: FakeScreenCapture(frames: [makeFrame(seq: 1)]), desktop: desktop,
                                memory: try MemoryStore(databasePath: ":memory:"), config: TurnEngineConfig(verificationSettleMs: 0))
        let trace = LatencyTrace(id: 1)
        let result = await LatencyTrace.$current.withValue(trace) { await engine.submitInstruction("Baja un poco") }
        try expect(result.succeeded)
        try expect(await desktop.sawTrace, "The executor runs with the command's trace")
        let order: [LatencyStage] = [.turnStarted, .frameRequested, .frameAcquired, .modelCallStarted, .modelResponseComplete, .actionStarted, .inputDispatched, .actionConfirmed]
        let times = try order.map { stage -> Double in
            guard let t = trace.timestamp(of: stage) else { throw TestFailure(message: "Missing \(stage.rawValue)") }
            return t
        }
        try expect(times == times.sorted(), "Stages are marked in pipeline order: \(zip(order.map(\.rawValue), times).map { "\($0)=\($1)" })")
        try expectEqual(trace.timestamp(of: .actionDecided), trace.timestamp(of: .modelResponseComplete), "A non-streamed action is decided when the reply completes")

        let untraced = await engine.submitInstruction("Baja otro poco")
        try expect(!untraced.cancelled, "Turns without a trace are unaffected")
    }

    static func streamedActionIsMarkedBeforeTheReplyCompletes() async throws {
        let desktop = TracingDesktopExecutor()
        let provider = StreamingTestProvider(action: DesktopAction(kind: .scroll, deltaY: -300, reason: "Scroll down"), tailMs: 150)
        let engine = TurnEngine(provider: provider, screen: FakeScreenCapture(frames: [makeFrame(seq: 1)]), desktop: desktop,
                                memory: try MemoryStore(databasePath: ":memory:"), config: TurnEngineConfig(verificationSettleMs: 0))
        let trace = LatencyTrace(id: 2)
        let result = await LatencyTrace.$current.withValue(trace) { await engine.submitInstruction("Scroll down") }
        try expect(result.succeeded)
        guard let sent = trace.timestamp(of: .modelRequestSent), let token = trace.timestamp(of: .firstToken),
              let decided = trace.timestamp(of: .actionDecided), let dispatched = trace.timestamp(of: .inputDispatched),
              let complete = trace.timestamp(of: .modelResponseComplete) else {
            throw TestFailure(message: "Missing streamed stages: \(trace.snapshot().marks)")
        }
        try expect(sent <= token && token <= decided && decided <= dispatched, "Request, token, decision and input are ordered")
        try expect(dispatched < complete, "A streamed action dispatches before the reply completes")
    }

    @MainActor
    static func replayedAudioReachesTheDetectorOnTime() async throws {
        var seed: UInt64 = 0xBADC_0FFE
        func noise(_ amp: Float) -> Float {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return (Float((seed >> 33) & 0xFFFF) / 32768.0 - 1.0) * amp
        }
        let speech: [Float] = (0..<14_400).map { i in
            let t = Float(i) / 16_000
            return (sin(2 * .pi * 155 * t) * 0.5 + sin(2 * .pi * 465 * t) * 0.35 + sin(2 * .pi * 930 * t) * 0.15) * 0.13 + noise(0.004)
        }
        let replay = AudioReplaySource(chunkMs: 21.3)
        let capture = AudioCaptureService(replay: replay)
        try expect(!capture.capturesMicrophone)
        var onset: Double = 0
        var completion: (count: Int, voiceEnd: Double, at: Double)?
        try capture.start(callbacks: .init(
            onSpeechStart: { onset = capture.currentSpeechOnsetMs },
            onUtteranceAudioReady: { samples, voiceEnd in
                completion = (samples.count, voiceEnd, MonotonicClock.nowMs())
            }
        ))
        defer { capture.stop() }
        replay.enqueue([Float](repeating: 0, count: LatencyBenchLead.samples) + speech)
        let deadline = MonotonicClock.nowMs() + 5_000
        while completion == nil, MonotonicClock.nowMs() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let completion, let playback = replay.currentPlayback else { throw TestFailure(message: "The replayed utterance never completed") }
        try expect(playback.finished)
        try expect(capture.lastCaptureChunkMs > 15 && capture.lastCaptureChunkMs < 60, "Chunk duration \(capture.lastCaptureChunkMs)")
        guard let voiced = PCMWave.voicedRange(speech) else { throw TestFailure(message: "No voiced range") }
        let spokenStart = playback.timeOfSample(LatencyBenchLead.samples + voiced.lowerBound)
        let spokenEnd = playback.timeOfSample(LatencyBenchLead.samples + voiced.upperBound)
        try expect(abs(onset - spokenStart) < 60, "Onset \(onset - spokenStart) ms from the spoken start")
        try expect(abs(completion.voiceEnd - spokenEnd) < 60, "Detected voice end \(completion.voiceEnd - spokenEnd) ms from the spoken end")
        let endpointDelay = completion.at - spokenEnd
        try expect(endpointDelay >= 360 && endpointDelay < 620, "Endpoint \(endpointDelay) ms after the spoken end")
        try expect(completion.count >= speech.count, "The clip keeps the whole utterance")
    }
}

/// Mirrors the benchmark's leading silence (`LatencyBenchAudio.leadSamples`, 400 ms).
enum LatencyBenchLead {
    static let samples = 6_400
}
