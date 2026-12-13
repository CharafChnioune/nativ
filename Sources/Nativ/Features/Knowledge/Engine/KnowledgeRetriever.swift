import Foundation

extension KnowledgeModelSelection {
    /// The model that embeds passages of text, with its wording.
    var textEmbedder: (model: String, profile: KnowledgeEmbeddingProfile)? {
        guard let embedding else { return nil }
        let profile = KnowledgeEmbeddingProfile.profile(for: embedding)
        return profile.document == nil ? nil : (embedding, profile)
    }

    /// The model that embeds pictures, with its wording.
    var imageEmbedder: (model: String, profile: KnowledgeEmbeddingProfile)? {
        guard let model = visualEmbedding ?? embedding else { return nil }
        let profile = KnowledgeEmbeddingProfile.profile(for: model)
        return profile.imageQuery == nil ? nil : (model, profile)
    }

    var textTag: String { textEmbedder.map { $0.profile.tag(for: $0.model) } ?? "" }
    var imageTag: String { imageEmbedder.map { $0.profile.tag(for: $0.model) } ?? "" }
}

/// Finds passages for a question: word search and vector search side by side, fused, then reranked.
/// It never fails on a missing model or a slow server: it falls back to what it has and says so in `notes`.
struct KnowledgeRetriever: Sendable {
    let store: KnowledgeStore
    var embedder: (any KnowledgeEmbedding)? = nil
    var reranker: (any KnowledgeReranking)? = nil
    var models = KnowledgeModelSelection()
    var prepareCollections: (@Sendable ([UUID]) async -> Void)?

    /// Candidates taken from each of the two text searches, and from the picture search.
    static let candidates = 50
    static let pictureCandidates = 20
    /// Next to vector search, a word match counts only when the passage contains at least this share of the question.
    static let wordCoverage = 0.5
    /// Measured: reranking the best 20 is as good as the best 30, in two thirds of the time.
    static let rerankDepth = 20
    /// Pictures cost the reranker far more than text.
    static let rerankPictures = 8
    static let perSource = 3
    /// A question waits this long for its vector, and this long for the reranker, before going on without.
    var embedTimeout: Duration = .seconds(30)
    var rerankTimeout: Duration = .seconds(15)

    func search(_ query: KnowledgeQuery) async -> KnowledgeResults {
        var results = KnowledgeResults()
        let question = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !query.collections.isEmpty, query.limit > 0 else { return results }

        await prepareCollections?(query.collections)
        let vectors = await vectors(for: question, modalities: query.modalities)
        if vectors.text == nil, vectors.image == nil { results.notes.insert(.lexicalOnly) }

        var words: [(ref: KnowledgeChunkRef, score: Double)] = []
        var passages: [(ref: KnowledgeChunkRef, score: Float)] = []
        var pictures: [(ref: KnowledgeChunkRef, score: Float)] = []
        let tokens = KnowledgeFTSQuery.tokens(of: question)
        let expression = KnowledgeFTSQuery.make(question)
        var passageCount = 0
        var tokenCounts = [Int](repeating: 0, count: tokens.count)
        for collection in query.collections {
            do {
                if let expression {
                    words += try await store.lexical(
                        expression, in: collection, limit: Self.candidates, sources: query.sourceKeys, modalities: query.modalities)
                    let frequencies = try await store.frequencies(of: tokens, in: collection)
                    passageCount += frequencies.total
                    tokenCounts = zip(tokenCounts, frequencies.matches).map(+)
                }
                if let vector = vectors.text {
                    passages += try await store.dense(
                        vector, in: collection, modality: .text, tag: models.textTag, limit: Self.candidates, floor: query.textFloor,
                        sources: query.sourceKeys)
                }
                if let vector = vectors.image {
                    pictures += try await store.dense(
                        vector, in: collection, modality: .image, tag: models.imageTag, limit: Self.pictureCandidates,
                        floor: vectors.imageFloor, sources: query.sourceKeys)
                }
                if try await !store.progress(of: collection, textTag: models.textTag, imageTag: models.imageTag).isComplete {
                    results.notes.insert(.indexing)
                }
            } catch {
                continue  // A collection deleted a moment ago has nothing to add.
            }
        }
        // Cosines of one model compare across collections; word scores nearly do, and the reranker settles the rest.
        words.sort { $0.score < $1.score }
        passages.sort { $0.score > $1.score }
        pictures.sort { $0.score > $1.score }
        var found = words.prefix(Self.candidates).map(\.ref)
        var coverage = [KnowledgeChunkRef: Double]()
        if !passages.isEmpty || query.textFloor > -.infinity {
            // Vector search judges a question asked in sentences better; only a solid word match adds to it.
            let weights = tokenCounts.map { KnowledgeFTSQuery.weight(matches: $0, of: passageCount) }
            for candidate in await load(found.map { (ref: $0, score: 0) }) {
                let chunk = candidate.chunk
                coverage[chunk.ref] = KnowledgeFTSQuery.coverage(of: tokens, weights: weights, in: chunk.header + "\n" + chunk.text)
            }
            found = found.filter { coverage[$0, default: 0] >= Self.wordCoverage }
        }
        // Text and picture ranks often tie. A partial OCR match can settle a tie without adding a vote.
        let fused = KnowledgeFusion.rank([
            found, passages.prefix(Self.candidates).map(\.ref), pictures.prefix(Self.pictureCandidates).map(\.ref),
        ], coverage: coverage)

        var ranked = await load(fused.prefix(max(Self.rerankDepth, query.limit * 4)).map { (ref: $0.id, score: $0.score) })
        if query.rerank, ranked.count > 1, let reranker, let model = models.reranker {
            if let reordered = await rerank(ranked, for: question, with: reranker, model: model) {
                ranked = reordered
            } else {
                results.notes.insert(.notReranked)
            }
        }
        let chosen = KnowledgeSelection.diversify(ranked, limit: query.limit * 2, perSource: Self.perSource) {
            "\($0.chunk.ref.collection)|\($0.chunk.sourceID)"
        }
        results.hits = Array(await hits(from: chosen, neighbours: query.neighbours).prefix(query.limit))
        return results
    }

    // MARK: - Private

    private struct Candidate: Sendable {
        var chunk: KnowledgeStoredChunk
        var source: KnowledgeSource
        var score: Double
        var isReranked = false
    }

    /// The question as unit vectors: one to compare with passages, one to compare with pictures.
    private func vectors(
        for question: String, modalities: Set<KnowledgeModality>
    ) async -> (text: [Float]?, image: [Float]?, imageFloor: Float) {
        guard let embedder else { return (nil, nil, 0) }
        let passages = modalities.contains(.text) ? models.textEmbedder : nil
        let pictures = modalities.contains(.image) ? models.imageEmbedder : nil
        let textWording = passages.map { $0.profile.query(for: question) }
        let imageWording = pictures.flatMap { $0.profile.imageQuery(for: question) }

        // A failure leaves that kind of search out and nothing else.
        func embed(_ texts: [String], _ model: String) async -> [[Float]]? {
            let vectors = try? await Self.withTimeout(embedTimeout) { try await embedder.embed(texts: texts, model: model) }
            return vectors?.count == texts.count ? vectors : nil
        }
        var text: [Float]?
        var image: [Float]?
        if let passages, let pictures, let textWording, let imageWording, passages.model == pictures.model {
            let both = await embed([textWording, imageWording], passages.model)
            text = both?[0]
            image = both?[1]
        } else {
            if let passages, let textWording { text = await embed([textWording], passages.model)?[0] }
            if let pictures, let imageWording { image = await embed([imageWording], pictures.model)?[0] }
        }
        return (
            text.flatMap { KnowledgeVectorCodec.prepared($0, dimensions: passages?.profile.dimensions) },
            image.flatMap { KnowledgeVectorCodec.prepared($0, dimensions: pictures?.profile.dimensions) },
            pictures?.profile.imageFloor ?? 0
        )
    }

    private func load(_ fused: [(ref: KnowledgeChunkRef, score: Double)]) async -> [Candidate] {
        var chunks: [KnowledgeChunkRef: KnowledgeStoredChunk] = [:]
        var sources: [UUID: [Int64: KnowledgeSource]] = [:]
        for (collection, refs) in Dictionary(grouping: fused.map(\.ref), by: \.collection) {
            guard let found = try? await store.chunks(refs.map(\.id), in: collection) else { continue }
            for chunk in found.values { chunks[chunk.ref] = chunk }
            sources[collection] = try? await store.sources(Set(found.values.map(\.sourceID)), in: collection)
        }
        return fused.compactMap { ref, score in
            guard let chunk = chunks[ref], let source = sources[ref.collection]?[chunk.sourceID] else { return nil }
            return Candidate(chunk: chunk, source: source, score: score)
        }
    }

    /// The candidates in the reranker's order, or `nil` when it failed or took too long.
    private func rerank(
        _ candidates: [Candidate], for question: String, with reranker: any KnowledgeReranking, model: String
    ) async -> [Candidate]? {
        var judged: [Candidate] = []
        var rest: [Candidate] = []
        var items: [KnowledgeRerankItem] = []
        var pictureCount = 0
        for candidate in candidates {
            let chunk = candidate.chunk
            var item: KnowledgeRerankItem?
            if judged.count < Self.rerankDepth {
                if chunk.modality == .image, let media = chunk.media, pictureCount < Self.rerankPictures {
                    pictureCount += 1
                    item = KnowledgeRerankItem(
                        text: chunk.text.isEmpty ? nil : String(chunk.text.prefix(500)),
                        image: store.mediaDirectory(for: chunk.ref.collection).appendingPathComponent(media))
                } else if chunk.modality == .text, !chunk.text.isEmpty {
                    item = KnowledgeRerankItem(text: Self.title(of: chunk) + "\n" + chunk.text)
                }
            }
            if let item {
                judged.append(candidate)
                items.append(item)
            } else {
                rest.append(candidate)
            }
        }
        let documents = items
        guard !documents.isEmpty, let scores = try? await Self.withTimeout(rerankTimeout, {
            try await reranker.rerank(query: question, documents: documents, model: model)
        }), scores.count == judged.count else { return nil }
        for index in judged.indices {
            judged[index].score = scores[index]
            judged[index].isReranked = true
        }
        // Equal scores keep the fused order.
        return judged.enumerated().sorted { ($0.element.score, $1.offset) > ($1.element.score, $0.offset) }.map(\.element) + rest
    }

    private func hits(from chosen: [Candidate], neighbours: Int) async -> [KnowledgeHit] {
        struct Window {
            var best: Candidate
            var chunks: [KnowledgeStoredChunk]
        }
        var windows: [Window] = []
        /// Per file, the passages that are already part of a hit: no text is shown twice.
        var shown: [String: Set<Int>] = [:]
        for candidate in chosen {
            let chunk = candidate.chunk
            let file = "\(chunk.ref.collection)|\(chunk.sourceID)"
            guard chunk.modality == .text else {
                windows.append(Window(best: candidate, chunks: [chunk]))
                continue
            }
            // A passage that already came along as the neighbour of a better one adds nothing.
            if shown[file]?.contains(chunk.ordinal) == true { continue }
            var run = ArraySlice([chunk])
            if neighbours > 0, let around = try? await store.chunks(
                ofSource: chunk.sourceID, ordinals: max(0, chunk.ordinal - neighbours)...(chunk.ordinal + neighbours), in: chunk.ref.collection
            ), let center = around.firstIndex(where: { $0.ref == chunk.ref }) {
                run = KnowledgeSelection.run(around: center, in: around) { Self.inSamePart($0.location, chunk.location) }
                // A hit keeps its own neighbours and never grows into a neighbouring hit, so the best
                // passages stay apart and in order instead of melting into one long stretch.
                while let first = run.first, first.ref != chunk.ref, shown[file]?.contains(first.ordinal) == true { run = run.dropFirst() }
                while let last = run.last, last.ref != chunk.ref, shown[file]?.contains(last.ordinal) == true { run = run.dropLast() }
            }
            shown[file, default: []].formUnion(run.map(\.ordinal))
            windows.append(Window(best: candidate, chunks: Array(run)))
        }
        return windows.map { window in
            let chunk = window.best.chunk
            let source = window.best.source
            let first = window.chunks.first ?? chunk
            let last = window.chunks.last ?? chunk
            var text = window.chunks.enumerated()
                .map { $0.offset == 0 ? $0.element.text : String($0.element.text.dropFirst($0.element.overlap)) }
                .joined(separator: "\n")
            // A table passage is unreadable without its header row, which is kept beside the text.
            if let row = first.header.split(separator: "\n", maxSplits: 1).dropFirst().first, !text.hasPrefix(row) {
                text = row + "\n" + text
            }
            let speakers = window.chunks.compactMap(\.speaker).flatMap { $0.components(separatedBy: ", ") }
            return KnowledgeHit(
                id: "\(chunk.ref.collection.uuidString)|\(chunk.ref.id)",
                collection: chunk.ref.collection,
                sourceKey: source.key,
                title: source.title,
                kind: source.kind,
                path: source.path,
                metadata: source.metadata,
                modality: chunk.modality,
                location: Self.span(from: first.location, to: last.location),
                speaker: speakers.isEmpty ? nil : speakers.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.joined(separator: ", "),
                text: text,
                excerpt: String(chunk.text.dropFirst(chunk.overlap)),
                imageURL: chunk.media.map { store.mediaDirectory(for: chunk.ref.collection).appendingPathComponent($0) },
                score: window.best.score,
                isReranked: window.best.isReranked
            )
        }
    }

    /// "Report.pdf › p. 12": the first line of a passage's header.
    private static func title(of chunk: KnowledgeStoredChunk) -> String {
        String(chunk.header.split(separator: "\n", maxSplits: 1).first ?? "")
    }

    /// Whether two passages may be shown as one: never across pages, slides, cells or chapters,
    /// so that a citation points at one place.
    private static func inSamePart(_ first: KnowledgeLocation, _ second: KnowledgeLocation) -> Bool {
        switch (first, second) {
        case (.lines, .lines), (.time, .time), (.whole, .whole): true
        case (.page(let a), .page(let b)), (.slide(let a), .slide(let b)): a == b
        case (.named(let a), .named(let b)): a == b
        default: false
        }
    }

    private static func span(from first: KnowledgeLocation, to last: KnowledgeLocation) -> KnowledgeLocation {
        switch (first, last) {
        case (.lines(let start, _), .lines(_, let end)): .lines(start, end)
        case (.time(let start, _), .time(_, let end)): .time(start: start, end: end)
        default: first
        }
    }

    private static func withTimeout<T: Sendable>(
        _ limit: Duration, _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask(operation: work)
            group.addTask {
                try await Task.sleep(for: limit)
                throw CancellationError()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}
