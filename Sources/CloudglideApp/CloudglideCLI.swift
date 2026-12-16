import Foundation
import AppKit
import CloudglideCore
import CloudglideProviders
import CloudglideMacOS
import CloudglideUI

@main
struct CloudglideCLI {
    // AppKit must own the main run loop outside of a running Swift concurrency job.
    // Nesting app.run() inside async main starves MainActor and main-queue work.
    @MainActor static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.isEmpty {
            launchGUI(args: [])
            return
        }
        if let first = args.first {
            if first == "gui" || first == "app" {
                launchGUI(args: Array(args.dropFirst()))
                return
            }
            if isGUILaunchArg(first) {
                launchGUI(args: args)
                return
            }
            if first == "latency-bench", args.count > 1, args[1] == "run" {
                launchLatencyBench(args: Array(args.dropFirst(2)))
                return
            }
        }
        Task {
            await runCLI()
            exit(0)
        }
        RunLoop.main.run()
    }

    static func runCLI() async {
        let args = Array(CommandLine.arguments.dropFirst())
        let command = args.first ?? "gui"

        switch command {
        case "voice-test":
            let recognizer = CohereSTTProvider()
            guard args.count == 2 else { exit(2) }
            do {
                let backend = try await recognizer.prepare()
                print("Cohere · " + backend)
                for _ in 0..<6 {
                    let result = try await recognizer.transcribe(audioFileURL: URL(fileURLWithPath: args[1]), languageHint: nil)
                    print(String(format: "%.1f ms", result.latencyMs), result.text)
                }
            } catch { print(error.localizedDescription); exit(1) }
        case "doctor":
            await runDoctor()
        case "memory":
            await runMemoryCommand(args: Array(args.dropFirst()))
        case "run":
            await runSingleInstruction(args: Array(args.dropFirst()))
        case "demo":
            await runReversibleDemo(args: Array(args.dropFirst()))
        case "benchmark":
            await runBenchmark(args: Array(args.dropFirst()))
        case "latency-bench":
            await LatencyBenchCLI.run(Array(args.dropFirst()))
        case "-h", "--help", "help":
            printHelp()
        default:
            fputs("Unknown command: \(command)\n", stderr)
            printHelp()
            exit(2)
        }
    }

    static func printHelp() {
        print("""
        Cloudglide - Open-source, model-agnostic macOS desktop assistant

        Usage:
          cloudglide [gui]                                       Launch standalone Liquid Glass floating island
          cloudglide doctor                                      Verify permissions, displays, STT, and model providers
          cloudglide voice-test <audio-file>                     Benchmark local Cohere STT on an audio file
          cloudglide run --share-screen --prompt "<text>"        Run one real desktop turn from the CLI
          cloudglide demo --share-screen [--model <slug>]        Run reproducible reversible macOS end-to-end demo
          cloudglide benchmark --share-screen [--samples N]      Measure p50/p95 latencies (STT, capture, AX, cancel, live turn)
          cloudglide latency-bench prepare-audio --corpus <json>  Synthesize missing benchmark recordings with say
          cloudglide latency-bench record --corpus <json>         Record the benchmark utterances with your voice
          cloudglide latency-bench pipeline --corpus <json>       Replay recordings through detection, transcription and routing
          cloudglide latency-bench run --share-screen --corpus <json>  Replay recordings through the full app and perform the commands
          cloudglide memory list                                 Inspect stored preferences, global notes, and tasks
          cloudglide memory add <scope> <k> <v>                  Save preference|global|task memory entry
          cloudglide memory search <query>                       Full-text search memory store
          cloudglide memory forget <id>                          Delete a specific memory record
          cloudglide memory clear <scope>                        Clear preference or global memory scope

        Options:
          --share-screen   Required for CLI run, demo, and benchmark to authorize sending desktop data to the model provider
          --provider <id>  Select a model provider (gui, run)
          --model <slug>   Select a model slug (gui, run, demo)
        """)
    }

    // MARK: - Standalone Liquid Glass Desktop App

    @MainActor
    static func launchGUI(args: [String]) {
        if DiskImageInstall.openInstalledCopyIfRequested() { return }
        let app = NSApplication.shared
        DockVisibility.shared.restore(in: app)
        let delegate: any NSApplicationDelegate
        if let pid = flagValue("--after-restart", in: args).flatMap(pid_t.init),
           pid > 0, pid != ProcessInfo.processInfo.processIdentifier,
           let previous = NSRunningApplication(processIdentifier: pid),
           let id = Bundle.main.bundleIdentifier, previous.bundleIdentifier == id,
           !previous.isTerminated {
            delegate = RelaunchGate(previous: previous) { makeDelegate(args: args) }
        } else {
            delegate = makeDelegate(args: args)
        }
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    /// Runs the app with recorded audio in place of the microphone and a throwaway memory store,
    /// then writes the latency report and quits. See scripts/latency/README.md.
    @MainActor
    static func launchLatencyBench(args: [String]) {
        guard args.contains("--share-screen") else {
            fputs("Blocked: 'cloudglide latency-bench run' performs the corpus commands and sends the screen to the model provider.\n", stderr)
            fputs("Pass --share-screen to authorize it.\n", stderr)
            exit(2)
        }
        let session = LatencyBenchSession.make(args: args)
        let memoryStore: MemoryStore
        do {
            memoryStore = try MemoryStore(databasePath: session.memoryPath)
        } catch {
            fputs("Failed to open the benchmark memory store: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
        let app = NSApplication.shared
        let delegate = CloudglideAppDelegate(memoryStore: memoryStore, provider: makeProvider(args: args), latencyBench: session)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    @MainActor
    private static func makeProvider(args: [String]) -> any ModelProvider {
        let preferredProvider = nonEmpty(flagValue("--provider", in: args) ?? UserDefaults.standard.string(forKey: "provider"))
        let preferredModel = nonEmpty(flagValue("--model", in: args) ?? UserDefaults.standard.string(forKey: "model"))
        let savedCustomACP = UserDefaults.standard.string(forKey: "customACPCommand") ?? ""
        if let preferredProvider {
            return ProviderRegistry.makeProvider(
                id: preferredProvider,
                model: preferredModel,
                customACPCommand: savedCustomACP
            )
        }
        return CodexSubscriptionProvider(model: preferredModel ?? "gpt-6.2-sol", reasoningEffort: "low")
    }

    @MainActor
    private static func makeDelegate(args: [String]) -> CloudglideAppDelegate {
        let provider = makeProvider(args: args)

        let memoryStore: MemoryStore
        do {
            memoryStore = try MemoryStore()
        } catch {
            fputs("Failed to open Cloudglide memory store: \(error.localizedDescription)\n", stderr)
            exit(1)
        }

        return CloudglideAppDelegate(memoryStore: memoryStore, provider: provider)
    }

    // MARK: - Doctor

    static func runDoctor() async {
        print("=== Cloudglide Doctor ===")
        let perms = PermissionsManager.currentStatus()
        let processIdentity = Bundle.main.bundleIdentifier ?? "unbundled CLI"
        print("macOS Permissions (current process: \(processIdentity)):")
        print("  Screen Recording : \(perms.screenRecording ? "GRANTED" : "MISSING")")
        print("  Accessibility    : \(perms.accessibility ? "GRANTED" : "MISSING")")
        print("  Microphone       : \(perms.microphone)")
        print("  Note: macOS TCC tracks permissions per app bundle or responsible host process.")
        print("        CLI runs check your terminal's TCC entry, which differs from Cloudglide.app.")

        let displays = ScreenCaptureService.enumerateDisplays()
        print("\nDisplays (\(displays.count)):")
        for d in displays {
            print("  id=\(d.displayID) bounds=(\(Int(d.cgBounds.x)),\(Int(d.cgBounds.y)) \(Int(d.cgBounds.width))x\(Int(d.cgBounds.height))pt) scale=\(d.scaleFactor)x primary=\(d.isPrimary)")
        }

        let cohere = CohereSTTProvider()
        print("\nLocal Speech-to-Text:")
        print("  \(cohere.capabilities.displayName): \(await cohere.isAvailable() ? "READY" : "NOT INSTALLED") (streams=\(cohere.capabilities.supportsStreamingPartials), autoLang=\(cohere.capabilities.supportsAutoLanguage))")

        let (best, healths) = await ProviderRegistry.selectBestProvider()
        print("\nModel Providers (best auto-selected: \(best.capabilities.providerID) / \(best.capabilities.defaultModel)):")
        for h in healths {
            let cap = h.capabilities
            print("  [\(h.available ? "OK" : "NO")] \(cap.providerID) (\(cap.defaultModel)) | auth=\(cap.authMode.rawValue) | vision=\(cap.supportsImages) | streamAudio=\(cap.streamingAudioInput) | pipeline=\(cap.recommendedPipeline.rawValue)")
            print("       \(h.reason)")
        }

        if let mem = try? MemoryStore() {
            let notes = (try? await mem.listNotes()) ?? []
            let tasks = (try? await mem.listTasks(limit: 5)) ?? []
            print("\nMemory Store: \(mem.databasePath) (\(notes.count) notes, \(tasks.count) recent tasks)")
        }
    }

    // MARK: - Memory CLI

    static func runMemoryCommand(args: [String]) async {
        guard let mem = try? MemoryStore() else {
            fputs("Could not open memory database.\n", stderr)
            exit(1)
        }
        let sub = args.first ?? "list"
        do {
            switch sub {
            case "list":
                let notes = try await mem.listNotes()
                let tasks = try await mem.listTasks(limit: 10)
                print("Database: \(mem.databasePath)")
                print("\nNotes (\(notes.count)):")
                for n in notes {
                    print("  [\(n.scope.kindString):\(n.scope.taskIDValue)] \(n.key) = \(n.content) (id=\(n.id))")
                }
                print("\nTasks (\(tasks.count)):")
                for t in tasks {
                    print("  #\(t.id) [\(t.state)] \(t.title) | \(t.lastSummary)")
                }
            case "add":
                guard args.count >= 4 else {
                    print("Usage: cloudglide memory add <preference|global|task> <key> <value>")
                    exit(2)
                }
                let scopeStr = args[1]
                let key = args[2]
                let value = args.dropFirst(3).joined(separator: " ")
                let scope: MemoryScope
                if scopeStr == "preference" { scope = .preference }
                else if scopeStr == "global" { scope = .global }
                else {
                    let task: TaskRecord
                    if let existing = try await mem.latestResumableTask() {
                        task = existing
                    } else {
                        task = try await mem.createTask(title: "CLI Task")
                    }
                    scope = .task(task.id)
                }
                let saved = try await mem.upsertNote(scope: scope, key: key, content: value)
                print("Saved [\(saved.scope.kindString)] \(saved.key) = \(saved.content) (id=\(saved.id))")
            case "search":
                let q = args.dropFirst().joined(separator: " ")
                let hits = try await mem.searchNotes(query: q)
                for h in hits {
                    print("  [\(h.scope.kindString)] \(h.key) = \(h.content) (id=\(h.id))")
                }
            case "forget":
                guard args.count >= 2 else { exit(2) }
                try await mem.forgetNote(id: args[1])
                print("Forgot memory record \(args[1])")
            case "clear":
                let s = args.dropFirst().first ?? "preference"
                if s == "preference" { try await mem.clearScope(.preference) }
                else if s == "global" { try await mem.clearScope(.global) }
                print("Cleared memory scope: \(s)")
            default:
                print("Unknown memory subcommand: \(sub)")
                exit(2)
            }
        } catch {
            fputs("Memory error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    // MARK: - Single CLI Turn

    static func runSingleInstruction(args: [String]) async {
        guard let prompt = flagValue("--prompt", in: args), !prompt.isEmpty else {
            fputs("Usage: cloudglide run --share-screen --prompt \"<instruction>\" [--provider <id>] [--model <slug>]\n", stderr)
            exit(2)
        }
        requireScreenShareConsent(command: "run", args: args)
        let preferredProvider = flagValue("--provider", in: args)
        let preferredModel = flagValue("--model", in: args)
        let (provider, _) = await ProviderRegistry.selectBestProvider(preferredID: preferredProvider, preferredModel: preferredModel)
        guard let mem = try? MemoryStore() else { exit(1) }

        let screen = ScreenCaptureService()
        let input = MacOSInputController()
        let engine = TurnEngine(provider: provider, screen: screen, desktop: input, memory: mem)
        _ = await engine.addListener(ConsoleEventListener())

        let result = await engine.submitInstruction(prompt)
        let metrics = await engine.metricsSnapshot()
        print("\nResult: succeeded=\(result.succeeded) cancelled=\(result.cancelled) steps=\(result.stepsExecuted)")
        print("Reply: \(result.finalReply)")
        print("Metrics: intentToFirstAction=\(String(format: "%.1f", metrics.intentToFirstAction.p50Ms))ms, actionToVerify=\(String(format: "%.1f", metrics.actionToVerification.p50Ms))ms, tokens=\(metrics.totalInputTokens)in/\(metrics.totalOutputTokens)out")
    }

    // MARK: - Reproducible Non-Destructive End-to-End macOS Demo

    static func runReversibleDemo(args: [String]) async {
        requireScreenShareConsent(command: "demo", args: args)
        print("=== Cloudglide Reproducible Non-Destructive End-to-End Demo ===")
        let perms = PermissionsManager.currentStatus()
        guard perms.screenRecording && perms.accessibility else {
            print("BLOCKED: Screen Recording (\(perms.screenRecording)) and Accessibility (\(perms.accessibility)) are required for live macOS control.")
            exit(1)
        }

        let textEditBundleID = "com.apple.TextEdit"
        guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: textEditBundleID) != nil else {
            print("BLOCKED: Cannot locate TextEdit.app to verify demo preconditions.")
            exit(1)
        }

        func runAppleScript(script: String, arguments: [String] = []) -> (exitCode: Int32, stdout: String)? {
            let proc = Process()
            let inPipe = Pipe()
            let outPipe = Pipe()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-"] + arguments
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
            } catch {
                return nil
            }
            if let data = script.data(using: .utf8) {
                inPipe.fileHandleForWriting.write(data)
            }
            try? inPipe.fileHandleForWriting.close()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (proc.terminationStatus, text)
        }

        // Precondition 1: Verify desktop windows are readable and TextEdit has no existing open windows.
        let runningTextEdit = NSRunningApplication.runningApplications(withBundleIdentifier: textEditBundleID).filter { !$0.isTerminated }
        let textEditPIDs = Set(runningTextEdit.map { Int($0.processIdentifier) })
        guard let windowInfoList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            print("BLOCKED: Cannot verify existing desktop windows before running the demo.")
            exit(1)
        }
        let existingTextEditWindows = windowInfoList.filter { info in
            let owner = info[kCGWindowOwnerName as String] as? String
            let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.intValue ?? -1
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            return (owner == "TextEdit" || textEditPIDs.contains(ownerPID)) && layer == 0
        }
        guard existingTextEditWindows.isEmpty else {
            print("BLOCKED: TextEdit already has \(existingTextEditWindows.count) open window(s). Close all TextEdit documents before running the demo.")
            exit(1)
        }

        // Precondition 2: If TextEdit is running, verify via AppleScript and Accessibility that it has zero open documents/windows.
        if !runningTextEdit.isEmpty {
            guard let docCountResult = runAppleScript(script: "tell application \"TextEdit\" to return count of documents"),
                  docCountResult.exitCode == 0,
                  let docCount = Int(docCountResult.stdout) else {
                print("BLOCKED: Cannot verify TextEdit document preconditions via AppleScript.")
                exit(1)
            }
            guard docCount == 0 else {
                print("BLOCKED: TextEdit already has \(docCount) open document(s). Close all TextEdit documents before running the demo.")
                exit(1)
            }
            for app in runningTextEdit {
                let axApp = AXUIElementCreateApplication(app.processIdentifier)
                var windowsRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                      let axWindows = windowsRef as? [AXUIElement] else {
                    print("BLOCKED: Cannot verify TextEdit window preconditions via Accessibility.")
                    exit(1)
                }
                guard axWindows.isEmpty else {
                    print("BLOCKED: TextEdit already has \(axWindows.count) open window(s). Close all TextEdit documents before running the demo.")
                    exit(1)
                }
            }
        }

        let preferredModel = flagValue("--model", in: args) ?? "gpt-6.2-sol"
        let (provider, _) = await ProviderRegistry.selectBestProvider(preferredID: "codex-subscription", preferredModel: preferredModel)
        let stt = CohereSTTProvider()

        let demoToken = String(UUID().uuidString.prefix(8))
        let expectedDemoText = "Cloudglide demo \(demoToken)"

        let demoDB = FileManager.default.temporaryDirectory.appendingPathComponent("cloudglide-demo-\(demoToken).sqlite3").path
        defer { try? FileManager.default.removeItem(atPath: demoDB) }
        guard let mem = try? MemoryStore(databasePath: demoDB) else { exit(1) }

        // Seed a user preference so we prove memory is injected and used during the session
        _ = try? await mem.upsertNote(scope: .preference, key: "signature", content: "Cloudglide macOS Demo")

        // Step 1: Real spoken instruction -> Cohere Transcribe 2 Nano local STT
        let spokenSentence = "Open TextEdit and create a new document"
        var finalInstruction = spokenSentence
        var voiceToIntentMs: Double = 0

        if await stt.isAvailable() {
            let wavPath = FileManager.default.temporaryDirectory.appendingPathComponent("cloudglide-demo-voice-\(demoToken).aiff")
            defer { try? FileManager.default.removeItem(at: wavPath) }
            let sayProc = Process()
            sayProc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            sayProc.arguments = ["-v", "Samantha", spokenSentence, "-o", wavPath.path]
            try? sayProc.run()
            sayProc.waitUntilExit()

            if let sttRes = try? await stt.transcribe(audioFileURL: wavPath, languageHint: "en"), !sttRes.text.isEmpty {
                finalInstruction = sttRes.text
                voiceToIntentMs = sttRes.latencyMs
                print("[1/4] Local STT (Cohere Transcribe 2 Nano): \"\(finalInstruction)\" in \(String(format: "%.1f", voiceToIntentMs)) ms")
            }
        } else {
            print("[1/4] Local Cohere STT unavailable; using text fallback instruction.")
        }

        // Step 2: Execute real observe -> decide -> act -> verify turn on macOS
        let screen = ScreenCaptureService()
        let input = MacOSInputController()
        let engine = TurnEngine(
            provider: provider,
            screen: screen,
            desktop: input,
            memory: mem,
            safety: SafetyPolicy(requireConfirmationForConsequential: true),
            config: TurnEngineConfig(maxStepsPerTurn: 3, verificationSettleMs: 300)
        )
        _ = await engine.addListener(ConsoleEventListener())

        print("[2/4] Running live turn with \(provider.capabilities.displayName) (\(provider.capabilities.defaultModel))...")
        let prompt = "\(finalInstruction). Use openApp for TextEdit, pressKey Cmd+n to create a brand-new untitled document (never edit any existing document), then typeText '\(expectedDemoText)'. Keep it minimal and non-destructive."
        let result = await engine.submitInstruction(prompt, voiceToIntentMs: voiceToIntentMs > 0 ? voiceToIntentMs : nil)

        // Step 3: Independently verify a new unsaved TextEdit document contains only the exact unique demo text.
        // Never print document contents and never run destructive cleanup.
        let verifyScript = """
        on run argv
            set expectedText to item 1 of argv
            tell application "TextEdit"
                set docCount to count of documents
                if docCount is 0 then return "NO_DOC"
                if docCount is greater than 2 then return "TOO_MANY_DOCS:" & docCount
                repeat with i from 1 to docCount
                    set docPath to ""
                    try
                        set p to path of document i
                        if p is not missing value then set docPath to p as text
                    end try
                    if docPath is not "" then return "EXISTING_FILE_DOC"
                end repeat
                if docCount is 2 then
                    set extraText to (text of document 2 as text)
                    if extraText is not "" then return "OTHER_DOC_NONEMPTY"
                end if
                set actualText to (text of document 1 as text)
                considering case
                    if actualText is expectedText or actualText is (expectedText & linefeed) or actualText is (expectedText & return) then
                        return "MATCH"
                    end if
                end considering
                return "MISMATCH"
            end tell
        end run
        """

        let textEditRunningAfter = !NSRunningApplication.runningApplications(withBundleIdentifier: textEditBundleID)
            .filter { !$0.isTerminated }
            .isEmpty
        var verified = false
        var verificationDetail = "TextEdit is not running"
        if textEditRunningAfter {
            if let checkResult = runAppleScript(script: verifyScript, arguments: [expectedDemoText]),
               checkResult.exitCode == 0 {
                switch checkResult.stdout {
                case "MATCH":
                    verified = true
                    verificationDetail = "exact match on new unsaved document"
                case "NO_DOC":
                    verificationDetail = "no open TextEdit document"
                case "EXISTING_FILE_DOC":
                    verificationDetail = "refused to verify a file-backed document"
                case "OTHER_DOC_NONEMPTY":
                    verificationDetail = "unexpected non-empty secondary document present"
                case "MISMATCH":
                    verificationDetail = "document text did not match expected demo token"
                default:
                    if checkResult.stdout.hasPrefix("TOO_MANY_DOCS:") {
                        verificationDetail = "unexpected open document count (\(checkResult.stdout.dropFirst("TOO_MANY_DOCS:".count)))"
                    } else {
                        verificationDetail = "unrecognized verification state"
                    }
                }
            } else {
                verificationDetail = "could not verify TextEdit document state via AppleScript"
            }
        }
        print("[3/4] Independent verification in TextEdit: verified=\(verified) (\(verificationDetail))")

        // Step 4: Verify restart continuity by reopening the same SQLite DB in a fresh MemoryStore instance
        let reopenedMem = try? MemoryStore(databasePath: demoDB)
        let persistedTasks = (try? await reopenedMem?.listTasks(limit: 5)) ?? []
        let persistedPrefs = (try? await reopenedMem?.listNotes(scope: .preference)) ?? []
        print("[4/4] Memory persistence after store reopen: \(persistedTasks.count) task(s), \(persistedPrefs.count) preference(s)")
        print("Note: Left any newly created demo document open in TextEdit; no destructive cleanup was performed.")

        let metrics = await engine.metricsSnapshot()
        print("\n=== Demo Summary ===")
        print("  Succeeded           : \(result.succeeded)")
        print("  Verified in TextEdit: \(verified)")
        print("  Voice -> Intent     : \(String(format: "%.1f", metrics.voiceToIntent.p50Ms)) ms")
        print("  Intent -> 1st Action: \(String(format: "%.1f", metrics.intentToFirstAction.p50Ms)) ms")
        print("  Action -> Verify    : \(String(format: "%.1f", metrics.actionToVerification.p50Ms)) ms")
        print("  Token Usage         : \(metrics.totalInputTokens) input / \(metrics.totalOutputTokens) output")
    }

    // MARK: - Benchmark (p50 / p95)

    static func runBenchmark(args: [String]) async {
        requireScreenShareConsent(command: "benchmark", args: args)
        let samples = max(1, Int(flagValue("--samples", in: args) ?? "5") ?? 5)
        print("=== Cloudglide Real Latency Benchmark (N=\(samples)) ===")

        // 1. ScreenCaptureKit + dHash + JPEG encode
        let screen = ScreenCaptureService()
        var captureMs: [Double] = []
        var jpegBytes: [Int] = []
        if CGPreflightScreenCaptureAccess() {
            for _ in 0..<samples {
                let t0 = MonotonicClock.nowMs()
                if let f = try? await screen.captureFreshFrame() {
                    captureMs.append(MonotonicClock.nowMs() - t0)
                    jpegBytes.append(f.jpegData.count)
                }
            }
        }
        let capSummary = LatencySummary.compute(from: captureMs)
        let avgKB = jpegBytes.isEmpty ? 0 : (jpegBytes.reduce(0, +) / jpegBytes.count) / 1024
        print("ScreenCaptureKit + JPEG + dHash + AX (avg \(avgKB) KB): p50=\(fmt(capSummary.p50Ms))ms p95=\(fmt(capSummary.p95Ms))ms min=\(fmt(capSummary.minMs))ms max=\(fmt(capSummary.maxMs))ms (n=\(capSummary.count))")

        // 2. Local STT (Cohere Transcribe 2 Nano in process)
        let stt = CohereSTTProvider()
        var sttMs: [Double] = []
        if await stt.isAvailable() {
            let wavURL = FileManager.default.temporaryDirectory.appendingPathComponent("cg-bench-stt.aiff")
            defer { try? FileManager.default.removeItem(at: wavURL) }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            p.arguments = ["-v", "Samantha", "Scroll down and highlight the settings button", "-o", wavURL.path]
            try? p.run()
            p.waitUntilExit()

            for _ in 0..<samples {
                if let res = try? await stt.transcribe(audioFileURL: wavURL, languageHint: "en") {
                    sttMs.append(res.latencyMs)
                }
            }
        }
        let sttSummary = LatencySummary.compute(from: sttMs)
        print("Local STT Cohere Transcribe 2 Nano (voice->intent): p50=\(fmt(sttSummary.p50Ms))ms p95=\(fmt(sttSummary.p95Ms))ms min=\(fmt(sttSummary.minMs))ms max=\(fmt(sttSummary.maxMs))ms (n=\(sttSummary.count))")

        // 3. Cancellation / Barge-in latency
        let benchDB = FileManager.default.temporaryDirectory.appendingPathComponent("cg-bench-\(UUID().uuidString).sqlite3").path
        defer { try? FileManager.default.removeItem(atPath: benchDB) }
        if let mem = try? MemoryStore(databasePath: benchDB) {
            let slowProvider = SlowBenchmarkProvider()
            let engine = TurnEngine(provider: slowProvider, screen: screen, desktop: NoopDesktopExecutor(), memory: mem)
            var cancelMs: [Double] = []
            for _ in 0..<samples {
                let t = Task { _ = await engine.submitInstruction("Slow task") }
                try? await Task.sleep(nanoseconds: 25_000_000)
                let c = await engine.interrupt(reason: "Benchmark barge-in")
                cancelMs.append(c)
                _ = await t.value
            }
            let cSummary = LatencySummary.compute(from: cancelMs)
            print("Interruption / Barge-in Cancellation: p50=\(fmt(cSummary.p50Ms))ms p95=\(fmt(cSummary.p95Ms))ms min=\(fmt(cSummary.minMs))ms max=\(fmt(cSummary.maxMs))ms (n=\(cSummary.count))")
        }

        // 4. Live Model Vision Decision Latency (Codex subscription gpt-6.2-sol, low reasoning)
        let codex = CodexSubscriptionProvider(model: "gpt-6.2-sol", reasoningEffort: "low")
        let health = await codex.healthCheck()
        if health.available, let frame = try? await screen.captureFreshFrame() {
            var modelMs: [Double] = []
            var inToks: [Int] = []
            var outToks: [Int] = []
            let liveSamples = min(3, samples)
            for i in 0..<liveSamples {
                let ctx = TurnContext(
                    turnID: "bench-\(i)",
                    taskID: 1,
                    taskTitle: "Screen Check",
                    userInstruction: "What app is currently visible on screen? Reply with zero actions and done=true.",
                    frame: frame,
                    recentHistory: [],
                    memoryContext: "",
                    previousOutcomes: [],
                    stepIndex: 0,
                    maxSteps: 1,
                    displayChangedSinceLastStep: false
                )
                let t0 = MonotonicClock.nowMs()
                if let dec = try? await codex.decide(context: ctx) {
                    modelMs.append(MonotonicClock.nowMs() - t0)
                    if let u = dec.usage {
                        inToks.append(u.inputTokens)
                        outToks.append(u.outputTokens)
                    }
                }
            }
            let mSummary = LatencySummary.compute(from: modelMs)
            let avgIn = inToks.isEmpty ? 0 : inToks.reduce(0, +) / inToks.count
            let avgOut = outToks.isEmpty ? 0 : outToks.reduce(0, +) / outToks.count
            print("Live Vision Decision (Codex gpt-6.2-sol low): p50=\(fmt(mSummary.p50Ms))ms p95=\(fmt(mSummary.p95Ms))ms min=\(fmt(mSummary.minMs))ms max=\(fmt(mSummary.maxMs))ms (n=\(mSummary.count), avg tokens=\(avgIn)in/\(avgOut)out)")
        }
    }

    private static func fmt(_ v: Double) -> String {
        String(format: "%.1f", v)
    }

    private static let valueFlags: Set<String> = [
        "--prompt", "--provider", "--model", "--samples", "--after-restart"
    ]

    private static func isGUILaunchArg(_ arg: String) -> Bool {
        arg.hasPrefix("-psn_")
            || arg.hasPrefix("-NS")
            || arg.hasPrefix("-Apple")
            || arg == "--provider"
            || arg == "--model"
            || arg == "--after-restart"
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func hasFlag(_ flag: String, in args: [String]) -> Bool {
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == flag { return true }
            if valueFlags.contains(arg) {
                i += 2
                continue
            }
            i += 1
        }
        return false
    }

    private static func requireScreenShareConsent(command: String, args: [String]) {
        guard hasFlag("--share-screen", in: args) else {
            fputs("Blocked: 'cloudglide \(command)' captures desktop state and sends it to the model provider.\n", stderr)
            fputs("Pass --share-screen to explicitly authorize sharing desktop data for this CLI command.\n", stderr)
            exit(2)
        }
    }

    private static func flagValue(_ flag: String, in args: [String]) -> String? {
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == flag {
                return (i + 1 < args.count) ? args[i + 1] : nil
            }
            if valueFlags.contains(arg) {
                i += 2
                continue
            }
            i += 1
        }
        return nil
    }
}

// MARK: - AppDelegate & Helpers

@MainActor
final class CloudglideAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let vm: CloudglideViewModel
    private var islandController: FloatingIslandWindowController?
    private var overlayController: AnnotationOverlayController?
    private var statusItem: NSStatusItem?
    private let hotkeyManager = GlobalHotkeyManager()
    private let releaseUpdater = ReleaseUpdater()
    private let latencyBench: LatencyBenchSession?

    init(memoryStore: MemoryStore, provider: any ModelProvider, latencyBench: LatencyBenchSession? = nil) {
        self.latencyBench = latencyBench
        if let latencyBench {
            self.vm = CloudglideViewModel(
                memoryStore: memoryStore,
                initialProvider: provider,
                audioCapture: latencyBench.capture,
                latencySink: latencyBench.collector.sink
            )
        } else {
            self.vm = CloudglideViewModel(memoryStore: memoryStore, initialProvider: provider)
        }
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        BrowserLauncher.startTrackingActivations()

        let island = FloatingIslandWindowController(vm: vm)
        let overlay = AnnotationOverlayController()
        self.islandController = island
        self.overlayController = overlay
        let present = vm.onExpandStateChanged
        vm.onExpandStateChanged = { [weak self] expanded in
            present?(expanded)
            if !expanded { self?.returnFocusIfCollapsed() }
        }

        vm.onAnnotationsChanged = { [weak overlay] anns, display, size in
            overlay?.showAnnotations(anns, display: display, imageSize: size)
        }
        vm.onCursorMoveRequested = { [weak overlay] pt, label, movesPointer in
            overlay?.guidePointer(to: pt, label: label, movesPointer: movesPointer)
        }
        vm.onCursorChatBubble = { [weak overlay] text in
            overlay?.showCursorSpeechBubble(text)
        }

        vm.onClearOverlay = { [weak overlay] in overlay?.clear() }
        vm.onClickCompleted = { [weak overlay] in overlay?.pulse() }
        hotkeyManager.onChange = { [weak self] voice, composer in
            guard let self else { return }
            self.vm.voiceShortcut = voice
            self.vm.composerRegistered = composer
        }
        // Register global hotkeys:
        // - Control + Space: reveal pill & immediately start/stop talking
        // - Cmd + Shift + J: open focused Sirius-style composer
        hotkeyManager.registerHotkeys(
            onVoiceTrigger: { [weak self] in
                guard let self else { return }
                self.showIsland()
                self.vm.toggleVoiceListening()
            },
            onComposerTrigger: { [weak self] in
                guard let self else { return }
                self.showIsland()
                self.vm.toggleExpanded()
            }
        )

        island.show()
        let args = CommandLine.arguments
        if latencyBench == nil {
            if args.contains("--welcome-manual") {
                vm.openWelcome(step: .agent, preferManual: true)
            } else if args.contains("--welcome") || !vm.hasCompletedOnboarding {
                vm.openWelcome(step: .agent, preferManual: false)
            }
        }
        // Exclude Cloudglide's own windows from ScreenCaptureKit frames so the model sees the user's desktop cleanly
        let ownIDs: Set<CGWindowID> = Set([island.windowID, overlay.windowID].filter { $0 != 0 })
        Task {
            await vm.screenService.setExcludedWindowIDs(ownIDs)
        }
        setupMenus()
        releaseUpdater.canInstallUnattended = { [weak self] in
            guard let vm = self?.vm else { return false }
            return vm.state == .idle && !vm.isListening && !vm.microphoneStarting &&
                !vm.live && !vm.sharing && !vm.showingWelcome && !vm.isExpanded &&
                vm.composerText.isEmpty && vm.signingIn == nil && vm.downloadingVoiceModelID == nil &&
                vm.openAIAPIKeyInput.isEmpty && vm.goKeyInput.isEmpty &&
                vm.directKeyDrafts.values.allSatisfy { $0.isEmpty } && NSApp.modalWindow == nil
        }
        vm.onCheckForUpdates = { [weak self] in self?.releaseUpdater.checkNow() }
        vm.onAutomaticUpdatesChanged = { [weak self] enabled in
            self?.releaseUpdater.automaticPreferenceChanged(enabled)
        }
        releaseUpdater.onStatus = { [weak vm] title, busy in
            vm?.updateButtonTitle = title
            vm?.checkingForUpdates = busy
        }
        if let latencyBench {
            let driver = LatencyBenchDriver(vm: vm, session: latencyBench)
            Task { @MainActor [vm] in
                let code = await driver.run()
                await vm.shutdown()
                exit(code)
            }
        } else {
            releaseUpdater.start()
        }
        returnFocusIfCollapsed()
        Task { @MainActor in
            let p = PermissionsManager.currentStatus()
            print("MainActor ready | screen=\(p.screenRecording) ax=\(p.accessibility) mic=\(p.microphone) voice=\(hotkeyManager.voiceStatus) composer=\(hotkeyManager.composerStatus)")
            fflush(stdout)
        }
    }

    private func setupMenus() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = IslandMark.menuIcon
        item.button?.setAccessibilityLabel("Cloudglide")
        item.menu = makeMenu()
        statusItem = item

        let main = NSMenu()
        let application = main.addItem(withTitle: "Cloudglide", action: nil, keyEquivalent: "")
        application.submenu = makeMenu()
        NSApp.mainMenu = main
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu(title: "Cloudglide")
        menu.delegate = self
        menu.addItem(NSMenuItem(title: "Talk", action: #selector(toggleMic), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Type", action: #selector(openComposer), keyEquivalent: "j"))
        menu.items.last?.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "Welcome Setup…", action: #selector(openWelcome), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Center Island", action: #selector(centerIsland), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Hide Island", action: #selector(toggleIsland), keyEquivalent: "g"))
        menu.addItem(NSMenuItem(title: "Hide Dock icon", action: #selector(toggleDockIcon), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(releaseUpdater.makeMenuItem())
        menu.addItem(NSMenuItem(title: "Quit Cloudglide", action: #selector(quitApp), keyEquivalent: "q"))
        for mi in menu.items where mi.target == nil { mi.target = self }
        return menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        let visible = islandController?.panel.isVisible ?? false
        for item in menu.items {
            switch item.action {
            case #selector(toggleIsland):
                item.title = visible ? "Hide Island" : "Show Island"
            case #selector(toggleDockIcon):
                item.state = DockVisibility.shared.isHidden ? .on : .off
            case #selector(toggleMic):
                let label = vm.isListening || vm.microphoneStarting ? "Stop Listening" : "Talk"
                item.title = label + (vm.voiceShortcut.map { "   " + $0 } ?? "")
            default: break
            }
        }
    }

    @objc private func toggleDockIcon() {
        let dock = DockVisibility.shared
        dock.setHidden(!dock.isHidden)
    }

    private func showIsland() {
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        islandController?.show()
        // Hiding during setup collapses the panel but leaves the current step intact.
        if vm.showingWelcome && !vm.isExpanded {
            vm.openWelcome(step: vm.onboardingStep, preferManual: vm.onboardingPreferManual)
        }
    }

    // LaunchServices activates regular apps on launch and Dock clicks. The compact
    // island is nonactivating so the next voice command belongs to the user's app.
    private func returnFocusIfCollapsed() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.vm.isExpanded, NSApp.isActive,
                  NSApp.modalWindow == nil, NSApp.keyWindow == nil else { return }
            NSApp.deactivate()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard let islandController else { return }
        if !islandController.panel.isVisible { showIsland() }
        returnFocusIfCollapsed()
    }

    @objc private func toggleIsland() {
        guard let panel = islandController?.panel else { return }
        if panel.isVisible {
            vm.hideToBackground()
        } else {
            showIsland()
        }
    }

    @objc private func openComposer() {
        showIsland()
        vm.openComposer(tab: .live)
    }

    @objc private func openSettings() {
        showIsland()
        vm.openSettings(tab: .models)
    }

    @objc private func openWelcome() {
        showIsland()
        vm.openWelcome(step: .agent, preferManual: false)
    }

    @objc private func centerIsland() {
        showIsland()
        vm.centerIsland()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showIsland()
        if vm.isExpanded {
            islandController?.panel.makeKeyAndOrderFront(nil)
        } else {
            returnFocusIfCollapsed()
        }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        hotkeyManager.unregister()
        Task {
            await vm.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    @objc private func toggleMic() {
        showIsland()
        vm.toggleVoiceListening()
    }

    @objc private func stopAction() {
        vm.stopOrPause()
    }

    @objc private func quitApp() {
        vm.stopListening()
        NSApplication.shared.terminate(nil)
    }
}

private struct ConsoleEventListener: TurnEventListener {
    func onEvent(_ event: TurnEvent) async {
        switch event {
        case .modelDecision(let d, let ms):
            print("  [model \(String(format: "%.0f", ms))ms] \(d.statusLabel): \(d.spokenReply) (actions=\(d.actions.count), annotations=\(d.annotations.count))")
        case .actionStarted(let a, _):
            print("  [act] \(a.kind.rawValue) \(a.reason)")
        case .actionCompleted(let o):
            print("  [done] \(o.kind.rawValue) ok=\(o.succeeded) (\(String(format: "%.0f", o.durationMs))ms) \(o.detail)")
        case .staleFrameDetected(let e, let a, let r):
            print("  [stale] expected #\(e) got #\(a): \(r)")
        case .interrupted(let r, let ms):
            print("  [interrupt] \(r) in \(String(format: "%.2f", ms))ms")
        default:
            break
        }
    }
}

private struct SlowBenchmarkProvider: ModelProvider {
    var capabilities: ProviderCapabilities {
        ProviderCapabilities(
            providerID: "bench-slow", displayName: "Benchmark Slow", authMode: .testDouble,
            streamingAudioInput: false, streamingAudioOutput: false, streamingVideoInput: false,
            supportsImages: false, supportsTools: false, supportsStructuredOutput: false,
            supportsCancellation: true, recommendedPipeline: .cascadedBatch,
            defaultModel: "slow", availableModels: ["slow"], notes: ""
        )
    }
    func healthCheck() async -> ProviderHealth {
        ProviderHealth(providerID: "bench-slow", available: true, reason: "ok", capabilities: capabilities)
    }
    func decide(context: TurnContext) async throws -> ModelDecision {
        try await Task.sleep(nanoseconds: 5_000_000_000)
        return ModelDecision(spokenReply: "Done", done: true)
    }
}

private struct NoopDesktopExecutor: DesktopToolExecutor {
    func execute(action: DesktopAction, frame: ScreenFrame, mapper: CoordinateMapper) async throws -> ActionOutcome {
        ActionOutcome(actionID: action.id, kind: action.kind, succeeded: true, detail: "noop", durationMs: 0)
    }
    func releaseAllHeldInputs() async {}
}
