import XCTest
@testable import Poki

/// Test Connection on the key page: one real request through pi to a custom endpoint, and the line the
/// owner reads for success, a rejected key, a missing model and a timeout. The key never shows.
@MainActor
final class ConnectionCheckTests: XCTestCase {
    private let key = "placeholder-test-key"
    private var language = AppLocalization.system
    private var savedDefaults: DefaultsSnapshot?
    private var savedOpenRouterKey: String?
    private var savedAnthropicKey: String?
    private let defaultsKeys = [
        "chat.provider",
        "chat.model.gemini",
        "chat.model.openrouter",
        "models.listed.openrouter",
        "models.enabled.openrouter",
        "models.reasoning.openrouter",
    ]

    /// The result's words follow Poki's language; these tests read the English ones.
    override func setUp() {
        ModelServerStub.clear()
        URLProtocol.registerClass(ModelServerStub.self)
        language = AppLocalization.shared.preference
        AppLocalization.shared.preference = "en"
        savedOpenRouterKey = ModelKeys.key(.openrouter)
        savedAnthropicKey = ModelKeys.key(.anthropic)
        savedDefaults = DefaultsSnapshot(keys: defaultsKeys, clear: true)
    }

    override func tearDown() {
        URLProtocol.unregisterClass(ModelServerStub.self)
        ModelServerStub.clear()
        AppLocalization.shared.preference = language
        savedDefaults?.restore()
        savedDefaults = nil
        if let savedOpenRouterKey {
            try? ModelKeys.save(savedOpenRouterKey, for: .openrouter)
        } else {
            ModelKeys.remove(.openrouter)
        }
        if let savedAnthropicKey {
            try? ModelKeys.save(savedAnthropicKey, for: .anthropic)
        } else {
            ModelKeys.remove(.anthropic)
        }
    }

    private func runSingleTurn(provider: ModelProvider, modelID: String) async throws -> PiLoop.Outcome {
        let model = try XCTUnwrap(provider.piModel(modelID))
        let loop = PiLoop(provider: provider, model: model, sessionID: UUID().uuidString, tools: []) { _ in
            .init(text: "", jpeg: nil, isError: false)
        }
        return await loop.run("Reply with OK.", instructions: "Be brief.", maxTurns: 1) { _ in }
    }

    private func check(_ answer: (status: Int, body: String)?) async -> ConnectionCheck.Result {
        ModelServerStub.answer = answer
        return await ConnectionCheck.run(.custom, key: key, customURL: "https://model-server.test/v1", modelID: "house-model")
    }

    func testTailnetHTTPPolicyIsScopedInTheAppBundle() throws {
        let ats = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? [String: Any])
        let exceptions = try XCTUnwrap(ats["NSExceptionDomains"] as? [String: [String: Bool]])
        XCTAssertEqual(ats["NSAllowsLocalNetworking"] as? Bool, true)
        XCTAssertNil(ats["NSAllowsArbitraryLoads"])
        XCTAssertEqual(exceptions, [
            "100.64.0.0/10": ["NSExceptionAllowsInsecureHTTPLoads": true],
            "ts.net": ["NSExceptionAllowsInsecureHTTPLoads": true, "NSIncludesSubdomains": true],
        ])
    }

    func testCustomChatProbeSendsHTTPToTheConfiguredTailnetAddress() async {
        ModelServerStub.additionalHosts = ["100.100.20.30", "model.example.ts.net"]
        let chunk = #"{"id":"chatcmpl-1","object":"chat.completion.chunk","created":1,"model":"house-model","choices":[{"index":0,"delta":{"role":"assistant","content":"OK"},"finish_reason":"stop"}]}"#
        ModelServerStub.answer = (200, "data: \(chunk)\n\ndata: [DONE]\n\n")
        for host in ["100.100.20.30", "model.example.ts.net"] {
            let base = "http://\(host):11434/v1"
            let run = await ConnectionCheck.runCustom(url: base, key: "", modelID: "house-model", api: .chatCompletions, reasoning: nil)
            XCTAssertEqual(run.result, .works(model: "house-model"))
            XCTAssertEqual(ModelServerStub.requests.last?.url?.absoluteString, base + "/chat/completions")
        }
        XCTAssertEqual(ModelServerStub.requests.count, 2)
    }

    func testCustomTransportFailuresGiveActionableFeedbackWithoutTryingAnotherAPI() async {
        let cases: [(URLError.Code, String)] = [
            (.appTransportSecurityRequiresSecureConnection, "Use the server’s HTTPS address."),
            (.serverCertificateUntrusted, "check that iOS trusts it."),
            (.dnsLookupFailed, "make sure it’s connected on this iPhone."),
        ]
        for (failure, guidance) in cases {
            ModelServerStub.recordedReset()
            ModelServerStub.failure = failure
            let run = await ConnectionCheck.runCustom(url: "https://model-server.test/v1", key: "", modelID: "house-model", api: .automatic, reasoning: nil)
            XCTAssertFalse(run.result.passed)
            XCTAssertTrue(run.result.words.contains(guidance), run.result.words)
            XCTAssertEqual(ModelServerStub.requests.map { $0.url?.path }, ["/v1/responses"])
        }
    }

    /// Automatic tries the Responses API first; an address without it (404 at /responses) is tested
    /// again in chat completions, and the check says which one answered.
    func testAutomaticFallsBackToChatCompletionsWhereThereIsNoResponsesAPI() async {
        let chunk = #"{"id":"chatcmpl-1","object":"chat.completion.chunk","created":1,"model":"house-model","choices":[{"index":0,"delta":{"role":"assistant","content":"OK"},"finish_reason":"stop"}]}"#
        ModelServerStub.responder = { request, _ in
            if request.url?.path == "/v1/responses" { return (404, "application/json", #"{"error":{"message":"Not Found"}}"#) }
            return (200, "text/event-stream", "data: \(chunk)\n\ndata: [DONE]\n\n")
        }
        let run = await ConnectionCheck.runCustom(url: "https://model-server.test/v1", key: key, modelID: "house-model", api: .automatic, reasoning: nil)
        XCTAssertTrue(run.result.passed)
        XCTAssertEqual(run.api, .chatCompletions)
        XCTAssertEqual(ModelServerStub.requests.map { $0.url?.path }, ["/v1/responses", "/v1/chat/completions"])
    }

    /// The Responses API is spoken where it is chosen, with the model's reasoning when the owner turns
    /// thinking on, as the official OpenAI account sends it.
    func testResponsesIsSentToTheResponsesPathWithReasoning() async throws {
        ModelServerStub.answer = (404, #"{"error":{"message":"Not Found"}}"#)
        let run = await ConnectionCheck.runCustom(url: "https://model-server.test/v1", key: key, modelID: "house-model", api: .responses, reasoning: true)
        XCTAssertFalse(run.result.passed)
        XCTAssertEqual(run.api, .responses)
        let sent = try XCTUnwrap(ModelServerStub.requests.first)
        XCTAssertEqual(sent.url?.path, "/v1/responses")
        XCTAssertEqual(sent.json["model"] as? String, "house-model")
        XCTAssertEqual(sent.json["store"] as? Bool, false)
        XCTAssertEqual((sent.json["reasoning"] as? [String: Any])?["effort"] as? String, "low")
        XCTAssertEqual(ModelServerStub.requests.count, 1)
    }

    func testOnlyAMissingResponsesAPIFallsBack() {
        XCTAssertTrue(ConnectionCheck.lacksResponses(.noEndpoint))
        XCTAssertTrue(ConnectionCheck.lacksResponses(.failed(status: 405, reason: nil)))
        XCTAssertFalse(ConnectionCheck.lacksResponses(.badKey(reason: nil)))
        XCTAssertFalse(ConnectionCheck.lacksResponses(.unreachable(reason: nil)))
        XCTAssertFalse(ConnectionCheck.lacksResponses(.timedOut))
        XCTAssertFalse(ConnectionCheck.lacksResponses(.works(model: "m")))
    }

    func testOpenCodeConnectionCheckSendsAnIsolatedSessionHeader() async {
        ModelServerStub.responder = { request, _ in
            let session = request.value(forHTTPHeaderField: "x-opencode-session")
            let isOpenCode = request.url?.host() == "opencode.ai"
            if isOpenCode {
                guard let session, UUID(uuidString: session) != nil else {
                    return (400, "application/json", #"{"error":{"message":"MissingSessionID"}}"#)
                }
            } else if session != nil {
                return (400, "application/json", #"{"error":{"message":"Unexpected session header"}}"#)
            }
            return (401, "application/json", #"{"error":{"message":"Invalid credential"}}"#)
        }

        let openCode = await ConnectionCheck.run(.custom, key: key,
            customURL: "https://opencode.ai/inference/go/openai/v1", modelID: "deepseek-v4-pro")
        XCTAssertEqual(openCode, .badKey(reason: "Invalid credential"))
        let other = await ConnectionCheck.run(.custom, key: key,
            customURL: "https://model-server.test/v1", modelID: "house-model")
        XCTAssertEqual(other, .badKey(reason: "Invalid credential"))
    }

    func testEachAnswerIsWordedForTheOwner() async {
        let chunk = #"{"id":"chatcmpl-1","object":"chat.completion.chunk","created":1,"model":"house-model-2026-11","choices":[{"index":0,"delta":{"role":"assistant","content":"OK"},"finish_reason":"stop"}]}"#
        let works = await check((200, "data: \(chunk)\n\ndata: [DONE]\n\n"))
        XCTAssertTrue(works.passed)
        XCTAssertEqual(works.words, "Connection works. Model: house-model-2026-11")

        // The server repeats the key in its reason; the owner sees it redacted.
        let rejected = await check((401, #"{"error":{"message":"Incorrect API key provided: \#(key)","type":"invalid_request_error","code":"invalid_api_key"}}"#))
        XCTAssertFalse(rejected.passed)
        XCTAssertEqual(rejected.words, "The key is not valid. Check that it was copied in full.")
        XCTAssertEqual(rejected.detail, "Incorrect API key provided: [redacted]")

        let noModel = await check((404, #"{"error":{"message":"The model `house-model` does not exist","type":"invalid_request_error","code":"model_not_found"}}"#))
        XCTAssertEqual(noModel.words, "The model house-model doesn’t exist, or this key can’t use it.")

        let late = await check(nil)
        XCTAssertEqual(late.words, "No answer within 10 seconds. Check the address and the network, then try again.")

        // A gateway that doubles the prefix (issue #344) works as the chat now reads it.
        let doubled = await check((200, "data:data: \(chunk)\n\ndata:\n\ndata:data: [DONE]\n\n"))
        XCTAssertTrue(doubled.passed)
        XCTAssertEqual(doubled.words, "Connection works. Model: house-model-2026-11")

        AppLocalization.shared.preference = "vi"
        XCTAssertEqual(works.words, "Kết nối thành công. Mô hình: house-model-2026-11")
        XCTAssertEqual(rejected.words, "Key không hợp lệ. Hãy kiểm tra xem bạn đã sao chép đầy đủ chưa.")

        for result in [works, rejected, noModel, late] {
            XCTAssertFalse(result.words.contains(key))
            XCTAssertFalse(result.detail?.contains(key) ?? false)
        }
    }

    func testUncataloguedOpenRouterModelOmitsThinkingParameters() async throws {
        let modelID = "vendor/new-chat"
        UserDefaults.standard.set([modelID], forKey: "models.listed.openrouter")
        ModelCatalog.set(modelID, on: true, for: .openrouter)
        ModelKeys.selectedProvider = .openrouter
        ModelKeys.selectedModel = modelID
        XCTAssertEqual(ModelKeys.model(for: .openrouter), modelID)

        let sse = #"data: {"id":"gen-1","object":"chat.completion.chunk","created":1,"model":"vendor/new-chat-20261026","choices":[{"index":0,"delta":{"role":"assistant","content":"OK"},"finish_reason":"stop"}]}"# + "\n\ndata: [DONE]\n\n"
        ModelServerStub.responder = { _, body in
            let json = TestJSON.decodeObjectIfPresent(body) ?? [:]
            if json["thinking"] != nil || json["reasoning"] != nil || json["reasoning_effort"] != nil || json["output_config"] != nil {
                return (400, "application/json", #"{"error":{"message":"Thinking.block_binding is not supported on vendor/new-chat-20261026","code":400}}"#)
            }
            return (200, "text/event-stream", sse)
        }

        let checkResult = await ConnectionCheck.run(.openrouter, key: key)
        XCTAssertEqual(checkResult, .works(model: "vendor/new-chat-20261026"))
        let first = try XCTUnwrap(ModelServerStub.requests.first)
        XCTAssertEqual(first.url?.absoluteString, "https://openrouter.ai/api/v1/chat/completions")
        XCTAssertEqual(first.json["model"] as? String, modelID)
        XCTAssertNil(first.json["thinking"])
        XCTAssertNil(first.json["reasoning"])
        XCTAssertNil(first.json["reasoning_effort"])
        XCTAssertNil(first.json["output_config"])

        try ModelKeys.save(key, for: .openrouter)
        let turnOutcome = try await runSingleTurn(provider: .openrouter, modelID: modelID)
        XCTAssertEqual(turnOutcome, .done)
        let second = try XCTUnwrap(ModelServerStub.requests.last)
        XCTAssertEqual(second.url?.absoluteString, "https://openrouter.ai/api/v1/chat/completions")
        XCTAssertNil(second.json["thinking"])
        XCTAssertNil(second.json["reasoning"])
        XCTAssertNil(second.json["reasoning_effort"])
        XCTAssertNil(second.json["output_config"])
    }

    func testOpenRouterModelListEnablesReasoningOnlyWhenSupported() async throws {
        try ModelKeys.save(key, for: .openrouter)
        let catalogJSON = #"""
        {"data":[
          {"id":"vendor/reasoning-chat","supported_parameters":["max_completion_tokens","reasoning","reasoning_effort","tools"]},
          {"id":"vendor/plain-chat","supported_parameters":["max_tokens","temperature","tools"]}
        ]}
        """#
        let sse = #"data: {"id":"gen-2","object":"chat.completion.chunk","created":1,"model":"served","choices":[{"index":0,"delta":{"role":"assistant","content":"OK"},"finish_reason":"stop"}]}"# + "\n\ndata: [DONE]\n\n"
        ModelServerStub.responder = { request, _ in
            if request.url?.path == "/api/v1/models" {
                return (200, "application/json", catalogJSON)
            }
            return (200, "text/event-stream", sse)
        }

        let count = try await ModelCatalog.refresh(.openrouter)
        XCTAssertEqual(count, 2)

        ModelServerStub.recordedReset()
        ModelCatalog.set("vendor/plain-chat", on: true, for: .openrouter)
        ModelKeys.selectedProvider = .openrouter
        ModelKeys.selectedModel = "vendor/plain-chat"
        let plainOutcome = try await runSingleTurn(provider: .openrouter, modelID: "vendor/plain-chat")
        XCTAssertEqual(plainOutcome, .done)
        let plainSent = try XCTUnwrap(ModelServerStub.requests.last)
        XCTAssertNil(plainSent.json["reasoning"])
        XCTAssertNil(plainSent.json["thinking"])

        ModelServerStub.recordedReset()
        ModelCatalog.set("vendor/reasoning-chat", on: true, for: .openrouter)
        ModelKeys.selectedModel = "vendor/reasoning-chat"
        let checkResult = await ConnectionCheck.run(.openrouter, key: key)
        XCTAssertEqual(checkResult, .works(model: "served"))
        let checkSent = try XCTUnwrap(ModelServerStub.requests.first)
        XCTAssertNil(checkSent.json["reasoning"])
        XCTAssertNil(checkSent.json["thinking"])

        let reasoningOutcome = try await runSingleTurn(provider: .openrouter, modelID: "vendor/reasoning-chat")
        XCTAssertEqual(reasoningOutcome, .done)
        let reasoningSent = try XCTUnwrap(ModelServerStub.requests.last)
        XCTAssertEqual((reasoningSent.json["reasoning"] as? [String: Any])?["effort"] as? String, "low")
        XCTAssertNil(reasoningSent.json["thinking"])
    }

    func testCataloguedModelsKeepTheirConfiguredBehavior() async throws {
        try ModelKeys.save(key, for: .openrouter)
        let anthropicSSE = """
        event: message_start
        data: {"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"anthropic/claude-sonnet-5.5","content":[],"stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":4,"output_tokens":1}}}

        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"OK"}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":1}}

        event: message_stop
        data: {"type":"message_stop"}

        """
        let openAISSE = #"data: {"id":"gen-3","object":"chat.completion.chunk","created":1,"model":"openai/gpt-6.1-sol","choices":[{"index":0,"delta":{"role":"assistant","content":"OK"},"finish_reason":"stop"}]}"# + "\n\ndata: [DONE]\n\n"
        ModelServerStub.responder = { request, _ in
            if request.url?.path == "/api/v1/messages" {
                return (200, "text/event-stream", anthropicSSE)
            }
            return (200, "text/event-stream", openAISSE)
        }

        ModelKeys.selectedProvider = .openrouter
        ModelKeys.selectedModel = "anthropic/claude-sonnet-5.5"
        let sonnetCheck = await ConnectionCheck.run(.openrouter, key: key)
        XCTAssertEqual(sonnetCheck, .works(model: "anthropic/claude-sonnet-5.5"))
        let sonnetSent = try XCTUnwrap(ModelServerStub.requests.first)
        XCTAssertEqual(sonnetSent.url?.absoluteString, "https://openrouter.ai/api/v1/messages")
        XCTAssertEqual((sonnetSent.json["thinking"] as? [String: Any])?["type"] as? String, "adaptive")

        ModelServerStub.recordedReset()
        let solOutcome = try await runSingleTurn(provider: .openrouter, modelID: "openai/gpt-6.1-sol")
        XCTAssertEqual(solOutcome, .done)
        let solSent = try XCTUnwrap(ModelServerStub.requests.last)
        XCTAssertEqual(solSent.url?.absoluteString, "https://openrouter.ai/api/v1/chat/completions")
        XCTAssertEqual((solSent.json["reasoning"] as? [String: Any])?["effort"] as? String, "low")

        let builtInTerra = try XCTUnwrap(ModelProvider.openai.piModel("gpt-6.1-terra"))
        XCTAssertEqual(builtInTerra.api, .openAIResponses)
        XCTAssertTrue(builtInTerra.reasoning)
    }

    /// The conservative setup is OpenRouter's alone: another provider's unlisted model (a dated Anthropic id
    /// from "Refresh the list") still takes its provider's built-in setup, thinking and output limit.
    func testUncataloguedDirectAnthropicModelKeepsThinkingAndOutputLimit() async throws {
        try ModelKeys.save(key, for: .anthropic)
        let sse = """
        event: message_start
        data: {"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"served","content":[],"stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":4,"output_tokens":1}}}

        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"OK"}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":1}}

        event: message_stop
        data: {"type":"message_stop"}

        """
        ModelServerStub.responder = { _, _ in (200, "text/event-stream", sse) }

        func chatRequest(_ modelID: String) async throws -> ModelServerStub.Sent {
            ModelServerStub.recordedReset()
            let outcome = try await runSingleTurn(provider: .anthropic, modelID: modelID)
            XCTAssertEqual(outcome, .done)
            return try XCTUnwrap(ModelServerStub.requests.last)
        }

        let listed = try XCTUnwrap(ModelProvider.anthropic.models.first?.id)
        let builtIn = try await chatRequest(listed)
        let dated = try await chatRequest(listed + "-20261001")
        XCTAssertEqual(dated.url?.absoluteString, builtIn.url?.absoluteString)
        XCTAssertEqual((dated.json["thinking"] as? [String: Any])?["type"] as? String, "adaptive")
        XCTAssertEqual(dated.json["max_tokens"] as? Int, builtIn.json["max_tokens"] as? Int)
        XCTAssertGreaterThan(dated.json["max_tokens"] as? Int ?? 0, 8_192)
    }

    func testGeminiConnectionCheckUsesProbeThinkingBudgetAndClassifiesNetworkAndExpiredKey() async throws {
        ModelServerStub.additionalHosts = ["generativelanguage.googleapis.com"]
        ModelKeys.selectedProvider = .gemini
        ModelKeys.selectedModel = "gemini-4-hydrogen"

        let geminiKey = "AIzaSyFakeGeminiConnCheck012345"
        let sse = #"data: {"candidates":[{"content":{"parts":[{"text":"OK"}]},"finishReason":"STOP"}],"modelVersion":"gemini-4-hydrogen-001"}"# + "\n\n"
        ModelServerStub.responder = { _, _ in (200, "text/event-stream", sse) }

        let works = await ConnectionCheck.run(.gemini, key: geminiKey)
        XCTAssertEqual(works, .works(model: "gemini-4-hydrogen-001"))
        let sent = try XCTUnwrap(ModelServerStub.requests.first)
        let gen = try XCTUnwrap(sent.json["generationConfig"] as? [String: Any])
        XCTAssertEqual(gen["maxOutputTokens"] as? Int, 256)
        if let thinking = gen["thinkingConfig"] as? [String: Any] {
            XCTAssertEqual(thinking["includeThoughts"] as? Bool, false)
        }

        // Network failure must be classified as .unreachable via Probe, never generic .failed(nil, ...).
        ModelServerStub.recordedReset()
        ModelServerStub.responder = nil
        ModelServerStub.answer = nil
        ModelServerStub.failure = .notConnectedToInternet
        let offline = await ConnectionCheck.run(.gemini, key: geminiKey)
        XCTAssertEqual(offline, .unreachable(reason: nil))

        // Expired Gemini key returns HTTP 400 with API_KEY_EXPIRED; classify as .badKey and redact key.
        ModelServerStub.responder = { _, _ in
            (400, "application/json", #"{"error":{"code":400,"message":"API key expired for \#(geminiKey). Please renew the API key.","status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_EXPIRED"}]}}"#)
        }
        let expired = await ConnectionCheck.run(.gemini, key: geminiKey)
        guard case .badKey(let expiredReason) = expired else {
            return XCTFail("Expected .badKey for expired Gemini key, got \(expired)")
        }
        XCTAssertFalse(expiredReason?.contains(geminiKey) ?? false)

        // Quota exhaustion (HTTP 429 RESOURCE_EXHAUSTED) classifies as .notAllowed.
        ModelServerStub.responder = { _, _ in
            (429, "application/json", #"{"error":{"code":429,"message":"Quota exceeded for quota metric","status":"RESOURCE_EXHAUSTED"}}"#)
        }
        let quota = await ConnectionCheck.run(.gemini, key: geminiKey)
        guard case .notAllowed = quota else {
            return XCTFail("Expected .notAllowed for Gemini 429 quota error, got \(quota)")
        }
    }
}
