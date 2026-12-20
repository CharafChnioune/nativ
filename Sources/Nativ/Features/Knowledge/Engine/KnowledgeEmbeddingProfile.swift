import Foundation

/// How one family of embedding models wants its input worded.
///
/// The server embeds exactly the string it is given, so the wording a model was trained with is added here.
/// Every string must stay identical to PROFILES in scripts/benchmarks/knowledge/measure.py, where it was measured;
/// the numbers are in scripts/benchmarks/knowledge/m0-evidence.json.
struct KnowledgeEmbeddingProfile: Equatable, Sendable {
    /// A question that is compared with passages of text. `{}` stands for the text.
    var query = "{}"
    /// A passage of text. `nil` when the model cannot compare a question with a passage.
    var document: String? = "{}"
    /// A question that is compared with pictures. `nil` when the model takes no pictures.
    var imageQuery: String? = nil
    /// The size vectors are cut to before they are stored. `nil` keeps them whole.
    var dimensions: Int? = nil
    /// A picture scoring below this is not a candidate. Without it the best picture of a library would
    /// rank high for every question, however unrelated.
    var imageFloor: Float = 0

    func query(for text: String) -> String { Self.fill(query, with: text) }
    func document(for text: String) -> String? { document.map { Self.fill($0, with: text) } }
    func imageQuery(for text: String) -> String? { imageQuery.map { Self.fill($0, with: text) } }

    /// Names the vectors a model makes under this profile. A passage is embedded again when its tag differs,
    /// so `revision` goes up whenever a wording above changes.
    func tag(for model: String) -> String {
        "\(model)#\(dimensions.map(String.init) ?? "full")#\(Self.revision)"
    }

    static let revision = 1

    /// The profile of a model, recognised by its name. An unknown model gets its text embedded as written.
    static func profile(for model: String) -> KnowledgeEmbeddingProfile {
        let name = (model.split(separator: "/").last.map(String.init) ?? model).lowercased()
        return families.first { name.contains($0.marker) }?.profile ?? KnowledgeEmbeddingProfile()
    }

    static let qwenVL = KnowledgeEmbeddingProfile(
        query: chat("Retrieve images or text relevant to the user's query."),
        document: chat("Represent the user's input."),
        imageQuery: "a photo of {}", dimensions: 1024, imageFloor: 0.25
    )
    /// The 8B model keeps its whole vector: the owner chose the most dimensions over a smaller index (2026-12-20).
    static let qwenVL8B: KnowledgeEmbeddingProfile = { var profile = qwenVL; profile.dimensions = 4096; return profile }()
    static let qwen = KnowledgeEmbeddingProfile(query: "Instruct: \(webSearch)\nQuery:{}", dimensions: 1024)
    static let harrier = KnowledgeEmbeddingProfile(query: "Instruct: \(webSearch)\nQuery: {}")
    static let octen = KnowledgeEmbeddingProfile(query: "Instruct: \(webSearch)\nQuery:{}", document: "- {}")
    static let nemotron = KnowledgeEmbeddingProfile(query: "query: {}", document: "passage: {}")
    /// A picture-and-caption model: it finds pictures well and cannot compare a question with a passage.
    static let mistral = KnowledgeEmbeddingProfile(document: nil, imageQuery: "{}", imageFloor: 0.16)

    private static let families: [(marker: String, profile: KnowledgeEmbeddingProfile)] = [
        ("qwen3-vl-embedding-8b", qwenVL8B), ("qwen3-vl-embedding", qwenVL), ("qwen3-embedding", qwen), ("harrier", harrier),
        ("octen-embedding", octen), ("nemotron-3-embed", nemotron), ("mistral-multimodal-embed", mistral),
    ]

    private static let webSearch = "Given a web search query, retrieve relevant passages that answer the query"

    private static func chat(_ instruction: String) -> String {
        "<|im_start|>system\n\(instruction)<|im_end|>\n<|im_start|>user\n{}<|im_end|>\n<|im_start|>assistant\n"
    }

    private static func fill(_ template: String, with text: String) -> String {
        // The text must not be able to open or close a token of the model's chat format.
        template.replacingOccurrences(of: "{}", with: text.replacingOccurrences(of: "<|", with: "< |"))
    }
}
