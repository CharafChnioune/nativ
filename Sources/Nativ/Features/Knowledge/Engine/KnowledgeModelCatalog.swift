import Foundation

/// Which installed models Knowledge uses. Nothing here is a setting: the user installs a model and it is used.
enum KnowledgeModelCatalog {
    /// One installed model, reduced to what the choice depends on.
    struct Installed: Equatable, Sendable {
        var id: String
        var embeds = false
        var reranks = false
        var transcribes = false
    }

    /// Picks the models to work with.
    ///
    /// The server keeps one embedding model loaded, so one model for text and pictures is preferred over
    /// two that would push each other out of memory on every switch. `preferred` is the embedding model
    /// the user chose in Settings.
    static func select(from installed: [Installed], preferred: String?, preferredSpeech: String? = nil) -> KnowledgeModelSelection {
        let embedders = installed.filter(\.embeds).map(\.id).sorted { rank($0, preferred: preferred) < rank($1, preferred: preferred) }
        let reads = { (id: String) in KnowledgeEmbeddingProfile.profile(for: id).document != nil }
        let sees = { (id: String) in KnowledgeEmbeddingProfile.profile(for: id).imageQuery != nil }

        var selection = KnowledgeModelSelection()
        let chosen = preferred.flatMap { embedders.contains($0) ? $0 : nil }
        selection.embedding = chosen.flatMap { reads($0) ? $0 : nil }
            ?? embedders.first { reads($0) && sees($0) } ?? embedders.first(where: reads) ?? embedders.first(where: sees)
        if let chosen, chosen != selection.embedding, sees(chosen) {
            selection.visualEmbedding = chosen
        } else if let embedding = selection.embedding, !sees(embedding) {
            selection.visualEmbedding = embedders.first(where: sees)
        }
        selection.reranker = installed.filter(\.reranks).map(\.id).sorted { rerankerRank($0) < rerankerRank($1) }.first
        let speech = installed.filter(\.transcribes).map(\.id)
        selection.speech = preferredSpeech.flatMap { speech.contains($0) ? $0 : nil }
            ?? speech.filter(isMultilingualSpeech).sorted().first
        return selection
    }

    /// Lower is better: the user's own choice, then the families that were measured, best first.
    private static func rank(_ id: String, preferred: String?) -> Int {
        if id == preferred { return 0 }
        let name = id.lowercased()
        return 1 + (measured.firstIndex { name.contains($0) } ?? measured.count)
    }

    /// A measured family that compares a question with passages of text, so Knowledge can use it to
    /// search (Mistral's picture-and-caption model cannot).
    static func readsText(_ id: String) -> Bool {
        let name = id.lowercased()
        return measured.contains { name.contains($0) } && KnowledgeEmbeddingProfile.profile(for: id).document != nil
    }

    /// Embedding families in order of preference, by the measurement in scripts/benchmarks/knowledge.
    private static let measured = [
        "qwen3-vl-embedding-2b", "qwen3-vl-embedding", "harrier", "qwen3-embedding", "octen-embedding", "nemotron-3-embed",
        "mistral-multimodal-embed",
    ]

    /// A reranker that also judges pictures goes before one that reads text only; smaller before larger.
    private static func rerankerRank(_ id: String) -> Int {
        let name = id.lowercased()
        return (name.contains("-vl-") ? 0 : 2) + (name.contains("2b") ? 0 : 1)
    }

    /// The user's files are Dutch as often as English, so a speech model that only knows English is not used.
    private static func isMultilingualSpeech(_ id: String) -> Bool {
        let name = id.lowercased()
        return name.contains("whisper") && !name.contains("distil") && !name.hasSuffix(".en") && !name.contains(".en-")
    }
}
