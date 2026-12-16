import Foundation

/// A named interval between two stages. Each end lists alternatives in priority order, so a
/// segment still resolves when an optional stage (for example a provider without streaming) is absent.
public struct LatencySegment: Sendable, Equatable {
    public let name: String
    public let from: [LatencyStage]
    public let to: [LatencyStage]
    /// True for differences that can legitimately be negative, such as capture lag.
    public let signed: Bool

    public init(_ name: String, from: [LatencyStage], to: [LatencyStage], signed: Bool = false) {
        self.name = name
        self.from = from
        self.to = to
        self.signed = signed
    }

    /// The first visible action is the first OS-visible input reported by the executor. A command
    /// whose executor never reported one (a rejected or failed attempt) has no end-to-end value.
    public static let firstVisible: [LatencyStage] = [.inputDispatched]

    /// Consecutive stages; together they add up to the end-to-end time for a typical turn.
    public static let stageBreakdown: [LatencySegment] = [
        LatencySegment("Endpoint wait (voice end -> endpoint)", from: [.voiceEnd], to: [.endpointDetected]),
        LatencySegment("Final transcript (endpoint -> text)", from: [.endpointDetected], to: [.transcriptFinal]),
        LatencySegment("Routing (text -> route)", from: [.transcriptFinal], to: [.routed]),
        LatencySegment("Turn start (route -> engine)", from: [.routed], to: [.turnStarted]),
        LatencySegment("Task bookkeeping (memory store)", from: [.turnStarted], to: [.frameRequested]),
        LatencySegment("Decision frame", from: [.frameRequested, .turnStarted], to: [.frameAcquired]),
        LatencySegment("Context build", from: [.frameAcquired], to: [.modelCallStarted]),
        LatencySegment("Provider request prep", from: [.modelCallStarted], to: [.modelRequestSent]),
        LatencySegment("Time to first token", from: [.modelRequestSent, .modelCallStarted], to: [.firstToken]),
        LatencySegment("First token -> action parsed", from: [.firstToken], to: [.actionDecided]),
        LatencySegment("Model call -> action parsed", from: [.modelCallStarted], to: [.actionDecided]),
        LatencySegment("Action handoff (parsed -> executor)", from: [.actionDecided, .routed], to: [.actionStarted]),
        LatencySegment("Executor -> first input", from: [.actionStarted], to: [.inputDispatched]),
        LatencySegment("Pointer glide (move start -> arrival)", from: [.pointerMoveStarted], to: [.pointerArrived]),
        LatencySegment("First input -> action confirmed", from: firstVisible, to: [.actionConfirmed])
    ]

    public static let endToEnd: [LatencySegment] = [
        LatencySegment("Spoken end -> first visible action", from: [.audioSpeechEnd], to: firstVisible),
        LatencySegment("Spoken start -> first visible action", from: [.audioSpeechStart], to: firstVisible),
        LatencySegment("Detected voice end -> first visible action", from: [.voiceEnd], to: firstVisible),
        LatencySegment("Speech onset -> first visible action", from: [.speechOnset], to: firstVisible),
        LatencySegment("Spoken end -> final transcript", from: [.audioSpeechEnd], to: [.transcriptFinal]),
        LatencySegment("Spoken end -> action confirmed", from: [.audioSpeechEnd], to: [.actionConfirmed]),
        LatencySegment("Capture lag (spoken end -> detected voice end)", from: [.audioSpeechEnd], to: [.voiceEnd], signed: true),
        LatencySegment("Speculation lead (prewarm -> final transcript)", from: [.prewarmStarted], to: [.transcriptFinal])
    ]

    /// The interval, or nil when an end is missing or the ends belong to different attempts
    /// (a local attempt that fell back to the model can leave them out of order).
    public func value(in record: LatencyTraceRecord) -> Double? {
        guard let interval = record.interval(from: from, to: to), signed || interval >= 0 else { return nil }
        return interval
    }
}

public struct LatencySegmentSummary: Codable, Sendable, Equatable {
    public let name: String
    public let summary: LatencySummary
}

public struct LatencyGroupSummary: Codable, Sendable, Equatable {
    public let group: String
    public let commands: Int
    public let endToEnd: [LatencySegmentSummary]
    public let stages: [LatencySegmentSummary]
}

public enum LatencyReport {
    public static func summarize(_ records: [LatencyTraceRecord], group: String) -> LatencyGroupSummary {
        func summaries(_ segments: [LatencySegment]) -> [LatencySegmentSummary] {
            segments.compactMap { segment in
                let values = records.compactMap { segment.value(in: $0) }
                guard !values.isEmpty else { return nil }
                return LatencySegmentSummary(name: segment.name, summary: LatencySummary.compute(from: values))
            }
        }
        return LatencyGroupSummary(
            group: group,
            commands: records.count,
            endToEnd: summaries(LatencySegment.endToEnd),
            stages: summaries(LatencySegment.stageBreakdown)
        )
    }

    /// Overall, then one group per value of the `route` attribute (`local`, `model`).
    public static func groups(_ records: [LatencyTraceRecord]) -> [LatencyGroupSummary] {
        var result = [summarize(records, group: "all")]
        let routes = Set(records.compactMap { $0.attributes["route"] }).sorted()
        for route in routes {
            result.append(summarize(records.filter { $0.attributes["route"] == route }, group: route))
        }
        return result
    }

    public static func markdown(_ groups: [LatencyGroupSummary]) -> String {
        func fmt(_ value: Double) -> String { String(format: "%.0f", value) }
        var out = ""
        for group in groups {
            out += "### \(group.group) (\(group.commands) commands)\n\n"
            out += "| Interval | n | p50 ms | p95 ms | min ms | max ms |\n| --- | ---: | ---: | ---: | ---: | ---: |\n"
            for row in group.endToEnd + group.stages {
                let s = row.summary
                out += "| \(row.name) | \(s.count) | \(fmt(s.p50Ms)) | \(fmt(s.p95Ms)) | \(fmt(s.minMs)) | \(fmt(s.maxMs)) |\n"
            }
            out += "\n"
        }
        return out
    }
}

/// One replayed utterance in a latency benchmark run.
public struct LatencyBenchItemResult: Codable, Sendable, Equatable {
    public let id: String
    public let run: Int
    public let language: String
    public let action: String
    public let expectedRoute: String
    public let text: String
    /// The trace chosen for the utterance (the last one that reached the router), if any.
    public let trace: LatencyTraceRecord?
    /// How many traces the utterance produced. More than one means the detector split it.
    public let traceCount: Int
    /// Set when the run gave up waiting or could not prepare the item.
    public let error: String?

    public init(id: String, run: Int, language: String, action: String, expectedRoute: String, text: String,
                trace: LatencyTraceRecord?, traceCount: Int, error: String?) {
        self.id = id
        self.run = run
        self.language = language
        self.action = action
        self.expectedRoute = expectedRoute
        self.text = text
        self.trace = trace
        self.traceCount = traceCount
        self.error = error
    }

    public var route: String? { trace?.attributes["route"] }
    public var transcript: String? { trace?.attributes["transcript"] }

    /// Spoken end to first visible action, when both are known.
    public var endToEndMs: Double? {
        trace.flatMap { LatencySegment.endToEnd[0].value(in: $0) }
    }
}

/// The complete output of a latency benchmark run.
public struct LatencyBenchResult: Codable, Sendable, Equatable {
    public let mode: String
    public let machine: String
    public let date: String
    public let environment: [String: String]
    public let items: [LatencyBenchItemResult]
    public let groups: [LatencyGroupSummary]

    public init(mode: String, machine: String, date: String, environment: [String: String], items: [LatencyBenchItemResult]) {
        self.mode = mode
        self.machine = machine
        self.date = date
        self.environment = environment
        self.items = items
        self.groups = LatencyReport.groups(items.compactMap(\.trace))
    }

    public func markdown() -> String {
        func fmt(_ value: Double?) -> String { value.map { String(format: "%.0f", $0) } ?? "-" }
        var out = "# Cloudglide latency benchmark (\(mode))\n\n"
        out += "- Machine: \(machine)\n- Date: \(date)\n"
        for key in environment.keys.sorted() { out += "- \(key): \(environment[key] ?? "")\n" }
        out += "\nPercentiles use the nearest rank. \"First visible action\" is the first OS-visible input "
        out += "(posted event, pointer glide start, app activation or URL open).\n\n"
        out += LatencyReport.markdown(groups)
        out += "### Per utterance\n\n"
        out += "| id | run | route (expected) | transcript | prewarm | spoken end -> transcript ms | spoken end -> first input ms | outcome |\n"
        out += "| --- | ---: | --- | --- | --- | ---: | ---: | --- |\n"
        for item in items {
            let route = "\(item.route ?? "-") (\(item.expectedRoute))"
            let transcript = (item.transcript ?? "-").replacingOccurrences(of: "|", with: "/")
            let outcome = item.error ?? (item.trace?.outcome ?? "no trace") + (item.traceCount > 1 ? ", split into \(item.traceCount)" : "")
            let toTranscript = item.trace?.interval(from: [.audioSpeechEnd], to: [.transcriptFinal])
            out += "| \(item.id) | \(item.run) | \(route) | \(transcript) | \(item.trace?.attributes["prewarm"] ?? "-") | \(fmt(toTranscript)) | \(fmt(item.endToEndMs)) | \(outcome) |\n"
        }
        return out
    }
}
