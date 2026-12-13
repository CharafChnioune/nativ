import Foundation
import NativServerKit

/// Smart Search in Artifacts on the Knowledge engine: generated pictures, videos, documents and audio are
/// indexed like library files, so documents are found by meaning too and a video by what is said and shown.
///
/// Artifacts adds these matches after the ones whose name or text contain the search, so only clear
/// matches are returned: pictures above their floor, passages that hold the words searched for, and
/// passages the reranker or the measured similarity floor judges relevant.
@MainActor
final class KnowledgeArtifactSearch: ObservableObject {
    @Published private(set) var indexedCount = 0
    private var progressTask: Task<Void, Never>?

    /// The lowest reranker relevance a match needs. Measured: half of the passages that answer a
    /// question score above 0.73, nine in ten of the others below 0.42.
    static let rerankFloor = 0.5
    /// Without a reranker, the lowest similarity a passage needs to count as a match by meaning; set where
    /// the measured passages that answer a question and the best wrong passage separate most.
    static let similarityFloor: Float = 0.63

    /// Brings the Artifacts collection in step with the artifacts: new ones are read, removed ones forgotten.
    func index(artifacts: [Artifact], fileURL: (Artifact) -> URL?) async {
        let hub = KnowledgeHub.shared
        guard let store = hub.store, let indexer = hub.indexer else { return }
        let collection = KnowledgeCollection.artifactsID
        _ = try? await store.createCollection(id: collection, kind: .artifacts, name: "Artifacts")
        let inputs = artifacts.compactMap { artifact in
            fileURL(artifact).map {
                KnowledgeSourceInput(key: artifact.id.uuidString, title: artifact.filename, content: .file($0, mimeType: artifact.mimeType))
            }
        }
        let keep = Set(inputs.map(\.key))
        let known = (try? await store.sources(in: collection)) ?? []
        try? await indexer.remove(known.map(\.key).filter { !keep.contains($0) }, from: collection)
        try? await indexer.add(inputs, to: collection, priority: .discovery)
    }

    /// Artifact IDs that match the search, best first; `nil` when Knowledge is not running.
    /// `model` and `client` are kept for the call site's sake: the engine picks its own models.
    func search(query: String, model: String, client: NativEmbeddingsClient, limit: Int = 400) async -> [UUID]? {
        guard let retriever = KnowledgeHub.shared.retriever else { return nil }
        var request = KnowledgeQuery(text: query, collections: [KnowledgeCollection.artifactsID], limit: min(limit, 60), neighbours: 0)
        request.textFloor = Self.similarityFloor
        let results = await retriever.search(request)
        if results.notes.contains(.indexing) { followProgress() }
        let reranked = results.hits.contains(where: \.isReranked)
        var seen = Set<UUID>()
        return results.hits
            .filter { !reranked || ($0.isReranked && $0.score >= Self.rerankFloor) }
            .compactMap { UUID(uuidString: $0.sourceKey) }
            .filter { seen.insert($0).inserted }
    }

    private func followProgress() {
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            while !Task.isCancelled, self != nil {
                let progress = try? await KnowledgeHub.shared.store?.progress(
                    of: KnowledgeCollection.artifactsID, textTag: KnowledgeHub.shared.models.textTag, imageTag: KnowledgeHub.shared.models.imageTag)
                guard let progress else { return }
                if self?.indexedCount != progress.embedded { self?.indexedCount = progress.embedded }
                if progress.isComplete { return }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }
}
