import Foundation
import CloudglideCore

/// The saved connection and the existing environment override have different IDs so a
/// shell variable cannot redirect a saved connection or pick up its Keychain entry.
package struct CustomOpenAIEndpoint: Equatable, Sendable {
    package static let id = "custom-openai"
    package static let environmentID = "local-openai-compatible"
    package static let defaultBaseURL = "http://localhost:11434/v1"
    private static let settingsKey = "customOpenAIEndpoint"

    package let baseURL: URL
    package let model: String
    private let isLoopback: Bool
    private var keyAccount: String { "\(Self.id):\(baseURL.absoluteString)" }

    package init?(baseURL: String, model: String) {
        let address = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty, model.rangeOfCharacter(from: .controlCharacters) == nil,
              let url = URL(string: address, encodingInvalidCharacters: false),
              let host = url.host()?.lowercased(), !host.isEmpty,
              url.user() == nil, url.password() == nil, url.query() == nil, url.fragment == nil,
              url.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        isLoopback = ["localhost", "127.0.0.1", "::1"].contains(host)
        guard url.scheme?.lowercased() == "https" || (isLoopback && url.scheme?.lowercased() == "http") else { return nil }
        self.baseURL = url
        self.model = model
    }

    package static func saved(in defaults: UserDefaults = .standard, modelOverride: String? = nil) -> Self? {
        guard let settings = defaults.dictionary(forKey: settingsKey),
              let address = settings["baseURL"] as? String,
              let model = settings["model"] as? String else { return nil }
        return Self(baseURL: address, model: modelOverride ?? model)
    }

    package func save(
        key: String, in defaults: UserDefaults = .standard,
        saveKey: (String, String) -> Bool = APIKeyKeychainStore.save
    ) -> Bool {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.utf8.allSatisfy({ (33...126).contains($0) }),
              key.isEmpty || saveKey(key, keyAccount) else { return false }
        defaults.set(["baseURL": baseURL.absoluteString, "model": model, "usesKey": !key.isEmpty], forKey: Self.settingsKey)
        return true
    }

    package func remove(
        from defaults: UserDefaults = .standard,
        deleteKey: (String) -> Bool = APIKeyKeychainStore.delete
    ) -> Bool {
        if defaults.dictionary(forKey: Self.settingsKey)?["usesKey"] as? Bool == true,
           !deleteKey(keyAccount) { return false }
        defaults.removeObject(forKey: Self.settingsKey)
        return true
    }

    package static func handles(_ id: String) -> Bool {
        id == Self.id || id == environmentID
    }

    package static func provider(
        id: String, model: String? = nil, defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        loadKey: (String) -> String? = APIKeyKeychainStore.load,
        transport: DirectAPITransport? = nil
    ) -> any ModelProvider {
        let endpoint: Self?
        let key: String?
        if id == environmentID {
            endpoint = Self(baseURL: environment["CLOUDGLIDE_OPENAI_BASE_URL"] ?? "",
                            model: model ?? environment["CLOUDGLIDE_MODEL"] ?? "llava")
            key = environment["OPENAI_API_KEY"]
        } else {
            endpoint = saved(in: defaults, modelOverride: model)
            if let endpoint, defaults.dictionary(forKey: settingsKey)?["usesKey"] as? Bool == true {
                guard let savedKey = loadKey(endpoint.keyAccount) else { return DisconnectedEndpoint(id: id) }
                key = savedKey
            } else {
                key = nil
            }
        }
        guard let endpoint else { return DisconnectedEndpoint(id: id) }
        return OpenAICompatibleProvider(
            providerID: id,
            displayName: endpoint.isLoopback ? "Local OpenAI-Compatible" : "Custom OpenAI-Compatible",
            baseURL: endpoint.baseURL, apiKey: key, model: endpoint.model,
            isLocal: endpoint.isLoopback, transport: transport
        )
    }
}

/// Keep the user's explicit destination even if its settings or credential disappeared.
private struct DisconnectedEndpoint: ModelProvider, UserFacingProviderError {
    let id: String
    var errorDescription: String? {
        id == CustomOpenAIEndpoint.environmentID
            ? "Check CLOUDGLIDE_OPENAI_BASE_URL and CLOUDGLIDE_MODEL."
            : "Check your custom endpoint and key in Settings → Agent."
    }

    var capabilities: ProviderCapabilities {
        ProviderCapabilities(
            providerID: id, displayName: "Custom OpenAI-Compatible", authMode: .apiKey,
            streamingAudioInput: false, streamingAudioOutput: false, streamingVideoInput: false,
            supportsImages: false, supportsTools: false, supportsStructuredOutput: false, supportsCancellation: true,
            recommendedPipeline: .hybridProgressiveCascaded, defaultModel: "", availableModels: [], notes: ""
        )
    }

    func healthCheck() async -> ProviderHealth {
        ProviderHealth(providerID: id, available: false, reason: localizedDescription, capabilities: capabilities)
    }

    func decide(context: TurnContext) async throws -> ModelDecision { throw self }
}
