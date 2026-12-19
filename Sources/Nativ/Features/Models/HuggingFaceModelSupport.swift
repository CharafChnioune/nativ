import Foundation
import NativServerKit

enum HuggingFaceModelSupport: Equatable, Sendable {
    case supported
    case unsupported
    case unknown
}

/// The pinned mlx-vlm loader reads Mistral's original Tekken layout and its
/// mlx-vlm conversion. Other conversions sharing the model_type use different packing.
enum NemoChonkNano: String, CaseIterable, Sendable {
    case mistral = "mistralai/NemoChonk-Nano-95B-A7B-Preview"
    case openUncensored = "OpenUncensored/NemoChonk-Nano-95B-A7B-Uncensored"
    case duckets = "Duckets/NemoChonk-Nano-95B-A7B-MLX-MXFP4"

    static let capabilities: Set<LocalModelCapability> = [.text, .vision, .tools, .reasoning]
    // The pinned mlx-vlm Mistral5 processor supplies this template, not the Tekken snapshot.
    static let reasoningEfforts = ["low", "high", "max"]
    static let expertBits = 4

    // The four indexed shards already include the edit. Keep the standalone copy out of the loader.
    var excludedFiles: [String] { self == .openUncensored ? ["abliteration_edit.safetensors"] : [] }
    var quantizationLabel: String { self == .duckets ? "MXFP4 + BF16" : "MXFP4 + FP8" }
    private var prefix: String { self == .duckets ? "model" : "consolidated" }
    var indexName: String { "\(prefix).safetensors.index.json" }
    var shardNames: Set<String> {
        let count = self == .duckets ? 14 : 4
        return Set((1...count).map { String(format: "\(prefix)-%05d-of-%05d.safetensors", $0, count) })
    }

    func acceptsHubFiles(_ names: Set<String>, modelType: String?) -> Bool {
        accepts(names.subtracting(excludedFiles), modelType: modelType)
    }

    func accepts(_ names: Set<String>, modelType: String?) -> Bool {
        guard names.isSuperset(of: ["params.json", "tekken.json", indexName]),
              names.filter({ $0.hasSuffix(".safetensors") }) == shardNames,
              !names.contains(where: { ["gguf", "bin", "pt", "pth", "py"].contains(($0 as NSString).pathExtension.lowercased()) })
        else { return false }
        switch self {
        case .mistral, .openUncensored: return !names.contains("config.json") && modelType == nil
        case .duckets: return names.isSuperset(of: ["config.json", "tokenizer_config.json"]) && modelType == "mistral5"
        }
    }

    static func isFamily(_ id: String, modelType: String? = nil) -> Bool {
        id.localizedCaseInsensitiveContains("nemochonk")
            || ["mistral5", "mistral_large5", "nemochonk", "nemochonk_flash_experimental"].contains(modelType?.lowercased() ?? "")
    }

    func matchesSearch(_ query: String) -> Bool {
        if query.isEmpty { return true }
        var term = query.lowercased().filter { $0.isLetter || $0.isNumber }
        guard !term.isEmpty else { return false }
        let name = rawValue.lowercased().filter { $0.isLetter || $0.isNumber }
        if name.contains(term) { return true }
        if self == .openUncensored {
            for alias in ["uncensored", "abliterated", "ongecensureerde", "ongecensureerd"] where term.contains(alias) {
                term = term.replacingOccurrences(of: alias, with: "")
                if term.isEmpty || name.contains(term) { return true }
            }
        }
        return ["mistral", "mistral5", "mistralnano", "mistral5nano", "mlx", "mxfp4"].contains(term)
    }
}

struct HuggingFaceModelSupportConfiguration: Decodable, Equatable, Sendable {
    let modelType: String?
    let speculatorsModelType: String?
    let architectures: [String]
    let hasMalformedMetadata: Bool
    let hasVisionConfig: Bool
    let hasAudioConfig: Bool
    let hasDFlashConfig: Bool
    let usesCustomCode: Bool
    let quantizationBits: Double?
    let quantizationMethod: String?
    /// The chat template can emit tool calls, the same marker `LocalModelDiscovery` looks for once a model is
    /// installed. The Hub's model summary carries the template as `chat_template_jinja` or in `tokenizer_config`.
    let templateSupportsTools: Bool

    enum CodingKeys: String, CodingKey {
        case modelType = "model_type"
        case speculatorsModelType = "speculators_model_type"
        case architectures
        case visionConfig = "vision_config"
        case audioConfig = "audio_config"
        case dFlashConfig = "dflash_config"
        case modelFile = "model_file"
        case autoMap = "auto_map"
        case chatTemplate = "chat_template_jinja"
        case tokenizerConfig = "tokenizer_config"
        case quantizationConfig = "quantization_config"
        case quantization
    }
    private enum TokenizerKeys: String, CodingKey { case chatTemplate = "chat_template" }
    private struct Quantization: Decodable {
        var bits: Double?
        var quant_method: String?
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        modelType = try? container.decode(String.self, forKey: .modelType)
        speculatorsModelType = try? container.decode(
            String.self,
            forKey: .speculatorsModelType
        )
        let decodedArchitectures = try? container.decode(
            [String].self,
            forKey: .architectures
        )
        architectures = decodedArchitectures ?? []
        // Missing or null fields are optional; invalid types are not evidence
        // that the runtime does (or does not) support this model.
        hasMalformedMetadata = try (
            (container.hasNonNullValue(forKey: .modelType) && modelType == nil)
                || (container.hasNonNullValue(forKey: .speculatorsModelType)
                    && speculatorsModelType == nil)
                || (container.hasNonNullValue(forKey: .architectures)
                    && decodedArchitectures == nil)
        )
        hasVisionConfig = try container.hasNonNullValue(forKey: .visionConfig)
        hasAudioConfig = try container.hasNonNullValue(forKey: .audioConfig)
        hasDFlashConfig = try container.hasNonNullValue(forKey: .dFlashConfig)
        let modelFile = try? container.decode(String.self, forKey: .modelFile)
        let hasAutoMap = try container.hasNonNullValue(forKey: .autoMap)
        usesCustomCode = modelFile?.isEmpty == false || hasAutoMap
        let quantizationConfig = try? container.decode(Quantization.self, forKey: .quantizationConfig)
        let quantization = try? container.decode(Quantization.self, forKey: .quantization)
        quantizationBits = quantizationConfig?.bits ?? quantization?.bits
        quantizationMethod = quantizationConfig?.quant_method ?? quantization?.quant_method
        let template = (try? container.decode(String.self, forKey: .chatTemplate)) ?? ""
        let tokenizerTemplate = (try? container.nestedContainer(keyedBy: TokenizerKeys.self, forKey: .tokenizerConfig))
            .flatMap { try? $0.decode(String.self, forKey: .chatTemplate) } ?? ""
        templateSupportsTools = (template + tokenizerTemplate).lowercased().contains("tool_call")
    }
}

struct HuggingFaceModelSupportClassifier: Sendable {
    private let registry: NativModelTypeRegistry

    init(registry: NativModelTypeRegistry) {
        self.registry = registry
    }

    func classify(
        configuration: HuggingFaceModelSupportConfiguration?,
        pipelineTag: String?,
        tags: [String]
    ) -> HuggingFaceModelSupport {
        guard let configuration, !configuration.hasMalformedMetadata else {
            return .unknown
        }

        let architectures = Set(configuration.architectures.map { $0.lowercased() })
        if architectures.contains("boundaryextractor")
            || architectures.contains("dflash2draftmodel")
        {
            return .supported
        }

        let normalizedTags = Set(tags.map { $0.lowercased() })
        if configuration.usesCustomCode
            || normalizedTags.contains("custom_code")
            || normalizedTags.contains("trust_remote_code")
        {
            return .unknown
        }

        if configuration.hasDFlashConfig {
            return .unknown
        }

        // Match the runtime's primary type, using the speculator type only
        // when model_type is absent or empty.
        let modelType: String?
        if let primaryType = configuration.modelType, !primaryType.isEmpty {
            modelType = primaryType
        } else {
            modelType = configuration.speculatorsModelType
        }
        if let modelType, !registry.capabilities(for: modelType).isEmpty {
            return .supported
        }

        let normalizedPipelineTag = pipelineTag?.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard normalizedPipelineTag?.isEmpty == false,
              configuration.modelType?.trimmingCharacters(
                  in: .whitespacesAndNewlines
              ).isEmpty == false,
              !configuration.hasVisionConfig,
              !configuration.hasAudioConfig
        else {
            return .unknown
        }
        return .unsupported
    }
}

private extension KeyedDecodingContainer {
    func hasNonNullValue(forKey key: Key) throws -> Bool {
        guard contains(key) else {
            return false
        }
        return try !decodeNil(forKey: key)
    }
}
