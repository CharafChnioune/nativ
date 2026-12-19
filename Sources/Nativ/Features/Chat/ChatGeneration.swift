import Foundation
import NativServerKit

/// An absent override follows the currently installed model. Card contents are never saved as preferences.
struct ChatGenerationPreferences: Codable, Equatable, Sendable {
    var reasoningEffort: String?
    var outputLimit: Int?
    var sampling: ChatSampling?
}

struct ChatSampling: Codable, Equatable, Sendable {
    var temperature: Double
    var topK: Int
    var topP: Double
    var minP: Double
    var repetitionPenaltyEnabled: Bool
    var repetitionPenalty: Double
    var presencePenalty: Double
    var frequencyPenalty: Double

    init(settings: NativSettings, card: ModelCardDefaults) {
        temperature = card.temperature ?? settings.temperature
        topK = card.topK ?? settings.topK
        topP = card.topP ?? settings.topP
        minP = card.minP ?? settings.minP
        repetitionPenaltyEnabled = card.repetitionPenalty != nil || settings.repetitionPenaltyEnabled
        repetitionPenalty = card.repetitionPenalty ?? settings.repetitionPenalty
        presencePenalty = card.presencePenalty ?? 0
        frequencyPenalty = card.frequencyPenalty ?? 0
    }

    var normalized: Self {
        var value = self
        value.temperature = min(2, max(0, temperature))
        value.topK = min(10_000, max(0, topK))
        value.topP = min(1, max(0, topP))
        value.minP = min(1, max(0, minP))
        value.repetitionPenalty = min(4, max(0.001, repetitionPenalty))
        value.presencePenalty = min(2, max(-2, presencePenalty))
        value.frequencyPenalty = min(2, max(-2, frequencyPenalty))
        return value
    }
}

struct ChatReasoning: Equatable {
    let levels: [String]
    let canDisable: Bool
    let supported: Bool
    let selected: String
    let enabled: Bool
    private let disabledEffort: String?

    init(model: LocalModel?, profile: ModelConfigProfile) {
        let declared = model?.reasoningEfforts ?? []
        let disabled = ["off", "none", "disabled"]
        disabledEffort = declared.first(where: disabled.contains)
        let choices = declared.filter { !disabled.contains($0) }
        levels = choices
        canDisable = model?.supportsThinkingToggle ?? true
        supported = model?.capabilities.contains(.reasoning) ?? profile.thinkingEnabled
        if let requested = profile.generation.reasoningEffort,
           choices.contains(requested) || (requested == "off" && canDisable) {
            selected = requested
        } else {
            selected = "auto"
        }
        enabled = supported && (!canDisable || (choices.isEmpty
            ? profile.thinkingEnabled : selected != "off"))
    }

    var options: [String] {
        ["auto"] + (canDisable ? ["off"] : []) + levels
    }

    func effort(card: ModelCardDefaults) -> String? {
        guard supported else { return nil }
        guard enabled else { return disabledEffort }
        if selected != "auto" { return selected }
        guard let value = card.reasoningEffort, levels.contains(value) else { return nil }
        return value
    }

    static func title(_ value: String) -> String {
        switch value {
        case "auto": String(localized: "Automatic")
        case "off": String(localized: "Off")
        case "minimal": String(localized: "Minimal")
        case "low": String(localized: "Low")
        case "medium": String(localized: "Medium")
        case "high": String(localized: "High")
        case "xhigh": String(localized: "Extra high")
        case "max": String(localized: "Max")
        default: value.capitalized
        }
    }
}

extension NativSettings {
    mutating func selectReasoning(_ value: String, for model: LocalModel) {
        let controls = ChatReasoning(model: model, profile: currentModelProfile)
        guard model.represents(languageModelID), controls.options.contains(value) else { return }
        thinkingEnabled = value != "off"
        chatGeneration.reasoningEffort = value == "auto" ? nil : value
    }
}

/// A turn keeps its own resolved model defaults across tool calls and pending model switches.
struct ChatGeneration {
    let model: LocalModel?
    let card: ModelCardDefaults
    let reasoning: ChatReasoning
    let sampling: ChatSampling
    let contextLimit: Int?
    let outputLimit: Int
    let automaticOutput: Bool

    init(settings: NativSettings, model: LocalModel?, card: ModelCardDefaults) {
        self.model = model
        self.card = card
        reasoning = ChatReasoning(model: model, profile: settings.currentModelProfile)
        let preferences = settings.chatGeneration
        sampling = (preferences.sampling ?? ChatSampling(settings: settings, card: card)).normalized
        contextLimit = [model?.contextSize, settings.maxKVSize].compactMap { $0 }.filter { $0 > 0 }.min()
        automaticOutput = preferences.outputLimit == nil
        let ceiling = [contextLimit, card.maxOutputTokens, preferences.outputLimit]
            .compactMap { $0 }.filter { $0 > 0 }.min()
        outputLimit = min(16_777_216, ceiling ?? 262_144)
    }

    @MainActor static func load(settings: NativSettings) async -> Self {
        let models = try? await LocalModelLibrary.availableModels(searchPaths: settings.localModelSearchPaths)
        let model = models?.first { $0.represents(settings.languageModelID) }
        let thinking = ChatReasoning(model: model, profile: settings.currentModelProfile).enabled
        let card: ModelCardDefaults
        if let peer = thinking ? model?.peerDefaults : model?.peerDefaultsWithoutThinking {
            card = peer.validated
        } else if let model, model.isEligibleForLanguageModelPicker {
            card = await ModelCardDefaults.load(modelID: model.repoID, snapshot: model.snapshotURL, thinking: thinking)
        } else {
            card = ModelCardDefaults()
        }
        return Self(settings: settings, model: model, card: card)
    }

    func request(
        settings: NativSettings, modelID: String, messages: [MLXChatMessage],
        tools: [MLXChatToolDefinition]?, stream: Bool
    ) -> MLXChatCompletionRequest {
        let thinking = reasoning.enabled
        let hasBudget = thinking && settings.thinkingBudgetEnabled && !settings.speculativeDecodingActive
        // Let the server choose the model's own delimiters, e.g. Tekken's [THINK].
        var request = MLXChatCompletionRequest(
            model: modelID, messages: messages,
            maxTokens: outputLimit,
            temperature: sampling.temperature, topK: sampling.topK, topP: sampling.topP, minP: sampling.minP,
            repetitionPenalty: sampling.repetitionPenaltyEnabled ? sampling.repetitionPenalty : nil,
            presencePenalty: sampling.presencePenalty, frequencyPenalty: sampling.frequencyPenalty,
            reasoningEffort: reasoning.effort(card: card),
            automaticMaxOutput: automaticOutput, automaticContextLimit: contextLimit,
            enableThinking: thinking,
            thinkingBudget: hasBudget ? min(outputLimit, settings.thinkingBudget) : nil,
            thinkingStartToken: thinking && settings.thinkingStartToken != "<think>" ? settings.thinkingStartToken : nil,
            thinkingEndToken: thinking && settings.thinkingEndToken != "</think>" ? settings.thinkingEndToken : nil,
            responseFormat: tools == nil ? settings.chatResponseFormat : nil,
            tools: tools, toolChoice: tools == nil ? nil : "auto", stream: stream
        )
        if settings.chatGeneration.sampling == nil {
            request.typicalP = card.typicalP
            request.topNSigma = card.topNSigma
            request.pLess = card.pLess
            request.repetitionContextSize = card.repetitionContextSize
            request.presenceContextSize = card.presenceContextSize
            request.frequencyContextSize = card.frequencyContextSize
        }
        return request
    }
}
