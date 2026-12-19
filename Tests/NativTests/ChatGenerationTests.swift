import Foundation
import XCTest
@testable import NativServerKit

final class ChatGenerationTests: XCTestCase {
    private let qwen4 = LocalModel.peer(
        repoID: "external/fixture", capabilities: [.text, .reasoning],
        contextSize: 1_048_576, reasoningEfforts: ["off", "low", "high", "xhigh"], supportsThinkingToggle: true
    )
    private let card = ModelCardDefaults(
        temperature: 1, topP: 0.95, topK: 20, minP: 0, repetitionPenalty: 1, presencePenalty: 0,
        frequencyPenalty: 0.15, reasoningEffort: "high"
    )

    private func request(
        _ settings: NativSettings, for model: LocalModel, card: ModelCardDefaults
    ) -> MLXChatCompletionRequest {
        ChatGeneration(settings: settings, model: model, card: card).request(
            settings: settings, modelID: model.repoID,
            messages: [MLXChatMessage(role: "user", content: "Hello")], tools: nil, stream: true
        )
    }

    func testNativeEffortAndMaximumSurviveChatResponsesAndTokenizerRequests() throws {
        let settings = NativSettings(languageModelID: qwen4.repoID, maxTokens: 2_048)
        let chat = request(settings, for: qwen4, card: card)
        let address = try XCTUnwrap(URL(string: "http://127.0.0.1:8181"))
        let client = NativChatClient(baseURL: address)
        let chatWire = try client.makeURLRequest(payload: chat, accepts: "application/json")
        let responseWire = try NativResponsesClient(baseURL: address, tenant: "test").makeResponseRequest(
            chat, input: NativResponsesClient.inputItems(chat.messages), compactThreshold: 8192
        )
        let count = try client.makePromptTokenCountURLRequest(for: chat)
        for wire in [chatWire, responseWire, count] {
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(wire.httpBody)) as? [String: Any])
            XCTAssertEqual(payload["reasoning_effort"] as? String, "high")
            XCTAssertEqual(payload["enable_thinking"] as? Bool, true)
            XCTAssertNil(payload["thinking_budget"])
            XCTAssertEqual(payload["nativ_max_output"] as? Bool, true)
            XCTAssertEqual(payload["nativ_context_limit"] as? Int, 1_048_576)
            XCTAssertEqual(payload[wire == chatWire ? "max_tokens" : "max_output_tokens"] as? Int, 1_048_576)
            if wire != count {
                XCTAssertEqual(payload["temperature"] as? Double, 1)
                XCTAssertEqual(payload["top_p"] as? Double, 0.95)
                XCTAssertEqual(payload["top_k"] as? Int, 20)
                XCTAssertEqual(payload["min_p"] as? Double, 0)
                XCTAssertEqual(payload["repetition_penalty"] as? Double, 1)
                XCTAssertEqual(payload["presence_penalty"] as? Double, 0)
                XCTAssertEqual(payload["frequency_penalty"] as? Double, 0.15)
            }
        }
    }

    func testSupportedModesAndBudgetAreIndependentAndSpeculationOnlyDropsBudget() {
        var settings = NativSettings(languageModelID: qwen4.repoID, thinkingBudgetEnabled: true, thinkingBudget: 640)
        settings.selectReasoning("xhigh", for: qwen4)
        var payload = request(settings, for: qwen4, card: card)
        XCTAssertEqual(payload.reasoningEffort, "xhigh")
        XCTAssertEqual(payload.thinkingBudget, 640)
        settings.speculativeDecodingEnabled = true
        settings.draftModelID = "fixture/drafter"
        settings.selectReasoning("medium", for: qwen4)
        payload = request(settings, for: qwen4, card: card)
        XCTAssertEqual(payload.reasoningEffort, "xhigh")
        XCTAssertNil(payload.thinkingBudget)
        settings.selectReasoning("off", for: qwen4)
        payload = request(settings, for: qwen4, card: card)
        XCTAssertEqual(payload.enableThinking, false)
        XCTAssertEqual(payload.reasoningEffort, "off")
        settings.selectReasoning("auto", for: qwen4)
        XCTAssertEqual(request(settings, for: qwen4, card: card).reasoningEffort, "high")
    }

    func testCardSamplersUseTheMLXRequestKeysOnlyInAutomaticMode() throws {
        var settings = NativSettings(languageModelID: qwen4.repoID)
        let extra = ModelCardDefaults(
            typicalP: 0.9, topNSigma: 1.5, pLess: false,
            repetitionContextSize: 256, presenceContextSize: 128, frequencyContextSize: 32
        )
        let data = try JSONEncoder().encode(request(settings, for: qwen4, card: extra))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(payload["typical_p"] as? Double, 0.9)
        XCTAssertEqual(payload["top_n_sigma"] as? Double, 1.5)
        XCTAssertEqual(payload["p_less"] as? Bool, false)
        XCTAssertEqual(payload["repetition_context_size"] as? Int, 256)
        XCTAssertEqual(payload["presence_context_size"] as? Int, 128)
        XCTAssertEqual(payload["frequency_context_size"] as? Int, 32)
        settings.chatGeneration.sampling = ChatSampling(settings: settings, card: card)
        XCTAssertNil(request(settings, for: qwen4, card: extra).typicalP)
    }

    func testQwen38DisablesWithBooleanAndNemoChonkRequiresNativeReasoning() {
        let qwen38 = LocalModel.peer(repoID: "org/qwen38", capabilities: [.text],
                                    reasoningEfforts: ["low", "medium", "xhigh"], supportsThinkingToggle: true)
        var settings = NativSettings(languageModelID: qwen38.repoID)
        settings.selectReasoning("off", for: qwen38)
        XCTAssertNil(request(settings, for: qwen38, card: card).reasoningEffort)
        XCTAssertEqual(request(settings, for: qwen38, card: card).enableThinking, false)
        for variant in NemoChonkNano.allCases {
            let nano = LocalModel.peer(repoID: variant.rawValue, capabilities: [.text])
            settings.setModelID(nano.repoID, for: .language)
            let controls = ChatReasoning(model: nano, profile: settings.currentModelProfile)
            XCTAssertEqual(controls.options, ["auto", "low", "high", "max"])
            settings.selectReasoning("off", for: nano)
            XCTAssertEqual(request(settings, for: nano, card: card).enableThinking, true)
            settings.selectReasoning("max", for: nano)
            let payload = request(settings, for: nano, card: card)
            XCTAssertEqual(payload.reasoningEffort, "max")
            XCTAssertNil(payload.thinkingStartToken)
            XCTAssertNil(payload.thinkingEndToken)
        }
    }

    func testManualSettingsStayWithModelAcrossSwitchSaveAndReset() throws {
        var settings = NativSettings(languageModelID: qwen4.repoID)
        settings.selectReasoning("low", for: qwen4)
        settings.chatGeneration.outputLimit = 1024
        var manual = ChatSampling(settings: settings, card: card)
        manual.temperature = 0.3
        settings.chatGeneration.sampling = manual
        settings.setModelID("org/second", for: .language)
        XCTAssertEqual(settings.chatGeneration, .init())
        settings.selectReasoning("xhigh", for: qwen4)
        XCTAssertNil(settings.chatGeneration.reasoningEffort)
        let bytes = try PropertyListEncoder().encode(settings)
        var restored = try PropertyListDecoder().decode(NativSettings.self, from: bytes)
        restored.setModelID(qwen4.repoID, for: .language)
        let manualRequest = request(restored, for: qwen4, card: card)
        XCTAssertEqual(manualRequest.reasoningEffort, "low")
        XCTAssertEqual(manualRequest.temperature, 0.3)
        XCTAssertFalse(manualRequest.automaticMaxOutput)
        XCTAssertEqual(manualRequest.maxTokens, 1024)
        restored.resetModelConfiguration()
        let reset = request(restored, for: qwen4, card: card)
        XCTAssertTrue(reset.automaticMaxOutput)
        XCTAssertEqual(reset.maxTokens, 1_048_576)
        XCTAssertEqual(reset.temperature, 1)
        XCTAssertEqual(reset.reasoningEffort, "high")
    }

    func testLegacyProfilesAndMissingMetadataUseAutomaticModeWithoutInventingEfforts() throws {
        let legacy = Data(#"{"languageModelID":"org/basic","maxTokens":2048,"modelConfigs":{"org/basic":{"thinkingEnabled":false}}}"#.utf8)
        var settings = try JSONDecoder().decode(NativSettings.self, from: legacy)
        let model = LocalModel.peer(repoID: "org/basic", capabilities: [.text], contextSize: 65_536)
        XCTAssertEqual(settings.chatGeneration, .init())
        XCTAssertFalse(ChatReasoning(model: model, profile: settings.currentModelProfile).supported)
        let payload = request(settings, for: model, card: card)
        XCTAssertNil(payload.reasoningEffort)
        XCTAssertEqual(payload.enableThinking, false)
        XCTAssertTrue(payload.automaticMaxOutput)
        XCTAssertEqual(payload.maxTokens, 65_536)
        settings.maxKVSize = 8192
        XCTAssertEqual(request(settings, for: model, card: card).maxTokens, 8192)
        XCTAssertEqual(request(settings, for: model, card: .init(maxOutputTokens: 4096)).maxTokens, 4096)
    }

    @MainActor
    func testPeerModeAndLocalModeUseTheSameControls() async throws {
        var peer = qwen4
        peer.peerDefaults = card
        peer.peerDefaultsWithoutThinking = .init(temperature: 0.7, topP: 0.8, presencePenalty: 1.5)
        LocalModelLibrary.setPeerModels([peer])
        defer { LocalModelLibrary.setPeerModels([]) }
        var settings = NativSettings(modelSearchPath: "/nonexistent-fixture", languageModelID: peer.repoID)
        let on = await ChatGeneration.load(settings: settings)
        XCTAssertEqual(on.sampling.temperature, 1)
        XCTAssertEqual(on.reasoning.effort(card: on.card), "high")
        settings.selectReasoning("off", for: peer)
        let off = await ChatGeneration.load(settings: settings)
        XCTAssertEqual(off.sampling.temperature, 0.7)
        XCTAssertEqual(off.sampling.presencePenalty, 1.5)
        XCTAssertEqual(off.reasoning.effort(card: off.card), "off")
    }
}
