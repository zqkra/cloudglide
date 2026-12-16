import Foundation

/// Moments in the life of one voice command, in the order they normally occur.
///
/// Every timestamp is `MonotonicClock.nowMs()`. A trace keeps the first occurrence of each stage,
/// so in a multi-step turn `firstToken`, `actionDecided` and `inputDispatched` describe the first
/// step, which is the one that produces the first visible action.
public enum LatencyStage: String, Codable, CaseIterable, Sendable {
    /// Benchmark only: first voiced sample of the replayed recording, as it was fed to capture.
    case audioSpeechStart
    /// Benchmark only: last voiced sample of the replayed recording, as it was fed to capture.
    case audioSpeechEnd
    /// First frame the detector attributed to the utterance, before the onset was confirmed.
    case speechOnset
    /// The detector confirmed speech (about 120 ms of voiced frames after the onset).
    case speechDetected
    /// The first preview transcript was shown.
    case firstPartial
    /// Speculation dispatched its first preparation (app index or DNS lookup).
    case prewarmStarted
    /// Last voiced frame of the utterance, as timestamped by the capture pipeline.
    case voiceEnd
    /// 200 ms of trailing silence: the early transcription of the clip started.
    case endpointCandidate
    /// The silence endpoint (or a manual finish) closed the utterance.
    case endpointDetected
    /// The final transcript is available to the router.
    case transcriptFinal
    /// The router committed to the local fast path or to the model.
    case routed
    /// The turn engine started the turn (task bookkeeping comes next).
    case turnStarted
    /// Task bookkeeping is done and the engine asks for the decision frame.
    case frameRequested
    /// The decision frame (latest capture or a fresh one) is in hand.
    case frameAcquired
    /// The engine called the provider.
    case modelCallStarted
    /// The provider wrote the request to its transport.
    case modelRequestSent
    /// The provider received the first streamed text.
    case firstToken
    /// The model's first executable action was parsed (streamed, or from the complete reply).
    case actionDecided
    /// The provider returned the complete decision.
    case modelResponseComplete
    /// The engine handed the first action to the desktop executor.
    case actionStarted
    /// The first OS-visible effect: a posted event, a pointer glide, an app activation or URL open.
    case inputDispatched
    /// The real pointer started moving toward a target.
    case pointerMoveStarted
    /// The pointer reached the target of that move.
    case pointerArrived
    /// The first desktop action finished and reported success.
    case actionConfirmed
    /// The command ended (turn result, local reply, or the transcript needed no action).
    case finished
}

extension LatencyStage {
    /// Whether an action counts toward `actionDecided`, `actionStarted` and `actionConfirmed`.
    /// Waits, overlay annotations and the finish marker produce no desktop input.
    public static func tracks(_ kind: DesktopActionKind) -> Bool {
        switch kind {
        case .wait, .annotate, .clearAnnotations, .finish, .systemNotify: return false
        default: return true
        }
    }
}

/// Records stage timestamps for one voice command.
///
/// A trace exists only while latency tracing is enabled; code on the hot path reaches it through
/// `LatencyTrace.current` or an explicit reference and does nothing when it is nil. Marking costs a
/// lock and a dictionary write and never suspends.
public final class LatencyTrace: @unchecked Sendable {
    /// The trace of the command the current task works on, if tracing is enabled.
    @TaskLocal public static var current: LatencyTrace?

    public let id: UInt64
    private let lock = NSLock()
    private var marks: [LatencyStage: Double] = [:]
    private var attributes: [String: String] = [:]
    private var outcome: String?

    public init(id: UInt64) {
        self.id = id
    }

    /// Records `stage` unless it was already recorded or the trace has finished.
    public func mark(_ stage: LatencyStage, at timestampMs: Double = MonotonicClock.nowMs()) {
        lock.lock()
        defer { lock.unlock() }
        guard outcome == nil, marks[stage] == nil else { return }
        marks[stage] = timestampMs
    }

    /// Sets a descriptive attribute such as the route or the speculation verdict. Later values win.
    public func annotate(_ key: String, _ value: String) {
        lock.lock()
        defer { lock.unlock() }
        guard outcome == nil else { return }
        attributes[key] = value
    }

    public func timestamp(of stage: LatencyStage) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        return marks[stage]
    }

    public func attribute(_ key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return attributes[key]
    }

    public var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return outcome != nil
    }

    /// Closes the trace and returns its record, or nil if it was already closed.
    public func finish(outcome: String, at timestampMs: Double = MonotonicClock.nowMs()) -> LatencyTraceRecord? {
        lock.lock()
        defer { lock.unlock() }
        guard self.outcome == nil else { return nil }
        marks[.finished] = marks[.finished] ?? timestampMs
        self.outcome = outcome
        return LatencyTraceRecord(id: id, outcome: outcome, marks: marks, attributes: attributes)
    }

    public func snapshot() -> LatencyTraceRecord {
        lock.lock()
        defer { lock.unlock() }
        return LatencyTraceRecord(id: id, outcome: outcome ?? "open", marks: marks, attributes: attributes)
    }
}

/// The stage timestamps and attributes of one finished command.
public struct LatencyTraceRecord: Codable, Sendable, Equatable {
    public let id: UInt64
    public let outcome: String
    /// Absolute monotonic timestamps in milliseconds, keyed by `LatencyStage.rawValue`.
    public let marks: [String: Double]
    public let attributes: [String: String]

    public init(id: UInt64, outcome: String, marks: [LatencyStage: Double], attributes: [String: String]) {
        self.id = id
        self.outcome = outcome
        self.marks = Dictionary(uniqueKeysWithValues: marks.map { ($0.key.rawValue, $0.value) })
        self.attributes = attributes
    }

    public init(id: UInt64, outcome: String, rawMarks: [String: Double], attributes: [String: String]) {
        self.id = id
        self.outcome = outcome
        self.marks = rawMarks
        self.attributes = attributes
    }

    public func timestamp(_ stage: LatencyStage) -> Double? {
        marks[stage.rawValue]
    }

    /// Milliseconds from the first available `from` stage to the first available `to` stage.
    public func interval(from: [LatencyStage], to: [LatencyStage]) -> Double? {
        guard let start = from.lazy.compactMap({ timestamp($0) }).first,
              let end = to.lazy.compactMap({ timestamp($0) }).first else { return nil }
        return end - start
    }

    /// The record with every timestamp made relative to `origin` (the earliest stage by default).
    public func relative(to origin: Double? = nil) -> [String: Double] {
        guard let base = origin ?? marks.values.min() else { return [:] }
        return marks.mapValues { $0 - base }
    }

    /// A copy with the benchmark's ground-truth stages added.
    public func adding(_ extra: [LatencyStage: Double], attributes moreAttributes: [String: String] = [:]) -> LatencyTraceRecord {
        var merged = marks
        for (stage, value) in extra where merged[stage.rawValue] == nil {
            merged[stage.rawValue] = value
        }
        return LatencyTraceRecord(
            id: id,
            outcome: outcome,
            rawMarks: merged,
            attributes: attributes.merging(moreAttributes) { _, new in new }
        )
    }
}

/// Receives finished traces. Implementations must not block the caller.
public protocol LatencyTraceSink: Sendable {
    func record(_ trace: LatencyTraceRecord)
}

/// Appends one JSON object per finished command to a file on a background queue.
public final class JSONLinesLatencyTraceSink: LatencyTraceSink, @unchecked Sendable {
    public let url: URL
    private let queue = DispatchQueue(label: "dev.cloudglide.latency-trace", qos: .utility)
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    public init(url: URL) {
        self.url = url
    }

    public func record(_ trace: LatencyTraceRecord) {
        queue.async { [url, encoder] in
            guard var line = try? encoder.encode(trace) else { return }
            line.append(0x0A)
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: url.path) {
                _ = fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: NSNumber(value: Int16(0o600))])
            }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        }
    }

    /// Waits until every record submitted so far is on disk.
    public func flush() {
        queue.sync {}
    }
}

/// Forwards finished traces to a closure; used by the latency benchmark.
public final class ClosureLatencyTraceSink: LatencyTraceSink, @unchecked Sendable {
    private let handler: @Sendable (LatencyTraceRecord) -> Void

    public init(_ handler: @escaping @Sendable (LatencyTraceRecord) -> Void) {
        self.handler = handler
    }

    public func record(_ trace: LatencyTraceRecord) {
        handler(trace)
    }
}
