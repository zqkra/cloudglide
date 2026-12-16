import Foundation
@preconcurrency import AVFoundation
import os
import CloudglideCore

/// Microphone PCM stays in memory. The speech model receives only bounded, voiced clips.
@MainActor
public final class AudioCaptureService {
    public struct Callbacks {
        public var onAudioLevel: (Float) -> Void
        public var onSpeechStart: () -> Void
        public var onPreview: ([Float]) -> Void
        public var onEndpointCandidate: ([Float]) -> Void
        public var onEndpointCandidateRevoked: () -> Void
        public var onUtteranceAudioReady: ([Float], Double) -> Void

        public init(
            onAudioLevel: @escaping (Float) -> Void = { _ in },
            onSpeechStart: @escaping () -> Void = {},
            onPreview: @escaping ([Float]) -> Void = { _ in },
            onEndpointCandidate: @escaping ([Float]) -> Void = { _ in },
            onEndpointCandidateRevoked: @escaping () -> Void = {},
            onUtteranceAudioReady: @escaping ([Float], Double) -> Void = { _, _ in }
        ) {
            self.onAudioLevel = onAudioLevel
            self.onSpeechStart = onSpeechStart
            self.onPreview = onPreview
            self.onEndpointCandidate = onEndpointCandidate
            self.onEndpointCandidateRevoked = onEndpointCandidateRevoked
            self.onUtteranceAudioReady = onUtteranceAudioReady
        }
    }

    private final class AudioChunkQueue: Sendable {
        private struct State {
            var token: Int = 0
            var chunks: [[Float]] = []
            var queuedSamples: Int = 0
            var drainScheduled: Bool = false
        }

        private let maxQueuedSamples: Int
        private let state = OSAllocatedUnfairLock(initialState: State())

        init(maxQueuedSamples: Int) {
            self.maxQueuedSamples = maxQueuedSamples
        }

        func reset(token: Int) {
            state.withLock { state in
                state.token = token
                state.chunks.removeAll(keepingCapacity: true)
                state.queuedSamples = 0
                state.drainScheduled = false
            }
        }

        func isValid(token: Int) -> Bool {
            state.withLock { $0.token == token }
        }

        func enqueue(_ chunk: [Float], token: Int) -> Bool {
            state.withLock { state in
                guard state.token == token, !chunk.isEmpty else { return false }
                state.chunks.append(chunk)
                state.queuedSamples += chunk.count
                if state.queuedSamples > maxQueuedSamples, state.chunks.count > 1 {
                    var dropCount = 0
                    while state.queuedSamples > maxQueuedSamples, state.chunks.count - dropCount > 1 {
                        state.queuedSamples -= state.chunks[dropCount].count
                        dropCount += 1
                    }
                    if dropCount > 0 {
                        state.chunks.removeFirst(dropCount)
                    }
                }
                if state.drainScheduled {
                    return false
                }
                state.drainScheduled = true
                return true
            }
        }

        func takeAll(token: Int) -> [[Float]] {
            state.withLock { state in
                guard state.token == token else { return [] }
                let result = state.chunks
                state.chunks.removeAll(keepingCapacity: true)
                state.queuedSamples = 0
                state.drainScheduled = false
                return result
            }
        }
    }

    private final class EngineObserver: @unchecked Sendable {
        private let observer: any NSObjectProtocol

        init(engine: AVAudioEngine, handler: @escaping @Sendable () -> Void) {
            self.observer = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { _ in
                handler()
            }
        }

        deinit {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // 16 kHz mono PCM timing delegated to SpeechVADEngine
    private static let sampleRate: Double = SpeechVADEngine.sampleRate
    private static let frameSamples: Int = SpeechVADEngine.frameSamples
    private static let frameDurationMs: Double = SpeechVADEngine.frameDurationMs
    private static let maxQueuedSamples: Int = 32_000       // 2.0 s backpressure bound
    private static let audioLevelIntervalMs: Double = 33.0  // ~30 Hz UI level updates

    /// Raised while Cloudglide is actively thinking/acting so room noise, breathing, or speaker cues
    /// never accidentally abort an in-flight turn, while clear human speech still interrupts immediately.
    public var assistantBusy: Bool {
        get { vad.assistantBusy }
        set { vad.assistantBusy = newValue }
    }

    private var engine: AVAudioEngine?
    private var tapInstalled = false
    private var configObserver: EngineObserver?
    private var reconfigureTask: Task<Void, Never>?
    private let chunkQueue = AudioChunkQueue(maxQueuedSamples: AudioCaptureService.maxQueuedSamples)

    private var isListening = false
    private var callbacks = Callbacks()
    private var generation = 0

    // Streaming audio buffer & SpeechVADEngine
    private var pendingSamples: [Float] = []
    private var vad = SpeechVADEngine()
    private var lastAudioLevelAtMs: Double = 0
    private let replay: AudioReplaySource?

    /// - Parameter replay: Recorded audio to deliver instead of the microphone (latency benchmark only).
    public init(replay: AudioReplaySource? = nil) {
        self.replay = replay
    }

    /// False when recorded audio replaces the microphone, so no microphone permission is needed.
    public var capturesMicrophone: Bool { replay == nil }

    /// Timestamp of the first frame of the utterance in progress (0 when none).
    public var currentSpeechOnsetMs: Double { vad.speechOnsetMs }

    /// Duration of the most recent buffer the input delivered. Audio waits up to this long before
    /// detection sees it, so it bounds how late end of speech can be noticed.
    public private(set) var lastCaptureChunkMs: Double = 0

    public func start(callbacks: Callbacks) throws {
        stop()
        self.callbacks = callbacks
        resetAudioPipelineState()
        let token = generation
        chunkQueue.reset(token: token)
        do {
            try startEngine(token: token)
            isListening = true
        } catch {
            generation &+= 1
            chunkQueue.reset(token: generation)
            teardownEngine()
            self.callbacks = Callbacks()
            throw error
        }
    }

    public func stop() {
        generation &+= 1
        reconfigureTask?.cancel()
        reconfigureTask = nil
        chunkQueue.reset(token: generation)
        teardownEngine()
        isListening = false
        callbacks = Callbacks()
        resetAudioPipelineState()
    }

    @discardableResult
    public func finishUtterance() -> Bool {
        finishUtteranceInternal(flushPending: true)
    }

    private func startEngine(token: Int) throws {
        if let replay {
            let queue = chunkQueue
            replay.start { [weak self] chunk in
                guard self != nil, queue.enqueue(chunk, token: token) else { return }
                Task { @MainActor [weak self] in
                    self?.drainAudioQueue(expectedToken: token)
                }
            }
            return
        }
        let newEngine = AVAudioEngine()
        let inputNode = newEngine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw NSError(domain: "CloudglideAudio", code: 1, userInfo: [NSLocalizedDescriptionKey: "No active audio input device"])
        }

        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.sampleRate, channels: 1, interleaved: false) else {
            throw NSError(domain: "CloudglideAudio", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to configure 16 kHz audio converter"])
        }

        var monoFallbackFormat: AVAudioFormat?
        let converter: AVAudioConverter
        if let direct = AVAudioConverter(from: hwFormat, to: targetFormat) {
            converter = direct
        } else if hwFormat.channelCount > 1,
                  hwFormat.commonFormat == .pcmFormatFloat32,
                  !hwFormat.isInterleaved,
                  let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hwFormat.sampleRate, channels: 1, interleaved: false),
                  let monoConverter = AVAudioConverter(from: mono, to: targetFormat) {
            monoFallbackFormat = mono
            converter = monoConverter
        } else {
            throw NSError(domain: "CloudglideAudio", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to configure 16 kHz audio converter"])
        }

        engine = newEngine
        installAudioTap(
            inputNode,
            hwFormat: hwFormat,
            monoFallbackFormat: monoFallbackFormat,
            targetFormat: targetFormat,
            converter: converter,
            queue: chunkQueue,
            token: token
        )
        tapInstalled = true

        configObserver = EngineObserver(engine: newEngine) { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleReconfigure(expectedToken: token)
            }
        }

        newEngine.prepare()
        do {
            try newEngine.start()
        } catch {
            teardownEngine()
            throw error
        }
    }

    private func teardownEngine() {
        replay?.stop()
        configObserver = nil
        if let activeEngine = engine {
            if tapInstalled {
                activeEngine.inputNode.removeTap(onBus: 0)
                tapInstalled = false
            }
            activeEngine.stop()
            activeEngine.reset()
            engine = nil
        } else {
            tapInstalled = false
        }
    }

    private func scheduleReconfigure(expectedToken: Int) {
        guard isListening, generation == expectedToken else { return }
        reconfigureTask?.cancel()
        reconfigureTask = Task { @MainActor [weak self] in
            await self?.reconfigureEngine(expectedToken: expectedToken)
        }
    }

    private func reconfigureEngine(expectedToken: Int) async {
        // Debounce rapid macOS route-change bursts (e.g. Bluetooth HFP/A2DP switching)
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled, isListening, generation == expectedToken else { return }

        drainAudioQueue(expectedToken: expectedToken)
        guard !Task.isCancelled, isListening, generation == expectedToken else { return }

        if vad.inSpeech, vad.triggered {
            _ = finishUtteranceInternal(flushPending: true)
            guard !Task.isCancelled, isListening, generation == expectedToken else { return }
        }

        teardownEngine()
        generation &+= 1
        let newToken = generation
        chunkQueue.reset(token: newToken)
        resetAudioPipelineState()

        let retryDelaysMs: [UInt64] = [0, 200, 400, 700]
        for delayMs in retryDelaysMs {
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard !Task.isCancelled, isListening, generation == newToken else { return }
            do {
                try startEngine(token: newToken)
                reconfigureTask = nil
                return
            } catch {
                teardownEngine()
            }
        }

        stop()
    }

    // AVAudioEngine invokes its tap off the main actor. Convert and enqueue into a bounded FIFO.
    private nonisolated func installAudioTap(
        _ node: AVAudioInputNode,
        hwFormat: AVAudioFormat,
        monoFallbackFormat: AVAudioFormat?,
        targetFormat: AVAudioFormat,
        converter: AVAudioConverter,
        queue: AudioChunkQueue,
        token: Int
    ) {
        node.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            guard self != nil, buffer.frameLength > 0, queue.isValid(token: token) else { return }

            let inputBuffer: AVAudioPCMBuffer
            if let monoFormat = monoFallbackFormat {
                guard let src = buffer.floatChannelData?[0],
                      let monoBuffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
                      let dst = monoBuffer.floatChannelData?[0] else { return }
                monoBuffer.frameLength = buffer.frameLength
                dst.update(from: src, count: Int(buffer.frameLength))
                inputBuffer = monoBuffer
            } else {
                inputBuffer = buffer
            }

            let ratio = targetFormat.sampleRate / inputBuffer.format.sampleRate
            let outFrames = AVAudioFrameCount(max(1, Int(ceil(Double(inputBuffer.frameLength) * ratio)) + 32))
            guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) else { return }

            var error: NSError?
            var didSupply = false
            let status = converter.convert(to: converted, error: &error) { _, outStatus in
                if didSupply {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                didSupply = true
                outStatus.pointee = .haveData
                return inputBuffer
            }

            if status == .error || error != nil {
                converter.reset()
                return
            }

            let count = Int(converted.frameLength)
            guard count > 0, let channelData = converted.floatChannelData?[0] else { return }
            let chunk = Array(UnsafeBufferPointer(start: channelData, count: count))
            if queue.enqueue(chunk, token: token) {
                Task { @MainActor [weak self] in
                    self?.drainAudioQueue(expectedToken: token)
                }
            }
        }
    }

    private func drainAudioQueue(expectedToken: Int) {
        guard isListening, generation == expectedToken else { return }
        let chunks = chunkQueue.takeAll(token: expectedToken)
        guard let lastChunk = chunks.last else { return }
        lastCaptureChunkMs = Double(lastChunk.count) * 1_000 / Self.sampleRate

        for chunk in chunks {
            pendingSamples.append(contentsOf: chunk)
        }

        let totalFrames = pendingSamples.count / Self.frameSamples
        guard totalFrames > 0 else { return }

        let consumableCount = totalFrames * Self.frameSamples
        let batch = Array(pendingSamples.prefix(consumableCount))
        pendingSamples.removeFirst(consumableCount)

        let nowMs = MonotonicClock.nowMs()
        var batchPeakLevel: Float = 0
        var offset = 0

        for frameIndex in 0..<totalFrames {
            guard isListening, generation == expectedToken else { return }
            let end = offset + Self.frameSamples
            let frameTimeMs = nowMs - Double(totalFrames - 1 - frameIndex) * Self.frameDurationMs
            let level = processFrame(batch[offset..<end], timestampMs: frameTimeMs, expectedToken: expectedToken)
            if level > batchPeakLevel { batchPeakLevel = level }
            offset = end
        }

        guard isListening, generation == expectedToken else { return }

        if lastAudioLevelAtMs == 0 || nowMs - lastAudioLevelAtMs >= Self.audioLevelIntervalMs {
            lastAudioLevelAtMs = nowMs
            callbacks.onAudioLevel(batchPeakLevel)
        }
    }

    private func processFrame(_ frame: ArraySlice<Float>, timestampMs: Double, expectedToken: Int) -> Float {
        let (level, events) = vad.processFrame(frame, timestampMs: timestampMs)
        for event in events {
            guard isListening, generation == expectedToken else { return level }
            switch event {
            case .speechStarted:
                callbacks.onSpeechStart()
            case .previewReady(let samples):
                callbacks.onPreview(samples)
            case .endpointCandidate(let samples):
                callbacks.onEndpointCandidate(samples)
            case .endpointCandidateRevoked:
                callbacks.onEndpointCandidateRevoked()
            case .utteranceCompleted(let samples, let voiceEndMs):
                callbacks.onUtteranceAudioReady(samples, voiceEndMs)
            }
        }
        return level
    }

    @discardableResult
    private func finishUtteranceInternal(flushPending: Bool) -> Bool {
        guard isListening, vad.inSpeech else { return false }
        let extra: [Float]
        if flushPending, !pendingSamples.isEmpty {
            extra = pendingSamples
            pendingSamples.removeAll(keepingCapacity: true)
        } else {
            extra = []
        }
        guard let event = vad.finishUtterance(extraSamples: extra),
              case .utteranceCompleted(let captured, let voiceEndMs) = event else {
            return false
        }
        callbacks.onUtteranceAudioReady(captured, voiceEndMs)
        return true
    }

    private func resetAudioPipelineState() {
        pendingSamples.removeAll(keepingCapacity: true)
        vad.resetAll()
        lastAudioLevelAtMs = 0
    }
}
