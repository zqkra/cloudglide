import CTranscribe
@preconcurrency import AVFoundation
import Foundation
import CloudglideCore

public struct STTResult: Sendable, Equatable {
    public let text: String
    public let latencyMs: Double
    public let engineID: String
    public let modelID: String

    public init(text: String, latencyMs: Double, engineID: String, modelID: String) {
        self.text = text
        self.latencyMs = latencyMs
        self.engineID = engineID
        self.modelID = modelID
    }
}

public protocol STTProvider: Sendable {
    var capabilities: STTCapabilities { get }
    func isAvailable() async -> Bool
    func transcribe(audioFileURL: URL, languageHint: String?) async throws -> STTResult
}

public struct LocalVoiceModelOption: Identifiable, Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let shortName: String
    public let badge: String
    public let fileName: String
    public let downloadURL: URL
    public let expectedBytes: Int64
    public let sizeLabel: String
    public let expectedSHA256: String
    public let isDefault: Bool
    public let supportedLanguages: [String]

    public init(
        id: String,
        displayName: String,
        shortName: String,
        badge: String,
        fileName: String,
        downloadURL: URL,
        expectedBytes: Int64,
        sizeLabel: String,
        expectedSHA256: String,
        isDefault: Bool,
        supportedLanguages: [String]
    ) {
        self.id = id
        self.displayName = displayName
        self.shortName = shortName
        self.badge = badge
        self.fileName = fileName
        self.downloadURL = downloadURL
        self.expectedBytes = expectedBytes
        self.sizeLabel = sizeLabel
        self.expectedSHA256 = expectedSHA256
        self.isDefault = isDefault
        self.supportedLanguages = supportedLanguages
    }

    public static var modelsDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["CLOUDGLIDE_MODELS_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Cloudglide/Models", isDirectory: true)
    }

    public func localURL(in directory: URL = Self.modelsDirectory) -> URL {
        directory.appendingPathComponent(fileName)
    }

    public var isInstalled: Bool {
        FileManager.default.isReadableFile(atPath: localURL().path)
    }

    public static let cohere2 = LocalVoiceModelOption(
        id: "cohere-transcribe-2.0-nano",
        displayName: "Cohere Transcribe 2 Nano",
        shortName: "Cohere 2",
        badge: "Default · 14 languages",
        fileName: "cohere-transcribe-2.0-nano-Q8_0.gguf",
        downloadURL: URL(string: "https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/resolve/e964315c3683c5c767418452ccce0819f455ac11/cohere-transcribe-2.0-nano-Q8_0.gguf")!,
        expectedBytes: 527_797_280,
        sizeLabel: "~503 MB",
        expectedSHA256: "2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89",
        isDefault: true,
        supportedLanguages: ["en", "fr", "de", "es", "it", "pt", "nl", "pl", "el", "ar", "ja", "zh", "vi", "ko", "auto"]
    )

    public static let parakeetV3 = LocalVoiceModelOption(
        id: "parakeet-tdt-0.6b-v3",
        displayName: "NVIDIA Parakeet TDT v3",
        shortName: "Parakeet v3",
        badge: "Fastest · 25 languages",
        fileName: "parakeet-tdt-0.6b-v3-Q5_K_M.gguf",
        downloadURL: URL(string: "https://huggingface.co/handy-computer/parakeet-tdt-0.6b-v3-gguf/resolve/d8d8c32cb2017c57e5307767343e97870f8a7f53/parakeet-tdt-0.6b-v3-Q5_K_M.gguf")!,
        expectedBytes: 548_946_272,
        sizeLabel: "~524 MB",
        expectedSHA256: "cc722e76adc1a629fc0b2535de879d99b8160d07ad4c0215e2ca7d7ea0ae4b8f",
        isDefault: false,
        supportedLanguages: ["en", "es", "fr", "de", "it", "pt", "nl", "pl", "ru", "uk", "sv", "da", "fi", "cs", "ro", "hu", "auto"]
    )

    public static let whisperTurbo = LocalVoiceModelOption(
        id: "whisper-large-v3-turbo",
        displayName: "Whisper Large v3 Turbo",
        shortName: "Whisper Turbo",
        badge: "99+ languages",
        fileName: "whisper-large-v3-turbo-Q5_K_M.gguf",
        downloadURL: URL(string: "https://huggingface.co/handy-computer/whisper-large-v3-turbo-gguf/resolve/18ada752005f5fddef499256f9a458d0b37a203a/whisper-large-v3-turbo-Q5_K_M.gguf")!,
        expectedBytes: 619_628_096,
        sizeLabel: "~591 MB",
        expectedSHA256: "06fc9923c09fb3ae878ea12c34d1be3ed18fad039ab14b4b045c7b6c40af56b2",
        isDefault: false,
        supportedLanguages: ["auto", "en", "es", "fr", "de", "it", "pt", "ja", "zh", "ko", "ar", "hi", "ru"]
    )

    public static let moonshineSmall = LocalVoiceModelOption(
        id: "moonshine-streaming-small",
        displayName: "Moonshine Streaming Small",
        shortName: "Moonshine",
        badge: "Ultra-light · English",
        fileName: "moonshine-streaming-small-Q8_0.gguf",
        downloadURL: URL(string: "https://huggingface.co/handy-computer/moonshine-streaming-small-gguf/resolve/e53f28b0cb90308390c852068b950a1aadd238b0/moonshine-streaming-small-Q8_0.gguf")!,
        expectedBytes: 198_506_848,
        sizeLabel: "~189 MB",
        expectedSHA256: "d03670f69629b649085d0f44a63d97668b4119117cc9611a4e4ad94341713dfc",
        isDefault: false,
        supportedLanguages: ["en", "auto"]
    )

    public static let catalog: [LocalVoiceModelOption] = [
        .cohere2,
        .parakeetV3,
        .whisperTurbo,
        .moonshineSmall
    ]

    public static var defaultModel: LocalVoiceModelOption { .cohere2 }

    public static func option(id: String?) -> LocalVoiceModelOption {
        guard let id else { return defaultModel }
        return catalog.first(where: { $0.id == id }) ?? defaultModel
    }
}

/// A model and its reusable decoder belong to one serial executor.
/// The C API does not support overlapping runs on a shared Metal backend.
public actor CohereSTTProvider: STTProvider {
    public nonisolated let modelID = "cohere-transcribe-2.0-nano"
    public nonisolated let capabilities = STTCapabilities(
        engineID: "cloudglide-local-stt", displayName: "Cohere Transcribe 2 Nano",
        isLocal: true, supportsStreamingPartials: false, supportsAutoLanguage: true,
        supportedLanguages: ["en","fr","de","es","it","pt","nl","pl","el","ar","ja","zh","vi","ko","auto"],
        notes: "In-process transcribe.cpp on Metal. Supports Cohere 2, Parakeet v3, Whisper Turbo, and Moonshine with zero cloud audio.")
    public static var defaultURL: URL {
        LocalVoiceModelOption.defaultModel.localURL()
    }
    private var activeOption: LocalVoiceModelOption
    private var url: URL
    private var runtime: Runtime?

    private final class Runtime {
        let model: OpaquePointer
        let session: OpaquePointer
        init(_ path: String, displayName: String) throws {
            var m: OpaquePointer?
            var s: OpaquePointer?
            guard transcribe_model_load_file(path, nil, &m) == TRANSCRIBE_OK, let m else {
                throw ProviderError.invalidResponse("Could not load the local \(displayName) model.")
            }
            guard transcribe_session_init(m, nil, &s) == TRANSCRIBE_OK, let s else {
                transcribe_model_free(m)
                throw ProviderError.invalidResponse("Could not initialize speech recognition.")
            }
            model = m
            session = s
        }
        deinit {
            transcribe_session_free(session)
            transcribe_model_free(model)
        }
    }

    public init(url: URL = defaultURL, option: LocalVoiceModelOption = .defaultModel) {
        self.activeOption = option
        self.url = url
    }

    public init(option: LocalVoiceModelOption) {
        self.activeOption = option
        self.url = option.localURL()
    }

    public func currentModelOption() -> LocalVoiceModelOption { activeOption }

    public func setModel(_ option: LocalVoiceModelOption) {
        let nextURL = option.localURL()
        if activeOption.id != option.id || url != nextURL {
            runtime = nil
            activeOption = option
            url = nextURL
        }
    }

    public func isAvailable() async -> Bool { FileManager.default.isReadableFile(atPath: url.path) }

    @discardableResult public func prepare() throws -> String {
        if runtime == nil { runtime = try Runtime(url.path, displayName: activeOption.shortName) }
        return String(cString: transcribe_model_backend(runtime!.model))
    }

    public func close() { runtime = nil }

    public func transcribe(samples: [Float], languageHint: String? = nil) throws -> STTResult {
        let start = MonotonicClock.nowMs()
        try Task.checkCancellation()
        guard !samples.isEmpty, samples.count <= 16000 * 60 else { throw ProviderError.invalidResponse("Audio is empty or too long.") }
        try prepare()
        try Task.checkCancellation()
        let session = runtime!.session
        var params = transcribe_run_params()
        transcribe_run_params_init(&params)
        params.timestamps = TRANSCRIBE_TIMESTAMPS_NONE
        let status = (languageHint ?? "auto").withCString { lang in
            if languageHint != nil && languageHint != "auto" { params.language = lang }
            return transcribe_run(session, samples, Int32(samples.count), &params)
        }
        try Task.checkCancellation()
        guard status == TRANSCRIBE_OK, let raw = transcribe_full_text(session) else {
            throw ProviderError.invalidResponse("\(activeOption.shortName) could not transcribe the audio (\(status.rawValue)).")
        }
        let text = String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
        return STTResult(text: text, latencyMs: MonotonicClock.nowMs() - start, engineID: capabilities.engineID, modelID: activeOption.id)
    }

    public func transcribe(audioFileURL: URL, languageHint: String?) async throws -> STTResult {
        let file = try AVAudioFile(forReading: audioFileURL)
        let format = file.processingFormat
        guard file.length > 0, file.length <= Int64(format.sampleRate * 60),
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)),
              let target = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let converter = AVAudioConverter(from: format, to: target),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(file.length) * 16000 / format.sampleRate + 128))
        else { throw ProviderError.invalidResponse("Unsupported audio format.") }
        try file.read(into: input)
        nonisolated(unsafe) var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, state in
            if supplied { state.pointee = .endOfStream; return nil }
            supplied = true
            state.pointee = .haveData
            return input
        }
        if let error { throw error }
        let pcm = Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
        return try transcribe(samples: pcm, languageHint: languageHint)
    }
}

/// Discovers and instantiates available ModelProviders without assuming subscriptions include paid APIs.
public enum ProviderRegistry {
    public static func makeDirectAPIProvider(
        _ api: DirectAPI,
        model: String? = nil,
        loadKeychain: (String) -> String? = { APIKeyKeychainStore.load(account: $0) },
        environment: [String: String] = ProcessInfo.processInfo.environment,
        timeoutSeconds: Double = 40,
        transport: DirectAPITransport? = nil
    ) -> any ModelProvider {
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel = (trimmed?.isEmpty == false) ? trimmed! : api.defaultModel
        let key = api.resolveSavedKey(loadKeychain: loadKeychain, environment: environment)
        switch api {
        case .openRouter, .trustedRouter:
            return OpenRouterProvider(
                api: api,
                model: resolvedModel,
                apiKey: key,
                timeoutSeconds: timeoutSeconds,
                transport: transport
            )
        case .anthropic:
            return AnthropicProvider(
                model: resolvedModel,
                apiKey: key,
                timeoutSeconds: timeoutSeconds,
                transport: transport
            )
        case .gemini:
            return GeminiProvider(
                apiKey: key,
                model: resolvedModel,
                timeoutSeconds: timeoutSeconds,
                transport: transport
            )
        }
    }

    public static func makeProvider(
        id: String,
        model: String? = nil,
        customACPCommand: String = "",
        customACPName: String = "ACP Agent"
    ) -> any ModelProvider {
        let nonEmptyModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel = (nonEmptyModel?.isEmpty == false) ? nonEmptyModel : nil
        if let direct = DirectAPI(rawValue: id) {
            return makeDirectAPIProvider(direct, model: resolvedModel)
        }
        switch id {
        case "codex-subscription":
            return CodexSubscriptionProvider(model: resolvedModel ?? "gpt-6.2-sol", reasoningEffort: "low")
        case "claude-subscription":
            return ClaudeSubscriptionProvider(model: resolvedModel ?? "sonnet")
        case "acp-opencode":
            return ACPProvider.openCode(model: resolvedModel ?? "opencode/nemotron-3.5-super-vl-free")
        case "acp-antigravity":
            return ACPProvider.antigravity(model: resolvedModel ?? "gemini-4-neon-low")
        case "acp-cursor":
            return ACPProvider.cursor(model: resolvedModel ?? "default")
        case "acp-devin":
            return ACPProvider.devin(model: resolvedModel ?? "default")
        case OpenCodeGoProvider.id:
            return OpenCodeGoProvider(model: resolvedModel ?? OpenCodeGoProvider.defaultModel)
        case "openai-api":
            return OpenAICompatibleProvider(
                providerID: "openai-api",
                displayName: "OpenAI API",
                baseURL: URL(string: "https://api.openai.com/v1")!,
                apiKey: APIKeyKeychainStore.resolveOpenAIKey(),
                model: resolvedModel ?? "gpt-4.1",
                isLocal: false
            )
        case "acp-custom":
            let parts = customACPCommand.split(separator: " ").map(String.init)
            return ACPProvider(
                agentID: "custom",
                displayName: customACPName.isEmpty ? "ACP Agent" : customACPName,
                commandPath: parts.first ?? "/usr/bin/env",
                commandArgs: Array(parts.dropFirst()),
                modelID: resolvedModel ?? "default"
            )
        default:
            return OpenAICompatibleProvider(model: resolvedModel ?? "gpt-4o")
        }
    }

    public static func defaultProviders() -> [any ModelProvider] {
        var list: [any ModelProvider] = [
            CodexSubscriptionProvider(model: "gpt-6.2-sol", reasoningEffort: "low"),
            ClaudeSubscriptionProvider(model: "sonnet"),
            ACPProvider.openCode(model: "opencode/nemotron-3.5-super-vl-free"),
            ACPProvider.antigravity(model: "gemini-4-neon-low"),
            ACPProvider.cursor(model: "default"),
            ACPProvider.devin(model: "default"),
            OpenCodeGoProvider(),
            makeDirectAPIProvider(.openRouter),
            makeDirectAPIProvider(.anthropic)
        ]

        let env = ProcessInfo.processInfo.environment
        if let customBase = env["CLOUDGLIDE_OPENAI_BASE_URL"], let url = URL(string: customBase) {
            list.append(OpenAICompatibleProvider(
                providerID: "local-openai-compatible",
                displayName: "Local OpenAI-Compatible",
                baseURL: url,
                apiKey: env["OPENAI_API_KEY"],
                model: env["CLOUDGLIDE_MODEL"] ?? "llava",
                isLocal: true
            ))
        } else {
            list.append(OpenAICompatibleProvider(
                providerID: "openai-api",
                displayName: "OpenAI API",
                baseURL: URL(string: "https://api.openai.com/v1")!,
                apiKey: APIKeyKeychainStore.resolveOpenAIKey(),
                model: env["CLOUDGLIDE_OPENAI_MODEL"] ?? "gpt-4.1",
                isLocal: false
            ))
        }

        list.append(makeDirectAPIProvider(.gemini, environment: env))

        // Discover optional user-configured ACP agent (same ACP standard used by T3 Code)
        if let acpCmd = env["CLOUDGLIDE_ACP_COMMAND"], !acpCmd.isEmpty {
            let parts = acpCmd.split(separator: " ").map(String.init)
            if let bin = parts.first {
                list.append(ACPProvider(
                    agentID: "custom",
                    displayName: env["CLOUDGLIDE_ACP_NAME"] ?? "Custom ACP Agent",
                    commandPath: bin,
                    commandArgs: Array(parts.dropFirst()),
                    modelID: env["CLOUDGLIDE_MODEL"] ?? "default"
                ))
            }
        }
        list.append(makeDirectAPIProvider(.trustedRouter, environment: env))
        return list
    }

    public static func selectBestProvider(preferredID: String? = nil, preferredModel: String? = nil) async -> (provider: any ModelProvider, healths: [ProviderHealth]) {
        var providers = defaultProviders()
        if let preferredID, !preferredID.isEmpty, let preferredModel, !preferredModel.isEmpty {
            let custom = makeProvider(id: preferredID, model: preferredModel)
            if let idx = providers.firstIndex(where: { $0.capabilities.providerID == preferredID }) {
                providers[idx] = custom
            } else {
                providers.insert(custom, at: 0)
            }
        } else if let preferredModel, !preferredModel.isEmpty {
            providers.insert(CodexSubscriptionProvider(model: preferredModel, reasoningEffort: "low"), at: 0)
        }

        return await selectBestProvider(preferredID: preferredID, from: providers)
    }

    /// Selects the best available provider from an explicit list without silently choosing metered API-key providers.
    public static func selectBestProvider(
        preferredID: String? = nil,
        from providers: [any ModelProvider]
    ) async -> (provider: any ModelProvider, healths: [ProviderHealth]) {
        let healths: [ProviderHealth] = await withTaskGroup(of: (Int, ProviderHealth).self) { group in
            for (idx, p) in providers.enumerated() {
                group.addTask { (idx, await p.healthCheck()) }
            }
            var ordered = Array<ProviderHealth?>(repeating: nil, count: providers.count)
            for await (idx, health) in group {
                ordered[idx] = health
            }
            return ordered.compactMap { $0 }
        }

        if let preferredID, !preferredID.isEmpty,
           let idx = providers.firstIndex(where: { $0.capabilities.providerID == preferredID }),
           healths[idx].available {
            return (providers[idx], healths)
        }

        if let idx = healths.firstIndex(where: { $0.available && $0.capabilities.authMode != .apiKey }) {
            return (providers[idx], healths)
        }

        if let fallback = healths.firstIndex(where: { $0.capabilities.authMode != .apiKey }) {
            return (providers[fallback], healths)
        }

        // An empty or API-only candidate list cannot authorize metered requests.
        return (CodexSubscriptionProvider(), healths)
    }
}
