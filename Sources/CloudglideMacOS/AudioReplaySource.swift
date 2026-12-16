import Foundation
import CloudglideCore

/// Replaces the microphone with recorded 16 kHz mono audio for the latency benchmark.
///
/// A dedicated thread delivers fixed-size chunks on a real-time schedule, the way the input tap
/// delivers buffers, so detection, transcription and the turn run exactly as they would live.
/// Between utterances it delivers low-level noise like an idle microphone.
public final class AudioReplaySource: @unchecked Sendable {
    /// When the queued utterance played, in `MonotonicClock` milliseconds.
    public struct Playback: Sendable, Equatable {
        /// The moment its first sample would have been spoken into a microphone.
        public let originMs: Double
        public let sampleCount: Int
        /// True once its last sample was delivered.
        public let finished: Bool

        /// The moment sample `index` would have been spoken.
        public func timeOfSample(_ index: Int) -> Double {
            originMs + Double(index) * 1_000 / SpeechVADEngine.sampleRate
        }
    }

    public let chunkSamples: Int
    private let noiseAmplitude: Float
    private let lock = NSLock()
    private var pending: [Float] = []
    private var cursor = 0
    private var playback: Playback?
    private var runToken = 0
    private var noiseState: UInt64 = 0x9E37_79B9_7F4A_7C15

    /// - Parameters:
    ///   - chunkMs: Duration of each delivered buffer. Match the input tap of the Mac under test.
    ///   - noiseAmplitude: Peak amplitude of the idle noise between utterances.
    public init(chunkMs: Double = 21.3, noiseAmplitude: Float = 0.0005) {
        self.chunkSamples = max(SpeechVADEngine.frameSamples, Int((chunkMs * SpeechVADEngine.sampleRate / 1_000).rounded()))
        self.noiseAmplitude = noiseAmplitude
    }

    /// Queues one utterance. Any utterance still playing is replaced.
    public func enqueue(_ samples: [Float]) {
        lock.lock()
        defer { lock.unlock() }
        pending = samples
        cursor = 0
        playback = nil
    }

    /// Drops the rest of the queued utterance; idle noise follows.
    public func cancel() {
        lock.lock()
        defer { lock.unlock() }
        pending = []
        cursor = 0
    }

    public var currentPlayback: Playback? {
        lock.lock()
        defer { lock.unlock() }
        return playback
    }

    public var isIdle: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cursor >= pending.count
    }

    /// Starts delivering chunks to `deliver` from a background thread until `stop()`.
    func start(deliver: @escaping @Sendable ([Float]) -> Void) {
        lock.lock()
        runToken &+= 1
        let token = runToken
        lock.unlock()
        let intervalNs = UInt64(Double(chunkSamples) * 1_000_000_000 / SpeechVADEngine.sampleRate)
        let thread = Thread { [weak self] in
            var deadline = DispatchTime.now().uptimeNanoseconds
            while let self {
                deadline += intervalNs
                let now = DispatchTime.now().uptimeNanoseconds
                if deadline > now {
                    Thread.sleep(forTimeInterval: Double(deadline - now) / 1_000_000_000)
                }
                guard let chunk = self.nextChunk(token: token) else { return }
                deliver(chunk)
            }
        }
        thread.name = "Cloudglide audio replay"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() {
        lock.lock()
        runToken &+= 1
        lock.unlock()
    }

    private func nextChunk(token: Int) -> [Float]? {
        lock.lock()
        defer { lock.unlock() }
        guard token == runToken else { return nil }
        var chunk = [Float](repeating: 0, count: chunkSamples)
        for i in 0..<chunkSamples {
            noiseState = noiseState &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            chunk[i] = (Float(noiseState >> 40) / Float(1 << 24) - 0.5) * 2 * noiseAmplitude
        }
        if cursor < pending.count {
            let startCursor = cursor
            let take = min(chunkSamples, pending.count - cursor)
            for i in 0..<take { chunk[i] += pending[cursor + i] }
            cursor += take
            // A chunk is delivered once its last sample is captured, so the utterance's first sample
            // was spoken (startCursor + chunkSamples) samples before now. Delivery is never early but
            // can be late when the scheduler coalesces wake-ups, so the earliest estimate is the best.
            let origin = MonotonicClock.nowMs() - Double(startCursor + chunkSamples) * 1_000 / SpeechVADEngine.sampleRate
            playback = Playback(
                originMs: min(origin, playback?.originMs ?? origin),
                sampleCount: pending.count,
                finished: cursor >= pending.count
            )
        }
        return chunk
    }
}
