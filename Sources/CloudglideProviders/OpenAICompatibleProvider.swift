import Foundation
import Security
import CloudglideCore

/// Minimal macOS Keychain store for user-supplied API keys (never written to UserDefaults or logs).
public enum APIKeyKeychainStore {
    @TaskLocal package static var disableKeychainReads = false
    private static let service = "com.cloudglide.api-keys"

    public static func save(_ key: String, account: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update != errSecItemNotFound { return update == errSecSuccess }
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    public static func load(account: String) -> String? {
        guard !disableKeychainReads else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    @discardableResult
    public static func delete(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let result = SecItemDelete(query as CFDictionary)
        return result == errSecSuccess || result == errSecItemNotFound
    }

    public static func resolveOpenAIKey() -> String? {
        if let env = ProcessInfo.processInfo.environment["OPENAI_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        return load(account: "openai-api")
    }
}

/// Model-agnostic adapter for OpenAI API, OpenRouter, Ollama, LM Studio, vLLM, or any OpenAI-compatible vision endpoint.
public final class OpenAICompatibleProvider: ModelProvider, Sendable {
    public let providerID: String
    public let displayName: String
    public let baseURL: URL
    private let apiKey: String?
    private let transport: DirectAPITransport

    public enum Failure: UserFacingProviderError {
        case access, quota, unavailable, credentials, request
        public var errorDescription: String? {
            switch self {
            case .access: "Check your API key, model access and billing settings."
            case .quota: "API limit reached. Check your quota or try again later."
            case .unavailable: "The model endpoint is unavailable. Try again later."
            case .credentials: "Connect your OpenAI API key in Settings → Agent."
            case .request: "The model endpoint declined this request."
            }
        }
    }
    public let model: String
    public let isLocal: Bool
    private var isCustom: Bool { isLocal || CustomOpenAIEndpoint.handles(providerID) }
    private var missingKey: Bool { !isCustom && (apiKey ?? "").isEmpty }

    public var capabilities: ProviderCapabilities {
        ProviderCapabilities(
            providerID: providerID,
            displayName: displayName,
            authMode: isLocal ? .localModel : .apiKey,
            streamingAudioInput: false,
            streamingAudioOutput: false,
            streamingVideoInput: false,
            supportsImages: true,
            supportsTools: true,
            supportsStructuredOutput: true,
            supportsCancellation: true,
            recommendedPipeline: .hybridProgressiveCascaded,
            defaultModel: model,
            availableModels: isCustom ? [model] : Array(Set(["gpt-4.1", "gpt-4.1-mini", "gpt-4o", "gpt-4o-mini", model])).sorted(),
            notes: "OpenAI-compatible /chat/completions endpoint with inline JPEG vision."
        )
    }

    public init(
        providerID: String = "openai-compatible",
        displayName: String = "OpenAI-Compatible API",
        baseURL: URL = URL(string: "https://api.openai.com/v1")!,
        apiKey: String? = APIKeyKeychainStore.resolveOpenAIKey(),
        model: String = "gpt-4.1",
        isLocal: Bool = false,
        transport: DirectAPITransport? = nil
    ) {
        self.providerID = providerID
        self.displayName = displayName
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.isLocal = isLocal
        self.transport = transport ?? DirectAPIHTTP.send
    }

    public func healthCheck() async -> ProviderHealth {
        if missingKey {
            return ProviderHealth(
                providerID: providerID,
                available: false,
                reason: "No API key configured (set OPENAI_API_KEY or CLOUDGLIDE_OPENAI_BASE_URL for local server)",
                capabilities: capabilities
            )
        }
        return ProviderHealth(
            providerID: providerID,
            available: true,
            reason: isCustom ? "OpenAI-compatible endpoint configured" : "OpenAI API key configured",
            capabilities: capabilities
        )
    }

    public func decide(context: TurnContext) async throws -> ModelDecision {
        if missingKey {
            throw Failure.credentials
        }

        let endpoint = baseURL.appendingPathComponent("chat/completions")
        try Task.checkCancellation()
        var request = URLRequest(url: endpoint, timeoutInterval: 40)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        var content: [[String: Any]] = [["type": "text", "text": DecisionPrompt.buildUserPrompt(context: context)]]
        if !context.frame.jpegData.isEmpty {
            let dataURL = "data:image/jpeg;base64,\(context.frame.jpegData.base64EncodedString())"
            content.append(["type": "image_url", "image_url": ["url": dataURL, "detail": "high"]])
        }
        let body: [String: Any] = [
            "model": model,
            "temperature": 0.1,
            "response_format": ["type": "json_object"],
            "messages": [
                ["role": "system", "content": DecisionPrompt.buildSystemInstructions()],
                [
                    "role": "user",
                    "content": content
                ]
            ]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let result: (Data, Int)
        do { result = try await transport(request) }
        catch {
            try Task.checkCancellation()
            throw Failure.unavailable
        }
        try Task.checkCancellation()
        switch result.1 {
        case 200...299: return try Self.parseCompletion(result.0)
        case 401...403: throw Failure.access
        case 429: throw Failure.quota
        case 500...599: throw Failure.unavailable
        default: throw Failure.request
        }
    }

    static func parseCompletion(_ data: Data) throws -> ModelDecision {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any] else {
            throw ProviderError.invalidResponse("Missing completion message")
        }
        let blocks = message["content"] as? [[String: Any]]
        let content = message["content"] as? String ?? blocks?.compactMap { block -> String? in
            guard block["type"] as? String == "text", block["thought"] as? Bool != true else { return nil }
            return block["text"] as? String
        }.joined() ?? ""
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProviderError.invalidResponse("Missing choices[0].message.content")
        }

        var usage: TokenUsage?
        if let u = obj["usage"] as? [String: Any] {
            usage = TokenUsage(
                inputTokens: (u["prompt_tokens"] as? Int) ?? 0,
                cachedInputTokens: 0,
                outputTokens: (u["completion_tokens"] as? Int) ?? 0,
                estimatedCostUSD: nil
            )
        }
        return try DecisionPrompt.parseDecision(from: content, usage: usage)
    }
}
