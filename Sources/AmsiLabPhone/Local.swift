import Foundation
import MLX
import MLXAudioCore
import MLXAudioSTT
import MLXAudioTTS
import NativSDK
import NaturalLanguage
import Observation
import os

/// What runs on this device itself, with the Swift packages of Nativ's maker (nativ-sdk-swift and mlx-audio-swift):
/// dictation, a voice for Dutch and one for English, and a small chat model for when no Mac is near. Everything
/// else, and everything heavier, stays with the Mac.
@MainActor
@Observable
final class Local {
    enum Kind: String, CaseIterable, Identifiable, Sendable {
        case hear, dutch, english, chat

        var id: String { rawValue }

        /// The model's name on Hugging Face.
        var repo: String {
            switch self {
            case .hear: "FermionResearch/Phonon-2.5"
            case .dutch: "gradium/phonon-40m-nl"
            case .english: "mlx-community/Kokoro-82M-bf16"
            case .chat: "hletrd/Qwen3.5-2B-Uncensored-MLX-4bit"
            }
        }

        var title: String {
            switch self {
            case .hear: String(localized: "Dictation")
            case .dutch: String(localized: "Dutch voice")
            case .english: String(localized: "English voice")
            case .chat: String(localized: "Chat without the Mac")
            }
        }

        /// Megabytes on disk and, once loaded, in memory: measured on a Mac with the same packages.
        var size: (disk: Int, memory: Int) {
            switch self {
            case .hear: (500, 800)
            case .dutch: (120, 450)
            case .english: (350, 1_100)
            case .chat: (1_700, 2_300)
            }
        }
    }

    enum Problem: LocalizedError {
        case memory, missing

        var errorDescription: String? {
            switch self {
            case .memory: String(localized: "This device has too little free memory for this model now.")
            case .missing: String(localized: "This model is not on this device.")
            }
        }
    }

    /// False in the simulator: MLX needs the device's own graphics chip.
    static var possible: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        true
        #endif
    }

    /// In Application Support: iOS may empty a cache folder, and a model is a long download.
    nonisolated static let folder = URL.applicationSupportDirectory.appendingPathComponent("Models")

    /// The models that have run on this device once.
    private(set) var ready: Set<Kind>
    /// What is being fetched and how far it is, 0 to 1; below 0 when the package does not say.
    private(set) var fetching: [Kind: Double] = [:]
    private(set) var problems: [Kind: String] = [:]
    /// A model that failed in this run: the Mac does its work until the app starts again.
    @ObservationIgnored private var broken: Set<Kind> = []
    @ObservationIgnored private let engine = Engine()

    init() {
        ready = Self.possible ? Set((UserDefaults.standard.stringArray(forKey: "local") ?? []).compactMap(Kind.init)) : []
        guard Self.possible else { return }
        var folder = Self.folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // A model can be fetched again: it stays out of the backup.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        // Both packages keep their downloads where this says.
        setenv("HF_HUB_CACHE", folder.path, 1)
        // What MLX keeps of freed memory for reuse. Without a limit it grows past a gigabyte.
        Memory.cacheLimit = 64 * 1_024 * 1_024
    }

    // MARK: Fetching

    /// Brings a model onto this device and loads it once, which proves that it runs here.
    func fetch(_ kind: Kind, from mac: Mac) async {
        guard Self.possible, fetching[kind] == nil else { return }
        fetching[kind] = -1
        problems[kind] = nil
        defer { fetching[kind] = nil }
        do {
            if kind == .dutch { try await copyVoice(from: mac) }
            try await engine.load(kind) { [weak self] done in
                Task { @MainActor in if self?.fetching[kind] != nil { self?.fetching[kind] = done } }
            }
            // The audio package loads from its own copy; the download beside it is the same bytes again.
            if kind == .hear || kind == .english { try? FileManager.default.removeItem(at: Self.folders(kind)[0]) }
            broken.remove(kind)
            ready.insert(kind)
            UserDefaults.standard.set(ready.map(\.rawValue), forKey: "local")
        } catch {
            problems[kind] = error.localizedDescription
        }
    }

    func remove(_ kind: Kind) async {
        await engine.drop(kind)
        for folder in Self.folders(kind) { try? FileManager.default.removeItem(at: folder) }
        ready.remove(kind)
        UserDefaults.standard.set(ready.map(\.rawValue), forKey: "local")
    }

    /// Where a model's files are: the download first, then what the audio package keeps beside it.
    nonisolated static func folders(_ kind: Kind) -> [URL] {
        var names = ["models--" + kind.repo.replacingOccurrences(of: "/", with: "--"), "mlx-audio/" + kind.repo.replacingOccurrences(of: "/", with: "_")]
        if kind == .hear { names.append("mlx-audio/phonon2") }
        if kind == .dutch { names = ["phonon-40m-nl"] }
        return names.map { folder.appendingPathComponent($0) }
    }

    /// The Dutch voice is behind a licence on Hugging Face, which the owner accepted for their own use. So it comes
    /// from their own Mac, file by file, and from nowhere else.
    private func copyVoice(from mac: Mac) async throws {
        let listed: [String: Any]
        do {
            listed = try await mac.json("GET", "/mac/voice/phonon-40m-nl")
        } catch let error as MacError where error.status == 404 {
            throw MacError(status: 404, message: String(localized: "Install the Dutch voice (gradium/phonon-40m-nl) in Amsi Lab on the Mac first."))
        }
        let files = (listed["files"] as? [[String: Any]] ?? []).compactMap { file in (file["path"] as? String).map { (path: $0, bytes: file["bytes"] as? Int ?? 0) } }
        guard !files.isEmpty else { throw Problem.missing }
        let total = max(files.reduce(0) { $0 + $1.bytes }, 1)
        var done = 0
        for file in files {
            // A place on this device by the Mac's word: plain names only.
            let parts = file.path.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }) else { continue }
            let place = parts.reduce(Self.folders(.dutch)[0]) { $0.appendingPathComponent(String($1)) }
            try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await mac.data(mac.request("GET", "/mac/voice/phonon-40m-nl/" + file.path)).0.write(to: place)
            done += file.bytes
            fetching[.dutch] = Double(done) / Double(total)
        }
    }

    // MARK: Use

    /// What was said in a recording (WAV): heard on this device when dictation is here, else by the Mac.
    func hear(_ wav: Data, or mac: Mac) async throws -> String {
        if ready.contains(.hear), !broken.contains(.hear) {
            do { return try await engine.hear(wav) } catch { broken.insert(.hear) }
        }
        return try await mac.hear(wav)
    }

    /// One piece of a text as speech (WAV), nil past the last piece. In a voice on this device when there is one
    /// for the text's language, else in the Mac's voice.
    func speak(_ text: String, part: Int, or mac: Mac) async throws -> Data? {
        let language = NLLanguageRecognizer.dominantLanguage(for: text)
        guard let kind: Kind = language == .dutch ? .dutch : language == .english ? .english : nil, ready.contains(kind), !broken.contains(kind) else {
            return try await mac.speak(text, part: part)
        }
        let pieces = Self.pieces(text)
        guard part < pieces.count else { return nil }
        do {
            return try await engine.speak(pieces[part], in: kind)
        } catch {
            // The Mac cuts a text its own way, so it takes over only at the start. The next text is the Mac's from its first piece.
            broken.insert(kind)
            return part == 0 ? try await mac.speak(text, part: 0) : nil
        }
    }

    /// One answer of the chat model on this device, piece by piece. `thinking` is true for what the model thinks.
    func answer(_ messages: [ChatMessage], piece: @escaping @MainActor (_ text: String, _ thinking: Bool) -> Void) async throws {
        guard ready.contains(.chat) else { throw Problem.missing }
        let turns = messages.filter { $0.role == "user" || !$0.text.isEmpty }.map { Engine.Turn(user: $0.role == "user", text: $0.text, photo: $0.photo) }
        try await engine.answer(turns, piece: piece)
    }

    /// Sentences, so the first one sounds while the next is made. Signs of formatting are not read aloud.
    nonisolated static func pieces(_ text: String) -> [String] {
        let plain = text.filter { !"*#`_>|".contains($0) }
        var pieces: [String] = []
        plain.enumerateSubstrings(in: plain.startIndex..., options: [.bySentences, .localized]) { sentence, _, _, _ in
            let sentence = (sentence ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sentence.isEmpty else { return }
            // Short sentences go together: a voice sounds better with some run-up.
            if let last = pieces.last, last.count + sentence.count < 200 { pieces[pieces.count - 1] = last + " " + sentence } else { pieces.append(sentence) }
        }
        return pieces
    }

    // MARK: Proof on a real device

    /// Runs every model that is on this device, or that it can fetch by itself, and prints times and free memory.
    /// Started from a Mac: `xcrun devicectl device process launch --console --device <id> io.github.charafchnioune.amsilab -AmsiSelfTest`.
    func selfTest(mac: Mac) async {
        func free() -> Int { Int(os_proc_available_memory()) / 1_000_000 }
        func timed<T>(_ what: String, _ work: () async throws -> T) async -> T? {
            let start = Date()
            do {
                let result = try await work()
                print(String(format: "%@: %.1f s, free memory %d MB", what, Date().timeIntervalSince(start), free()))
                return result
            } catch {
                print("\(what): FAILED: \(error.localizedDescription)")
                return nil
            }
        }
        assert(Self.pieces("One. **Two**, and more.\n\nThree?").joined(separator: "|") == "One. Two, and more. Three?")
        print("self-test, free memory at start \(free()) MB, physical \(ProcessInfo.processInfo.physicalMemory / 1_000_000) MB")
        for kind in Kind.allCases where !ready.contains(kind) {
            // The Dutch voice needs the Mac; the others come from Hugging Face.
            _ = await timed("fetch \(kind.rawValue)") { await fetch(kind, from: mac) }
            if let problem = problems[kind] { print("  \(kind.rawValue): \(problem)") }
        }
        var spoken: Data?
        if ready.contains(.dutch) {
            for round in 1...2 { spoken = await timed("Dutch voice, round \(round)") { try await engine.speak("Goedemiddag. De vergadering begint om drie uur in de grote zaal.", in: .dutch) } }
        }
        if ready.contains(.english) {
            for round in 1...2 {
                let english = await timed("English voice, round \(round)") { try await engine.speak("Good afternoon. The meeting starts at three in the main hall.", in: .english) }
                spoken = spoken ?? english
            }
        }
        if ready.contains(.hear), let spoken {
            for round in 1...2 { if let heard = await timed("dictation of the voice, round \(round)", { try await engine.hear(spoken) }) { print("  heard: \(heard)") } }
        }
        if ready.contains(.chat) {
            for round in 1...2 {
                // Both ends are on the main thread.
                nonisolated(unsafe) var answer = ""
                let start = Date()
                _ = await timed("chat, round \(round)") {
                    try await engine.answer([.init(user: true, text: "Leg in twee zinnen uit waarom de lucht blauw is.", photo: nil)]) { text, thinking in if !thinking { answer += text } }
                }
                print(String(format: "  %d characters, %.0f per second: %@", answer.count, Double(answer.count) / max(Date().timeIntervalSince(start), 0.01), answer))
            }
        }
        print("self-test done, free memory \(free()) MB")
    }
}

/// The one place that touches the packages' models, one call at a time and off the main thread.
private actor Engine {
    struct Turn: Sendable {
        let user: Bool
        let text: String
        let photo: Data?
    }

    private var stt: (any STTGenerationModel)?
    private var voice: (kind: Local.Kind, model: any SpeechGenerationModel)?
    private var llm: NativSDK.NativModel?

    func drop(_ kind: Local.Kind) {
        switch kind {
        case .hear: stt = nil
        case .dutch, .english: if voice?.kind == kind { voice = nil }
        case .chat: llm = nil
        }
        Memory.clearCache()
    }

    func load(_ kind: Local.Kind, progress: @escaping @Sendable (Double) -> Void) async throws {
        switch kind {
        case .hear: if stt != nil { return }
        case .dutch, .english: if voice?.kind == kind { return }
        case .chat: if llm != nil { return }
        }
        // What the system still lets this app take. Too little: the other models make room first. Still too
        // little: the Mac does this work.
        if os_proc_available_memory() < (kind.size.memory + 300) * 1_000_000 {
            (stt, voice, llm) = (nil, nil, nil)
            Memory.clearCache()
        }
        guard os_proc_available_memory() >= kind.size.memory * 1_000_000 else { throw Local.Problem.memory }
        switch kind {
        case .hear:
            stt = try await STT.loadModel(modelRepo: kind.repo)
        case .dutch:
            // A folder copied from the Mac. Its config names a type that the package knows as "phonon".
            voice = (kind, try await TTS.loadModel(modelRepo: Local.folders(kind)[0].path, modelType: "phonon"))
        case .english:
            voice = (kind, try await TTS.loadModel(modelRepo: kind.repo))
        case .chat:
            llm = try await NativSDK.NativModel.loadModel(from: .repository(kind.repo)) { progress($0.fractionCompleted) }
        }
    }

    func hear(_ wav: Data) async throws -> String {
        try await load(.hear) { _ in }
        guard let stt else { throw Local.Problem.missing }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("hear-\(UUID().uuidString).wav")
        try wav.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let (_, audio) = try loadAudioArray(from: file, sampleRate: stt.sampleRate)
        return stt.generate(audio: audio).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A text in a voice, as WAV.
    func speak(_ text: String, in kind: Local.Kind) async throws -> Data {
        try await load(kind) { _ in }
        guard let voice, voice.kind == kind else { throw Local.Problem.missing }
        let rate = voice.model.sampleRate
        let audio = try await Self.spoken(text, by: Carried(value: voice.model), voice: kind == .english ? "bf_emma" : nil)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("speak-\(UUID().uuidString).wav")
        try AudioUtils.writeWavFile(samples: audio.asArray(Float.self), sampleRate: rate, fileURL: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try Data(contentsOf: file)
    }

    /// The package's voice works on its own thread. The engine makes one call at a time, so the model may go there.
    private struct Carried: @unchecked Sendable {
        let value: any SpeechGenerationModel
    }

    private nonisolated static func spoken(_ text: String, by model: Carried, voice: String?) async throws -> MaterializedArray {
        try await model.value.generate(text: text, voice: voice, refAudio: nil, refText: nil, language: nil)
    }

    /// The turns as the SDK reads them. A picture goes to the model as a file in `folder`.
    private nonisolated static func messages(_ turns: some Sequence<(offset: Int, element: Turn)>, in folder: URL) throws -> [NativSDK.Chat.Message] {
        try turns.map { index, turn in
            guard turn.user else { return .assistant(turn.text) }
            guard let photo = turn.photo else { return .user(turn.text) }
            let file = folder.appendingPathComponent("\(index).jpg")
            try photo.write(to: file)
            return .user(turn.text, images: [.url(file)])
        }
    }

    func answer(_ turns: [Turn], piece: @escaping @MainActor (String, Bool) -> Void) async throws {
        try await load(.chat) { _ in }
        guard let llm, !turns.isEmpty else { throw Local.Problem.missing }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("answer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var options = ModelGenerationOptions()
        options.output.maxTokens = 2_048
        let session = ModelSession(model: llm, instructions: "You are Amsi, an assistant that runs on this device, without the internet. Answer in the language of the user.",
                                   history: try Self.messages(turns.enumerated().dropLast(), in: folder), options: options)
        do {
            for try await event in try await session.generate(input: UserInput(chat: try Self.messages(turns.enumerated().suffix(1), in: folder))) {
                switch event {
                case .chunk(let text): await piece(text, false)
                case .reasoning(let text): await piece(text, true)
                default: break
                }
            }
        } catch {
            await session.close()
            throw error
        }
        await session.close()
    }
}
