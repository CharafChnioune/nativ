import Foundation
import NativServerKit

@MainActor
final class ArtifactSearchIndex: ObservableObject {
    @Published private(set) var indexedCount = 0
    @Published private(set) var isIndexing = false

    // Visual (image / video frame) and text (metadata / document body) component
    // vectors live in separate groups: they occupy different regions of the
    // embedding space and are matched against differently-phrased queries.
    struct StoredVectors: Codable {
        var visual: [[Float]] = []
        var text: [[Float]] = []
    }

    /// Smart Search's built-in model. An index saved without a model name was made with it.
    static let defaultModelID = "mlx-community/Qwen3-VL-Embedding-2B-bf16"

    /// How one model family is queried and judged. Scores of different families are not comparable.
    struct Profile: Equatable {
        // Images need a caption-style prompt; text retrieval needs a query prompt.
        var visualPrefix = "a photo of "
        /// `nil`: the model cannot judge text against text, so only pictures and video frames are searched.
        var textPrefix: String? = "Query: "
        /// A picture above this score is a match on its own.
        var visualThreshold: Float = 0.35
        /// Below it, a picture still counts when it is above `visualFloor` and within `visualSpread`
        /// of the best picture: a broad query ("a bird") scores lower than a specific one.
        var visualFloor: Float = .infinity
        var visualSpread: Float = 0
        var textThreshold: Float = 0.50

        /// Contrastive (CLIP-style) encoders align text with pictures only. Measured with Mistral
        /// Multimodal Embed on 20 labelled photos and 22 queries, in English and Dutch: a specific
        /// query scored 0.204 and up on its picture and at most 0.198 on the others; broad queries
        /// scored 0.16-0.21 on theirs. These values found 46 of 48 wanted pictures with 5 others.
        /// Text against text is unusable: a file name scored as high as a real match for one-word
        /// queries. A small sample: adjust when real libraries show misses or noise.
        static let contrastive = Profile(
            visualPrefix: "", textPrefix: nil, visualThreshold: 0.20, visualFloor: 0.16, visualSpread: 0.05
        )
    }

    /// Models besides the built-in one whose prompts and thresholds were measured.
    // shortcut: knows Mistral Multimodal Embed by name; measure a profile before adding another model.
    static func hasMeasuredProfile(_ model: String) -> Bool {
        model.localizedCaseInsensitiveContains("Mistral-Multimodal-Embed")
    }

    static func profile(for model: String) -> Profile {
        hasMeasuredProfile(model) ? .contrastive : Profile()
    }

    private var vectors: [UUID: StoredVectors] = [:]
    private var indexModel: String
    private let storageURL: URL

    init(storageURL: URL? = nil) {
        let support = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? FileManager.default.temporaryDirectory
        self.storageURL = storageURL ?? support
            .appendingPathComponent(NativBuildIdentity.applicationSupportDirectoryName, isDirectory: true)
            .appendingPathComponent("Artifact Vectors.json")
        (indexModel, vectors) = Self.load(self.storageURL)
        indexedCount = vectors.count
    }

    var hasIndex: Bool {
        !vectors.isEmpty
    }

    func index(
        artifacts: [Artifact],
        model: String,
        client: NativEmbeddingsClient,
        visualURLs: @escaping (Artifact) async -> [String],
        textChunks: @escaping (Artifact) async -> [String]
    ) async {
        guard !isIndexing else {
            return
        }
        isIndexing = true
        defer { isIndexing = false }
        adopt(model)

        let liveIDs = Set(artifacts.map(\.id))
        vectors = vectors.filter { liveIDs.contains($0.key) }

        for artifact in artifacts where vectors[artifact.id] == nil {
            // A search with another model may have started the index over meanwhile.
            if Task.isCancelled || indexModel != model {
                break
            }
            if let stored = await Self.embed(
                artifact: artifact, model: model, client: client,
                visualURLs: visualURLs, textChunks: Self.profile(for: model).textPrefix == nil ? nil : textChunks
            ), indexModel == model {
                vectors[artifact.id] = stored
                indexedCount = vectors.count
            }
        }
        Self.save(vectors, model: indexModel, to: storageURL)
    }

    func search(query: String, model: String, client: NativEmbeddingsClient, limit: Int = 400) async -> [UUID]? {
        adopt(model)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !vectors.isEmpty else {
            return nil
        }
        let profile = Self.profile(for: model)
        guard let visualVector = try? await client.embed(text: profile.visualPrefix + trimmed, model: model) else {
            return nil
        }
        var queryText: [Float] = []
        if let textPrefix = profile.textPrefix {
            guard let textVector = try? await client.embed(text: textPrefix + trimmed, model: model) else {
                return nil
            }
            queryText = Self.normalized(textVector)
        }
        return Self.rank(
            vectors, visual: Self.normalized(visualVector), text: queryText, profile: profile, limit: limit
        )
    }

    static func rank(
        _ vectors: [UUID: StoredVectors], visual queryVisual: [Float], text queryText: [Float],
        profile: Profile, limit: Int
    ) -> [UUID] {
        let scored = vectors.map { id, stored in
            (
                id: id,
                visual: stored.visual.map { Self.dot(queryVisual, $0) }.max() ?? -1,
                text: stored.text.map { Self.dot(queryText, $0) }.max() ?? -1
            )
        }
        let bestVisual = scored.map(\.visual).max() ?? -1
        let visualCutoff = min(profile.visualThreshold, max(profile.visualFloor, bestVisual - profile.visualSpread))
        let ranked = scored
            .compactMap { entry -> (id: UUID, score: Float)? in
                guard entry.visual > visualCutoff || entry.text > profile.textThreshold else {
                    return nil
                }
                return (entry.id, max(entry.visual, entry.text))
            }
            .sorted { $0.score > $1.score }
            .prefix(limit)
        return ranked.map(\.id)
    }

    /// Vectors of another model cannot be compared with this one's: a model change starts the index over.
    func adopt(_ model: String) {
        guard model != indexModel else {
            return
        }
        clear()
        indexModel = model
    }

    func clear() {
        vectors = [:]
        indexedCount = 0
        try? FileManager.default.removeItem(at: storageURL)
    }

    // MARK: - Embedding

    private static func embed(
        artifact: Artifact,
        model: String,
        client: NativEmbeddingsClient,
        visualURLs: (Artifact) async -> [String],
        textChunks: ((Artifact) async -> [String])?
    ) async -> StoredVectors? {
        var stored = StoredVectors()

        for url in await visualURLs(artifact) {
            if let vector = try? await client.embed(dataURL: url, model: model) {
                stored.visual.append(normalized(vector))
            }
        }

        guard let textChunks else {
            return stored.visual.isEmpty ? nil : stored
        }
        let metadata = [artifact.filename, artifact.sessionTitle, artifact.prompt ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        var texts = metadata.isEmpty ? [] : [metadata]
        texts.append(contentsOf: await textChunks(artifact))
        for text in texts {
            if let vector = try? await client.embed(text: text, model: model) {
                stored.text.append(normalized(vector))
            }
        }

        return (stored.visual.isEmpty && stored.text.isEmpty) ? nil : stored
    }

    private static func normalized(_ vector: [Float]) -> [Float] {
        let magnitude = sqrt(vector.reduce(0) { $0 + $1 * $1 })
        guard magnitude > 0 else {
            return vector
        }
        return vector.map { $0 / magnitude }
    }

    private static func dot(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else {
            return 0
        }
        var total: Float = 0
        for index in 0..<a.count {
            total += a[index] * b[index]
        }
        return total
    }

    // MARK: - Persistence

    private struct Saved: Codable {
        var model: String
        var vectors: [String: StoredVectors]
    }

    private static func load(_ url: URL) -> (model: String, vectors: [UUID: StoredVectors]) {
        guard let data = try? Data(contentsOf: url) else {
            return (defaultModelID, [:])
        }
        // Before the model was recorded the file held the vectors alone.
        let saved = (try? JSONDecoder().decode(Saved.self, from: data))
            ?? Saved(
                model: defaultModelID,
                vectors: (try? JSONDecoder().decode([String: StoredVectors].self, from: data)) ?? [:]
            )
        var result: [UUID: StoredVectors] = [:]
        for (key, value) in saved.vectors {
            if let id = UUID(uuidString: key) {
                result[id] = value
            }
        }
        return (saved.model, result)
    }

    private static func save(_ vectors: [UUID: StoredVectors], model: String, to url: URL) {
        var raw: [String: StoredVectors] = [:]
        for (id, value) in vectors {
            raw[id.uuidString] = value
        }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard let data = try? JSONEncoder().encode(Saved(model: model, vectors: raw)) else {
            return
        }
        try? data.write(to: url, options: .atomic)
    }
}
