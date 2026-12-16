import Foundation
import CloudglideCore
import CloudglideProviders

public enum DirectAPITests {
    private actor RequestRecorder {
        var requests: [URLRequest] = []
        private let responder: @Sendable (URLRequest) async throws -> (Data, Int)

        init(responder: @escaping @Sendable (URLRequest) async throws -> (Data, Int)) {
            self.responder = responder
        }

        func handle(_ request: URLRequest) async throws -> (Data, Int) {
            requests.append(request)
            return try await responder(request)
        }
    }

    private final class StubModelProvider: ModelProvider, Sendable {
        let capabilities: ProviderCapabilities
        private let isAvailable: Bool

        init(id: String, authMode: AuthMode, available: Bool) {
            self.isAvailable = available
            self.capabilities = ProviderCapabilities(
                providerID: id,
                displayName: id,
                authMode: authMode,
                streamingAudioInput: false,
                streamingAudioOutput: false,
                streamingVideoInput: false,
                supportsImages: true,
                supportsTools: true,
                supportsStructuredOutput: true,
                supportsCancellation: true,
                recommendedPipeline: .hybridProgressiveCascaded,
                defaultModel: "stub-model",
                availableModels: ["stub-model"],
                notes: "Test stub"
            )
        }

        func healthCheck() async -> ProviderHealth {
            ProviderHealth(
                providerID: capabilities.providerID,
                available: isAvailable,
                reason: isAvailable ? "available" : "unavailable",
                capabilities: capabilities
            )
        }

        func decide(context: TurnContext) async throws -> ModelDecision {
            ModelDecision(spokenReply: "ok", done: true)
        }
    }

    public static func runAll() async throws {
        try testMetadataContract()
        try await testVerifyRequestsAndResponses()
        try await testOpenRouterInference()
        try await testTrustedRouterConnection()
        try await testAnthropicInference()
        try await testGeminiInference()
        try await testErrorMappingAndSanitization()
        try await testTimeoutAndCancellation()
        try await testKeySeparationAndRegistry()
    }

    // MARK: - Helpers

    private static func makeTurnContext(instruction: String = "Click the Save button") -> TurnContext {
        TurnContext(
            turnID: UUID().uuidString,
            taskID: 42,
            taskTitle: "Direct API Test",
            userInstruction: instruction,
            frame: makeFrame(seq: 7, axSummary: "[0] Button \"Save\" @(120,240 80x28pt)"),
            recentHistory: [],
            memoryContext: "",
            previousOutcomes: [],
            stepIndex: 0,
            maxSteps: 3,
            displayChangedSinceLastStep: false
        )
    }

    private static func sampleDecisionJSON(reply: String = "Clicking Save", done: Bool = false) -> String {
        """
        {
          "actions": [
            {"kind": "click", "x": 120, "y": 240, "reason": "Click Save button"}
          ],
          "annotations": [
            {"kind": "targetRing", "point": {"x": 120, "y": 240}, "colorHex": "#F7D96E", "ttlSeconds": 5.0}
          ],
          "statusLabel": "Clicking Save",
          "spokenReply": "\(reply)",
          "taskTitle": "Save document",
          "memoryUpdates": [],
          "needsVerification": \(!done),
          "done": \(done)
        }
        """
    }

    private static func testTrustedRouterConnection() async throws {
        let api = DirectAPI.trustedRouter
        let key = "sk-tr-v1-synthetic"
        let verify = RequestRecorder { _ in (Data(#"{"data":{"label":"synthetic"}}"#.utf8), 200) }
        try await api.verify(key: key, transport: { try await verify.handle($0) })
        let verification = try expectFirst(await verify.requests)
        try expectEqual(verification.url?.absoluteString, "https://api.trustedrouter.com/v1/key")
        try expectEqual(verification.httpMethod, "GET")
        try expect(verification.httpBody == nil)
        try expectEqual(verification.value(forHTTPHeaderField: "Authorization"), "Bearer " + key)

        let inference = RequestRecorder { _ in
            let response = ["choices": [["message": ["content": sampleDecisionJSON(done: true)]]]]
            return (try JSONSerialization.data(withJSONObject: response), 200)
        }
        let store = [api.rawValue: key, DirectAPI.openRouter.rawValue: "sk-or-synthetic"]
        let provider = ProviderRegistry.makeDirectAPIProvider(
            api, loadKeychain: { store[$0] }, environment: [:],
            transport: { try await inference.handle($0) }
        )
        try expect(await provider.healthCheck().available)
        try expect(try await provider.decide(context: makeTurnContext()).done)
        let completion = try expectFirst(await inference.requests)
        try expectEqual(completion.url?.absoluteString, "https://api.trustedrouter.com/v1/chat/completions")
        try expectEqual(completion.value(forHTTPHeaderField: "Authorization"), "Bearer " + key)
        let body = try JSONSerialization.jsonObject(with: completion.httpBody ?? Data()) as? [String: Any]
        try expectEqual(body?["model"] as? String, "anthropic/claude-haiku-5.5")
        let messages = body?["messages"] as? [[String: Any]]
        let content = messages?.last?["content"] as? [[String: Any]]
        try expectEqual(content?.last?["type"] as? String, "image_url")

        for (destination, wrongKey) in [(DirectAPI.openRouter, key), (api, "sk-or-synthetic")] {
            do {
                try await destination.verify(key: wrongKey) { _ in
                    throw TestFailure(message: "Wrong-provider key reached transport")
                }
                throw TestFailure(message: "Accepted a wrong-provider key")
            } catch let error as DirectAPIError {
                try expectEqual(error, .invalidKey(destination))
            }
        }
    }

    // MARK: - 1. Metadata Contract

    private static func testMetadataContract() throws {
        try expectEqual(DirectAPI.allCases, [.openRouter, .trustedRouter, .anthropic, .gemini])
        try expectEqual(DirectAPI.openRouter.rawValue, "openrouter-api")
        try expectEqual(DirectAPI.anthropic.rawValue, "anthropic-api")
        try expectEqual(DirectAPI.gemini.rawValue, "gemini-api")

        for api in DirectAPI.allCases {
            try expect(!api.title.isEmpty, "Title must not be empty for \(api.rawValue)")
            try expect(!api.models.isEmpty, "Models must not be empty for \(api.rawValue)")
            try expectEqual(api.models.first, api.defaultModel)
            try expectEqual(Set(api.models).count, api.models.count, "Duplicate models in \(api.rawValue)")
        }
    }

    // MARK: - 2. Non-Inference Verify Requests & Validation

    private static func testVerifyRequestsAndResponses() async throws {
        // OpenRouter GET /api/v1/key
        let orRecorder = RequestRecorder { _ in
            (Data(#"{"data":{"label":"test-key","usage":0.12,"limit":10}}"#.utf8), 200)
        }
        try await DirectAPI.openRouter.verify(key: "  fake-or-key-123  ", transport: { try await orRecorder.handle($0) })
        let orRequests = await orRecorder.requests
        try expectEqual(orRequests.count, 1)
        try expectEqual(orRequests[0].httpMethod, "GET")
        try expectEqual(orRequests[0].url?.absoluteString, "https://openrouter.ai/api/v1/key")
        try expect(orRequests[0].httpBody == nil)
        try expectEqual(orRequests[0].value(forHTTPHeaderField: "Authorization"), "Bearer fake-or-key-123")
        try expectEqual(orRequests[0].value(forHTTPHeaderField: "Accept"), "application/json")
        try expectEqual(orRequests[0].value(forHTTPHeaderField: "X-Title"), "Cloudglide")
        try expect(orRequests[0].value(forHTTPHeaderField: "HTTP-Referer")?.hasPrefix("https://") == true)
        try expect(orRequests[0].value(forHTTPHeaderField: "User-Agent")?.hasPrefix("Cloudglide/") == true)

        // Anthropic GET /v1/models?limit=1
        let antRecorder = RequestRecorder { _ in
            (Data(#"{"data":[{"id":"claude-sonnet-5-5","type":"model"}],"has_more":true}"#.utf8), 200)
        }
        try await DirectAPI.anthropic.verify(key: "fake-ant-key-456", transport: { try await antRecorder.handle($0) })
        let antRequests = await antRecorder.requests
        try expectEqual(antRequests.count, 1)
        try expectEqual(antRequests[0].httpMethod, "GET")
        try expectEqual(antRequests[0].url?.absoluteString, "https://api.anthropic.com/v1/models?limit=1")
        try expect(antRequests[0].httpBody == nil)
        try expectEqual(antRequests[0].value(forHTTPHeaderField: "x-api-key"), "fake-ant-key-456")
        try expectEqual(antRequests[0].value(forHTTPHeaderField: "anthropic-version"), AnthropicProvider.apiVersion)
        try expect(antRequests[0].value(forHTTPHeaderField: "Authorization") == nil)

        // Gemini GET /v1beta/models?pageSize=1 with x-goog-api-key header (never query param)
        let gemRecorder = RequestRecorder { _ in
            (Data(#"{"models":[{"name":"models/gemini-4-neon"}]}"#.utf8), 200)
        }
        try await DirectAPI.gemini.verify(key: "fake-gem-key-789", transport: { try await gemRecorder.handle($0) })
        let gemRequests = await gemRecorder.requests
        try expectEqual(gemRequests.count, 1)
        try expectEqual(gemRequests[0].httpMethod, "GET")
        try expectEqual(gemRequests[0].url?.absoluteString, "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1")
        try expect(gemRequests[0].httpBody == nil)
        try expectEqual(gemRequests[0].value(forHTTPHeaderField: "x-goog-api-key"), "fake-gem-key-789")
        try expect(gemRequests[0].url?.absoluteString.contains("fake-gem-key-789") == false)
        try expect(gemRequests[0].value(forHTTPHeaderField: "Authorization") == nil)

        // Reject malformed keys before calling transport
        for api in DirectAPI.allCases {
            for badKey in ["", "   \n", "bad key space", "fake\r\nX-Injected: 1", "sk-non-ascii-\u{00E9}"] {
                do {
                    try await api.verify(key: badKey) { _ in
                        throw TestFailure(message: "Transport should not be called for malformed key")
                    }
                    throw TestFailure(message: "Accepted malformed key for \(api.rawValue)")
                } catch let error as DirectAPIError {
                    try expectEqual(error, .invalidKey(api))
                }
            }

            // Reject malformed 200 verify bodies
            for malformed in ["{}", "null", "not json", #"{"error":"denied"}"#, #"{"data":"wrong","models":"wrong"}"#] {
                do {
                    try await api.verify(key: "fake-valid-key") { _ in (Data(malformed.utf8), 200) }
                    throw TestFailure(message: "Accepted malformed verify body for \(api.rawValue)")
                } catch let error as DirectAPIError {
                    try expectEqual(error, .unavailable(api))
                }
            }
        }
    }

    // MARK: - 3. OpenRouter Inference

    private static func testOpenRouterInference() async throws {
        let context = makeTurnContext()
        let expectedB64 = context.frame.jpegData.base64EncodedString()

        for model in DirectAPI.openRouter.models {
            let recorder = RequestRecorder { _ in
                let response: [String: Any] = [
                    "choices": [
                        ["message": ["role": "assistant", "content": sampleDecisionJSON()]]
                    ],
                    "usage": [
                        "prompt_tokens": 140,
                        "completion_tokens": 42,
                        "prompt_tokens_details": ["cached_tokens": 30],
                        "cost": 0.0025
                    ]
                ]
                return (try JSONSerialization.data(withJSONObject: response), 200)
            }
            let provider = OpenRouterProvider(model: model, apiKey: "fake-or-key") {
                try await recorder.handle($0)
            }
            try expect(provider.capabilities.supportsImages)
            try expectEqual(provider.capabilities.providerID, "openrouter-api")
            try expectEqual(provider.capabilities.authMode, .apiKey)

            let decision = try await provider.decide(context: context)
            try expectEqual(decision.actions.count, 1)
            try expectEqual(decision.actions[0].kind, .click)
            try expectEqual(decision.actions[0].x, 120)
            try expectEqual(decision.actions[0].y, 240)
            try expectEqual(decision.annotations.count, 1)
            try expectEqual(decision.statusLabel, "Clicking Save")
            try expect(decision.needsVerification && !decision.done)
            try expectEqual(decision.usage?.inputTokens, 140)
            try expectEqual(decision.usage?.cachedInputTokens, 30)
            try expectEqual(decision.usage?.outputTokens, 42)
            try expectApprox(decision.usage?.estimatedCostUSD ?? 0, 0.0025, accuracy: 0.0001)

            let req = try expectFirst(await recorder.requests)
            try expectEqual(req.httpMethod, "POST")
            try expectEqual(req.url?.absoluteString, "https://openrouter.ai/api/v1/chat/completions")
            try expectEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer fake-or-key")
            try expectEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/json")
            try expectEqual(req.value(forHTTPHeaderField: "X-Title"), "Cloudglide")

            let body = try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]
            try expect(body?["temperature"] == nil, "Leave sampling defaults to the model")
            try expectEqual(body?["model"] as? String, model)
            try expectEqual(body?["stream"] as? Bool, false)
            let messages = body?["messages"] as? [[String: Any]]
            try expectEqual(messages?.count, 2)
            try expectEqual(messages?[0]["role"] as? String, "system")
            let systemText = messages?[0]["content"] as? String ?? ""
            try expect(systemText.contains("Cloudglide"))
            let userParts = messages?[1]["content"] as? [[String: Any]]
            try expectEqual(userParts?.count, 2)
            try expectEqual(userParts?[0]["type"] as? String, "text")
            try expectEqual(userParts?[1]["type"] as? String, "image_url")
            let imageObj = userParts?[1]["image_url"] as? [String: Any]
            try expectEqual(imageObj?["url"] as? String, "data:image/jpeg;base64,\(expectedB64)")
        }

        // Also accept array-formatted message content parts from OpenRouter models
        let partsProvider = OpenRouterProvider(apiKey: "fake-or-key") { _ in
            let response: [String: Any] = [
                "choices": [[
                    "message": [
                        "content": [
                            ["type": "text", "text": sampleDecisionJSON(reply: "Done", done: true)]
                        ]
                    ]
                ]]
            ]
            return (try JSONSerialization.data(withJSONObject: response), 200)
        }
        let partsDecision = try await partsProvider.decide(context: context)
        try expectEqual(partsDecision.spokenReply, "Done")
        try expect(partsDecision.done)
    }

    // MARK: - 4. Anthropic Claude Inference

    private static func testAnthropicInference() async throws {
        let context = makeTurnContext()
        let expectedB64 = context.frame.jpegData.base64EncodedString()

        for model in DirectAPI.anthropic.models {
            let recorder = RequestRecorder { _ in
                let response: [String: Any] = [
                    "id": "msg_test_01",
                    "type": "message",
                    "role": "assistant",
                    "content": [
                        ["type": "thinking", "thinking": "internal thoughts ignored"],
                        ["type": "text", "text": sampleDecisionJSON(reply: "Saved", done: true)]
                    ],
                    "usage": [
                        "input_tokens": 210,
                        "cache_read_input_tokens": 90,
                        "output_tokens": 55
                    ]
                ]
                return (try JSONSerialization.data(withJSONObject: response), 200)
            }
            let provider = AnthropicProvider(model: model, apiKey: "fake-ant-key") {
                try await recorder.handle($0)
            }
            try expect(provider.capabilities.supportsImages)
            try expectEqual(provider.capabilities.providerID, "anthropic-api")
            try expectEqual(provider.capabilities.authMode, .apiKey)

            let decision = try await provider.decide(context: context)
            try expectEqual(decision.actions.first?.kind, .click)
            try expectEqual(decision.spokenReply, "Saved")
            try expect(decision.done)
            try expectEqual(decision.usage?.inputTokens, 210)
            try expectEqual(decision.usage?.cachedInputTokens, 90)
            try expectEqual(decision.usage?.outputTokens, 55)

            let req = try expectFirst(await recorder.requests)
            try expectEqual(req.httpMethod, "POST")
            try expectEqual(req.url?.absoluteString, "https://api.anthropic.com/v1/messages")
            try expectEqual(req.value(forHTTPHeaderField: "x-api-key"), "fake-ant-key")
            try expectEqual(req.value(forHTTPHeaderField: "anthropic-version"), AnthropicProvider.apiVersion)
            try expect(req.value(forHTTPHeaderField: "Authorization") == nil)

            let body = try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]
            try expect(body?["temperature"] == nil, "Leave sampling defaults to the model")
            try expectEqual(body?["model"] as? String, model)
            try expect((body?["max_tokens"] as? Int ?? 0) >= 1024)
            try expect((body?["system"] as? String)?.contains("Cloudglide") == true)
            let messages = body?["messages"] as? [[String: Any]]
            let content = messages?.first?["content"] as? [[String: Any]]
            try expectEqual(content?.count, 2)
            try expectEqual(content?[0]["type"] as? String, "image")
            let source = content?[0]["source"] as? [String: Any]
            try expectEqual(source?["type"] as? String, "base64")
            try expectEqual(source?["media_type"] as? String, "image/jpeg")
            try expectEqual(source?["data"] as? String, expectedB64)
            try expectEqual(content?[1]["type"] as? String, "text")
        }
    }

    // MARK: - 5. Google Gemini Inference

    private static func testGeminiInference() async throws {
        let context = makeTurnContext()
        let expectedB64 = context.frame.jpegData.base64EncodedString()

        for model in DirectAPI.gemini.models {
            let recorder = RequestRecorder { _ in
                let response: [String: Any] = [
                    "candidates": [[
                        "content": [
                            "role": "model",
                            "parts": [
                                ["text": "hidden reasoning", "thought": true],
                                ["text": sampleDecisionJSON(reply: "Gemini clicked", done: false)]
                            ]
                        ]
                    ]],
                    "usageMetadata": [
                        "promptTokenCount": 180,
                        "cachedContentTokenCount": 50,
                        "candidatesTokenCount": 38
                    ]
                ]
                return (try JSONSerialization.data(withJSONObject: response), 200)
            }
            let provider = GeminiProvider(apiKey: "fake-gem-key", model: model) {
                try await recorder.handle($0)
            }
            try expect(provider.capabilities.supportsImages)
            try expectEqual(provider.capabilities.providerID, "gemini-api")
            try expectEqual(provider.capabilities.authMode, .apiKey)

            let decision = try await provider.decide(context: context)
            try expectEqual(decision.actions.first?.kind, .click)
            try expectEqual(decision.spokenReply, "Gemini clicked")
            try expectEqual(decision.usage?.inputTokens, 180)
            try expectEqual(decision.usage?.cachedInputTokens, 50)
            try expectEqual(decision.usage?.outputTokens, 38)

            let req = try expectFirst(await recorder.requests)
            try expectEqual(req.httpMethod, "POST")
            try expectEqual(
                req.url?.absoluteString,
                "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent"
            )
            try expectEqual(req.value(forHTTPHeaderField: "x-goog-api-key"), "fake-gem-key")
            try expect(req.url?.absoluteString.contains("fake-gem-key") == false)
            try expect(req.url?.query == nil)

            let body = try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]
            try expect(body?["temperature"] == nil, "Leave sampling defaults to the model")
            let sys = body?["systemInstruction"] as? [String: Any]
            let sysParts = sys?["parts"] as? [[String: Any]]
            try expect((sysParts?.first?["text"] as? String)?.contains("Cloudglide") == true)
            let contents = body?["contents"] as? [[String: Any]]
            let parts = contents?.first?["parts"] as? [[String: Any]]
            try expectEqual(parts?.count, 2)
            let inlineData = parts?[1]["inlineData"] as? [String: Any]
            try expectEqual(inlineData?["mimeType"] as? String, "image/jpeg")
            try expectEqual(inlineData?["data"] as? String, expectedB64)
            let genConfig = body?["generationConfig"] as? [String: Any]
            try expectEqual(genConfig?["responseMimeType"] as? String, "application/json")
        }

        // Unsafe Gemini model identifiers must be rejected before calling transport
        for unsafeModel in ["", "../models/other", "gemini-4-neon?key=leak", "models/gemini-4-neon", "bad model"] {
            let bad = GeminiProvider(apiKey: "fake-gem-key", model: unsafeModel) { _ in
                throw TestFailure(message: "Transport should not be called for invalid Gemini model \(unsafeModel)")
            }
            let health = await bad.healthCheck()
            try expect(!health.available)
            do {
                _ = try await bad.decide(context: context)
                throw TestFailure(message: "Accepted unsafe Gemini model \(unsafeModel)")
            } catch let error as DirectAPIError {
                try expectEqual(error, .invalidModel(.gemini))
            }
        }
    }

    // MARK: - 6. Error Mapping, Redirect Rejection & Sanitization

    private static func testErrorMappingAndSanitization() async throws {
        let secretLeak = "TOP_SECRET_BACKEND_TOKEN_999"
        let statusExpectations: [(Int, (DirectAPI) -> DirectAPIError)] = [
            (301, { .unavailable($0) }),
            (302, { .unavailable($0) }),
            (307, { .unavailable($0) }),
            (400, { .requestRejected($0) }),
            (401, { .invalidKey($0) }),
            (402, { .billingOrAccess($0) }),
            (403, { .billingOrAccess($0) }),
            (408, { .timedOut($0) }),
            (429, { .rateLimited($0) }),
            (500, { .unavailable($0) }),
            (503, { .unavailable($0) }),
            (504, { .timedOut($0) })
        ]

        for api in DirectAPI.allCases {
            for (status, expectedFn) in statusExpectations {
                let expected = expectedFn(api)
                do {
                    try await api.verify(key: "fake-key") { _ in
                        (Data("raw error containing \(secretLeak)".utf8), status)
                    }
                    throw TestFailure(message: "Expected failure for \(api.rawValue) status \(status)")
                } catch let error as DirectAPIError {
                    try expectEqual(error, expected)
                    let desc = error.localizedDescription
                    try expect(!desc.contains(secretLeak), "Error leaked raw server text")
                    try expect(!desc.contains("fake-key"), "Error leaked API key")
                    try expect(!desc.contains("\u{2014}"), "Error description must not contain em dash")
                }
            }
        }

        // Gemini returns HTTP 400 with API_KEY_INVALID for invalid keys
        let geminiInvalidBody = Data(#"{"error":{"code":400,"message":"API key not valid. TOP_SECRET_BACKEND_TOKEN_999","details":[{"reason":"API_KEY_INVALID"}]}}"#.utf8)
        do {
            try await DirectAPI.gemini.verify(key: "fake-bad-gem") { _ in (geminiInvalidBody, 400) }
            throw TestFailure(message: "Expected Gemini 400 API_KEY_INVALID failure")
        } catch let error as DirectAPIError {
            try expectEqual(error, .invalidKey(.gemini))
            try expect(!error.localizedDescription.contains(secretLeak))
        }

        // Anthropic returns HTTP 400 when account credit balance is too low
        let anthropicLowCredit = Data(#"{"type":"error","error":{"type":"invalid_request_error","message":"Your credit balance is too low. TOP_SECRET_BACKEND_TOKEN_999"}}"#.utf8)
        do {
            let provider = AnthropicProvider(apiKey: "fake-ant-key") { _ in (anthropicLowCredit, 400) }
            _ = try await provider.decide(context: makeTurnContext())
            throw TestFailure(message: "Expected Anthropic low credit failure")
        } catch let error as DirectAPIError {
            try expectEqual(error, .billingOrAccess(.anthropic))
            try expect(!error.localizedDescription.contains(secretLeak))
        }

        // Malformed model JSON output must never leak raw model content
        let context = makeTurnContext()
        for (api, badKey) in [(DirectAPI.openRouter, "sk-ant-example"),
                              (.anthropic, "sk-or-example"), (.gemini, "sk-proj-example")] {
            do {
                try await api.verify(key: badKey) { _ in
                    throw TestFailure(message: "Sent a key to the wrong provider")
                }
                throw TestFailure(message: "An unrelated credential was accepted")
            } catch DirectAPIError.invalidKey(let rejected) {
                try expectEqual(rejected, api)
            }
        }
        let reasoningOnly = GeminiProvider(apiKey: "test") { _ in
            let thought: [String: Any] = ["thought": true, "text": #"{"actions":[{"kind":"click","x":42,"y":88}],"done":false}"#]
            let reply = ["candidates": [["content": ["parts": [thought]]]]]
            return (try JSONSerialization.data(withJSONObject: reply), 200)
        }
        do {
            _ = try await reasoningOnly.decide(context: context)
            throw TestFailure(message: "Gemini thought content became a desktop action")
        } catch DirectAPIError.invalidResponse(.gemini) {}

        let garbledOpenRouter = OpenRouterProvider(apiKey: "fake-or-key") { _ in
            let response: [String: Any] = ["choices": [["message": ["content": "not json \(secretLeak)"]]]]
            return (try JSONSerialization.data(withJSONObject: response), 200)
        }
        do {
            _ = try await garbledOpenRouter.decide(context: context)
            throw TestFailure(message: "Expected invalidResponse for garbled OpenRouter content")
        } catch let error as DirectAPIError {
            try expectEqual(error, .invalidResponse(.openRouter))
            try expect(!error.localizedDescription.contains(secretLeak))
        }

        let garbledAnthropic = AnthropicProvider(apiKey: "fake-ant-key") { _ in
            let response: [String: Any] = ["content": [["type": "text", "text": "not json \(secretLeak)"]]]
            return (try JSONSerialization.data(withJSONObject: response), 200)
        }
        do {
            _ = try await garbledAnthropic.decide(context: context)
            throw TestFailure(message: "Expected invalidResponse for garbled Anthropic content")
        } catch let error as DirectAPIError {
            try expectEqual(error, .invalidResponse(.anthropic))
            try expect(!error.localizedDescription.contains(secretLeak))
        }

        let garbledGemini = GeminiProvider(apiKey: "fake-gem-key") { _ in
            let response: [String: Any] = ["candidates": [["content": ["parts": [["text": "not json \(secretLeak)"]]]]]]
            return (try JSONSerialization.data(withJSONObject: response), 200)
        }
        do {
            _ = try await garbledGemini.decide(context: context)
            throw TestFailure(message: "Expected invalidResponse for garbled Gemini content")
        } catch let error as DirectAPIError {
            try expectEqual(error, .invalidResponse(.gemini))
            try expect(!error.localizedDescription.contains(secretLeak))
        }

        // Transport network errors are sanitized
        do {
            try await DirectAPI.openRouter.verify(key: "fake-key") { _ in
                throw URLError(.cannotConnectToHost)
            }
            throw TestFailure(message: "Expected unavailable on transport failure")
        } catch let error as DirectAPIError {
            try expectEqual(error, .unavailable(.openRouter))
        }

        do {
            try await DirectAPI.anthropic.verify(key: "fake-key") { _ in
                throw URLError(.timedOut)
            }
            throw TestFailure(message: "Expected timedOut on URLError.timedOut")
        } catch let error as DirectAPIError {
            try expectEqual(error, .timedOut(.anthropic))
        }
    }

    // MARK: - 7. Timeout & Cancellation

    private static func testTimeoutAndCancellation() async throws {
        // Timeout on verify
        do {
            try await DirectAPI.openRouter.verify(key: "fake-key", timeoutSeconds: 0.04) { _ in
                try await Task.sleep(for: .seconds(5))
                return (Data(), 200)
            }
            throw TestFailure(message: "Verify should have timed out")
        } catch let error as DirectAPIError {
            try expectEqual(error, .timedOut(.openRouter))
        }

        // Timeout on decide
        let slowGemini = GeminiProvider(apiKey: "fake-key", timeoutSeconds: 0.04) { _ in
            try await Task.sleep(for: .seconds(5))
            return (Data(), 200)
        }
        do {
            _ = try await slowGemini.decide(context: makeTurnContext())
            throw TestFailure(message: "Decide should have timed out")
        } catch let error as DirectAPIError {
            try expectEqual(error, .timedOut(.gemini))
        }

        // Cancellation on verify
        let verifyTask = Task {
            try await DirectAPI.anthropic.verify(key: "fake-key", timeoutSeconds: 5) { _ in
                try await Task.sleep(for: .seconds(5))
                return (Data(), 200)
            }
        }
        verifyTask.cancel()
        do {
            try await verifyTask.value
            throw TestFailure(message: "Cancelled verify returned normally")
        } catch is CancellationError {}

        // Cancellation on decide (including URLError.cancelled mapping)
        let cancellingProvider = OpenRouterProvider(apiKey: "fake-key", timeoutSeconds: 5) { _ in
            throw URLError(.cancelled)
        }
        let decideTask = Task {
            try await cancellingProvider.decide(context: makeTurnContext())
        }
        do {
            _ = try await decideTask.value
            throw TestFailure(message: "Cancelled decide returned normally")
        } catch is CancellationError {}
    }

    // MARK: - 8. Key Separation, Gemini Env Fallback & Registry Selection

    private static func testKeySeparationAndRegistry() async throws {
        // Keychain isolation: key for one account never leaks to another provider
        let openRouterOnlyStore: [String: String] = [
            DirectAPI.openRouter.rawValue: "fake-or-only"
        ]
        try expectEqual(
            DirectAPI.openRouter.resolveSavedKey(loadKeychain: { openRouterOnlyStore[$0] }, environment: [:]),
            "fake-or-only"
        )
        try expectEqual(
            DirectAPI.anthropic.resolveSavedKey(loadKeychain: { openRouterOnlyStore[$0] }, environment: [:]),
            nil
        )
        try expectEqual(
            DirectAPI.gemini.resolveSavedKey(loadKeychain: { openRouterOnlyStore[$0] }, environment: [:]),
            nil
        )

        // Unrelated accounts and env vars never leak into direct APIs
        let unrelatedStore: [String: String] = [
            "openai-api": "fake-openai-key",
            OpenCodeGoProvider.id: "fake-go-key"
        ]
        let unrelatedEnv: [String: String] = [
            "OPENAI_API_KEY": "fake-openai-env",
            "ANTHROPIC_API_KEY": "fake-anthropic-env",
            "OPENROUTER_API_KEY": "fake-openrouter-env"
        ]
        for api in DirectAPI.allCases {
            try expectEqual(
                api.resolveSavedKey(loadKeychain: { unrelatedStore[$0] }, environment: unrelatedEnv),
                nil,
                "\(api.rawValue) must not read unrelated accounts or env vars"
            )
        }

        // Gemini respects GEMINI_API_KEY env fallback, while OpenRouter and Anthropic ignore it
        let geminiEnv = ["GEMINI_API_KEY": "  fake-gem-env-key  "]
        try expectEqual(
            DirectAPI.gemini.resolveSavedKey(loadKeychain: { _ in nil }, environment: geminiEnv),
            "fake-gem-env-key"
        )
        try expectEqual(
            DirectAPI.openRouter.resolveSavedKey(loadKeychain: { _ in nil }, environment: geminiEnv),
            nil
        )
        try expectEqual(
            DirectAPI.anthropic.resolveSavedKey(loadKeychain: { _ in nil }, environment: geminiEnv),
            nil
        )

        // Saved Keychain Gemini key takes precedence over GEMINI_API_KEY env fallback
        let geminiStore = [DirectAPI.gemini.rawValue: "fake-gem-keychain-key"]
        try expectEqual(
            DirectAPI.gemini.resolveSavedKey(loadKeychain: { geminiStore[$0] }, environment: geminiEnv),
            "fake-gem-keychain-key"
        )

        // ProviderRegistry.makeDirectAPIProvider wires each provider strictly to its own key
        let multiStore: [String: String] = [
            DirectAPI.openRouter.rawValue: "or-isolated-key",
            DirectAPI.anthropic.rawValue: "ant-isolated-key"
        ]
        let orRecorder = RequestRecorder { _ in
            let response: [String: Any] = ["choices": [["message": ["content": sampleDecisionJSON(done: true)]]]]
            return (try JSONSerialization.data(withJSONObject: response), 200)
        }
        let antRecorder = RequestRecorder { _ in
            let response: [String: Any] = ["content": [["type": "text", "text": sampleDecisionJSON(done: true)]]]
            return (try JSONSerialization.data(withJSONObject: response), 200)
        }
        let gemRecorder = RequestRecorder { _ in
            let response: [String: Any] = ["candidates": [["content": ["parts": [["text": sampleDecisionJSON(done: true)]]]]]]
            return (try JSONSerialization.data(withJSONObject: response), 200)
        }

        let orProvider = ProviderRegistry.makeDirectAPIProvider(
            .openRouter,
            loadKeychain: { multiStore[$0] },
            environment: geminiEnv,
            transport: { try await orRecorder.handle($0) }
        )
        let antProvider = ProviderRegistry.makeDirectAPIProvider(
            .anthropic,
            loadKeychain: { multiStore[$0] },
            environment: geminiEnv,
            transport: { try await antRecorder.handle($0) }
        )
        let gemProvider = ProviderRegistry.makeDirectAPIProvider(
            .gemini,
            loadKeychain: { multiStore[$0] },
            environment: geminiEnv,
            transport: { try await gemRecorder.handle($0) }
        )

        _ = try await orProvider.decide(context: makeTurnContext())
        _ = try await antProvider.decide(context: makeTurnContext())
        _ = try await gemProvider.decide(context: makeTurnContext())

        try expectEqual(await orRecorder.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer or-isolated-key")
        try expectEqual(await antRecorder.requests.first?.value(forHTTPHeaderField: "x-api-key"), "ant-isolated-key")
        try expectEqual(await gemRecorder.requests.first?.value(forHTTPHeaderField: "x-goog-api-key"), "fake-gem-env-key")

        // ProviderRegistry.makeProvider supports all DirectAPI cases and preserves existing providers
        for api in DirectAPI.allCases {
            let createdDefault = ProviderRegistry.makeProvider(id: api.rawValue)
            try expectEqual(createdDefault.capabilities.providerID, api.rawValue)
            try expectEqual(createdDefault.capabilities.defaultModel, api.defaultModel)
            try expectEqual(createdDefault.capabilities.availableModels, api.models)
            try expect(createdDefault.capabilities.supportsImages)

            let customModel = api.models.last!
            let createdCustom = ProviderRegistry.makeProvider(id: api.rawValue, model: customModel)
            try expectEqual(createdCustom.capabilities.defaultModel, customModel)
        }
        try expectEqual(ProviderRegistry.makeProvider(id: "openai-api", model: "gpt-4.1").capabilities.providerID, "openai-api")
        try expectEqual(ProviderRegistry.makeProvider(id: OpenCodeGoProvider.id).capabilities.providerID, OpenCodeGoProvider.id)
        try expectEqual(ProviderRegistry.makeProvider(id: "codex-subscription").capabilities.providerID, "codex-subscription")
        try expectEqual(ProviderRegistry.makeProvider(id: "claude-subscription").capabilities.providerID, "claude-subscription")

        let defaultIDs = ProviderRegistry.defaultProviders().map { $0.capabilities.providerID }
        try expectEqual(defaultIDs.last, DirectAPI.trustedRouter.rawValue)
        for api in DirectAPI.allCases {
            try expect(defaultIDs.contains(api.rawValue), "defaultProviders must include \(api.rawValue)")
        }

        // Never silently select a metered API-key provider without explicit user preference
        let unavailableSub = StubModelProvider(id: "codex-subscription", authMode: .subscriptionCLI, available: false)
        let availableSub = StubModelProvider(id: "claude-subscription", authMode: .subscriptionCLI, available: true)
        let availableLocal = StubModelProvider(id: "local-openai-compatible", authMode: .localModel, available: true)
        let availableOR = StubModelProvider(id: DirectAPI.openRouter.rawValue, authMode: .apiKey, available: true)
        let availableAnt = StubModelProvider(id: DirectAPI.anthropic.rawValue, authMode: .apiKey, available: true)
        let availableGem = StubModelProvider(id: DirectAPI.gemini.rawValue, authMode: .apiKey, available: true)

        let availableTR = StubModelProvider(id: DirectAPI.trustedRouter.rawValue, authMode: .apiKey, available: true)

        for list in [[], [availableOR, availableGem, availableTR]] {
            let (fallback, _) = await ProviderRegistry.selectBestProvider(from: list)
            try expect(fallback.capabilities.authMode != .apiKey)
        }

        let (noPrefOnlyMetered, _) = await ProviderRegistry.selectBestProvider(
            preferredID: nil,
            from: [unavailableSub, availableOR, availableAnt, availableGem, availableTR]
        )
        try expectEqual(noPrefOnlyMetered.capabilities.providerID, "codex-subscription")
        try expect(noPrefOnlyMetered.capabilities.authMode != .apiKey)

        // Even if a metered provider appears first, never silently select it without preference
        let (meteredFirstNoPref, _) = await ProviderRegistry.selectBestProvider(
            preferredID: nil,
            from: [availableOR, unavailableSub, availableGem]
        )
        try expectEqual(meteredFirstNoPref.capabilities.providerID, "codex-subscription")

        // When a subscription or local provider is available, auto-select it over metered APIs
        let (prefersSub, _) = await ProviderRegistry.selectBestProvider(
            preferredID: nil,
            from: [unavailableSub, availableOR, availableSub, availableGem]
        )
        try expectEqual(prefersSub.capabilities.providerID, "claude-subscription")

        let (prefersLocal, _) = await ProviderRegistry.selectBestProvider(
            preferredID: nil,
            from: [unavailableSub, availableOR, availableLocal, availableGem]
        )
        try expectEqual(prefersLocal.capabilities.providerID, "local-openai-compatible")

        // When user explicitly prefers a metered DirectAPI provider and it is available, honor it
        for api in DirectAPI.allCases {
            let (explicit, _) = await ProviderRegistry.selectBestProvider(
                preferredID: api.rawValue,
                from: [unavailableSub, availableSub, availableOR, availableAnt, availableGem, availableTR]
            )
            try expectEqual(explicit.capabilities.providerID, api.rawValue)
        }
    }

    private static func expectFirst<T>(_ items: [T], file: String = #fileID, line: Int = #line) throws -> T {
        guard let first = items.first else {
            throw TestFailure(message: "\(file):\(line) - Expected at least one recorded request")
        }
        return first
    }
}
