import Foundation
import NativServerKit
import NaturalLanguage

/// Resolves read-aloud for an explicit speech request.
@MainActor
struct ChatSpeechPreparation {
    /// Multilingual Chatterbox with its built-in voice; it loads its speech tokenizer from a second repository.
    static let defaultModelID = "mlx-community/chatterbox-fp16"
    static let defaultModelTokenizerID = "mlx-community/S3TokenizerV2"

    struct Model: Equatable {
        let id: String
        let isInstalled: Bool
    }

    var resolveModel: (NativSettings) async throws -> Model
    var downloadModel: (Model, NativSettings) async throws -> Void
    var prepareServer: (NativSettings) async throws -> Void
    var appliedSettings: (() -> NativSettings)? = nil

    /// The chosen voice when it is installed, otherwise the default, which the app downloads on first use.
    static func selectModel(preferredModelID: String?, installedModels: [LocalModel]) -> Model {
        let id: String
        if let preferredModelID, !preferredModelID.isEmpty,
           installedModels.first(where: { $0.repoID == preferredModelID })?.capabilities.contains(.textToSpeech) != false {
            id = preferredModelID
        } else {
            id = defaultModelID
        }
        let installed = installedModels.contains { $0.repoID == id && $0.capabilities.contains(.textToSpeech) }
        return Model(id: id, isInstalled: installed)
    }

    /// Amsi's own voice for an answer it speaks in a conversation: the small Phonon model of the answer's language.
    static let conversationVoices: [NLLanguage: String] = [.dutch: "gradium/phonon-40m-nl", .english: "gradium/phonon-40m-en"]

    /// The voice for a spoken answer: Phonon when the answer is in one of its languages and that model is
    /// installed (its licence is accepted per account, so the app never downloads it), else the read-aloud voice.
    static func conversationModel(for text: String, readAloud: Model, installedModels: [LocalModel],
                                  utterance: String? = nil) -> Model {
        // A short answer such as “Ja.”, “15” or “Oké!” alone is ambiguous.
        let reference = text.filter(\.isLetter).count < 18 ? utterance ?? text : text
        let inferred = NLLanguageRecognizer.dominantLanguage(for: reference)
        let language = reference.filter(\.isLetter).count < 6 && utterance != nil
            ? NLLanguage(rawValue: Locale.current.language.languageCode?.identifier ?? "nl") : inferred
        guard let language, let voice = conversationVoices[language],
              installedModels.contains(where: { $0.repoID == voice && $0.capabilities.contains(.textToSpeech) })
        else { return readAloud }
        return Model(id: voice, isInstalled: true)
    }

    /// This preparation, with Amsi's own voice for the text.
    func speaking(_ text: String, utterance: String? = nil) -> Self {
        var copy = self
        copy.resolveModel = { settings in
            let installed = (try? await LocalModelLibrary.availableModels(searchPaths: settings.localModelSearchPaths)) ?? []
            let fallback = Self.Model(id: "", isInstalled: false)
            let voice = Self.conversationModel(for: text, readAloud: fallback, installedModels: installed, utterance: utterance)
            if voice != fallback { return voice }
            return try await resolveModel(settings)
        }
        return copy
    }

    static func resolveModel(for settings: NativSettings) async throws -> Model {
        let installed: [LocalModel]
        do {
            installed = try await LocalModelLibrary.availableModels(searchPaths: settings.localModelSearchPaths)
        } catch LocalModelDiscoveryError.pathNotFound(_) {
            // A new cache is created by the downloader when no voice is installed.
            installed = []
        }
        try Task.checkCancellation()
        return selectModel(preferredModelID: settings.textToSpeechModelID, installedModels: installed)
    }

    static func automatic(using appModel: NativModel) -> Self {
        Self(
            resolveModel: resolveModel(for:),
            downloadModel: { model, settings in
                guard model.id == defaultModelID, !LocalModelLibrary.hasPeerOffering(model.id) else { return }
                for repoID in [model.id, defaultModelTokenizerID] {
                    try await HuggingFaceDownloadManager.shared.downloadIfNeeded(
                        repoID: repoID,
                        sizeBytes: nil,
                        cachePath: settings.modelSearchPath,
                        volumeIdentifier: settings.externalModelCache?.volumeIdentifier,
                        token: appModel.effectiveHuggingFaceToken
                    )
                }
            },
            prepareServer: { _ in
                try Task.checkCancellation()
                if !appModel.isRunning { appModel.startServer() }
                guard appModel.isRunning else { throw PreparationError.serverUnavailable }

                let settings = appModel.clientSettings
                let client = NativMetricsClient(baseURL: settings.serverBaseURL, timeout: 2)
                let deadline = ContinuousClock.now.advanced(by: .seconds(180))
                while ContinuousClock.now < deadline {
                    try Task.checkCancellation()
                    guard appModel.activeServerBaseURL == settings.serverBaseURL else { throw PreparationError.serverUnavailable }
                    do {
                        _ = try await client.fetchMetrics(apiKey: settings.serverAPIKey)
                        return
                    } catch let error as URLError where [.cannotConnectToHost, .networkConnectionLost, .timedOut].contains(error.code) {
                        try await Task.sleep(for: .milliseconds(250))
                    }
                }
                throw PreparationError.serverUnavailable
            },
            appliedSettings: { appModel.clientSettings }
        )
    }

    private enum PreparationError: LocalizedError {
        case serverUnavailable

        var errorDescription: String? {
            String(localized: "The speech service could not start. Try reading aloud again.")
        }
    }
}
