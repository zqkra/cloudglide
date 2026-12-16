import AppKit
import Foundation
import CloudglideCore
import CloudglideMacOS
import CloudglideProviders
import CloudglideUI

// Voice-to-action latency benchmark. See scripts/latency/README.md.
//
//   cloudglide latency-bench prepare-audio --corpus <corpus.json> [--force]
//   cloudglide latency-bench record        --corpus <corpus.json> [--only id,id] [--force]
//   cloudglide latency-bench pipeline      --corpus <corpus.json> --out <dir> [--runs N] [--chunk-ms 21.3]
//   cloudglide latency-bench run           --corpus <corpus.json> --out <dir> [--runs N] [--chunk-ms 21.3]
//
// `run` (which requires --share-screen) launches the full app with recorded audio in place of the microphone: real detector,
// recognizer, speculation, router, provider, screen capture and input. It performs the commands.
// `pipeline` is headless and stops at the router (no provider, no input), so it runs anywhere.

struct LatencyBenchOptions {
    let corpusURL: URL
    let outputURL: URL
    let runs: Int
    let only: Set<String>?
    let chunkMs: Double
    let warmups: Int
    let settleMs: UInt64
    let timeoutSeconds: Double
    let force: Bool
    /// Browser for `openURL` preparations (app name or bundle path); the default browser when nil.
    let browser: String?
    /// Seconds without keyboard or mouse input required before each utterance; 0 disables the gate.
    let idleGateSeconds: Double

    static func parse(_ args: [String]) throws -> LatencyBenchOptions {
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        guard let corpus = value("--corpus") else {
            throw PCMWave.Error.invalid("Missing --corpus <corpus.json>")
        }
        let corpusURL = URL(fileURLWithPath: (corpus as NSString).expandingTildeInPath).standardizedFileURL
        let out = value("--out").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL }
            ?? corpusURL.deletingLastPathComponent().appendingPathComponent("results", isDirectory: true)
        return LatencyBenchOptions(
            corpusURL: corpusURL,
            outputURL: out,
            runs: max(1, Int(value("--runs") ?? "1") ?? 1),
            only: value("--only").map { Set($0.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }) },
            chunkMs: max(10, Double(value("--chunk-ms") ?? "21.3") ?? 21.3),
            warmups: max(0, Int(value("--warmups") ?? "1") ?? 1),
            settleMs: UInt64(max(0, Int(value("--settle-ms") ?? "1500") ?? 1500)),
            timeoutSeconds: max(5, Double(value("--timeout") ?? "45") ?? 45),
            force: args.contains("--force"),
            browser: value("--browser"),
            idleGateSeconds: max(0, Double(value("--idle-gate") ?? "0") ?? 0)
        )
    }

    var corpusDirectory: URL { corpusURL.deletingLastPathComponent() }

    func selectedItems(_ corpus: LatencyCorpus) -> [LatencyCorpus.Item] {
        guard let only else { return corpus.items }
        let unknown = only.subtracting(corpus.items.map(\.id))
        guard unknown.isEmpty, !only.isEmpty else {
            fputs("--only names utterances that are not in the corpus: \(unknown.sorted().joined(separator: ", "))\n", stderr)
            exit(2)
        }
        return corpus.items.filter { only.contains($0.id) }
    }
}

/// Collects finished traces from any thread.
final class LatencyRecordCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [LatencyTraceRecord] = []

    var sink: ClosureLatencyTraceSink {
        ClosureLatencyTraceSink { [weak self] record in self?.append(record) }
    }

    private func append(_ record: LatencyTraceRecord) {
        lock.lock()
        stored.append(record)
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return stored.count
    }

    func records(from index: Int) -> [LatencyTraceRecord] {
        lock.lock()
        defer { lock.unlock() }
        return index < stored.count ? Array(stored[index...]) : []
    }
}

enum LatencyBenchAudio {
    /// Leading silence before each utterance, so the detector sees an idle microphone first.
    static let leadSamples = 6_400

    static func load(_ item: LatencyCorpus.Item, in directory: URL) throws -> [Float] {
        let url = item.wavURL(relativeTo: directory)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw PCMWave.Error.invalid("Missing recording \(url.path). Run `cloudglide latency-bench prepare-audio` or `record` first.")
        }
        return try PCMWave.decode(Data(contentsOf: url))
    }

    /// Installed `say` voices as (name, locale).
    static func installedVoices() -> [(name: String, locale: String)] {
        guard let output = run("/usr/bin/say", ["-v", "?"]) else { return [] }
        let pattern = try? NSRegularExpression(pattern: #"^(.+?)\s+([a-z]{2,3}_[A-Za-z0-9]+)\s+#"#)
        return output.split(separator: "\n").compactMap { line in
            let text = String(line)
            guard let match = pattern?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let name = Range(match.range(at: 1), in: text), let locale = Range(match.range(at: 2), in: text) else { return nil }
            return (String(text[name]), String(text[locale]))
        }
    }

    /// Voices that are always installed but are sound effects rather than speech.
    private static let noveltyVoices: Set<String> = [
        "Albert", "Bad News", "Bahh", "Bells", "Boing", "Bubbles", "Cellos", "Wobble", "Good News",
        "Jester", "Organ", "Superstar", "Trinoids", "Whisper", "Zarvox", "Junior", "Ralph", "Fred", "Kathy"
    ]
    private static let defaultVoices = ["es": ["Paulina", "Mónica"], "en": ["Samantha", "Daniel"]]

    /// `say` silently falls back to the system voice for a name it does not have, and some installed
    /// voices are not listed by `say -v ?`. A voice exists when its output differs from the fallback's.
    static func isAvailable(voice: String) -> Bool {
        let directory = FileManager.default.temporaryDirectory
        let probe = directory.appendingPathComponent("cloudglide-voice-\(UUID().uuidString).aiff")
        let fallback = directory.appendingPathComponent("cloudglide-voice-\(UUID().uuidString).aiff")
        defer {
            try? FileManager.default.removeItem(at: probe)
            try? FileManager.default.removeItem(at: fallback)
        }
        guard run("/usr/bin/say", ["-v", voice, "-o", probe.path, "uno dos"]) != nil,
              run("/usr/bin/say", ["-v", "Cloudglide No Such Voice", "-o", fallback.path, "uno dos"]) != nil,
              let a = try? Data(contentsOf: probe), let b = try? Data(contentsOf: fallback) else { return false }
        return a != b
    }

    static func voice(for item: LatencyCorpus.Item, installed: [(name: String, locale: String)]) -> String? {
        let preferred = [item.voice].compactMap { $0 } + (defaultVoices[item.language] ?? [])
        if let voice = preferred.first(where: isAvailable(voice:)) { return voice }
        let listed = installed.filter { $0.locale.hasPrefix(item.language + "_") && !noveltyVoices.contains($0.name) }
        return listed.first?.name
    }

    static func synthesize(_ item: LatencyCorpus.Item, voice: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("cloudglide-say-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: temp) }
        guard run("/usr/bin/say", ["-v", voice, "-o", temp.path, "--file-format=WAVE", "--data-format=LEI16@16000", item.text]) != nil else {
            throw PCMWave.Error.invalid("say failed for \(item.id) with voice \(voice)")
        }
        let samples = try PCMWave.decode(Data(contentsOf: temp))
        guard PCMWave.voicedRange(samples) != nil else { throw PCMWave.Error.invalid("say produced silence for \(item.id)") }
        try PCMWave.encode(samples).write(to: url, options: .atomic)
    }

    @discardableResult
    static func run(_ path: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func environment(chunkMs: Double) -> [String: String] {
        let info = Bundle.main.infoDictionary
        var env: [String: String] = [
            "App version": "\(info?["CFBundleShortVersionString"] as? String ?? "dev") (\(info?["CFBundleVersion"] as? String ?? "-"))",
            "macOS": ProcessInfo.processInfo.operatingSystemVersionString,
            "Replay buffer": String(format: "%.1f ms", chunkMs)
        ]
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        if size > 0 {
            var buffer = [CChar](repeating: 0, count: size)
            sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0)
            env["CPU"] = String(cString: buffer)
        }
        return env
    }

    static func write(_ result: LatencyBenchResult, to directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let base = directory.appendingPathComponent("latency-\(result.mode)-\(stamp)")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(result).write(to: base.appendingPathExtension("json"), options: .atomic)
        try result.markdown().write(to: base.appendingPathExtension("md"), atomically: true, encoding: .utf8)
        return base
    }

    /// Ground-truth speech start and end of the replayed clip.
    static func groundTruth(_ playback: AudioReplaySource.Playback?, voiced: Range<Int>?) -> [LatencyStage: Double] {
        guard let playback, let voiced else { return [:] }
        return [
            .audioSpeechStart: playback.timeOfSample(leadSamples + voiced.lowerBound),
            .audioSpeechEnd: playback.timeOfSample(leadSamples + voiced.upperBound)
        ]
    }

    /// The trace that describes the utterance: the last one that reached the router, otherwise the last one.
    static func primary(_ records: [LatencyTraceRecord]) -> LatencyTraceRecord? {
        records.last(where: { $0.timestamp(.routed) != nil }) ?? records.last(where: { $0.attributes["transcript"] != nil }) ?? records.last
    }
}

// MARK: - CLI subcommands

enum LatencyBenchCLI {
    static func run(_ args: [String]) async {
        guard let command = args.first else {
            fputs("Usage: cloudglide latency-bench prepare-audio|record|pipeline|run --corpus <corpus.json> [--out <dir>]\n", stderr)
            exit(2)
        }
        let options: LatencyBenchOptions
        let corpus: LatencyCorpus
        do {
            options = try LatencyBenchOptions.parse(Array(args.dropFirst()))
            corpus = try LatencyCorpus.load(from: options.corpusURL)
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            exit(2)
        }
        switch command {
        case "prepare-audio":
            prepareAudio(corpus, options)
        case "record":
            await LatencyRecorder.record(corpus, options)
        case "pipeline":
            await LatencyPipelineBench.run(corpus, options)
        default:
            fputs("Unknown latency-bench command \(command)\n", stderr)
            exit(2)
        }
    }

    static func prepareAudio(_ corpus: LatencyCorpus, _ options: LatencyBenchOptions) {
        let voices = LatencyBenchAudio.installedVoices()
        var failures = 0
        for item in options.selectedItems(corpus) {
            let url = item.wavURL(relativeTo: options.corpusDirectory)
            if FileManager.default.fileExists(atPath: url.path), !options.force {
                print("keep \(item.id): \(url.lastPathComponent)")
                continue
            }
            guard let voice = LatencyBenchAudio.voice(for: item, installed: voices) else {
                print("FAIL \(item.id): no installed say voice for \(item.language)")
                failures += 1
                continue
            }
            do {
                try LatencyBenchAudio.synthesize(item, voice: voice, to: url)
                print("wrote \(item.id) with \(voice): \(url.path)")
            } catch {
                print("FAIL \(item.id): \(error.localizedDescription)")
                failures += 1
            }
        }
        exit(failures == 0 ? 0 : 1)
    }
}

// MARK: - Recording real voices

@MainActor
enum LatencyRecorder {
    static func record(_ corpus: LatencyCorpus, _ options: LatencyBenchOptions) async {
        guard await PermissionsManager.requestMicrophone() else {
            fputs("Microphone access is required (System Settings > Privacy & Security > Microphone for your terminal).\n", stderr)
            exit(1)
        }
        let capture = AudioCaptureService()
        var chunkSamples: [Double] = []
        for item in options.selectedItems(corpus) {
            let url = item.wavURL(relativeTo: options.corpusDirectory)
            if FileManager.default.fileExists(atPath: url.path), !options.force {
                print("keep \(item.id)")
                continue
            }
            print("\n[\(item.id)] Say, then stay quiet: \"\(item.text)\"")
            let samples: [Float] = await withCheckedContinuation { continuation in
                var resumed = false
                do {
                    try capture.start(callbacks: .init(
                        onSpeechStart: { print("  listening...") },
                        onUtteranceAudioReady: { samples, _ in
                            guard !resumed else { return }
                            resumed = true
                            chunkSamples.append(capture.lastCaptureChunkMs)
                            continuation.resume(returning: samples)
                        }
                    ))
                } catch {
                    print("  microphone unavailable: \(error.localizedDescription)")
                    resumed = true
                    continuation.resume(returning: [])
                }
            }
            capture.stop()
            guard !samples.isEmpty else { exit(1) }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try PCMWave.encode(samples).write(to: url, options: .atomic)
                print(String(format: "  saved %.2f s to %@", Double(samples.count) / 16_000, url.path))
            } catch {
                print("  could not save: \(error.localizedDescription)")
                exit(1)
            }
        }
        if !chunkSamples.isEmpty {
            let summary = LatencySummary.compute(from: chunkSamples)
            print(String(format: "\nInput buffers on this Mac: p50 %.1f ms (min %.1f, max %.1f). Pass --chunk-ms %.1f to run/pipeline.",
                         summary.p50Ms, summary.minMs, summary.maxMs, summary.p50Ms))
        }
        exit(0)
    }
}

// MARK: - Headless pipeline replay (detector, recognizer, speculation, router)

@MainActor
enum LatencyPipelineBench {
    final class Utterance {
        let trace: LatencyTrace
        var candidate: (samples: [Float], job: Task<STTResult?, Never>)?
        var partialRunning = false
        var done = false
        init(id: UInt64) { trace = LatencyTrace(id: id) }
    }

    static func run(_ corpus: LatencyCorpus, _ options: LatencyBenchOptions) async {
        let modelID = UserDefaults.standard.string(forKey: "selectedVoiceModelID")
        let stt = CohereSTTProvider(option: LocalVoiceModelOption.option(id: modelID))
        guard await stt.isAvailable() else {
            fputs("Local voice model missing. Download it in Cloudglide (Settings > Voice) first.\n", stderr)
            exit(2)
        }
        let backend: String
        do {
            backend = try await stt.prepare()
            _ = try await stt.transcribe(samples: [Float](repeating: 0, count: 16_000), languageHint: nil)
        } catch {
            fputs("Recognizer failed to start: \(error.localizedDescription)\n", stderr)
            exit(2)
        }
        let items = options.selectedItems(corpus)
        var audio: [String: [Float]] = [:]
        do {
            for item in items { audio[item.id] = try LatencyBenchAudio.load(item, in: options.corpusDirectory) }
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            exit(2)
        }
        let speculation = SpeculationController(effects: SpeculativePrewarmer())
        let replay = AudioReplaySource(chunkMs: options.chunkMs)
        let capture = AudioCaptureService(replay: replay)
        let collector = LatencyRecordCollector()
        let sink = collector.sink
        var current: Utterance?
        var traceCount: UInt64 = 0

        func finish(_ utterance: Utterance, _ outcome: String) {
            guard !utterance.done else { return }
            utterance.done = true
            if let record = utterance.trace.finish(outcome: outcome) { sink.record(record) }
        }

        let callbacks = AudioCaptureService.Callbacks(
            onSpeechStart: {
                if let previous = current { finish(previous, "superseded") }
                traceCount &+= 1
                let utterance = Utterance(id: traceCount)
                let onset = capture.currentSpeechOnsetMs
                if onset > 0 { utterance.trace.mark(.speechOnset, at: onset) }
                utterance.trace.mark(.speechDetected)
                current = utterance
                let id = traceCount
                Task { await speculation.beginUtterance(id) }
            },
            onPreview: { samples in
                guard let utterance = current, !utterance.partialRunning else { return }
                utterance.partialRunning = true
                let id = utterance.trace.id
                Task { @MainActor in
                    let text = (try? await stt.transcribe(samples: samples, languageHint: nil))?.text ?? ""
                    utterance.partialRunning = false
                    guard !text.isEmpty, !utterance.done else { return }
                    utterance.trace.mark(.firstPartial)
                    if !(await speculation.observePartial(text, utterance: id)).isEmpty {
                        utterance.trace.mark(.prewarmStarted)
                    }
                }
            },
            onEndpointCandidate: { samples in
                guard let utterance = current else { return }
                utterance.candidate?.job.cancel()
                utterance.trace.mark(.endpointCandidate)
                let id = utterance.trace.id
                let job = Task<STTResult?, Never> { try? await stt.transcribe(samples: samples, languageHint: nil) }
                utterance.candidate = (samples, job)
                Task { @MainActor in
                    guard let text = await job.value?.text, !text.isEmpty, !utterance.done else { return }
                    if !(await speculation.observePartial(text, utterance: id)).isEmpty {
                        utterance.trace.mark(.prewarmStarted)
                    }
                }
            },
            onEndpointCandidateRevoked: {
                current?.candidate?.job.cancel()
                current?.candidate = nil
            },
            onUtteranceAudioReady: { samples, end in
                guard let utterance = current else { return }
                let trace = utterance.trace
                trace.mark(.voiceEnd, at: end)
                trace.mark(.endpointDetected)
                trace.annotate("captureChunkMs", String(format: "%.1f", capture.lastCaptureChunkMs))
                let reusable = utterance.candidate.flatMap { $0.samples == samples ? $0.job : nil }
                if reusable == nil { utterance.candidate?.job.cancel() }
                trace.annotate("earlyTranscript", reusable == nil ? "no" : "reused")
                let id = trace.id
                Task { @MainActor in
                    let early = await reusable?.value
                    let result: STTResult?
                    if let early { result = early } else { result = try? await stt.transcribe(samples: samples, languageHint: nil) }
                    guard let text = result?.text.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                        finish(utterance, "no-turn")
                        return
                    }
                    trace.mark(.transcriptFinal)
                    trace.annotate("transcript", text)
                    switch DesktopRequest.parse(text) {
                    case .findInPage?, .shortcut?: trace.annotate("route", "local")
                    default: trace.annotate("route", "model")
                    }
                    trace.mark(.routed)
                    let verdict = await speculation.finalize(text, utterance: id)
                    trace.annotate("prewarm", verdict.traceLabel)
                    finish(utterance, "routed")
                }
            }
        )
        do {
            try capture.start(callbacks: callbacks)
        } catch {
            fputs("Could not start the replayed capture: \(error.localizedDescription)\n", stderr)
            exit(2)
        }

        print("Recognizer: \(await stt.currentModelOption().displayName) on \(backend)")
        var results: [LatencyBenchItemResult] = []
        for run in 1...options.runs {
            for item in items {
                guard let samples = audio[item.id] else { continue }
                let before = collector.count
                replay.enqueue([Float](repeating: 0, count: LatencyBenchAudio.leadSamples) + samples)
                let deadline = MonotonicClock.nowMs() + options.timeoutSeconds * 1_000
                var quietSince: Double?
                var timedOut = true
                while MonotonicClock.nowMs() < deadline {
                    try? await Task.sleep(for: .milliseconds(20))
                    let settled = replay.currentPlayback?.finished == true && collector.count > before && (current?.done ?? true)
                    if settled {
                        quietSince = quietSince ?? MonotonicClock.nowMs()
                        if MonotonicClock.nowMs() - quietSince! >= 600 { timedOut = false; break }
                    } else {
                        quietSince = nil
                    }
                }
                let playback = replay.currentPlayback
                if timedOut {
                    replay.cancel()
                    capture.stop()
                    if let utterance = current { finish(utterance, "timed-out") }
                    current = nil
                    do {
                        try capture.start(callbacks: callbacks)
                    } catch {
                        fputs("Could not restart the replayed capture: \(error.localizedDescription)\n", stderr)
                        exit(2)
                    }
                }
                let records = collector.records(from: before)
                let truth = LatencyBenchAudio.groundTruth(playback, voiced: PCMWave.voicedRange(samples))
                let trace = LatencyBenchAudio.primary(records)?.adding(truth)
                let error: String?
                if timedOut {
                    error = "timed out after \(Int(options.timeoutSeconds)) s"
                } else if trace?.attributes["transcript"] == nil {
                    error = "no transcript (\(trace?.outcome ?? "no trace"))"
                } else {
                    error = nil
                }
                results.append(LatencyBenchItemResult(
                    id: item.id, run: run, language: item.language, action: item.action, expectedRoute: item.expectedRoute,
                    text: item.text, trace: trace, traceCount: records.count, error: error
                ))
                let e2e = trace.flatMap { LatencySegment("", from: [.audioSpeechEnd], to: [.transcriptFinal]).value(in: $0) }
                print("\(item.id) run \(run): '\(trace?.attributes["transcript"] ?? "-")' route=\(trace?.attributes["route"] ?? "-") prewarm=\(trace?.attributes["prewarm"] ?? "-") spoken end -> transcript \(e2e.map { String(format: "%.0f ms", $0) } ?? "-")")
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
        capture.stop()
        var environment = LatencyBenchAudio.environment(chunkMs: options.chunkMs)
        environment["Recognizer"] = "\(await stt.currentModelOption().displayName) on \(backend)"
        await stt.close()
        environment["Scope"] = "Headless: detector, recognizer, speculation and router only (no provider, no input)"
        let result = LatencyBenchResult(
            mode: "pipeline", machine: ProcessInfo.processInfo.hostName,
            date: ISO8601DateFormatter().string(from: Date()), environment: environment, items: results
        )
        do {
            let base = try LatencyBenchAudio.write(result, to: options.outputURL)
            print("\n" + LatencyReport.markdown(result.groups))
            print("Wrote \(base.path).json and .md")
        } catch {
            fputs("Could not write results: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
        let misrouted = results.filter { $0.route != $0.expectedRoute }.count
        let failed = results.filter { $0.error != nil }.count
        print("Utterances routed differently than expected: \(misrouted) of \(results.count); failed: \(failed)")
        exit(failed == 0 && misrouted == 0 ? 0 : 1)
    }
}
