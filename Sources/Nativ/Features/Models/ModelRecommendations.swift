import Foundation
import NativServerKit

/// What the app recommends per use: the best small and large model for this Mac. Language, image and
/// video models are ranked by the Arena leaderboard dataset (huggingface.co/datasets/lmarena-ai/leaderboard-dataset,
/// CC BY 4.0); speech, read-aloud and Knowledge models by their own public leaderboards.
/// Language models are recommended only as uncensored (abliterated/heretic) MLX builds; image
/// models prefer such a build and otherwise fall back to the original.
enum ModelRecommendationCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case coding, chat, reasoning, vision, imageGeneration, imageEditing, speechToText, textToSpeech, embeddings

    static let language: [Self] = [.coding, .chat, .reasoning, .vision]
    static let videoBoards = [ArenaBoard("text_to_video", "overall"), ArenaBoard("image_to_video", "overall")]

    var id: Self { self }
    var isLanguage: Bool { Self.language.contains(self) }
    var isImage: Bool { self == .imageGeneration || self == .imageEditing }
    /// Models that run beside the chat model, so they get a smaller share of memory.
    var isHelper: Bool { task != nil }

    /// How the app files an installed helper model, and the server loader that runs it.
    var task: (installed: ModelPrimaryTask, loader: NativModelCapability)? {
        switch self {
        case .speechToText: (.speechToText, .speechToText)
        case .textToSpeech: (.textToSpeech, .textToSpeech)
        case .embeddings: (.embeddings, .embeddings)
        default: nil
        }
    }

    /// The leaderboard of a helper category; the others are ranked by Arena.
    var leaderboard: (name: String, url: URL)? {
        switch self {
        case .speechToText: ("Open ASR Leaderboard", URL(string: "https://huggingface.co/spaces/hf-audio/open_asr_leaderboard")!)
        case .textToSpeech: ("TTS Arena", URL(string: "https://huggingface.co/spaces/TTS-AGI/TTS-Arena-V2")!)
        case .embeddings: ("MTEB (Multilingual, v2)", URL(string: "https://huggingface.co/spaces/mteb/leaderboard")!)
        default: nil
        }
    }

    var title: String {
        switch self {
        case .coding: String(localized: "Coding")
        case .chat: String(localized: "General chat")
        case .reasoning: String(localized: "Reasoning & math")
        case .vision: String(localized: "Vision & documents")
        case .imageGeneration: String(localized: "Image generation")
        case .imageEditing: String(localized: "Image editing")
        case .speechToText: String(localized: "Speech to text")
        case .textToSpeech: String(localized: "Read aloud")
        case .embeddings: String(localized: "Knowledge & Smart Search")
        }
    }

    var systemImage: String {
        switch self {
        case .coding: "chevron.left.forwardslash.chevron.right"
        case .chat: "bubble.left.and.bubble.right"
        case .reasoning: "function"
        case .vision: "doc.text.viewfinder"
        case .imageGeneration: "photo"
        case .imageEditing: "wand.and.stars"
        case .speechToText: "waveform"
        case .textToSpeech: "speaker.wave.2"
        case .embeddings: "square.stack.3d.up"
        }
    }

    /// The capability every pick in this category has.
    var capability: LocalModelCapability {
        switch self {
        case .coding, .chat, .reasoning: .text
        case .vision: .vision
        case .imageGeneration: .imageGeneration
        case .imageEditing: .imageEditing
        case .speechToText: .speechToText
        case .textToSpeech: .textToSpeech
        case .embeddings: .embeddings
        }
    }

    /// Arena boards whose scores are combined for this category.
    var boards: [ArenaBoard] {
        switch self {
        case .coding: [.init("text_style_control", "coding"), .init("webdev", "overall")]
        case .chat: [.init("text_style_control", "overall"), .init("text_style_control", "instruction_following")]
        case .reasoning: [.init("text_style_control", "math"), .init("text_style_control", "hard_prompts")]
        case .vision: [.init("vision_style_control", "overall"), .init("document_style_control", "overall")]
        case .imageGeneration: [.init("text_to_image", "overall")]
        case .imageEditing: [.init("image_edit", "overall")]
        case .speechToText, .textToSpeech, .embeddings: []
        }
    }
}

struct ArenaBoard: Hashable, Sendable {
    let config: String
    let category: String

    init(_ config: String, _ category: String) {
        self.config = config
        self.category = category
    }
}

struct ArenaRow: Decodable, Equatable, Sendable {
    let name: String
    let rating: Double
    let publishDate: String?

    enum CodingKeys: String, CodingKey {
        case name = "model_name", rating, publishDate = "leaderboard_publish_date"
    }
}

/// Reads the official Arena dataset through Hugging Face's dataset viewer API. The Arena website
/// itself has no API and its terms forbid automated access.
enum ArenaLeaderboard {
    static let datasetURL = URL(string: "https://huggingface.co/datasets/lmarena-ai/leaderboard-dataset")!

    /// Up to 300 non-proprietary models of one board, best first.
    static func rows(_ board: ArenaBoard) async throws -> [ArenaRow] {
        var rows: [ArenaRow] = []
        for offset in stride(from: 0, to: 300, by: 100) {
            var request = URLRequest(url: url(board, offset: offset))
            request.timeoutInterval = 20
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw URLError(.badServerResponse)
            }
            let page = try decode(data)
            rows += page
            if page.count < 100 { break }
        }
        return rows
    }

    static func url(_ board: ArenaBoard, offset: Int) -> URL {
        let query = [
            ("dataset", "lmarena-ai/leaderboard-dataset"), ("config", board.config), ("split", "latest"),
            ("where", "\"category\"='\(board.category)' AND \"license\"!='Proprietary'"),
            ("orderby", "\"rank\""), ("offset", String(offset)), ("length", "100"),
        ]
        // URLComponents leaves "=" and "&" in values alone; the filter expression needs them encoded.
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "=&+")
        let encoded = query.map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: allowed) ?? $1)" }
        return URL(string: "https://datasets-server.huggingface.co/filter?" + encoded.joined(separator: "&"))!
    }

    static func decode(_ data: Data) throws -> [ArenaRow] {
        struct Page: Decodable {
            struct Item: Decodable { let row: ArenaRow }
            let rows: [Item]
        }
        return try JSONDecoder().decode(Page.self, from: data).rows.map(\.row)
    }
}

/// The Open ASR Leaderboard (huggingface.co/spaces/hf-audio/open_asr_leaderboard). Its result files are
/// private, so the tables the Space shows are read from its Gradio configuration (no documented API).
enum OpenASRLeaderboard {
    static let url = URL(string: "https://hf-audio-open-asr-leaderboard.hf.space/config")!

    /// Open models ranked for a language, best first, with the language they were ranked for: the
    /// language's own column, the main table for English, or nil for the multilingual average.
    static func rows(_ data: Data, language: String) throws -> (rows: [ArenaRow], language: String?) {
        let tables = tables(in: try JSONSerialization.jsonObject(with: data))
        if language == "en" {
            let english = tables.filter { $0.column("Average WER") != nil && $0.column("RTFx") != nil }
            guard let table = english.max(by: { $0.data.count < $1.data.count }), let score = table.column("Average WER"),
                  case let rows = table.rows(score: score), !rows.isEmpty else { throw URLError(.cannotParseResponse) }
            return (rows, "en")
        }
        guard let table = tables.first(where: { $0.column("Average ER") != nil }), let average = table.column("Average ER") else {
            throw URLError(.cannotParseResponse)
        }
        // Columns are named in English after a flag, e.g. "🇳🇱 Dutch".
        let name = Locale(identifier: "en").localizedString(forLanguageCode: language) ?? ""
        let own = name.isEmpty ? nil : table.headers.firstIndex { $0.hasSuffix(" " + name) }
        let rows = table.rows(score: own ?? average)
        guard !rows.isEmpty else { throw URLError(.cannotParseResponse) }
        return (rows, own == nil ? nil : language)
    }

    struct Table {
        let headers: [String]
        let data: [[Any]]

        func column(_ prefix: String) -> Int? { headers.firstIndex { $0.hasPrefix(prefix) } }

        /// Models with a Hugging Face link (the others are closed services); a lower error ranks higher.
        func rows(score: Int) -> [ArenaRow] {
            guard let model = headers.firstIndex(where: { $0.lowercased() == "model" }) else { return [] }
            return data.compactMap { cells -> ArenaRow? in
                guard cells.count > max(model, score), let repo = ModelRecommendationRanking.hubRepo(in: "\(cells[model])"),
                      let error = OpenASRLeaderboard.number(cells[score]) else { return nil }
                return ArenaRow(name: String(repo.split(separator: "/").last ?? Substring(repo)), rating: -error, publishDate: nil)
            }
            .sorted { $0.rating > $1.rating }
        }
    }

    static func tables(in json: Any) -> [Table] {
        if let object = json as? [String: Any] {
            if let headers = object["headers"] as? [String], let data = object["data"] as? [[Any]] {
                return [Table(headers: headers, data: data)]
            }
            return object.values.flatMap { tables(in: $0) }
        }
        return (json as? [Any])?.flatMap { tables(in: $0) } ?? []
    }

    static func number(_ value: Any) -> Double? {
        if let number = value as? NSNumber, !(value is Bool) { return number.doubleValue }
        return (value as? String).flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    }
}

/// TTS Arena V2 (huggingface.co/spaces/TTS-AGI/TTS-Arena-V2), through the route its own page uses.
enum TTSArenaLeaderboard {
    static let url = URL(string: "https://tts-agi-tts-arena-v2.hf.space/api/models")!

    private struct Response: Decodable { let models: [Model] }
    private struct Model: Decodable {
        struct Score: Decodable { let elo: Double?; let preliminary: Bool? }
        let name: String
        let url: String?
        let elo: Double?
        let preliminary: Bool?
        let suspended: Bool?
        let languages: [String: Score?]?
    }

    /// Ranked by the Elo of the language when it has votes, otherwise by the overall Elo. Open models
    /// often link to their company or GitHub page, so links don't tell them apart; closed services
    /// drop out later because they have no MLX build.
    static func rows(_ data: Data, language: String) throws -> [ArenaRow] {
        let models = try JSONDecoder().decode(Response.self, from: data).models.filter {
            $0.preliminary != true && $0.suspended != true
        }
        func name(_ model: Model) -> String {
            model.url.flatMap { ModelRecommendationRanking.hubRepo(in: $0) }.map { String($0.split(separator: "/").last ?? "") } ?? model.name
        }
        let inLanguage = models.compactMap { model -> ArenaRow? in
            guard let score = model.languages?[language] ?? nil, score.preliminary != true, let elo = score.elo else { return nil }
            return ArenaRow(name: name(model), rating: elo, publishDate: nil)
        }
        let rows = inLanguage.isEmpty
            ? models.compactMap { model in model.elo.map { ArenaRow(name: name(model), rating: $0, publishDate: nil) } }
            : inLanguage
        guard !rows.isEmpty else { throw URLError(.cannotParseResponse) }
        return rows.sorted { $0.rating > $1.rating }
    }
}

/// The MTEB leaderboard's own backend (huggingface.co/spaces/mteb/leaderboard; results CC0), for the
/// multilingual benchmark, so Dutch counts.
enum MTEBLeaderboard {
    static let url = URL(string: "https://mteb-leaderboard-backend.hf.space/v1/benchmarks/MTEB%28Multilingual%2C%20v2%29/scores")!

    private struct Response: Decodable {
        struct Row: Decodable {
            struct Model: Decodable { let name: String; let openWeights: Bool? }
            let model: Model
            let meanTask: Double?
        }
        let rows: [Row]
    }

    /// Open models of a family Knowledge can use, best first.
    static func rows(_ data: Data) throws -> [ArenaRow] {
        let rows = try JSONDecoder().decode(Response.self, from: data).rows.compactMap { row -> ArenaRow? in
            guard row.model.openWeights == true, let score = row.meanTask, score > 0,
                  KnowledgeModelCatalog.readsText(row.model.name) else { return nil }
            return ArenaRow(name: String(row.model.name.split(separator: "/").last ?? ""), rating: score, publishDate: nil)
        }
        guard !rows.isEmpty else { throw URLError(.cannotParseResponse) }
        return rows.sorted { $0.rating > $1.rating }
    }
}

/// Music Arena (github.com/gclef-cmu/music-arena, MIT): dated leaderboard files. Its website forbids
/// automated access; these published files do not.
enum MusicArenaLeaderboard {
    static let pageURL = URL(string: "https://github.com/gclef-cmu/music-arena")!
    static let folderURL = URL(string: "https://api.github.com/repos/gclef-cmu/music-arena/contents/components/frontend/ma_frontend/leaderboard")!

    private struct Entry: Decodable {
        let name: String
        let type: String
        let download_url: String?
    }

    /// The newest dated folder's boards ("vocal", "instrumental"), open models only.
    static func boards() async throws -> [String: [ArenaRow]] {
        let folders = try JSONDecoder().decode([Entry].self, from: try await ModelRecommendations.fetch(folderURL))
        guard let latest = folders.filter({ $0.type == "dir" }).map(\.name).max() else { throw URLError(.cannotParseResponse) }
        let files = try JSONDecoder().decode([Entry].self, from: try await ModelRecommendations.fetch(folderURL.appendingPathComponent(latest)))
        var boards: [String: [ArenaRow]] = [:]
        for file in files where file.name.hasSuffix(".tsv") {
            guard let url = file.download_url.flatMap(URL.init(string:)) else { continue }
            let board = String(file.name.split(separator: "_").first ?? "")
            boards[board] = rows(String(decoding: try await ModelRecommendations.fetch(url), as: UTF8.self), folder: latest)
        }
        guard !boards.values.joined().isEmpty else { throw URLError(.cannotParseResponse) }
        return boards
    }

    static func rows(_ tsv: String, folder: String) -> [ArenaRow] {
        let lines = tsv.split(whereSeparator: \.isNewline).map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        guard let header = lines.first, let model = header.firstIndex(of: "Model"), let score = header.firstIndex(of: "Arena Score") else {
            return []
        }
        let access = header.firstIndex(of: "access")
        let date = folder.count == 8 ? "\(folder.prefix(4))-\(folder.dropFirst(4).prefix(2))-\(folder.suffix(2))" : nil
        return lines.dropFirst().compactMap { cells -> ArenaRow? in
            guard cells.count > max(model, score), let rating = Double(cells[score]) else { return nil }
            if let access, access < cells.count, cells[access] == "Proprietary" { return nil }
            return ArenaRow(name: cells[model], rating: rating, publishDate: date)
        }
    }
}

/// A repository from a Hub listing with default fields: small enough to list 1000 at a time.
struct HubListing: Decodable, Equatable, Sendable {
    let id: String
    let downloads: Int
    let tags: [String]
    let isPrivate: Bool

    enum CodingKeys: String, CodingKey { case id, downloads, tags, isPrivate = "private" }

    init(id: String, downloads: Int = 0, tags: [String] = [], isPrivate: Bool = false) {
        self.id = id
        self.downloads = downloads
        self.tags = tags
        self.isPrivate = isPrivate
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        downloads = try container.decodeIfPresent(Int.self, forKey: .downloads) ?? 0
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        isPrivate = try container.decodeIfPresent(Bool.self, forKey: .isPrivate) ?? false
    }
}

struct ModelRecommendation: Codable, Equatable, Sendable {
    enum Size: String, Codable, Sendable { case large, small }

    let category: ModelRecommendationCategory
    let size: Size
    let repoID: String
    let arenaName: String
    let isUncensored: Bool
    let downloadSizeBytes: Int64
    /// The model's Hub JSON, so rows can be shown without the network.
    let hubData: Data
    /// The language a speech or read-aloud pick was ranked for; nil when no language applies.
    var language: String? = nil

    var badge: String {
        size == .large ? String(localized: "Large") : String(localized: "Small")
    }
}

/// A pick ready for a row: its Hub model and the badge the row shows.
struct RecommendedModel: Identifiable, Sendable {
    let pick: ModelRecommendation
    let model: HuggingFaceModel

    var id: String { pick.repoID }

    /// "Large" or "Small"; an image model without an uncensored build also says "Original", and a
    /// pick ranked for another language than the Mac's names that language.
    var badge: String {
        var parts = [pick.badge]
        if pick.category.isImage && !pick.isUncensored {
            parts.append(String(localized: "Original"))
        }
        if let language = pick.language, language != ModelRecommendations.macLanguage,
           let name = Locale.current.localizedString(forLanguageCode: language) {
            parts.append(name.capitalized(with: .current))
        }
        return parts.joined(separator: " · ")
    }
}

struct ModelRecommendationSnapshot: Codable, Equatable, Sendable {
    let fetchedAt: Date
    /// Newest Arena publication date used, "yyyy-MM-dd".
    let arenaDate: String?
    let totalMemoryBytes: UInt64
    let picks: [ModelRecommendation]
    /// Video model families by normalized Arena name; the server's video profiles are ranked with them.
    let videoRatings: [String: Double]
    /// The Mac language speech was ranked for; nil in a cache from before speech recommendations.
    var language: String? = nil
    /// False when a source failed: the app then tries again after an hour instead of a day.
    var complete: Bool? = nil
    var music: MusicRatings? = nil
}

/// Music Arena scores (0...1 per board) by normalized model name.
struct MusicRatings: Codable, Equatable, Sendable {
    /// Last day of the votes, "yyyy-MM-dd".
    let date: String?
    let vocal: [String: Double]
    let instrumental: [String: Double]
}

struct ModelRecommendationSources: Sendable {
    var arenaRows: @Sendable (ArenaBoard) async throws -> [ArenaRow]
    /// A Hub model listing: search term, `filter` values, limit.
    var hubListing: @Sendable (String, [String], Int) async throws -> [HubListing]
    var modelData: @Sendable (String) async -> Data?
    var downloadSize: @Sendable (String) async -> Int64?
    /// Speech-to-text ranking for a language, and the language it was ranked for.
    var speechToTextRows: @Sendable (String) async throws -> (rows: [ArenaRow], language: String?) = { _ in
        throw URLError(.resourceUnavailable)
    }
    var textToSpeechRows: @Sendable (String) async throws -> [ArenaRow] = { _ in throw URLError(.resourceUnavailable) }
    var embeddingRows: @Sendable () async throws -> [ArenaRow] = { throw URLError(.resourceUnavailable) }
    /// Music Arena boards by name ("vocal", "instrumental"), open models only.
    var musicBoards: @Sendable () async throws -> [String: [ArenaRow]] = { throw URLError(.resourceUnavailable) }

    static func live(token: String?) -> Self {
        Self(
            arenaRows: { try await ArenaLeaderboard.rows($0) },
            hubListing: { search, filters, limit in
                let data = try await HuggingFaceModelCatalog.listingData(
                    search: search, filters: filters, limit: limit, token: token
                )
                return try JSONDecoder().decode([HubListing].self, from: data)
            },
            modelData: { try? await HuggingFaceModelCatalog.modelData(id: $0, token: token) },
            downloadSize: { await HubModelSizeResolver.shared.resolveSize(for: $0, token: token) },
            speechToTextRows: { try OpenASRLeaderboard.rows(try await ModelRecommendations.fetch(OpenASRLeaderboard.url), language: $0) },
            textToSpeechRows: { try TTSArenaLeaderboard.rows(try await ModelRecommendations.fetch(TTSArenaLeaderboard.url), language: $0) },
            embeddingRows: { try MTEBLeaderboard.rows(try await ModelRecommendations.fetch(MTEBLeaderboard.url)) },
            musicBoards: { try await MusicArenaLeaderboard.boards() }
        )
    }
}

enum ModelRecommendations {
    /// A large pick uses at most this share of memory, a small one at most the second; both stay
    /// inside the 80% budget the app's "Likely fits" badge uses, leaving room for context and other apps.
    static let largeShare = 0.60
    static let smallShare = 0.25
    /// Speech, read-aloud and Knowledge models run beside the chat model, so they get much less.
    static let helperLargeShare = 0.15
    static let helperSmallShare = 0.05
    /// Size lookups per base model before the walk moves on.
    static let variantsPerModel = 3

    /// The language of the Mac's first preferred language, e.g. "nl".
    static var macLanguage: String {
        Locale.preferredLanguages.first.flatMap { Locale(identifier: $0).language.languageCode?.identifier } ?? "en"
    }

    /// A public leaderboard file. Spaces can be asleep, so this waits longer than a Hub request.
    static func fetch(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    /// Every source is read on its own: a source that fails keeps its categories' previous picks
    /// (from `previous`), and only when all of them fail does the refresh fail.
    @concurrent
    static func compute(
        _ sources: ModelRecommendationSources,
        totalMemoryBytes: UInt64,
        language: String = "en",
        previous: ModelRecommendationSnapshot? = nil,
        now: Date = .now
    ) async throws -> ModelRecommendationSnapshot {
        // The Hub allows 500 anonymous calls per 5 minutes; a search asked twice in one refresh (the
        // same model on two image boards, read aloud's English pass) is made once.
        let memo = ListingMemo(fetch: sources.hubListing)
        var sources = sources
        sources.hubListing = { try await memo.listing($0, $1, $2) }
        async let arena = try? arenaPicks(sources, totalMemoryBytes: totalMemoryBytes)
        async let speech = try? helperPicks(.speechToText, sources: sources, language: language, totalMemoryBytes: totalMemoryBytes)
        async let voices = try? helperPicks(.textToSpeech, sources: sources, language: language, totalMemoryBytes: totalMemoryBytes)
        async let knowledge = try? helperPicks(.embeddings, sources: sources, language: language, totalMemoryBytes: totalMemoryBytes)
        async let music = try? musicRatings(sources)
        let (arenaPart, speechPicks, voicePicks, knowledgePicks, musicPart) = await (arena, speech, voices, knowledge, music)
        guard arenaPart != nil || speechPicks != nil || voicePicks != nil || knowledgePicks != nil || musicPart != nil else {
            throw URLError(.notConnectedToInternet)
        }
        let kept = previous?.totalMemoryBytes == totalMemoryBytes ? previous : nil
        let fresh = (arenaPart?.picks ?? []) + (speechPicks ?? []) + (voicePicks ?? []) + (knowledgePicks ?? [])
        let picks = ModelRecommendationCategory.allCases.flatMap { category -> [ModelRecommendation] in
            let new = fresh.filter { $0.category == category }
            let chosen = new.isEmpty ? (kept?.picks.filter { $0.category == category } ?? []) : new
            return chosen.sorted { $0.size == .large && $1.size == .small }
        }
        let videoRatings = arenaPart.map(\.videoRatings).flatMap { $0.isEmpty ? nil : $0 } ?? kept?.videoRatings ?? [:]
        return ModelRecommendationSnapshot(
            fetchedAt: now, arenaDate: arenaPart?.date ?? kept?.arenaDate, totalMemoryBytes: totalMemoryBytes,
            picks: picks, videoRatings: videoRatings, language: language,
            complete: arenaPart != nil && speechPicks != nil && voicePicks != nil && knowledgePicks != nil && musicPart != nil,
            music: musicPart ?? kept?.music
        )
    }

    private actor ListingMemo {
        private let fetch: @Sendable (String, [String], Int) async throws -> [HubListing]
        private var results: [String: [HubListing]] = [:]

        init(fetch: @escaping @Sendable (String, [String], Int) async throws -> [HubListing]) { self.fetch = fetch }

        func listing(_ term: String, _ filters: [String], _ limit: Int) async throws -> [HubListing] {
            let key = "\(term)\u{0}\(filters.joined(separator: ","))\u{0}\(limit)"
            if let cached = results[key] { return cached }
            let fresh = try await fetch(term, filters, limit)
            results[key] = fresh
            return fresh
        }
    }

    /// The Arena part: language and image picks, video family ratings and the newest Arena date.
    private static func arenaPicks(
        _ sources: ModelRecommendationSources,
        totalMemoryBytes: UInt64
    ) async throws -> (picks: [ModelRecommendation], videoRatings: [String: Double], date: String?) {
        let boards = Set(ModelRecommendationCategory.allCases.flatMap(\.boards) + ModelRecommendationCategory.videoBoards)
        let rows = try await withThrowingTaskGroup(of: (ArenaBoard, [ArenaRow]).self) { group in
            for board in boards {
                group.addTask { (board, try await sources.arenaRows(board)) }
            }
            return try await group.reduce(into: [ArenaBoard: [ArenaRow]]()) { $0[$1.0] = $1.1 }
        }
        // One listing per spelling; matching the ranking against it happens locally.
        var index: [HubListing] = []
        for term in ["abliterated", "heretic", "uncensored"] {
            index += try await sources.hubListing(term, ["mlx"], 1000)
        }
        var seen = Set<String>()
        index = index.filter { seen.insert($0.id).inserted }

        let picks = await withTaskGroup(of: [ModelRecommendation].self) { group in
            for category in ModelRecommendationCategory.allCases where !category.boards.isEmpty {
                let ranking = ModelRecommendationRanking.ranking(category.boards.map { rows[$0] ?? [] })
                let languageIndex = index
                group.addTask {
                    await pick(category, ranking: ranking, index: languageIndex, sources: sources, totalMemoryBytes: totalMemoryBytes)
                }
            }
            return await group.reduce(into: []) { $0 += $1 }
        }
        var videoRatings: [String: Double] = [:]
        for entry in ModelRecommendationRanking.ranking(ModelRecommendationCategory.videoBoards.map { rows[$0] ?? [] }) {
            videoRatings[entry.key] = entry.score
        }
        let dates: [String] = rows.values.flatMap { $0.compactMap(\.publishDate) }
        return (picks, videoRatings, dates.max())
    }

    /// Speech, read-aloud and Knowledge picks from their own leaderboards. Read aloud keeps to models
    /// that speak the Mac's language; when none does, it recommends English ones, labelled so.
    private static func helperPicks(
        _ category: ModelRecommendationCategory,
        sources: ModelRecommendationSources,
        language: String,
        totalMemoryBytes: UInt64
    ) async throws -> [ModelRecommendation] {
        switch category {
        case .speechToText:
            let (rows, ranked) = try await sources.speechToTextRows(language)
            return await pick(category, ranking: ModelRecommendationRanking.ranking([rows]), language: ranked, sources: sources, totalMemoryBytes: totalMemoryBytes)
        case .textToSpeech:
            let ranking = ModelRecommendationRanking.ranking([try await sources.textToSpeechRows(language)])
            let picks = await pick(category, ranking: ranking, language: language, sources: sources, totalMemoryBytes: totalMemoryBytes)
            guard picks.isEmpty, language != "en" else { return picks }
            return await pick(category, ranking: ranking, language: "en", sources: sources, totalMemoryBytes: totalMemoryBytes)
        case .embeddings:
            let rows = try await sources.embeddingRows()
            return await pick(category, ranking: ModelRecommendationRanking.ranking([rows]), sources: sources, totalMemoryBytes: totalMemoryBytes)
        default:
            return []
        }
    }

    private static func musicRatings(_ sources: ModelRecommendationSources) async throws -> MusicRatings {
        let boards = try await sources.musicBoards()
        func ratings(_ board: String) -> [String: Double] {
            var result: [String: Double] = [:]
            for entry in ModelRecommendationRanking.ranking([boards[board] ?? []]) { result[entry.key] = entry.score }
            return result
        }
        let dates: [String] = boards.values.flatMap { $0.compactMap(\.publishDate) }
        return MusicRatings(date: dates.max(), vocal: ratings("vocal"), instrumental: ratings("instrumental"))
    }

    /// Walks the ranking top-down: the first variant within the large share is "large"; the first
    /// later model within the small share, smaller than large, is "small".
    private static func pick(
        _ category: ModelRecommendationCategory,
        ranking: [ModelRecommendationRanking.Entry],
        index: [HubListing] = [],
        language: String? = nil,
        sources: ModelRecommendationSources,
        totalMemoryBytes: UInt64
    ) async -> [ModelRecommendation] {
        let largeLimit = UInt64(Double(totalMemoryBytes) * (category.isHelper ? helperLargeShare : largeShare))
        let smallLimit = UInt64(Double(totalMemoryBytes) * (category.isHelper ? helperSmallShare : smallShare))
        var large: (pick: ModelRecommendation, bytes: UInt64)?
        var small: ModelRecommendation?
        // Only language models are matched locally; the others cost a Hub search per model.
        for entry in ranking.prefix(category.isLanguage ? 300 : 40) where large == nil || small == nil {
            let candidates = await candidates(for: entry, category: category, index: index, language: language, sources: sources)
            guard !candidates.isEmpty else { continue }
            if large == nil {
                // Large means quality: the most precise build that fits.
                let ordered = candidates.sorted { $0.order(preciseFirst: true) < $1.order(preciseFirst: true) }
                if let found = await firstFitting(ordered, limit: largeLimit, below: nil, entry: entry, category: category, size: .large, language: language, sources: sources, totalMemoryBytes: totalMemoryBytes) {
                    large = found
                    continue
                }
            }
            if small == nil, large != nil {
                // Small means light: the leanest build that fits, of a different model.
                let ordered = candidates.sorted { $0.order(preciseFirst: false) < $1.order(preciseFirst: false) }
                small = await firstFitting(ordered, limit: smallLimit, below: large?.bytes, entry: entry, category: category, size: .small, language: language, sources: sources, totalMemoryBytes: totalMemoryBytes)?.pick
            }
        }
        return [large?.pick, small].compactMap { $0 }
    }

    private struct Candidate {
        let listing: HubListing
        let bits: Int
        let isUncensored: Bool

        /// Uncensored builds first, then by precision, then the most downloaded.
        func order(preciseFirst: Bool) -> (Int, Int, Int) {
            (isUncensored ? 0 : 1, preciseFirst ? -bits : bits, -listing.downloads)
        }
    }

    private static func candidates(
        for entry: ModelRecommendationRanking.Entry,
        category: ModelRecommendationCategory,
        index: [HubListing],
        language: String?,
        sources: ModelRecommendationSources
    ) async -> [Candidate] {
        if category.isLanguage {
            return index.compactMap { listing in
                guard !listing.isPrivate, !listing.id.lowercased().contains("gguf"),
                      ModelRecommendationRanking.isUncensored(listing.id), ModelRecommendationRanking.matches(entry.key, repoID: listing.id),
                      let bits = ModelRecommendationRanking.quantizationBits(listing.id) else { return nil }
                return Candidate(listing: listing, bits: bits, isUncensored: true)
            }
        }
        if category.isHelper {
            // The leaderboard names the original repository; its MLX builds carry that name.
            let term = entry.name.replacingOccurrences(of: #"[-_]hf$"#, with: "", options: [.regularExpression, .caseInsensitive])
            let found = (try? await sources.hubListing(term, ["mlx"], 100)) ?? []
            // A voice must speak the language; nearly every voice speaks English, so that needs no tag.
            let speaks = { (listing: HubListing) in
                category != .textToSpeech || language == nil || language == "en" || listing.tags.contains(language ?? "")
            }
            return found.compactMap { listing in
                guard !listing.isPrivate, !listing.id.lowercased().contains("gguf"),
                      ModelRecommendationRanking.matches(entry.key, repoID: listing.id), speaks(listing),
                      let bits = ModelRecommendationRanking.precisionBits(listing.id) else { return nil }
                return Candidate(listing: listing, bits: bits, isUncensored: false)
            }
        }
        // Image models are rarely abliterated; prefer an uncensored build and otherwise take the original.
        let found = (try? await sources.hubListing(entry.key, [], 100)) ?? []
        return found.compactMap { listing in
            guard !listing.isPrivate, ModelRecommendationRanking.matches(entry.key, repoID: listing.id),
                  ModelRecommendationRanking.isLoadableImageRelease(listing),
                  ChatImageModelSelection.downloadableCapabilities(modelID: listing.id, tags: listing.tags)
                    .contains(category.capability),
                  let bits = ModelRecommendationRanking.precisionBits(listing.id) else { return nil }
            return Candidate(listing: listing, bits: bits, isUncensored: ModelRecommendationRanking.isUncensored(listing.id))
        }
    }

    private struct HubFiles: Decodable {
        struct File: Decodable { let rfilename: String }
        let siblings: [File]?
    }

    private static func firstFitting(
        _ candidates: [Candidate],
        limit: UInt64,
        below ceiling: UInt64?,
        entry: ModelRecommendationRanking.Entry,
        category: ModelRecommendationCategory,
        size: ModelRecommendation.Size,
        language: String?,
        sources: ModelRecommendationSources,
        totalMemoryBytes: UInt64
    ) async -> (pick: ModelRecommendation, bytes: UInt64)? {
        var tried = 0
        for candidate in candidates where tried < variantsPerModel {
            // A size in the name rules out what clearly cannot fit without asking the Hub.
            if let parameters = LocalModelDiscovery.parameterCount(from: candidate.listing.id),
               Double(parameters) * Double(candidate.bits) / 8 > Double(limit) { continue }
            tried += 1
            guard let bytes = await sources.downloadSize(candidate.listing.id),
                  let estimate = LocalModelMemoryEstimate(
                    downloadSizeBytes: bytes, capabilities: [category.capability], totalMemoryBytes: totalMemoryBytes),
                  estimate.workingSetBytes <= limit, ceiling.map({ estimate.workingSetBytes < $0 }) ?? true,
                  let data = await sources.modelData(candidate.listing.id),
                  let model = try? JSONDecoder().decode(HuggingFaceModel.self, from: data) else { continue }
            let files = Set(((try? JSONDecoder().decode(HubFiles.self, from: data))?.siblings ?? []).map(\.rfilename))
            guard isUsable(model, files: files, for: category) else { continue }
            return (ModelRecommendation(
                category: category, size: size, repoID: model.id, arenaName: entry.name,
                isUncensored: candidate.isUncensored, downloadSizeBytes: bytes, hubData: data,
                language: category == .speechToText || category == .textToSpeech ? language : nil
            ), estimate.workingSetBytes)
        }
        return nil
    }

    static func isUsable(_ model: HuggingFaceModel, files: Set<String> = [], for category: ModelRecommendationCategory) -> Bool {
        guard !model.isPrivate, !model.isGated else { return false }
        if let task = category.task {
            // Predict how the app files the model once installed, so it lands in the right menu.
            let type = model.supportConfiguration?.modelType ?? ""
            let config: [String: Any] = ["model_type": type, "architectures": model.supportConfiguration?.architectures ?? []]
            let embeddingLayout = ["modules.json", "sentence_bert_config.json", "1_Pooling/config.json"].contains(where: files.contains)
            return model.support == .supported
                && ModelPrimaryTaskResolver.resolve(model: model.id, config: config, hasEmbeddingLayout: embeddingLayout) == task.installed
                && ModelPrimaryTaskResolver.bundledRegistry?.capabilities(for: type).contains(task.loader) == true
                && (category != .speechToText || !needsProcessorFiles(type) || files.contains("preprocessor_config.json"))
        }
        guard category.isLanguage else { return true }
        // The owner's rule for chat models (6 December 2026): uncensored, and able to see images and call tools.
        return model.support == .supported
            && model.capabilities.contains(.text)
            && model.capabilities.isSuperset(of: [.vision, .tools])
            && model.capabilities.isDisjoint(with: [.drafter, .embeddings, .reranking])
    }

    /// Speech models the server cannot load without their processor files. Whisper is one too: mlx-audio
    /// loads its processor from the model folder and fails without it.
    static func needsProcessorFiles(_ modelType: String) -> Bool {
        LocalModelDiscovery.speechToTextModelTypesRequiringPreprocessor.contains(modelType) || modelType == "whisper"
    }
}

enum ModelRecommendationRanking {
    struct Entry: Equatable, Sendable {
        let key: String
        let name: String
        let score: Double
    }

    /// Combines boards per model: each board's ratings are scaled to 0...1 (boards use different
    /// scales) and averaged over the boards a model appears on. Best first.
    static func ranking(_ boards: [[ArenaRow]]) -> [Entry] {
        var scores: [String: [Double]] = [:]
        var names: [String: String] = [:]
        for rows in boards where !rows.isEmpty {
            var best: [String: Double] = [:]
            for row in rows {
                let key = key(row.name)
                best[key] = max(best[key] ?? -.infinity, row.rating)
                if names[key] == nil { names[key] = row.name }
            }
            let low = best.values.min() ?? 0, high = best.values.max() ?? 0
            for (key, rating) in best {
                scores[key, default: []].append(high > low ? (rating - low) / (high - low) : 1)
            }
        }
        return scores.map { key, values in
            Entry(key: key, name: names[key] ?? key, score: values.reduce(0, +) / Double(values.count))
        }
        .sorted { ($0.score, $1.key) > ($1.score, $0.key) }
    }

    /// One spelling for a model: "Gemma 4 31B" and the older slug "gemma-4-31b" both give
    /// "gemma-4-31b"; "FLUX.2 [klein] 4B" gives "flux2-klein-4b".
    static func key(_ name: String) -> String {
        var value = name.lowercased()
        for (pattern, replacement) in [
            (#"\s*\([^)]*\)"#, ""), (#"[\[\]]"#, ""), (#"[-_ ]?20\d{6}$"#, ""), (#"[-_ ]preview$"#, ""), (#"[-_ ]hf$"#, ""),
            (#"\.0(?=$|[-_ /])"#, ""), (#"\."#, ""), (#"[-_ /]+"#, "-"),
        ] {
            value = value.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return value.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// The model's key starts the repository name, or follows one leading token such as an uploader
    /// prefix ("Huihui-gemma-4-31b-it-abliterated"), and only build words follow it. Tokens are compared
    /// joined, so "Maya 1" finds "maya1"; "GLM-5.3-Flash" or "DeepSeek-V4-Pro-Qwen3.5-9B" are other models.
    static func matches(_ key: String, repoID: String) -> Bool {
        let wanted = key.split(separator: "-").joined()
        let name = self.key(String(repoID.split(separator: "/").last ?? Substring(repoID))).split(separator: "-").map(String.init)
        guard !wanted.isEmpty else { return false }
        return (0...1).contains { start in
            var joined = ""
            for end in start..<name.count {
                joined += name[end]
                guard joined.count < wanted.count else {
                    guard joined == wanted else { return false }
                    let rest = Array(name[(end + 1)...])
                    return rest.indices.allSatisfy { index in
                        isBuildWord(rest[index])
                            || (rest[index].allSatisfy(\.isNumber) && index + 1 < rest.count && rest[index + 1].hasPrefix("bit"))
                    }
                }
            }
            return false
        }
    }

    /// Instruction tuning, uncensoring, format and version words of a build's name.
    static func isBuildWord(_ token: String) -> Bool {
        token.range(of: #"^(it|instruct|chat|abliterated|heretic|uncensored|mlx|diffusers|dwq|v\d+|\d+bits?|bits?|mxfp\d|nvfp\d|fp8|int\d+|q\d|bf16|fp16)$"#,
                    options: .regularExpression) != nil
    }

    /// Whether an Arena model belongs to a family: "ltx-2" covers "ltx-2-19b" but not "ltx-25".
    static func belongs(_ key: String, toFamily family: String) -> Bool {
        let tokens = key.split(separator: "-"), wanted = family.split(separator: "-")
        return tokens.count >= wanted.count && Array(tokens.prefix(wanted.count)) == wanted
    }

    /// The image runtime loads Diffusers folders (model_index.json), not ComfyUI single files or GGUF.
    /// A third party's copy of another maker's model is a repackage, unless it is an uncensored build.
    static func isLoadableImageRelease(_ listing: HubListing) -> Bool {
        let tags = listing.tags.map { $0.lowercased() }
        guard tags.contains("diffusers"), !tags.contains("comfyui"), !tags.contains("gguf") else { return false }
        let organization = listing.id.split(separator: "/").first.map { $0.lowercased() } ?? ""
        let foreignBase = tags.contains { $0.hasPrefix("base_model:") && !$0.contains(":\(organization)/") }
        return !foreignBase || isUncensored(listing.id)
    }

    static func isUncensored(_ repoID: String) -> Bool {
        repoID.range(of: "abliterat|heretic|uncensor", options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// "org/name" from a Hugging Face model link, also inside an HTML anchor; nil for other sites.
    static func hubRepo(in text: String) -> String? {
        guard let range = text.range(of: #"huggingface\.co/[\w.-]+/[\w.-]+"#, options: .regularExpression) else { return nil }
        return String(text[range].dropFirst("huggingface.co/".count))
    }

    /// Bits of a build of a small helper model: the quantization in its name, 16 for bf16, fp16 or
    /// no marking, and nil below 4 bits.
    static func precisionBits(_ repoID: String) -> Int? {
        if let bits = quantizationBits(repoID) { return bits }
        if let bits = LocalModelDiscovery.quantizationBits(from: repoID) { return bits >= 4 ? bits : nil }
        return 16
    }

    /// Bits of a quantized build when its name says so and it keeps enough quality (4 bits or more).
    static func quantizationBits(_ repoID: String) -> Int? {
        let name = repoID.lowercased()
        // Plain fp8 is not counted: third-party fp8 copies of image models may not load in MLX.
        if name.contains("mxfp8") || name.range(of: #"(^|[/_-])(int8|q8)($|[/_-])"#, options: .regularExpression) != nil { return 8 }
        if name.contains("mxfp4") || name.contains("nvfp4")
            || name.range(of: #"(^|[/_-])(int4|q4)($|[/_-])"#, options: .regularExpression) != nil { return 4 }
        guard let bits = LocalModelDiscovery.quantizationBits(from: repoID), bits >= 4, bits <= 8 else { return nil }
        return bits
    }
}

/// Keeps the last computed recommendations on disk and refreshes them at most daily, only when a
/// screen that shows them asks. Without a network the saved ones stay in use.
@MainActor
final class ModelRecommendationStore: ObservableObject {
    static let shared = ModelRecommendationStore()

    @Published private(set) var snapshot: ModelRecommendationSnapshot?
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastRefreshFailed = false
    private var models: [String: HuggingFaceModel] = [:]
    private var refreshTask: Task<Void, Never>?
    private var lastAttempt: Date?
    private let url: URL
    private let totalMemoryBytes: UInt64
    private let language: String
    private let sources: (String?) -> ModelRecommendationSources

    init(
        url: URL = NativBuildIdentity.applicationSupportDirectory().appendingPathComponent("ModelRecommendations.json"),
        totalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        language: String = ModelRecommendations.macLanguage,
        sources: @escaping (String?) -> ModelRecommendationSources = { .live(token: $0) }
    ) {
        self.url = url
        self.totalMemoryBytes = totalMemoryBytes
        self.language = language
        self.sources = sources
        if let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode(ModelRecommendationSnapshot.self, from: data) {
            apply(saved)
        }
    }

    var needsRefresh: Bool {
        guard let snapshot else { return true }
        // A refresh where a source failed is retried after an hour rather than a day.
        let lifetime: TimeInterval = snapshot.complete == false ? 3600 : 24 * 3600
        return snapshot.totalMemoryBytes != totalMemoryBytes || snapshot.language != language
            || Date.now.timeIntervalSince(snapshot.fetchedAt) > lifetime
    }

    func refreshIfNeeded(token: String?) async {
        if let refreshTask {
            return await refreshTask.value
        }
        // After a failed or empty attempt, wait a few minutes instead of retrying on every screen.
        guard needsRefresh, lastAttempt.map({ Date.now.timeIntervalSince($0) > 300 }) ?? true else { return }
        let task = Task { await refresh(token: token) }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    func recommendations(for category: ModelRecommendationCategory) -> [RecommendedModel] {
        (snapshot?.picks ?? []).filter { $0.category == category }.compactMap { pick in
            models[pick.repoID].map { RecommendedModel(pick: pick, model: $0) }
        }
    }

    /// Image picks for the chat's image tool. The first time this waits for a ranking; after that
    /// the saved one answers at once and a stale one refreshes in the background.
    func imageModels(for capability: LocalModelCapability, token: String?) async -> [HuggingFaceModel] {
        if snapshot == nil {
            await refreshIfNeeded(token: token)
        } else {
            Task { await refreshIfNeeded(token: token) }
        }
        return ModelRecommendationCategory.allCases
            .filter { !$0.isLanguage && $0.capability == capability }
            .flatMap { recommendations(for: $0).map(\.model) }
    }

    private func refresh(token: String?) async {
        isRefreshing = true
        lastAttempt = .now
        defer { isRefreshing = false }
        do {
            // Categories whose source fails keep their previous picks.
            let fresh = try await ModelRecommendations.compute(
                sources(token), totalMemoryBytes: totalMemoryBytes, language: language, previous: snapshot
            )
            lastRefreshFailed = false
            apply(fresh)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(fresh).write(to: url, options: .atomic)
        } catch {
            lastRefreshFailed = true
        }
    }

    private func apply(_ snapshot: ModelRecommendationSnapshot) {
        let decoder = JSONDecoder()
        models = Dictionary(snapshot.picks.compactMap { pick in
            (try? decoder.decode(HuggingFaceModel.self, from: pick.hubData)).map { (pick.repoID, $0) }
        }, uniquingKeysWith: { first, _ in first })
        self.snapshot = snapshot
    }

    /// "Ranking: Arena, CC BY 4.0, updated <date>", or nil before the first ranking arrived.
    var attribution: String? {
        guard let snapshot else { return nil }
        let date = snapshot.arenaDate.flatMap(Self.day) ?? snapshot.fetchedAt.formatted(date: .abbreviated, time: .omitted)
        return String(localized: "Ranking: Arena, CC BY 4.0, updated \(date)")
    }

    /// "Ranking: Music Arena, votes until <date>", or nil before music ratings arrived.
    var musicAttribution: String? {
        guard let date = snapshot?.music?.date.flatMap(Self.day) else { return nil }
        return String(localized: "Ranking: Music Arena, votes until \(date)")
    }

    /// "2026-07-31" as the user's short date.
    private static func day(_ text: String) -> String? {
        (try? Date(text, strategy: Date.ISO8601FormatStyle(timeZone: .current).year().month().day()))?
            .formatted(date: .abbreviated, time: .omitted)
    }
}
