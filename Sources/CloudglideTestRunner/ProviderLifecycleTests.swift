import Foundation
import CloudglideCore
import CloudglideProviders

enum ProviderLifecycleTests {
    static func process() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await CancellableProcess.run(executablePath: "/usr/bin/touch", arguments: [marker.path])
        }
        do {
            _ = try await task.value
            throw TestFailure(message: "Pre-cancelled process launched")
        } catch is CancellationError {}
        try expect(!FileManager.default.fileExists(atPath: marker.path))

        // A 1 MiB write cannot fit in the pipe before the reader exits.
        do {
            _ = try await CancellableProcess.run(executablePath: "/usr/bin/true", arguments: [],
                                                  stdinData: Data(repeating: 65, count: 1 << 20))
            throw TestFailure(message: "An incomplete write was reported as successful")
        } catch ProviderError.processFailed {}
    }

    static func cancel() async throws {
        for useACP in [true, false] {
            let acp = ACPPersistentSession(commandPath: "/bin/sleep", commandArgs: ["5"])
            let codex = CodexAppServerSession(codexPath: "/bin/sleep", model: "test", overrideArguments: ["5"])
            let task = Task {
                if useACP {
                    _ = try await acp.prompt(systemInstructions: "", userPrompt: "test", imageBase64: "")
                } else {
                    _ = try await codex.decide(promptText: "test", imageURL: nil)
                }
            }
            try await Task.sleep(for: .milliseconds(120))
            let clock = ContinuousClock()
            let start = clock.now
            task.cancel()
            let result = await task.result
            let duration = start.duration(to: clock.now)
            await acp.shutdown()
            await codex.shutdown()
            guard case .failure(let error) = result, error is CancellationError else {
                throw TestFailure(message: "Handshake cancellation was not propagated")
            }
            try expect(duration < .seconds(1), "Cancelled initialization waited for the process")
        }
    }

    static func catalog() async throws {
        let empty = ACPProvider(agentID: "opencode", displayName: "OpenCode", commandPath: "/usr/bin/true",
                                availableModels: ["fallback/model"])
        let health = await empty.healthCheck()
        try expect(!health.available)
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await empty.healthCheck()
        }.value
        try expect(!cancelled.available)
        for id in ["kimi-k2.6", "kimi-k2.7-code"] {
            let go = OpenCodeGoProvider(model: id, key: nil)
            try expectEqual(go.capabilities.defaultModel, OpenCodeGoProvider.defaultModel)
        }
        try expect(!OpenCodeGoProvider(model: "unknown", key: nil).capabilities.supportsImages)
    }

    static func localEndpoint() async throws {
        let id = "local-openai-compatible"
        try expectEqual(ProviderRegistry.makeProvider(id: id, model: "vision:latest").capabilities.providerID, id)
        let environment = ["CLOUDGLIDE_OPENAI_BASE_URL": "http://localhost:11434/v1", "CLOUDGLIDE_MODEL": "llava"]
        let provider = CustomOpenAIEndpoint.provider(id: id, model: "vision:latest", environment: environment)
        try expectEqual(provider.capabilities.providerID, id)
        try expectEqual(provider.capabilities.defaultModel, "vision:latest")
        try expectEqual((provider as? OpenAICompatibleProvider)?.baseURL.absoluteString, environment["CLOUDGLIDE_OPENAI_BASE_URL"])
        let original = CustomOpenAIEndpoint.provider(id: id, environment: environment)
        try expectEqual(original.capabilities.defaultModel, "llava")
        let missing = CustomOpenAIEndpoint.provider(id: id, environment: [:])
        try expect(!(await missing.healthCheck()).available)
        let alternate = OpenAICompatibleProvider(providerID: "other", apiKey: nil, isLocal: true)
        let (selected, _) = await ProviderRegistry.selectBestProvider(preferredID: id, from: [alternate, missing])
        try expectEqual(selected.capabilities.providerID, id, "Never fall back from an explicit custom destination")
    }

    static func customEndpoint() async throws {
        let suite = "cloudglide-tests-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = CustomOpenAIEndpoint.id
        for url in ["", "relative", "file:///tmp/v1", "http://localhost.example/v1", "http://192.0.2.1/v1",
                    "https://user:secret@example.com", "https://example.com/v1?key=secret", "https://example.com/#key",
                    "http://localhost:70000/v1"] {
            try expect(CustomOpenAIEndpoint(baseURL: url, model: "test") == nil, "Accepted invalid URL: \(url)")
        }
        try expect(CustomOpenAIEndpoint(baseURL: "http://localhost:11434/v1", model: "  ") == nil)
        try expect(CustomOpenAIEndpoint(baseURL: "http://[::1]:11434/v1", model: "vision") != nil)
        let context = TurnContext(turnID: "test", taskID: 1, taskTitle: "", userInstruction: "Help",
            frame: makeFrame(), recentHistory: [], memoryContext: "", previousOutcomes: [],
            stepIndex: 0, maxSteps: 3, displayChangedSinceLastStep: false)
        let reply = #"{"actions":[],"spokenReply":"OK","done":true,"needsVerification":false}"#
        let response = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": reply]]]])
        let env = ["OPENAI_API_KEY": "unrelated", "CLOUDGLIDE_OPENAI_BASE_URL": "https://different.example/v1"]
        let local = CustomOpenAIEndpoint(baseURL: " http://127.0.0.1:11434/v1/ ", model: " vision:latest ")!
        try expect(local.save(key: "", in: defaults, saveKey: { _, _ in false }))
        try expectEqual(CustomOpenAIEndpoint.saved(in: defaults), local)
        let ollama = CustomOpenAIEndpoint.provider(id: id, defaults: defaults, environment: env,
                                                   loadKey: { _ in "wrong-key" }) { request in
            try expectEqual(request.url?.absoluteString, "http://127.0.0.1:11434/v1/chat/completions")
            try expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            try expectEqual(body?["model"] as? String, "vision:latest")
            let messages = body?["messages"] as? [[String: Any]]
            let parts = messages?.last?["content"] as? [[String: Any]]
            let image = parts?.last?["image_url"] as? [String: Any]
            try expectEqual(image?["url"] as? String, "data:image/jpeg;base64,\(context.frame.jpegData.base64EncodedString())")
            return (response, 200)
        }
        try expectEqual(ollama.capabilities.authMode, .localModel)
        try expectEqual(try await ollama.decide(context: context).spokenReply, "OK")
        try expect(local.remove(from: defaults, deleteKey: { _ in false }))

        let remote = CustomOpenAIEndpoint(baseURL: "https://gateway.example/api/v1", model: "org/model")!
        try expect(!remote.save(key: "invalid\nkey", in: defaults, saveKey: { _, _ in true }))
        try expect(!remote.save(key: "test-key", in: defaults, saveKey: { _, _ in false }))
        try expect(CustomOpenAIEndpoint.saved(in: defaults) == nil)
        var account = ""
        try expect(remote.save(key: "test-key", in: defaults) { key, name in
            account = name
            return key == "test-key"
        })
        try expect(account != "openai-api" && account.contains("gateway.example"))
        try expect(!String(describing: defaults.persistentDomain(forName: suite)).contains("test-key"))
        let gateway = CustomOpenAIEndpoint.provider(id: id, model: "override", defaults: defaults, environment: env,
                                                     loadKey: { $0 == account ? "test-key" : nil }) { request in
            try expectEqual(request.url?.absoluteString, "https://gateway.example/api/v1/chat/completions")
            try expectEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
            return (response, 200)
        }
        try expectEqual(gateway.capabilities.availableModels, ["override"])
        try expectEqual(try await gateway.decide(context: context).spokenReply, "OK")
        let (automatic, _) = await ProviderRegistry.selectBestProvider(from: [gateway])
        try expect(automatic.capabilities.providerID != id)
        let unavailable = CustomOpenAIEndpoint.provider(id: id, defaults: defaults, environment: env, loadKey: { _ in nil })
        try expect(!(await unavailable.healthCheck()).available)
        try expect(!remote.remove(from: defaults, deleteKey: { _ in false }))
        try expectEqual(CustomOpenAIEndpoint.saved(in: defaults), remote)
        try expect(remote.remove(from: defaults, deleteKey: { $0 == account }))
        try expect(CustomOpenAIEndpoint.saved(in: defaults) == nil)
        let removed = CustomOpenAIEndpoint.provider(id: id, defaults: defaults, environment: env)
        try expect(!(await removed.healthCheck()).available)
        do {
            _ = try await removed.decide(context: context)
            throw TestFailure(message: "Used a removed endpoint")
        } catch let error as UserFacingProviderError {
            try expect(error.localizedDescription.contains("Settings"))
        }
    }

    static func http() async throws {
        let context = TurnContext(turnID: "test", taskID: 1, taskTitle: "", userInstruction: "Help",
            frame: makeFrame(jpegData: Data()), recentHistory: [], memoryContext: "", previousOutcomes: [],
            stepIndex: 0, maxSteps: 3, displayChangedSinceLastStep: false)
        let blocks = [["type": "thinking", "text": "ignored"],
                      ["type": "text", "text": #"{"actions":[],"spokenReply":"OK","done":true,"needsVerification":false}"#]]
        let body = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": blocks]]]])
        let provider = OpenAICompatibleProvider(apiKey: "test") { request in
            let data = request.httpBody ?? Data()
            try expect(!String(decoding: data, as: UTF8.self).contains("image_url"))
            try expect(request.timeoutInterval <= 40)
            return (body, 200)
        }
        let go = OpenCodeGoProvider(key: "test") { _ in (body, 200) }
        try expectEqual(try await provider.decide(context: context).spokenReply, "OK")
        try expectEqual(try await go.decide(context: context).spokenReply, "OK")
        let limited = OpenCodeGoProvider(key: "test") { _ in (Data("private".utf8), 429) }
        let engine = TurnEngine(provider: limited, screen: FakeScreenCapture(frames: [makeFrame()]),
                                desktop: FakeDesktopExecutor(), memory: try MemoryStore(databasePath: ":memory:"))
        let outcome = await engine.submitInstruction("Review the screen")
        try expect(!outcome.succeeded)
        try expectEqual(outcome.finalReply, OpenCodeGoProvider.Failure.limit.localizedDescription)
        for code in [302, 401, 403, 429, 500] {
            let bad = OpenAICompatibleProvider(apiKey: "test") { _ in (Data("sensitive response".utf8), code) }
            do {
                _ = try await bad.decide(context: context)
                throw TestFailure(message: "HTTP failure treated as success")
            } catch let error as UserFacingProviderError {
                try expect(!error.localizedDescription.contains("sensitive response"))
            }
        }
    }
}
