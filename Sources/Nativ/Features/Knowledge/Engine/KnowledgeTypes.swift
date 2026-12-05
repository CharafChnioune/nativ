import Foundation

// Knowledge: retrieval over the user's own files (fork feature).
// Value types only, so chat, the Libraries page and tests can share them.

enum KnowledgeCollectionKind: String, Codable, Sendable {
    /// Attachments of one chat that did not fit its context. The collection ID is the chat's ID.
    case chat
    case library
    case recordings
    case artifacts
}

struct KnowledgeCollection: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    var kind: KnowledgeCollectionKind
    var name: String
    var createdAt: Date

    static let recordingsID = UUID(uuidString: "4B4E4F57-0000-4000-8000-000000000001")!
    static let artifactsID = UUID(uuidString: "4B4E4F57-0000-4000-8000-000000000002")!
}

enum KnowledgeSourceKind: String, Codable, Sendable {
    case document, image, video, audio, web, records
}

enum KnowledgeModality: String, Codable, Sendable {
    case text, image
}

/// Where inside a source a passage sits.
enum KnowledgeLocation: Equatable, Codable, Sendable {
    case page(Int)
    case slide(Int)
    case lines(Int, Int)
    case named(String)
    case time(start: Double, end: Double)
    case whole

    /// English and stable: models read it and repeat it back in tool calls.
    var label: String {
        switch self {
        case .page(let number): "p. \(number)"
        case .slide(let number): "slide \(number)"
        case .lines(let first, let last): first == last ? "line \(first)" : "lines \(first)-\(last)"
        case .named(let name): name
        case .time(let start, let end): start == end ? Self.clock(start) : "\(Self.clock(start))-\(Self.clock(end))"
        case .whole: "whole file"
        }
    }

    static func clock(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        return String(format: "%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }
}

/// A ready-made piece of text with optional speaker and time, such as one turn of a meeting.
struct KnowledgeRecord: Equatable, Sendable {
    var text: String
    var speaker: String? = nil
    var start: Double? = nil
    var end: Double? = nil
}

struct KnowledgeSourceInput: Sendable {
    /// Stable identity inside its collection: an attachment ID, an absolute path, a URL or a recording ID.
    var key: String
    var title: String
    /// `nil` lets the file's type decide.
    var kind: KnowledgeSourceKind? = nil
    var metadata: [String: String] = [:]
    /// The linked folder this file was found under, if any.
    var folder: String? = nil
    var content: Content

    enum Content: Sendable {
        /// Read from disk when indexed. The file is linked, never copied.
        case file(URL, mimeType: String = "")
        case text(String)
        case records([KnowledgeRecord])
    }
}

enum KnowledgeSourceState: Int, Codable, Sendable {
    case pending = 0, ready, failed, missing
}

struct KnowledgeSource: Identifiable, Equatable, Sendable {
    var id: String { key }
    let key: String
    let kind: KnowledgeSourceKind
    let title: String
    let path: String?
    let folder: String?
    let metadata: [String: String]
    /// Changes whenever the content does: size and date of a file, a hash of given text.
    let stamp: String
    let state: KnowledgeSourceState
    /// A short machine-readable reason when `state` is `.failed`, such as "password" or "unsupported";
    /// on a ready source, why it is only partly indexed, such as "no_speech_model".
    let error: String
    let characters: Int
    let chunkCount: Int
    let embeddedCount: Int
    let addedAt: Date

    var fileURL: URL? { path.map { URL(fileURLWithPath: $0) } }
}

struct KnowledgeHit: Identifiable, Equatable, Codable, Sendable {
    /// The collection and the passage that was found: the same for one passage however its neighbours fall.
    let id: String
    let collection: UUID
    let sourceKey: String
    let title: String
    let kind: KnowledgeSourceKind
    let path: String?
    let metadata: [String: String]
    let modality: KnowledgeModality
    let location: KnowledgeLocation
    let speaker: String?
    /// The passage, with neighbouring passages merged in. For a picture: the text read from it.
    let text: String
    /// The one passage that was found, without its neighbours: what to show a person as "the source".
    let excerpt: String
    /// A JPEG kept by the index: a photo, a rendered page or a video frame.
    let imageURL: URL?
    /// The reranker's 0...1 relevance when `isReranked`, otherwise the fused rank score.
    let score: Double
    let isReranked: Bool

    var citation: String { "\(title) · \(modality == .image && location == .whole ? "image" : location.label)" }
}

struct KnowledgeQuery: Sendable {
    var text: String
    var collections: [UUID]
    var limit = 8
    var sourceKeys: Set<String>? = nil
    var modalities: Set<KnowledgeModality> = [.text, .image]
    var rerank = true
    /// How many passages before and after a hit are merged into it.
    var neighbours = 1
    /// Set when only clear matches may come back: passages must be at least this similar by meaning,
    /// and a word match must hold the question. Without it the closest passages always come back.
    var textFloor: Float = -.infinity
}

struct KnowledgeResults: Equatable, Sendable {
    var hits: [KnowledgeHit] = []
    var notes: Set<Note> = []

    enum Note: Sendable {
        /// No embedding model or no server: only word search ran.
        case lexicalOnly
        /// The reranker was missing, busy or too slow: the fused order was kept.
        case notReranked
        /// Some sources of the searched collections are not indexed yet.
        case indexing
    }
}

struct KnowledgeProgress: Equatable, Sendable {
    var sources = 0
    var ready = 0
    var failed = 0
    var missing = 0
    var chunks = 0
    var embedded = 0

    var isComplete: Bool { ready + failed + missing >= sources && embedded >= chunks }
}

/// The models the engine may use right now. `nil` means "not available".
struct KnowledgeModelSelection: Equatable, Sendable {
    var embedding: String? = nil
    /// Only set when pictures need a different model than text.
    var visualEmbedding: String? = nil
    var reranker: String? = nil
    var speech: String? = nil
}

enum KnowledgeError: LocalizedError, Equatable {
    case collectionNotFound(UUID)
    case database(Int32, String)
    case unsupportedSchema(String)

    var errorDescription: String? {
        switch self {
        case .collectionNotFound: "This library no longer exists."
        case .database(_, let message): "The knowledge index could not be read: \(message)"
        case .unsupportedSchema(let version): "The knowledge index was made by a newer version of the app (\(version))."
        }
    }
}

/// Lets the chat store report a deleted chat without knowing what Knowledge is.
enum KnowledgeChatEvents {
    @MainActor static var onDeleted: ((UUID) -> Void)?

    static func deleted(_ id: UUID) {
        Task { @MainActor in onDeleted?(id) }
    }
}
