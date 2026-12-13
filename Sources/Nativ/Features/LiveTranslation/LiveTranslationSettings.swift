import Combine
import Foundation
import NativTranslationKit

/// Only explicit preferences are durable. Audio and transcript content are not saved.
@MainActor
final class LiveTranslationSettings: ObservableObject {
    struct Value: Codable, Equatable {
        var sourceLanguage = "nl"
        var targetLanguage = "en"
        /// The fast route: the owner's choice after listening. On MLX it does not hold a man's voice in English
        /// (measured 8 December 2026); the fixed-voice route does.
        var provider: TranslationProviderID = .lfm3OmniDirect
        var source: TranslationSource = .microphone
        var output: TranslationOutputMode = .speechAndCaptions
        var quantization = "8bit"
        var inputDeviceID = ""
        var outputDeviceID: UInt32 = 0
        var headphones = false
        var overlay = true
        var shortcut: VoiceShortcut = .init(keyCode: 17, keyDisplay: "T", modifiers: [.control, .option])
        /// The voice of the person speaking the source language, and of the person answering in the target language.
        var sourceVoice: TranslationVoice = .female
        var targetVoice: TranslationVoice = .female
        /// An omni model chosen from Hugging Face; nil is the model this build ships with.
        var model: TranslationModelManifest.Model?
        var peerModelID: String?

        init() {}
        private enum CodingKeys: String, CodingKey {
            case sourceLanguage, targetLanguage, provider, source, output, quantization, inputDeviceID, outputDeviceID,
                 headphones, overlay, shortcut, sourceVoice, targetVoice, model, peerModelID
        }
        /// Older saves can hold routes and fields that no longer exist; they become Omni and the rest is kept.
        init(from decoder: any Decoder) throws {
            self.init()
            let values = try decoder.container(keyedBy: CodingKeys.self)
            sourceLanguage = try values.decodeIfPresent(String.self, forKey: .sourceLanguage) ?? sourceLanguage
            targetLanguage = try values.decodeIfPresent(String.self, forKey: .targetLanguage) ?? targetLanguage
            provider = (try? values.decodeIfPresent(String.self, forKey: .provider)).flatMap(TranslationProviderID.init(rawValue:)) ?? provider
            source = try values.decodeIfPresent(TranslationSource.self, forKey: .source) ?? source
            output = try values.decodeIfPresent(TranslationOutputMode.self, forKey: .output) ?? output
            // A precision saved for the earlier GGUF builds ("Q8_0") does not exist for MLX.
            quantization = (try? values.decodeIfPresent(String.self, forKey: .quantization))
                .flatMap { TranslationOmniCatalog.quantizationOrder.contains($0) ? $0 : nil } ?? quantization
            inputDeviceID = try values.decodeIfPresent(String.self, forKey: .inputDeviceID) ?? inputDeviceID
            outputDeviceID = try values.decodeIfPresent(UInt32.self, forKey: .outputDeviceID) ?? outputDeviceID
            headphones = try values.decodeIfPresent(Bool.self, forKey: .headphones) ?? headphones
            overlay = try values.decodeIfPresent(Bool.self, forKey: .overlay) ?? overlay
            shortcut = try values.decodeIfPresent(VoiceShortcut.self, forKey: .shortcut) ?? shortcut
            sourceVoice = (try? values.decodeIfPresent(TranslationVoice.self, forKey: .sourceVoice)) ?? sourceVoice
            targetVoice = (try? values.decodeIfPresent(TranslationVoice.self, forKey: .targetVoice)) ?? targetVoice
            peerModelID = try values.decodeIfPresent(String.self, forKey: .peerModelID)
            model = try? values.decodeIfPresent(TranslationModelManifest.Model.self, forKey: .model)
        }

        func requiresFreshSession(comparedTo other: Self) -> Bool {
            var sessionPreferences = self
            sessionPreferences.overlay = other.overlay
            sessionPreferences.shortcut = other.shortcut
            return sessionPreferences != other
        }

        /// A model download depends only on the chosen files.
        func changesDownload(comparedTo other: Self) -> Bool { model != other.model || peerModelID != other.peerModelID || quantization != other.quantization }

        /// Only who speaks changed (languages or voices), so a running conversation can go straight on.
        func changesOnlySpeakers(comparedTo other: Self) -> Bool {
            var same = self
            (same.sourceLanguage, same.targetLanguage) = (other.sourceLanguage, other.targetLanguage)
            (same.sourceVoice, same.targetVoice) = (other.sourceVoice, other.targetVoice)
            return same == other && self != other
        }

        /// Swaps who speaks: the languages and their voices change places.
        mutating func swapSpeakers() {
            (sourceLanguage, targetLanguage) = (targetLanguage, sourceLanguage)
            (sourceVoice, targetVoice) = (targetVoice, sourceVoice)
        }
    }
    @Published var value: Value {
        didSet {
            if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: Self.key) }
        }
    }
    private let defaults: UserDefaults
    private static let key = "io.github.charafchnioune.nativ.translation.preferences.v1"
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        value = defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode(Value.self, from: $0) } ?? Value()
    }
    var configuration: TranslationConfiguration {
        .init(languagePair: .init(source: value.sourceLanguage, target: value.targetLanguage),
              source: value.source, outputMode: value.output, provider: value.provider,
              speakerVoices: [value.sourceLanguage: value.sourceVoice, value.targetLanguage: value.targetVoice])
    }
}
