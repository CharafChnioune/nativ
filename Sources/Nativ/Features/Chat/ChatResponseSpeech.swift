import AVFoundation
import Foundation
import NativServerKit
import NaturalLanguage
import Observation

@MainActor
protocol ChatSpeechPlayback: AnyObject {
    var onFinish: ((String?) -> Void)? { get set }
    func play() -> Bool
    func stop()
}

/// What reading a response aloud needs: the chat's player, the settings and how a voice is made ready.
struct ChatResponseSpeechContext {
    let speech: ChatResponseSpeech
    let settings: NativSettings
    let preparation: ChatSpeechPreparation
}

/// Owns response playback and a short-lived, bounded audio cache for the visible transcript.
@MainActor
@Observable
final class ChatResponseSpeech {
    /// The language to read in, for models that need one. Chatterbox wants one of its own ISO codes; without
    /// it the server falls back to "a", Kokoro's code for American English, and Chatterbox refuses.
    /// Other models keep their own default.
    nonisolated static func language(of text: String, model: String) -> String? {
        guard model.lowercased().contains("chatterbox") else { return nil }
        // Chatterbox's languages; NaturalLanguage cannot recognise the 23rd, Swahili.
        let codes: [NLLanguage: String] = [
            .arabic: "ar", .danish: "da", .german: "de", .greek: "el", .english: "en", .spanish: "es",
            .finnish: "fi", .french: "fr", .hebrew: "he", .hindi: "hi", .italian: "it", .japanese: "ja",
            .korean: "ko", .malay: "ms", .dutch: "nl", .norwegian: "no", .polish: "pl", .portuguese: "pt",
            .russian: "ru", .swedish: "sv", .turkish: "tr", .simplifiedChinese: "zh", .traditionalChinese: "zh",
        ]
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = Array(codes.keys)
        recognizer.processString(text)
        if let language = recognizer.dominantLanguage, let code = codes[language] { return code }
        let system = Locale.current.language.languageCode?.identifier ?? "en"
        return codes.values.contains(system) ? system : "en"
    }

    /// Whole sentences per request: a short first piece so sound starts soon, and each next piece at most twice
    /// the last, because Chatterbox computes speech in about half its playing time. Chinese and Japanese say more
    /// per character.
    nonisolated static func chunks(of text: String, language: String?) -> [String] {
        let scale = ["zh", "ja"].contains(language ?? "") ? 3 : 1
        var chunks: [String] = []
        var rest = text
        for limit in [80, 160] {
            let pieces = KnowledgeChunker.split(rest, maximum: limit / scale)
            guard let first = pieces.first else { break }
            chunks.append(first)
            rest = pieces.dropFirst().joined(separator: " ")
        }
        return (chunks + KnowledgeChunker.split(rest, maximum: 300 / scale))
            .filter { $0.contains { $0.isLetter || $0.isNumber } }
    }

    enum Phase: Equatable {
        case idle, preparing, downloading, startingServer, generating, playing
    }

    private(set) var messageID: UUID?
    private(set) var phase: Phase = .idle
    private(set) var preparingModelID: String?
    private(set) var downloadProgress: Double?
    var errorMessage: String?

    @ObservationIgnored private var audioLease: AudioSessionLease?
    @ObservationIgnored private let audioOwner = AudioSessionOwner(name: String(localized: "Chat read aloud"))
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var playback: (any ChatSpeechPlayback)?
    @ObservationIgnored private var requestID: UUID?
    /// Synthesized pieces waiting for their turn, and the pieces of the response not yet played to the end.
    @ObservationIgnored private var queued: [(key: CacheKey, data: Data)] = []
    @ObservationIgnored private var unplayed = 0
    @ObservationIgnored private var receivingSentences = false
    @ObservationIgnored private weak var conversationAudio: LiveConversationAudio?
    @ObservationIgnored private let synthesize: @MainActor (String, String?, NativSettings) async throws -> Data
    @ObservationIgnored private let makePlayback: @MainActor (Data) throws -> any ChatSpeechPlayback
    @ObservationIgnored private var audioCache: [CacheKey: CachedAudio] = [:]
    @ObservationIgnored private var cacheExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var cacheAccess: UInt64 = 0
    @ObservationIgnored private let cacheLifetime: Duration
    @ObservationIgnored private let cacheByteLimit: Int
    @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant

    private struct CacheKey: Hashable {
        let messageID: UUID
        let text: String
        let modelID: String
        let serverURL: URL
        let apiKey: String?
    }

    private struct CachedAudio {
        let data: Data
        let expiresAt: ContinuousClock.Instant
        var lastAccess: UInt64
    }

    init(
        synthesize: @escaping @MainActor (String, String?, NativSettings) async throws -> Data = { text, language, settings in
            guard let modelID = settings.textToSpeechModelID else {
                throw ChatResponseSpeechError.modelNotSelected
            }
            return try await NativAudioClient(
                baseURL: settings.serverBaseURL,
                apiKey: settings.serverAPIKey
            ).synthesize(text: text, model: modelID, language: language)
        },
        makePlayback: @escaping @MainActor (Data) throws -> any ChatSpeechPlayback = {
            try ChatResponseAudioPlayback(data: $0)
        },
        cacheLifetime: Duration = .seconds(300),
        cacheByteLimit: Int = 64 * 1024 * 1024,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { .now }
    ) {
        self.synthesize = synthesize
        self.makePlayback = makePlayback
        self.cacheLifetime = cacheLifetime
        self.cacheByteLimit = cacheByteLimit
        self.now = now
    }

    isolated deinit {
        cacheExpiryTask?.cancel()
        task?.cancel()
        playback?.onFinish = nil
        playback?.stop()
        if let audioLease { AudioSessionCoordinator.shared.release(audioLease) }
    }

    func toggle(
        messageID: UUID, text: String, settings: NativSettings,
        preparation: ChatSpeechPreparation? = nil,
        remainingSentences: AsyncStream<String>? = nil, conversationAudio: LiveConversationAudio? = nil
    ) {
        if self.messageID == messageID {
            stop()
            return
        }

        stop()
        errorMessage = nil
        let settings = settings.normalized()
        guard settings.textToSpeechModelID != nil || preparation != nil else {
            errorMessage = ChatResponseSpeechError.modelNotSelected.localizedDescription
            return
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        let requestID = UUID()
        self.requestID = requestID
        self.conversationAudio = conversationAudio
        self.receivingSentences = remainingSentences != nil
        self.messageID = messageID
        phase = preparation == nil ? .generating : .preparing
        task = Task { [weak self, synthesize, weak conversationAudio] in
            var cacheKey: CacheKey?
            do {
                var settings = settings
                var selectedModel: ChatSpeechPreparation.Model?
                if let preparation {
                    let selected = try await preparation.resolveModel(settings)
                    try Task.checkCancellation()
                    guard self?.requestID == requestID else { return }
                    selectedModel = selected
                    settings.textToSpeechModelID = selected.id
                    self?.preparingModelID = selected.id
                }
                guard let modelID = settings.textToSpeechModelID else {
                    throw ChatResponseSpeechError.modelNotSelected
                }
                // Speech models say Markdown symbols aloud; code is read only when there is nothing else.
                let prose = ChatWorkDocument.translationText(text)
                let spoken = prose.contains(where: \.isLetter) ? prose : ChatWorkDocument.plainText(text)
                let language = Self.language(of: spoken, model: modelID)
                let chunks = Self.chunks(of: spoken, language: language)
                func cacheKeys(_ settings: NativSettings) -> [CacheKey] {
                    chunks.map { CacheKey(messageID: messageID, text: $0, modelID: modelID,
                                          serverURL: settings.serverBaseURL, apiKey: settings.serverAPIKey) }
                }
                var keys = cacheKeys(settings)
                guard !keys.isEmpty else {
                    self?.stop()
                    return
                }
                if let preparation, let selectedModel, remainingSentences != nil || keys.contains(where: { self?.cachedAudio(for: $0) == nil }) {
                    if !selectedModel.isInstalled {
                        self?.phase = .downloading
                        try await preparation.downloadModel(selectedModel, settings)
                        try Task.checkCancellation()
                        guard self?.requestID == requestID else { return }
                    }
                    self?.phase = .startingServer
                    try await preparation.prepareServer(settings)
                    if let applied = preparation.appliedSettings?() {
                        settings.serverHost = applied.serverHost
                        settings.serverPort = applied.serverPort
                        settings.serverAPIKey = applied.serverAPIKey
                        keys = cacheKeys(settings)
                    }
                    try Task.checkCancellation()
                    guard self?.requestID == requestID else { return }
                }
                self?.phase = .generating
                @MainActor func enqueue(_ keys: [CacheKey]) async throws {
                    guard self?.requestID == requestID else { throw CancellationError() }
                    self?.unplayed += keys.count
                    for key in keys {
                        // Keep at most two synthesized sentences ahead of a live caller.
                        while remainingSentences != nil, let count = self?.queued.count, count >= 2 {
                            try await Task.sleep(for: .milliseconds(50))
                        }
                        try Task.checkCancellation()
                        guard self?.requestID == requestID else { throw CancellationError() }
                        cacheKey = key
                        var data = self?.cachedAudio(for: key)
                        if data == nil {
                            let synthesized = try await synthesize(key.text, language, settings)
                            try Task.checkCancellation()
                            guard self?.requestID == requestID else { return }
                            self?.cacheAudio(synthesized, for: key)
                            data = synthesized
                        }
                        guard let self, self.requestID == requestID, let data else { return }
                        if self.audioLease == nil && conversationAudio == nil {
                            let lease = try await AudioSessionCoordinator.shared.acquire(owner: self.audioOwner, resources: [.playback])
                            guard self.requestID == requestID, !Task.isCancelled else {
                                AudioSessionCoordinator.shared.release(lease)
                                return
                            }
                            self.audioLease = lease
                        }
                        self.queued.append((key, data))
                        self.playNext(requestID)
                    }
                }
                try await enqueue(keys)
                if let remainingSentences {
                    for await sentence in remainingSentences {
                        try Task.checkCancellation()
                        let next = Self.chunks(of: sentence, language: language).map {
                            CacheKey(messageID: messageID, text: $0, modelID: modelID,
                                     serverURL: settings.serverBaseURL, apiKey: settings.serverAPIKey)
                        }
                        try await enqueue(next)
                    }
                    guard let self, self.requestID == requestID else { return }
                    self.receivingSentences = false
                    self.playNext(requestID)
                }
            } catch {
                guard let self, self.requestID == requestID else { return }
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    self.stop()
                } else {
                    self.fail(error.localizedDescription, evicting: cacheKey)
                }
            }
        }
    }

    /// Plays the next synthesized piece when none is playing; the response ends after its last piece.
    private func playNext(_ requestID: UUID) {
        guard self.requestID == requestID, playback == nil else { return }
        guard !queued.isEmpty else {
            if unplayed == 0 && !receivingSentences { stop() } else { phase = .generating }
            return
        }
        let (key, data) = queued.removeFirst()
        do {
            let playback = try conversationAudio?.playback(for: data) ?? makePlayback(data)
            playback.onFinish = { [weak self] error in
                guard let self, self.requestID == requestID else { return }
                if let error { return self.fail(error, evicting: key) }
                self.playback = nil
                self.unplayed -= 1
                self.playNext(requestID)
            }
            self.playback = playback
            guard playback.play() else { throw ChatResponseSpeechError.playbackUnavailable }
            phase = .playing
        } catch {
            fail(error.localizedDescription, evicting: key)
        }
    }

    private func fail(_ message: String, evicting key: CacheKey?) {
        if let key { audioCache.removeValue(forKey: key) }
        stop()
        errorMessage = message
    }

    func stop() {
        requestID = nil
        task?.cancel()
        task = nil
        playback?.onFinish = nil
        playback?.stop()
        playback = nil
        queued.removeAll()
        unplayed = 0
        receivingSentences = false
        conversationAudio = nil
        if let audioLease { AudioSessionCoordinator.shared.release(audioLease) }
        audioLease = nil
        messageID = nil
        preparingModelID = nil
        downloadProgress = nil
        phase = .idle
    }

    func updateDownloadProgress(_ progress: Double) {
        guard phase == .downloading else { return }
        downloadProgress = progress
    }

    var statusText: String? {
        switch phase {
        case .preparing, .startingServer: String(localized: "Preparing voice…")
        case .downloading:
            if let downloadProgress, downloadProgress > 0 {
                String(localized: "Downloading voice… \(Int(downloadProgress * 100))%")
            } else {
                String(localized: "Downloading voice…")
            }
        case .generating: String(localized: "Generating audio…")
        case .idle, .playing: nil
        }
    }

    private func cachedAudio(for key: CacheKey) -> Data? {
        pruneExpiredAudio()
        guard var entry = audioCache[key] else { return nil }
        cacheAccess += 1
        entry.lastAccess = cacheAccess
        audioCache[key] = entry
        return entry.data
    }

    private func cacheAudio(_ data: Data, for key: CacheKey) {
        guard cacheLifetime > .zero, !data.isEmpty, data.count <= cacheByteLimit else { return }
        pruneExpiredAudio()
        cacheAccess += 1
        audioCache[key] = CachedAudio(
            data: data, expiresAt: now().advanced(by: cacheLifetime), lastAccess: cacheAccess
        )
        // Bound both audio bytes and retained message text; evict the least recently played piece.
        while audioCache.count > 256 || audioCache.values.reduce(0, { $0 + $1.data.count }) > cacheByteLimit {
            guard let oldest = audioCache.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key else { break }
            audioCache.removeValue(forKey: oldest)
        }
        scheduleCacheExpiry()
    }

    private func pruneExpiredAudio() {
        let currentTime = now()
        audioCache = audioCache.filter { $0.value.expiresAt > currentTime }
    }

    private func scheduleCacheExpiry() {
        cacheExpiryTask?.cancel()
        cacheExpiryTask = nil
        guard let nextExpiry = audioCache.values.map(\.expiresAt).min() else { return }
        let delay = now().duration(to: nextExpiry)
        // Release cached buffers even when the user never plays another response.
        cacheExpiryTask = Task { [weak self] in
            do { try await Task.sleep(for: max(delay, .zero)) } catch { return }
            guard let self else { return }
            self.pruneExpiredAudio()
            self.scheduleCacheExpiry()
        }
    }
}

private enum ChatResponseSpeechError: LocalizedError {
    case modelNotSelected
    case playbackUnavailable

    var errorDescription: String? {
        switch self {
        case .modelNotSelected:
            String(localized: "Choose a text-to-speech model in Models before reading aloud.")
        case .playbackUnavailable:
            String(localized: "The response audio could not be played.")
        }
    }
}

@MainActor
private final class ChatResponseAudioPlayback: NSObject, ChatSpeechPlayback, AVAudioPlayerDelegate {
    var onFinish: ((String?) -> Void)?
    private let player: AVAudioPlayer

    init(data: Data) throws {
        player = try AVAudioPlayer(data: data)
        super.init()
        player.delegate = self
    }

    func play() -> Bool { player.play() }
    func stop() { player.stop() }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.onFinish?(flag ? nil : ChatResponseSpeechError.playbackUnavailable.localizedDescription)
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        let message = error?.localizedDescription ?? String(localized: "The response audio could not be decoded.")
        Task { @MainActor [weak self] in self?.onFinish?(message) }
    }
}
