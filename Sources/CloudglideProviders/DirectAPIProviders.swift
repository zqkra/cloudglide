import Foundation
import CloudglideCore

/// Injected HTTP transport returning response body bytes and HTTP status code.
public typealias DirectAPITransport = @Sendable (URLRequest) async throws -> (Data, Int)

/// Supported direct pay-as-you-go API providers with isolated credentials and vision models.
public enum DirectAPI: String, CaseIterable, Sendable {
    case openRouter = "openrouter-api"
    case trustedRouter = "trustedrouter-api"
    case anthropic = "anthropic-api"
    case gemini = "gemini-api"

    public var title: String {
        switch self {
        case .openRouter: return "OpenRouter"
        case .trustedRouter: return "TrustedRouter"
        case .anthropic: return "Anthropic Claude"
        case .gemini: return "Google Gemini"
        }
    }

    /// Vision-capable models for each provider. The first entry is the default model.
    public var models: [String] {
        switch self {
        case .openRouter:
            return [
                "anthropic/claude-sonnet-5.5",
                "google/gemini-4-neon",
                "openai/gpt-6.3-astra",
                "google/gemini-3.5-flash",
                "anthropic/claude-opus-5.5"
            ]
        case .trustedRouter:
            return ["anthropic/claude-haiku-5.5"]
        case .anthropic:
            return [
                "claude-sonnet-5-5",
                "claude-haiku-5-5",
                "claude-opus-5-5",
                "claude-sonnet-4-6"
            ]
        case .gemini:
            return [
                "gemini-4-neon",
                "gemini-4-hydrogen",
                "gemini-4-carbon",
                "gemini-3.5-flash"
            ]
        }
    }

    public var defaultModel: String {
        models[0]
    }

    /// Resolves the saved API key for this provider without crossing provider accounts.
    /// Gemini respects the existing GEMINI_API_KEY environment fallback when no Keychain item exists.
    public func resolveSavedKey() -> String? {
        resolveSavedKey(
            loadKeychain: { APIKeyKeychainStore.load(account: $0) },
            environment: ProcessInfo.processInfo.environment
        )
    }

    /// Testable key resolver with explicit Keychain and environment lookups.
    public func resolveSavedKey(
        loadKeychain: (String) -> String?,
        environment: [String: String]
    ) -> String? {
        if let stored = loadKeychain(rawValue)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !stored.isEmpty {
            return stored
        }
        if self == .gemini,
           let env = environment["GEMINI_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        return nil
    }

    /// Verifies key access using a non-inference metadata endpoint. Stores nothing.
    public func verify(key: String) async throws {
        try await verify(key: key, timeoutSeconds: 12, transport: DirectAPIHTTP.send)
    }

    /// Verifies key access using an injected transport for deterministic testing. Stores nothing.
    public func verify(
        key: String,
        timeoutSeconds: Double = 12,
        transport: @escaping DirectAPITransport
    ) async throws {
        try Task.checkCancellation()
        let cleanKey = try DirectAPIHTTP.sanitizeKey(key, api: self)
        let request = makeVerifyRequest(key: cleanKey, timeoutSeconds: timeoutSeconds)
        let data = try await DirectAPIHTTP.perform(
            request,
            api: self,
            timeoutSeconds: timeoutSeconds,
            transport: transport
        )
        try validateVerifyResponse(data)
    }

    private func makeVerifyRequest(key: String, timeoutSeconds: Double) -> URLRequest {
        let url: URL
        switch self {
        case .openRouter:
            url = URL(string: "https://openrouter.ai/api/v1/key")!
        case .trustedRouter:
            url = URL(string: "https://api.trustedrouter.com/v1/key")!
        case .anthropic:
            url = URL(string: "https://api.anthropic.com/v1/models?limit=1")!
        case .gemini:
            url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1")!
        }

        var request = URLRequest(url: url, timeoutInterval: max(0.01, timeoutSeconds))
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(DirectAPIHTTP.userAgent, forHTTPHeaderField: "User-Agent")

        switch self {
        case .openRouter:
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.setValue(OpenRouterProvider.refererURL, forHTTPHeaderField: "HTTP-Referer")
            request.setValue(OpenRouterProvider.appTitle, forHTTPHeaderField: "X-Title")
        case .trustedRouter:
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        case .anthropic:
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue(AnthropicProvider.apiVersion, forHTTPHeaderField: "anthropic-version")
        case .gemini:
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        }
        return request
    }

    private func validateVerifyResponse(_ data: Data) throws {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DirectAPIError.unavailable(self)
        }
        switch self {
        case .openRouter, .trustedRouter:
            guard object["data"] as? [String: Any] != nil else {
                throw DirectAPIError.unavailable(self)
            }
        case .anthropic:
            guard object["data"] as? [[String: Any]] != nil else {
                throw DirectAPIError.unavailable(self)
            }
        case .gemini:
            guard object["models"] as? [[String: Any]] != nil else {
                throw DirectAPIError.unavailable(self)
            }
        }
    }
}

/// Sanitized user-facing errors for direct API adapters. Never includes raw server payloads or secrets.
public enum DirectAPIError: UserFacingProviderError, Equatable, Sendable {
    case invalidKey(DirectAPI)
    case billingOrAccess(DirectAPI)
    case rateLimited(DirectAPI)
    case timedOut(DirectAPI)
    case unavailable(DirectAPI)
    case invalidModel(DirectAPI)
    case requestRejected(DirectAPI)
    case invalidResponse(DirectAPI)

    public var errorDescription: String? {
        switch self {
        case .invalidKey(let api):
            return "Check your \(api.title) API key."
        case .billingOrAccess(let api):
            return "This \(api.title) API key does not have access or enough credits."
        case .rateLimited(let api):
            return "\(api.title) rate limit reached. Try again later."
        case .timedOut(let api):
            return "\(api.title) timed out. Check your connection and try again."
        case .unavailable(let api):
            return "Could not reach \(api.title). Check your connection and try again."
        case .invalidModel(let api):
            return "Choose a valid \(api.title) vision model."
        case .requestRejected(let api):
            return "\(api.title) declined the request. Check your model and account."
        case .invalidResponse(let api):
            return "\(api.title) returned an unreadable response. Try again."
        }
    }
}

enum DirectAPIHTTP {
    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            // Never forward Authorization, x-api-key or x-goog-api-key headers across redirects.
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.waitsForConnectivity = false
        return URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }()

    static var userAgent: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        return "Cloudglide/\(version) (macOS)"
    }

    static func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    static func sanitizeKey(_ raw: String?, api: DirectAPI) throws -> String {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw DirectAPIError.invalidKey(api)
        }
        // Catch common paste mistakes before sending a key to the wrong host.
        if (trimmed.hasPrefix("sk-or-") && api != .openRouter) ||
            (trimmed.hasPrefix("sk-tr-") && api != .trustedRouter) ||
            (trimmed.hasPrefix("sk-ant-") && api != .anthropic) ||
            (trimmed.hasPrefix("AIza") && api != .gemini) ||
            trimmed.hasPrefix("sk-proj-") {
            throw DirectAPIError.invalidKey(api)
        }
        return trimmed
    }

    static func perform(
        _ request: URLRequest,
        api: DirectAPI,
        timeoutSeconds: Double,
        transport: @escaping DirectAPITransport
    ) async throws -> Data {
        try Task.checkCancellation()
        guard request.url?.scheme?.lowercased() == "https" else {
            throw DirectAPIError.unavailable(api)
        }

        let effectiveTimeout = max(0.01, timeoutSeconds)
        let (data, status) = try await executeWithTimeout(
            request: request,
            api: api,
            timeoutSeconds: effectiveTimeout,
            transport: transport
        )
        try Task.checkCancellation()

        switch status {
        case 200..<300:
            return data
        case 300...399:
            throw DirectAPIError.unavailable(api)
        case 401:
            throw DirectAPIError.invalidKey(api)
        case 402:
            throw DirectAPIError.billingOrAccess(api)
        case 403:
            if api == .gemini && isGeminiInvalidKeyPayload(data) {
                throw DirectAPIError.invalidKey(api)
            }
            throw DirectAPIError.billingOrAccess(api)
        case 408, 504:
            throw DirectAPIError.timedOut(api)
        case 429:
            throw DirectAPIError.rateLimited(api)
        case 500...599:
            throw DirectAPIError.unavailable(api)
        case 400:
            if api == .gemini && isGeminiInvalidKeyPayload(data) {
                throw DirectAPIError.invalidKey(api)
            }
            if api == .anthropic && isAnthropicBillingPayload(data) {
                throw DirectAPIError.billingOrAccess(api)
            }
            throw DirectAPIError.requestRejected(api)
        default:
            throw DirectAPIError.requestRejected(api)
        }
    }

    private enum RaceOutcome: Sendable {
        case response(Data, Int)
        case timedOut
    }

    private static func executeWithTimeout(
        request: URLRequest,
        api: DirectAPI,
        timeoutSeconds: Double,
        transport: @escaping DirectAPITransport
    ) async throws -> (Data, Int) {
        do {
            return try await withThrowingTaskGroup(of: RaceOutcome.self) { group in
                group.addTask {
                    let (data, status) = try await transport(request)
                    return .response(data, status)
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(timeoutSeconds))
                    return .timedOut
                }

                guard let outcome = try await group.next() else {
                    group.cancelAll()
                    throw DirectAPIError.unavailable(api)
                }
                group.cancelAll()

                switch outcome {
                case .response(let data, let status):
                    return (data, status)
                case .timedOut:
                    throw DirectAPIError.timedOut(api)
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let direct as DirectAPIError {
            throw direct
        } catch let urlError as URLError {
            if urlError.code == .cancelled || Task.isCancelled {
                throw CancellationError()
            }
            if urlError.code == .timedOut {
                throw DirectAPIError.timedOut(api)
            }
            throw DirectAPIError.unavailable(api)
        } catch {
            try Task.checkCancellation()
            throw DirectAPIError.unavailable(api)
        }
    }

    /// Classifies Gemini's HTTP 400/403 API_KEY_INVALID payload without surfacing raw server text.
    private static func isGeminiInvalidKeyPayload(_ data: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = obj["error"] as? [String: Any] else {
            return false
        }
        if let details = error["details"] as? [[String: Any]],
           details.contains(where: { ($0["reason"] as? String) == "API_KEY_INVALID" }) {
            return true
        }
        if let message = error["message"] as? String,
           message.lowercased().contains("api key not valid") {
            return true
        }
        return false
    }

    /// Classifies Anthropic's HTTP 400 low-credit payload without surfacing raw server text.
    private static func isAnthropicBillingPayload(_ data: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = obj["error"] as? [String: Any],
              let message = error["message"] as? String else {
            return false
        }
        let lower = message.lowercased()
        return lower.contains("credit balance") || lower.contains("insufficient credit")
    }
}

/// Direct vision adapter for OpenRouter-compatible chat completions.
public final class OpenRouterProvider: ModelProvider, Sendable {
    public static let id = DirectAPI.openRouter.rawValue
    public static let defaultModel = DirectAPI.openRouter.defaultModel
    public static let visionModels = DirectAPI.openRouter.models
    static let refererURL = "https://github.com/zqkra/cloudglide"
    static let appTitle = "Cloudglide"
    private let api: DirectAPI
    private let completionsURL: URL

    public let model: String
    private let apiKey: String?
    private let timeoutSeconds: Double
    private let transport: DirectAPITransport

    public convenience init(
        model: String = DirectAPI.openRouter.defaultModel,
        apiKey: String? = DirectAPI.openRouter.resolveSavedKey(),
        timeoutSeconds: Double = 40,
        transport: DirectAPITransport? = nil
    ) {
        self.init(api: .openRouter, model: model, apiKey: apiKey, timeoutSeconds: timeoutSeconds, transport: transport)
    }

    init(api: DirectAPI, model: String, apiKey: String?, timeoutSeconds: Double, transport: DirectAPITransport?) {
        self.api = api
        self.completionsURL = api == .trustedRouter
            ? URL(string: "https://api.trustedrouter.com/v1/chat/completions")!
            : URL(string: "https://openrouter.ai/api/v1/chat/completions")!
        self.model = model
        self.apiKey = apiKey
        self.timeoutSeconds = timeoutSeconds
        self.transport = transport ?? DirectAPIHTTP.send
    }

    public var capabilities: ProviderCapabilities {
        ProviderCapabilities(
            providerID: api.rawValue,
            displayName: api.title,
            authMode: .apiKey,
            streamingAudioInput: false,
            streamingAudioOutput: false,
            streamingVideoInput: false,
            supportsImages: true,
            supportsTools: true,
            supportsStructuredOutput: true,
            supportsCancellation: true,
            recommendedPipeline: .hybridProgressiveCascaded,
            defaultModel: model,
            availableModels: api.models,
            notes: "\(api.title) chat completions with inline JPEG vision."
        )
    }

    public func healthCheck() async -> ProviderHealth {
        let hasKey = (try? DirectAPIHTTP.sanitizeKey(apiKey, api: api)) != nil
        let hasModel = !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let ready = hasKey && hasModel
        return ProviderHealth(
            providerID: api.rawValue,
            available: ready,
            reason: ready ? "\(api.title) API key configured" : "Connect \(api.title) in Agent settings.",
            capabilities: capabilities
        )
    }

    public func decide(context: TurnContext) async throws -> ModelDecision {
        try Task.checkCancellation()
        let key = try DirectAPIHTTP.sanitizeKey(apiKey, api: api)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            throw DirectAPIError.invalidModel(api)
        }

        var request = URLRequest(url: completionsURL, timeoutInterval: max(0.01, timeoutSeconds))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(DirectAPIHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if api == .openRouter {
            request.setValue(Self.refererURL, forHTTPHeaderField: "HTTP-Referer")
            request.setValue(Self.appTitle, forHTTPHeaderField: "X-Title")
        }

        var userContent: [[String: Any]] = [
            ["type": "text", "text": DecisionPrompt.buildUserPrompt(context: context)]
        ]
        if !context.frame.jpegData.isEmpty {
            let imageURL = "data:image/jpeg;base64," + context.frame.jpegData.base64EncodedString()
            userContent.append([
                "type": "image_url",
                "image_url": ["url": imageURL]
            ])
        }

        let body: [String: Any] = [
            "model": trimmedModel,
            "stream": false,
            "messages": [
                ["role": "system", "content": DecisionPrompt.buildSystemInstructions()],
                ["role": "user", "content": userContent]
            ]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data = try await DirectAPIHTTP.perform(
            request,
            api: api,
            timeoutSeconds: timeoutSeconds,
            transport: transport
        )
        try Task.checkCancellation()
        return try Self.parseResponse(data, api: api)
    }

    static func parseResponse(_ data: Data, api: DirectAPI = .openRouter) throws -> ModelDecision {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any] else {
            throw DirectAPIError.invalidResponse(api)
        }

        let text: String
        if let contentString = message["content"] as? String {
            text = contentString
        } else if let contentParts = message["content"] as? [[String: Any]] {
            text = contentParts.compactMap { part -> String? in
                if let partType = part["type"] as? String, partType != "text" {
                    return nil
                }
                return part["text"] as? String
            }.joined()
        } else {
            throw DirectAPIError.invalidResponse(api)
        }

        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DirectAPIError.invalidResponse(api)
        }

        var usage: TokenUsage?
        if let u = obj["usage"] as? [String: Any] {
            let details = u["prompt_tokens_details"] as? [String: Any]
            usage = TokenUsage(
                inputTokens: (u["prompt_tokens"] as? NSNumber)?.intValue ?? 0,
                cachedInputTokens: (details?["cached_tokens"] as? NSNumber)?.intValue ?? 0,
                outputTokens: (u["completion_tokens"] as? NSNumber)?.intValue ?? 0,
                estimatedCostUSD: (u["cost"] as? NSNumber)?.doubleValue
            )
        }

        do {
            return try DecisionPrompt.parseDecision(from: text, usage: usage)
        } catch {
            throw DirectAPIError.invalidResponse(api)
        }
    }
}

/// Anthropic Claude direct Messages API adapter with inline base64 JPEG vision.
public final class AnthropicProvider: ModelProvider, Sendable {
    public static let id = DirectAPI.anthropic.rawValue
    public static let defaultModel = DirectAPI.anthropic.defaultModel
    public static let visionModels = DirectAPI.anthropic.models
    public static let apiVersion = "2023-06-01"
    private static let messagesURL = URL(string: "https://api.anthropic.com/v1/messages")!

    public let model: String
    private let apiKey: String?
    private let timeoutSeconds: Double
    private let transport: DirectAPITransport

    public init(
        model: String = DirectAPI.anthropic.defaultModel,
        apiKey: String? = DirectAPI.anthropic.resolveSavedKey(),
        timeoutSeconds: Double = 40,
        transport: DirectAPITransport? = nil
    ) {
        self.model = model
        self.apiKey = apiKey
        self.timeoutSeconds = timeoutSeconds
        self.transport = transport ?? DirectAPIHTTP.send
    }

    public var capabilities: ProviderCapabilities {
        ProviderCapabilities(
            providerID: DirectAPI.anthropic.rawValue,
            displayName: DirectAPI.anthropic.title,
            authMode: .apiKey,
            streamingAudioInput: false,
            streamingAudioOutput: false,
            streamingVideoInput: false,
            supportsImages: true,
            supportsTools: true,
            supportsStructuredOutput: true,
            supportsCancellation: true,
            recommendedPipeline: .hybridProgressiveCascaded,
            defaultModel: model,
            availableModels: DirectAPI.anthropic.models,
            notes: "Anthropic Messages API (/v1/messages) with inline base64 JPEG vision."
        )
    }

    public func healthCheck() async -> ProviderHealth {
        let hasKey = (try? DirectAPIHTTP.sanitizeKey(apiKey, api: .anthropic)) != nil
        let hasModel = !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let ready = hasKey && hasModel
        return ProviderHealth(
            providerID: DirectAPI.anthropic.rawValue,
            available: ready,
            reason: ready ? "Anthropic API key configured" : "Connect Anthropic Claude in Agent settings.",
            capabilities: capabilities
        )
    }

    public func decide(context: TurnContext) async throws -> ModelDecision {
        try Task.checkCancellation()
        let key = try DirectAPIHTTP.sanitizeKey(apiKey, api: .anthropic)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            throw DirectAPIError.invalidModel(.anthropic)
        }

        var request = URLRequest(url: Self.messagesURL, timeoutInterval: max(0.01, timeoutSeconds))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(DirectAPIHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")

        var userContent: [[String: Any]] = []
        if !context.frame.jpegData.isEmpty {
            userContent.append([
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": "image/jpeg",
                    "data": context.frame.jpegData.base64EncodedString()
                ]
            ])
        }
        userContent.append([
            "type": "text",
            "text": DecisionPrompt.buildUserPrompt(context: context)
        ])

        let body: [String: Any] = [
            "model": trimmedModel,
            "max_tokens": 2048,
            "system": DecisionPrompt.buildSystemInstructions(),
            "messages": [
                ["role": "user", "content": userContent]
            ]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data = try await DirectAPIHTTP.perform(
            request,
            api: .anthropic,
            timeoutSeconds: timeoutSeconds,
            transport: transport
        )
        try Task.checkCancellation()
        return try Self.parseResponse(data)
    }

    static func parseResponse(_ data: Data) throws -> ModelDecision {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let contentBlocks = obj["content"] as? [[String: Any]] else {
            throw DirectAPIError.invalidResponse(.anthropic)
        }

        let text = contentBlocks.compactMap { block -> String? in
            guard (block["type"] as? String) == "text" else { return nil }
            return block["text"] as? String
        }.joined()

        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DirectAPIError.invalidResponse(.anthropic)
        }

        var usage: TokenUsage?
        if let u = obj["usage"] as? [String: Any] {
            usage = TokenUsage(
                inputTokens: (u["input_tokens"] as? NSNumber)?.intValue ?? 0,
                cachedInputTokens: (u["cache_read_input_tokens"] as? NSNumber)?.intValue ?? 0,
                outputTokens: (u["output_tokens"] as? NSNumber)?.intValue ?? 0,
                estimatedCostUSD: nil
            )
        }

        do {
            return try DecisionPrompt.parseDecision(from: text, usage: usage)
        } catch {
            throw DirectAPIError.invalidResponse(.anthropic)
        }
    }
}

/// Google Gemini vision adapter using header authentication and generateContent REST API.
public final class GeminiProvider: ModelProvider, Sendable {
    public static let id = DirectAPI.gemini.rawValue
    public static let defaultModel = DirectAPI.gemini.defaultModel
    public static let visionModels = DirectAPI.gemini.models

    public let model: String
    private let apiKey: String?
    private let timeoutSeconds: Double
    private let transport: DirectAPITransport

    public init(
        apiKey: String? = DirectAPI.gemini.resolveSavedKey(),
        model: String = DirectAPI.gemini.defaultModel,
        timeoutSeconds: Double = 40,
        transport: DirectAPITransport? = nil
    ) {
        self.apiKey = apiKey
        self.model = model
        self.timeoutSeconds = timeoutSeconds
        self.transport = transport ?? DirectAPIHTTP.send
    }

    public var capabilities: ProviderCapabilities {
        ProviderCapabilities(
            providerID: DirectAPI.gemini.rawValue,
            displayName: DirectAPI.gemini.title,
            authMode: .apiKey,
            streamingAudioInput: false,
            streamingAudioOutput: false,
            streamingVideoInput: false,
            supportsImages: true,
            supportsTools: true,
            supportsStructuredOutput: true,
            supportsCancellation: true,
            recommendedPipeline: .hybridProgressiveCascaded,
            defaultModel: model,
            availableModels: DirectAPI.gemini.models,
            notes: "Google Gemini generateContent REST API with inline JPEG vision and x-goog-api-key authentication."
        )
    }

    public func healthCheck() async -> ProviderHealth {
        let hasKey = (try? DirectAPIHTTP.sanitizeKey(apiKey, api: .gemini)) != nil
        let validModel = Self.validatedModelID(model) != nil
        let ready = hasKey && validModel
        return ProviderHealth(
            providerID: DirectAPI.gemini.rawValue,
            available: ready,
            reason: ready ? "Google Gemini API key configured" : "Connect Google Gemini in Agent settings.",
            capabilities: capabilities
        )
    }

    public func decide(context: TurnContext) async throws -> ModelDecision {
        try Task.checkCancellation()
        let key = try DirectAPIHTTP.sanitizeKey(apiKey, api: .gemini)
        guard let validModel = Self.validatedModelID(model),
              let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(validModel):generateContent") else {
            throw DirectAPIError.invalidModel(.gemini)
        }

        var request = URLRequest(url: url, timeoutInterval: max(0.01, timeoutSeconds))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(DirectAPIHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")

        var parts: [[String: Any]] = [
            ["text": DecisionPrompt.buildUserPrompt(context: context)]
        ]
        if !context.frame.jpegData.isEmpty {
            parts.append([
                "inlineData": [
                    "mimeType": "image/jpeg",
                    "data": context.frame.jpegData.base64EncodedString()
                ]
            ])
        }

        let body: [String: Any] = [
            "systemInstruction": [
                "parts": [["text": DecisionPrompt.buildSystemInstructions()]]
            ],
            "contents": [
                [
                    "role": "user",
                    "parts": parts
                ]
            ],
            "generationConfig": [
                "responseMimeType": "application/json"
            ]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data = try await DirectAPIHTTP.perform(
            request,
            api: .gemini,
            timeoutSeconds: timeoutSeconds,
            transport: transport
        )
        try Task.checkCancellation()
        return try Self.parseResponse(data)
    }

    static func validatedModelID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("..") else { return nil }
        let allowed = trimmed.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) ||   // 0-9
            (byte >= 65 && byte <= 90) ||   // A-Z
            (byte >= 97 && byte <= 122) ||  // a-z
            byte == 45 || byte == 46 || byte == 95 // - . _
        }
        return allowed ? trimmed : nil
    }

    static func parseResponse(_ data: Data) throws -> ModelDecision {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = obj["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            throw DirectAPIError.invalidResponse(.gemini)
        }

        let answerParts = parts.compactMap { part -> String? in
            if (part["thought"] as? Bool) == true { return nil }
            return part["text"] as? String
        }
        // Thought parts must never become desktop action proposals.
        let text = answerParts.joined()

        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DirectAPIError.invalidResponse(.gemini)
        }

        var usage: TokenUsage?
        if let meta = obj["usageMetadata"] as? [String: Any] {
            usage = TokenUsage(
                inputTokens: (meta["promptTokenCount"] as? NSNumber)?.intValue ?? 0,
                cachedInputTokens: (meta["cachedContentTokenCount"] as? NSNumber)?.intValue ?? 0,
                outputTokens: (meta["candidatesTokenCount"] as? NSNumber)?.intValue ?? 0,
                estimatedCostUSD: nil
            )
        }

        do {
            return try DecisionPrompt.parseDecision(from: text, usage: usage)
        } catch {
            throw DirectAPIError.invalidResponse(.gemini)
        }
    }
}
