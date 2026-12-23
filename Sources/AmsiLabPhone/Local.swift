import Foundation
import MLX
import MLXAudioCore
import MLXAudioSTT
import MLXAudioTTS
import MLXAudioVAD
import NativSDK
import NaturalLanguage
import Observation
import UIKit
import os

/// What runs on this device itself, with the Swift packages of Nativ's maker (nativ-sdk-swift and mlx-audio-swift):
/// speech, speaker labels, chat, translation, recording summaries and a picture trial on iPad.
@MainActor
@Observable
final class Local {
    enum Kind: String, CaseIterable, Identifiable, Sendable {
        case hear, speakers, dutch, english, chat, picture

        var id: String { rawValue }

        /// The model's name on Hugging Face.
        var repo: String {
            switch self {
            case .hear: "FermionResearch/Phonon-2.5"
            case .speakers: "mlx-community/diar_streaming_sortformer_4spk-v2.1-fp16"
            case .dutch: "gradium/phonon-40m-nl"
            case .english: "mlx-community/Kokoro-82M-bf16"
            case .picture: "prism-ml/bonsai-image-ternary-4B-mlx-2bit"
            case .chat: "hletrd/Qwen3.5-2B-Uncensored-MLX-4bit"
            }
        }

        var title: String {
            switch self {
            case .hear: String(localized: "Dictation")
            case .speakers: String(localized: "Speakers in recordings")
            case .dutch: String(localized: "Dutch voice")
            case .english: String(localized: "English voice")
            case .picture: String(localized: "Pictures on this iPad (trial)")
            case .chat: String(localized: "Chat without the Mac")
            }
        }

        /// Megabytes on disk and, once loaded, in memory: measured on a Mac with the same packages.
        var size: (disk: Int, memory: Int) {
            switch self {
            case .hear: (500, 800)
            case .speakers: (236, 600)
            case .dutch: (120, 450)
            case .english: (350, 1_100)
            case .chat: (1_700, 2_800)
            case .picture: (3_900, 4_200)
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

    /// Models downloaded to this device. The iPad only loads Bonsai when drawing.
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

    // Actors let other tasks in at each await. Hold the model across the entire operation, including
    // callbacks and streamed answers, so a second page cannot load or release it in the middle.
    @ObservationIgnored private var inUse = false
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []

    private func exclusive<T>(_ work: @MainActor () async throws -> T) async throws -> T {
        if inUse { await withCheckedContinuation { waiting.append($0) } }
        inUse = true
        defer {
            if waiting.isEmpty { inUse = false } else { waiting.removeFirst().resume() }
        }
        try Task.checkCancellation()
        return try await work()
    }

    // MARK: Fetching

    /// Brings a model onto this device and loads it once, which proves that it runs here.
    func fetch(_ kind: Kind, from mac: Mac) async {
        guard Self.possible, Kind.offered.contains(kind), fetching[kind] == nil else { return }
        fetching[kind] = -1
        problems[kind] = nil
        defer { fetching[kind] = nil }
        do {
            if kind == .dutch { try await copyVoice(from: mac) }
            let progress: @Sendable (Double) -> Void = { [weak self] done in
                Task { @MainActor in if self?.fetching[kind] != nil { self?.fetching[kind] = done } }
            }
            if kind == .picture {
                try await Self.fetchPicture(progress)
            } else {
                try await exclusive { try await engine.load(kind, fetch: true, progress: progress) }
            }
            // The audio package loads from its own copy; the download beside it is the same bytes again.
            if kind == .hear || kind == .speakers || kind == .english { try? FileManager.default.removeItem(at: Self.folders(kind)[0]) }
            broken.remove(kind)
            ready.insert(kind)
            UserDefaults.standard.set(ready.map(\.rawValue), forKey: "local")
        } catch {
            problems[kind] = error.localizedDescription
        }
    }

    func remove(_ kind: Kind) async {
        guard fetching[kind] == nil else { return }
        try? await exclusive {
            await engine.drop(kind)
            for folder in Self.folders(kind) { try? FileManager.default.removeItem(at: folder) }
            ready.remove(kind)
            UserDefaults.standard.set(ready.map(\.rawValue), forKey: "local")
        }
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
        let source = mac.host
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
            guard mac.host == source else { throw CancellationError() }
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
    func hear(_ wav: Data, or mac: Mac?) async throws -> String {
        let host = mac?.host
        if ready.contains(.hear), !broken.contains(.hear) {
            do { return try await exclusive { try await engine.hear(wav) } }
            catch {
                try Task.checkCancellation()
                if !(error is Problem) { broken.insert(.hear) }
                if mac?.paired != true { throw error }
            }
        }
        guard let mac, mac.paired, mac.host == host else { throw Problem.missing }
        return try await mac.hear(wav)
    }

    /// One piece of a text as speech (WAV), nil past the last piece. In a voice on this device when there is one
    /// for the text's language, else in the Mac's voice.
    func speak(_ text: String, part: Int, or mac: Mac?, languageCode: String? = nil) async throws -> Data? {
        let host = mac?.host
        let language = languageCode.map { NLLanguage(rawValue: $0) } ?? NLLanguageRecognizer.dominantLanguage(for: text)
        guard let kind: Kind = language == .dutch ? .dutch : language == .english ? .english : nil, ready.contains(kind), !broken.contains(kind) else {
            return try await mac?.speak(text, part: part)
        }
        let pieces = Self.pieces(text)
        guard part < pieces.count else { return nil }
        do {
            return try await exclusive { try await engine.speak(pieces[part], in: kind) }
        } catch {
            // The Mac cuts a text its own way, so it takes over only at the start. The next text is the Mac's from its first piece.
            try Task.checkCancellation()
            if !(error is Problem) { broken.insert(kind) }
            return part == 0 && mac?.host == host ? try await mac?.speak(text, part: 0) : nil
        }
    }

    /// One answer of the chat model on this device, piece by piece. `thinking` is true for what the model thinks.
    func answer(_ messages: [ChatMessage], piece: @escaping @MainActor (_ text: String, _ thinking: Bool) -> Void) async throws {
        guard ready.contains(.chat) else { throw Problem.missing }
        let turns = messages.filter { $0.role == "user" || !$0.text.isEmpty }.map { Engine.Turn(user: $0.role == "user", text: $0.text, photo: $0.photo) }
        try await exclusive { try await engine.answer(turns, piece: piece) }
    }

    func picture(_ prompt: String) async throws -> (png: Data, least: Int) {
        try await exclusive {
            guard Kind.offered.contains(.picture), ready.contains(.picture) else { throw Problem.missing }
            await engine.releaseModels()
            return try await Self.draw(prompt)
        }
    }

    /// An explicitly local recording never goes to the Mac, even if a model cannot run.
    func read(_ file: URL, progress: @escaping @MainActor (Double) -> Void) async throws -> [Spoken] {
        guard ready.contains(.hear) else { throw Problem.missing }
        return try await exclusive { try await engine.read(file, speakers: ready.contains(.speakers), progress: progress) }
    }

    /// Keep very short segments verbatim, including the last few words of a long recording.
    static let verbatimLimit = 200

    func notes(of transcript: String) async throws -> String {
        guard transcript.count > Self.verbatimLimit else { return transcript }
        guard ready.contains(.chat) else { throw Problem.missing }
        var result = ""
        try await exclusive {
            try await engine.answer([.init(user: true, text: transcript, photo: nil)], mode: .notes) { text, thinking in
                if !thinking { result += text }
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func translation(_ prompt: String) async throws -> String {
        guard ready.contains(.chat) else { throw Problem.missing }
        var result = ""
        try await exclusive {
            try await engine.answer([.init(user: true, text: prompt, photo: nil)], mode: .translation) { text, thinking in
                if !thinking { result += text }
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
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
        for kind in Kind.offered where !ready.contains(kind) && (kind != .dutch || mac.paired) {
            // The Dutch voice needs the Mac; the others come from Hugging Face.
            _ = await timed("fetch \(kind.rawValue)") { await fetch(kind, from: mac) }
            if let problem = problems[kind] { print("  \(kind.rawValue): \(problem)") }
        }
        var spoken: Data?
        // A developer can also copy the owner's licensed voice directly to the app container via devicectl.
        // Only a successful synthesis makes that copy available to the rest of the app.
        let copied = Self.folders(.dutch)[0].appendingPathComponent("model.safetensors")
        if ready.contains(.dutch) || FileManager.default.fileExists(atPath: copied.path) {
            for round in 1...2 { spoken = await timed("Dutch voice, round \(round)") { try await engine.speak("Goedemiddag. De vergadering begint om drie uur in de grote zaal.", in: .dutch) } }
            if spoken != nil, ready.insert(.dutch).inserted {
                UserDefaults.standard.set(ready.map(\.rawValue), forKey: "local")
            }
        }
        if ready.contains(.english) {
            for round in 1...2 {
                let english = await timed("English voice, round \(round)") { try await engine.speak("Good afternoon. The meeting starts at three in the main hall.", in: .english) }
                spoken = spoken ?? english
            }
        }
        if ready.contains(.hear), let spoken {
            for round in 1...2 { if let heard = await timed("dictation of the voice, round \(round)", { try await engine.hear(spoken) }) { print("  heard: \(heard)") } }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("trial-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: file) }
            if let lines = await timed("recording, speakers \(ready.contains(.speakers))", {
                try spoken.write(to: file)
                return try await read(file) { _ in }
            }) {
                let transcript = LocalReading.transcript(lines)
                print("  \(Set(lines.compactMap(\.speaker)).count) speakers, transcript: \(transcript)")
                if ready.contains(.chat), !transcript.isEmpty, let summary = await timed("summary", { try await notes(of: transcript) }) {
                    print("  summary: \(summary)")
                }
            }
        }
        if ready.contains(.chat) {
            let turn = PhoneTranslation(text: "De trein vertrekt donderdag om half vier in de middag.", source: "nl", target: "en")
            if let text = await timed("translation", { try turn.checked(await translation(turn.prompt)) }) {
                print("  translation: \(text)")
            }
            let meeting = """
                De vergadering begint donderdag om drie uur in de grote zaal. We hebben de zaal al gereserveerd voor twaalf personen.
                Noor stuurt woensdag de agenda naar de deelnemers. We hebben nog geen besluit genomen over het budget.
                """
            if let result = await timed("meeting summary", { try await notes(of: meeting) }) { print("  notes: \(result)") }
            for round in 1...2 {
                // Both ends are on the main thread.
                nonisolated(unsafe) var answer = ""
                let start = Date()
                _ = await timed("chat, round \(round)") {
                    try await engine.answer([.init(user: true, text: "Leg in twee zinnen uit waarom de lucht blauw is.", photo: nil)]) { text, thinking in if !thinking { answer += text } }
                }
                print(String(format: "  %d characters, %.0f per second: %@", answer.count, Double(answer.count) / max(Date().timeIntervalSince(start), 0.01), answer))
            }
            // A controlled image proves the vision path without opening any of the owner's photos.
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 1
            let sample = UIGraphicsImageRenderer(size: CGSize(width: 336, height: 336), format: format).jpegData(withCompressionQuality: 0.9) { context in
                UIColor.red.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 336, height: 336))
            }
            nonisolated(unsafe) var color = ""
            _ = await timed("vision") {
                try await engine.answer([.init(user: true, text: "What color fills this image? Reply with one English word.", photo: sample)]) { text, thinking in
                    if !thinking { color += text }
                }
            }
            print("  vision, expected red: \(color.prefix(80))")
        }
        if ready.contains(.picture), let result = await timed("Bonsai 512×512", { try await picture("A red bicycle by a lighthouse on the coast") }) {
            print("  \(result.png.count) PNG bytes, least free \(result.least / 1_000_000) MB")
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

    func releaseModels() {
        (stt, voice, llm) = (nil, nil, nil)
        Memory.clearCache()
    }

    func drop(_ kind: Local.Kind) {
        switch kind {
        case .hear: stt = nil
        case .speakers, .picture: break // Released after each recording or image.
        case .dutch, .english: if voice?.kind == kind { voice = nil }
        case .chat: llm = nil
        }
        Memory.clearCache()
    }

    func load(_ kind: Local.Kind, fetch: Bool = false, progress: @escaping @Sendable (Double) -> Void) async throws {
        switch kind {
        case .hear: if stt != nil { return }
        case .speakers: break
        case .picture: return // Downloaded separately, loaded only when drawing.
        case .dutch, .english: if voice?.kind == kind { return }
        case .chat: if llm != nil { return }
        }
        // What the system still lets this app take. Too little: the other models make room first. Still too
        // little: the Mac does this work.
        if kind == .chat || llm != nil || os_proc_available_memory() < (kind.size.memory + 300) * 1_000_000 {
            releaseModels()
        }
        guard os_proc_available_memory() >= kind.size.memory * 1_000_000 else { throw Local.Problem.memory }
        switch kind {
        case .picture: return
        case .hear:
            stt = try await STT.loadModel(modelRepo: kind.repo)
        case .speakers:
            _ = try await SortformerModel.fromPretrained(kind.repo)
        case .dutch:
            // A folder copied from the Mac. Its config names a type that the package knows as "phonon".
            voice = (kind, try await TTS.loadModel(modelRepo: Local.folders(kind)[0].path, modelType: "phonon"))
        case .english:
            voice = (kind, try await TTS.loadModel(modelRepo: kind.repo))
        case .chat:
            // A repository lookup checks the network. After the first download, open the cached revision directly.
            let source: ModelSource
            if fetch {
                source = .repository(kind.repo)
            } else {
                let cache = Local.folders(kind)[0]
                let revision = try String(contentsOf: cache.appendingPathComponent("refs/main"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !revision.isEmpty, revision.allSatisfy(\.isHexDigit) else { throw Local.Problem.missing }
                source = .directory(cache.appendingPathComponent("snapshots/\(revision)"))
            }
            llm = try await NativSDK.NativModel.loadModel(from: source) { progress($0.fractionCompleted) }
        }
    }

    func read(_ file: URL, speakers: Bool, progress: @escaping @MainActor (Double) -> Void) async throws -> [Spoken] {
        releaseModels()
        defer { Memory.clearCache() }
        let available = os_proc_available_memory()
        guard available >= 1_300_000_000 else { throw Local.Problem.memory }
        return try await LocalReading.read(file, speakers: speakers && available >= 1_600_000_000, progress: progress)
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

    enum Mode { case chat, notes, translation }

    func answer(_ turns: [Turn], mode: Mode = .chat, piece: @escaping @MainActor (String, Bool) -> Void) async throws {
        try await load(.chat) { _ in }
        guard let llm, !turns.isEmpty else { throw Local.Problem.missing }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("answer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var options = ModelGenerationOptions()
        options.output.maxTokens = mode == .notes ? 384 : 2_048
        options.sampling.temperature = mode == .chat ? 0.35 : 0
        let instructions = switch mode {
        case .chat: "You are Amsi, an assistant that runs on this device, without the internet. Answer clearly in the language of the user. For factual questions, use established facts and say when you are unsure. Never invent details."
        case .notes: LocalReading.instructions(for: turns.last?.text ?? "")
        case .translation: "Return only the translation in the requested language. Preserve all names, numbers, times and dates."
        }
        let session = ModelSession(model: llm, instructions: instructions,
                                   history: try Self.messages(turns.enumerated().dropLast(), in: folder), options: options)
        do {
            for try await event in try await session.generate(input: UserInput(chat: try Self.messages(turns.enumerated().suffix(1), in: folder))) {
                try Task.checkCancellation()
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
