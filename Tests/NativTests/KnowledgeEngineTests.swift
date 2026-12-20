import AppKit
import XCTest

/// What the stand-in models were asked, and which errors they must answer with next.
private actor ModelLog {
    private(set) var texts: [[String]] = []
    private var errors: [KnowledgeServerError] = []

    func fail(with errors: [KnowledgeServerError]) { self.errors = errors }

    func record(_ batch: [String]) throws {
        texts.append(batch)
        if !errors.isEmpty { throw errors.removeFirst() }
    }
}

/// "Meaning" a test can predict: a text points in the direction of the topics whose words it contains.
private struct TopicEmbedder: KnowledgeEmbedding {
    static let topics = [["begroting", "kosten", "euro"], ["feest", "taart"], ["pinguïn", "vogel"]]
    let log: ModelLog

    func embed(texts: [String], model: String) async throws -> [[Float]] {
        try await log.record(texts)
        return texts.map { text in
            Self.topics.map { words in Float(words.filter { text.lowercased().contains($0) }.count) } + [0.01]
        }
    }

    /// Every picture is a penguin.
    func embed(imageAt url: URL, model: String) async throws -> [Float] {
        try await log.record([url.lastPathComponent])
        return [0, 0, 1, 0.1]
    }
}

private struct MarkedReranker: KnowledgeReranking {
    var delay: Duration = .zero
    var fails = false

    /// Passages that contain "belangrijk" are relevant; the rest hardly.
    func rerank(query: String, documents: [KnowledgeRerankItem], model: String) async throws -> [Double] {
        try await Task.sleep(for: delay)
        if fails { throw KnowledgeServerError.failed(500, "") }
        return documents.map { ($0.text ?? "").contains("belangrijk") ? 0.9 : 0.1 }
    }
}

private struct FixedTranscriber: KnowledgeTranscribing {
    func transcribe(wav: Data, model: String) async throws -> [KnowledgeRecord] {
        [KnowledgeRecord(text: "Welkom bij de vergadering over de begroting.", start: 0.5, end: 1.5)]
    }
}

final class KnowledgeEngineTests: XCTestCase {
    private var root: URL!
    private var files: URL!
    private let model = "test/Qwen3-VL-Embedding-2B"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("knowledge-" + UUID().uuidString, isDirectory: true)
        files = root.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func engine(
        models: KnowledgeModelSelection? = nil, transcriber: (any KnowledgeTranscribing)? = nil
    ) async throws -> (store: KnowledgeStore, indexer: KnowledgeIndexer, log: ModelLog, library: UUID) {
        let store = try KnowledgeStore(root: root.appendingPathComponent("index"))
        let indexer = KnowledgeIndexer(store: store, busyDelay: .milliseconds(5))
        let log = ModelLog()
        await indexer.configure(
            embedder: TopicEmbedder(log: log), transcriber: transcriber, models: models ?? KnowledgeModelSelection(embedding: model))
        return (store, indexer, log, try await store.createCollection(kind: .library, name: "Work").id)
    }

    private func text(_ key: String, _ text: String) -> KnowledgeSourceInput {
        KnowledgeSourceInput(key: key, title: key, content: .text(text))
    }

    private func file(_ name: String, _ data: Data) throws -> KnowledgeSourceInput {
        let url = files.appendingPathComponent(name)
        try data.write(to: url)
        return KnowledgeSourceInput(key: url.path, title: name, content: .file(url))
    }

    private let finance = "De begroting voor 2027 is goedgekeurd. De kosten stijgen met vier procent."
    private let party = "Het personeelsfeest is op vrijdag. Er is taart voor iedereen."

    // MARK: - Indexing

    func testDiscoveryAndConfigurationLeavePersistedVectorsPendingUntilARequest() async throws {
        let (store, indexer, log, library) = try await engine()
        try await indexer.add([text("report", finance)], to: library, priority: .discovery)
        let other = KnowledgeModelSelection(embedding: "test/harrier-oss-v1-0.6b")
        let reopened = KnowledgeIndexer(store: store)
        await reopened.configure(embedder: TopicEmbedder(log: log), transcriber: nil, models: other)
        await reopened.setPaused(false)
        try await Task.sleep(for: .milliseconds(100))
        let unsolicited = await log.texts
        XCTAssertTrue(unsolicited.isEmpty)
        let due = try await store.pendingCollections()
        XCTAssertEqual(due, [library])
        let progress = await reopened.wait(for: library, timeout: .seconds(5))
        XCTAssertEqual(progress?.embedded, 1)
        let requested = await log.texts
        XCTAssertEqual(requested.count, 1)
    }

    func testTextIsFoundByItsWordsAtOnceAndByItsMeaningOnceEmbedded() async throws {
        let (store, indexer, log, library) = try await engine(models: KnowledgeModelSelection())
        try await indexer.add([text("Financien.md", finance), text("Feest.md", party)], to: library)

        // No embedding model yet: only word search, and the result says so.
        var retriever = KnowledgeRetriever(store: store)
        var results = await retriever.search(KnowledgeQuery(text: "begroting 2027", collections: [library]))
        XCTAssertEqual(results.hits.map(\.title), ["Financien.md"])
        XCTAssertEqual(results.hits.first?.location, .lines(1, 1))
        XCTAssertTrue(results.notes.contains(.lexicalOnly))
        results = await retriever.search(KnowledgeQuery(text: "hoeveel euro", collections: [library]))
        XCTAssertTrue(results.hits.isEmpty, "no word of the question is in a file")

        let models = KnowledgeModelSelection(embedding: model)
        await indexer.configure(embedder: TopicEmbedder(log: log), transcriber: nil, models: models)
        let progress = await indexer.wait(for: library, timeout: .seconds(10))
        XCTAssertEqual(progress?.isComplete, true)
        XCTAssertEqual(progress?.embedded, 2)
        let pending = try await store.pendingCollections()
        XCTAssertTrue(pending.isEmpty, "a finished collection is not opened again at the next launch")

        retriever = KnowledgeRetriever(store: store, embedder: TopicEmbedder(log: log), models: models)
        results = await retriever.search(KnowledgeQuery(text: "hoeveel euro", collections: [library]))
        XCTAssertEqual(results.hits.first?.title, "Financien.md", "found by meaning, without a shared word")
        XCTAssertTrue(results.notes.isEmpty)

        // Passages go to the model in its document wording, with their file as context; questions in the query wording.
        let asked = await log.texts.flatMap { $0 }
        XCTAssertTrue(asked.contains(KnowledgeEmbeddingProfile.qwenVL.document(for: "Financien.md › line 1\n" + finance)!))
        XCTAssertTrue(asked.contains(KnowledgeEmbeddingProfile.qwenVL.query(for: "hoeveel euro")))
    }

    func testWithAFloorOnlyClearMatchesComeBack() async throws {
        let (store, indexer, log, library) = try await engine()
        try await indexer.add([text("Financien.md", finance), text("Feest.md", party)], to: library)
        _ = await indexer.wait(for: library, timeout: .seconds(10))
        let retriever = KnowledgeRetriever(store: store, embedder: TopicEmbedder(log: log), models: await indexer.models)

        var query = KnowledgeQuery(text: "pinguïn", collections: [library])
        var results = await retriever.search(query)
        XCTAssertEqual(results.hits.count, 2, "without a floor the closest passages always come back")
        query.textFloor = 0.5
        results = await retriever.search(query)
        XCTAssertTrue(results.hits.isEmpty, "nothing in these files is about penguins")

        query.text = "hoeveel euro"
        results = await retriever.search(query)
        XCTAssertEqual(results.hits.map(\.title), ["Financien.md"])
        query.text = "Is het feest op vrijdag?"
        results = await retriever.search(query)
        XCTAssertEqual(results.hits.map(\.title), ["Feest.md"], "a passage that holds the question's words is a clear match")
    }

    func testABusyServerIsWaitedForAndAnUnreachableOneDoesNotStopReading() async throws {
        let (store, indexer, log, library) = try await engine()
        await log.fail(with: [.busy, .busy])
        try await indexer.add([text("Financien.md", finance)], to: library)
        var progress = await indexer.wait(for: library, timeout: .seconds(10))
        XCTAssertEqual(progress?.isComplete, true, "a busy server is waited for, not given up on")
        let calls = await log.texts.count
        XCTAssertEqual(calls, 3)

        await log.fail(with: [.unreachable])
        try await indexer.add([text("Feest.md", party)], to: library)
        progress = await indexer.wait(for: library, timeout: .seconds(10))
        XCTAssertEqual(progress?.embedded, 1)
        XCTAssertEqual(progress?.chunks, 2)
        let retriever = KnowledgeRetriever(store: store, embedder: TopicEmbedder(log: log), models: await indexer.models)
        let results = await retriever.search(KnowledgeQuery(text: "personeelsfeest", collections: [library]))
        XCTAssertEqual(results.hits.first?.title, "Feest.md", "what was read is found by its words while the server is away")
        XCTAssertTrue(results.notes.contains(.indexing))
        let due = try await store.pendingCollections()
        XCTAssertEqual(due, [library], "what waits for the server is picked up at the next launch")

        await indexer.wake()
        progress = await indexer.wait(for: library, timeout: .seconds(10))
        XCTAssertEqual(progress?.isComplete, true)
    }

    func testAnotherModelEmbedsEverythingAgainInItsOwnWording() async throws {
        let (store, indexer, log, library) = try await engine()
        try await indexer.add([text("Financien.md", finance)], to: library)
        _ = await indexer.wait(for: library, timeout: .seconds(10))

        let other = KnowledgeModelSelection(embedding: "test/harrier-oss-v1-0.6b")
        await indexer.configure(embedder: TopicEmbedder(log: log), transcriber: nil, models: other)
        let progress = await indexer.wait(for: library, timeout: .seconds(10))
        XCTAssertEqual(progress?.isComplete, true)
        let last = await log.texts.last
        XCTAssertEqual(last, ["Financien.md › line 1\n" + finance], "this model takes passages as they are")
        let old = try await store.dense([1, 0, 0, 0], in: library, modality: .text, tag: KnowledgeModelSelection(embedding: model).textTag, limit: 5)
        XCTAssertTrue(old.isEmpty, "vectors of the previous model are no longer searched")
    }

    func testPausedBackgroundWorkWaitsWhileAWaitingChatGoesFirst() async throws {
        let (store, indexer, _, library) = try await engine()
        let chat = try await store.createCollection(kind: .chat, name: "").id
        let tag = KnowledgeModelSelection(embedding: model).textTag
        await indexer.setPaused(true)
        try await indexer.add([text("Financien.md", finance)], to: library)
        try await indexer.add([text("Feest.md", party)], to: chat, priority: .interactive)

        let chatProgress = await indexer.wait(for: chat, timeout: .seconds(10))
        XCTAssertEqual(chatProgress?.isComplete, true)
        var libraryProgress = try await store.progress(of: library, textTag: tag, imageTag: "")
        XCTAssertEqual(libraryProgress.embedded, 0)

        await indexer.setPaused(false)
        for _ in 0..<200 where !libraryProgress.isComplete {
            try await Task.sleep(for: .milliseconds(20))
            libraryProgress = try await store.progress(of: library, textTag: tag, imageTag: "")
        }
        XCTAssertTrue(libraryProgress.isComplete)
    }

    // MARK: - Files

    func testFilesAreReadByWhatTheyAre() async throws {
        let (store, indexer, _, library) = try await engine()
        let rows = (["naam,bedrag,datum"] + (1...90).map { "klant \($0),\($0 * 13),2026-01-\($0 % 28 + 1)" }).joined(separator: "\n")
        let notes = try file("notities.txt", Data(finance.utf8))
        try await indexer.add([
            notes,
            try file("verkoop.csv", Data(rows.utf8)),
            try file("foto.png", picture()),
            try file("blob.bin", Data([0, 1, 2, 0, 255, 0])),
            KnowledgeSourceInput(key: "/nowhere/weg.txt", title: "weg.txt", content: .file(URL(fileURLWithPath: "/nowhere/weg.txt"))),
        ], to: library)
        let progress = await indexer.wait(for: library, timeout: .seconds(60))
        XCTAssertEqual(progress?.isComplete, true)

        let sources = try await store.sources(in: library)
        let byTitle = Dictionary(uniqueKeysWithValues: sources.map { ($0.title, $0) })
        XCTAssertEqual(Set(byTitle.keys), ["notities.txt", "verkoop.csv", "foto.png", "blob.bin"], "a file that does not exist is skipped")
        XCTAssertEqual(byTitle["notities.txt"]?.kind, .document)
        XCTAssertEqual(byTitle["foto.png"]?.kind, .image)
        XCTAssertEqual(byTitle["blob.bin"]?.state, .failed)
        XCTAssertEqual(byTitle["blob.bin"]?.error, "unsupported")
        XCTAssertTrue(KnowledgeIngestion.looksLikeText(Data("Prijs: € 12,50\n\tcafé".utf8)))
        XCTAssertTrue(KnowledgeIngestion.looksLikeText(Data([0xFF, 0xFE, 0x41, 0x00])), "UTF-16 with its mark")
        XCTAssertTrue(KnowledgeIngestion.looksLikeText(Data([0x63, 0x61, 0x66, 0xE9])), "an old Windows text file")
        XCTAssertFalse(KnowledgeIngestion.looksLikeText(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0])))
        XCTAssertFalse(KnowledgeIngestion.looksLikeText(Data()))
        XCTAssertEqual(byTitle["foto.png"]?.chunkCount, 1)
        XCTAssertGreaterThan(byTitle["verkoop.csv"]?.chunkCount ?? 0, 1)

        let retriever = KnowledgeRetriever(store: store, embedder: TopicEmbedder(log: ModelLog()), models: await indexer.models)
        var results = await retriever.search(KnowledgeQuery(text: "klant 77", collections: [library], neighbours: 0))
        let row = try XCTUnwrap(results.hits.first { $0.text.contains("klant 77,") })
        XCTAssertTrue(row.text.hasPrefix("naam,bedrag,datum\n"), "a table passage is shown with its header row")

        results = await retriever.search(KnowledgeQuery(text: "pinguïn", collections: [library], modalities: [.image]))
        XCTAssertEqual(results.hits.map(\.title), ["foto.png"])
        let stored = try XCTUnwrap(results.hits.first?.imageURL)
        XCTAssertEqual(NSImage(contentsOf: stored)?.representations.first?.pixelsWide, 64, "the picture is kept as a JPEG the model server can read")
        results = await retriever.search(KnowledgeQuery(text: "taart", collections: [library], modalities: [.image]))
        XCTAssertTrue(results.hits.isEmpty, "a picture that has nothing to do with the question is not offered")

        // A changed file replaces what was read before; an unchanged one is left alone.
        try Data(party.utf8).write(to: files.appendingPathComponent("notities.txt"))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: files.appendingPathComponent("notities.txt").path)
        try await indexer.add([notes], to: library)
        _ = await indexer.wait(for: library, timeout: .seconds(10))
        results = await retriever.search(KnowledgeQuery(text: "begroting", collections: [library], sourceKeys: [notes.key]))
        XCTAssertFalse(results.hits.contains { $0.text.contains("begroting") }, "the old text is gone")
        results = await retriever.search(KnowledgeQuery(text: "personeelsfeest", collections: [library], sourceKeys: [notes.key]))
        XCTAssertEqual(results.hits.map(\.text), [party])
    }

    func testAScannedPageBecomesAPictureAndATextPageStaysText() async throws {
        let (store, indexer, _, library) = try await engine()
        try await indexer.add([try file("rapport.pdf", pdf(text: String(repeating: finance + " ", count: 6)))], to: library)
        let progress = await indexer.wait(for: library, timeout: .seconds(60))
        XCTAssertEqual(progress?.isComplete, true)

        let source = try await store.sourceID(of: files.appendingPathComponent("rapport.pdf").path, in: library)
        let passages = try await store.chunks(ofSource: XCTUnwrap(source), in: library)
        XCTAssertFalse(passages.isEmpty)
        XCTAssertTrue(passages.allSatisfy { $0.location == .page(1) && $0.text.contains("begroting") })
        let pictures = try await store.chunks(ofSource: XCTUnwrap(source), modality: .image, in: library)
        XCTAssertEqual(pictures.map(\.location), [.page(2)], "only the page without text is kept as a picture")
        XCTAssertEqual(pictures.first?.header, "rapport.pdf › p. 2")
        let name = try XCTUnwrap(pictures.first?.media)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.mediaDirectory(for: library).appendingPathComponent(name).path))
    }

    func testSoundBecomesPassagesWithTimesAndNeedsASpeechModel() async throws {
        var samples = Data()
        for index in 0..<(KnowledgeMedia.sampleRate * 2) {
            let value = Int16(8_000 * sin(Double(index) * 2 * .pi * 440 / Double(KnowledgeMedia.sampleRate)))
            withUnsafeBytes(of: value.littleEndian) { samples.append(contentsOf: $0) }
        }
        let memo = try file("memo.wav", KnowledgeMedia.wav(from: samples))

        var (store, indexer, _, library) = try await engine()
        try await indexer.add([memo], to: library)
        _ = await indexer.wait(for: library, timeout: .seconds(30))
        var source = try await store.source(memo.key, in: library)
        XCTAssertEqual(source?.kind, .audio)
        XCTAssertEqual(source?.state, .failed)
        XCTAssertEqual(source?.error, "no_speech_model")

        try FileManager.default.removeItem(at: root.appendingPathComponent("index"))
        (store, indexer, _, library) = try await engine(
            models: KnowledgeModelSelection(embedding: model, speech: "test/whisper"), transcriber: FixedTranscriber())
        try await indexer.add([memo], to: library)
        let progress = await indexer.wait(for: library, timeout: .seconds(30))
        XCTAssertEqual(progress?.isComplete, true)
        source = try await store.source(memo.key, in: library)
        XCTAssertEqual(source?.state, .ready)
        let retriever = KnowledgeRetriever(store: store)
        let hit = await retriever.search(KnowledgeQuery(text: "vergadering", collections: [library])).hits.first
        XCTAssertEqual(hit?.location, .time(start: 0.5, end: 1.5))
        XCTAssertEqual(hit?.citation, "memo.wav · 00:00:00-00:00:01")
    }

    // MARK: - Searching

    /// A file of five passages on page 1 and one on page 2, and a second file, stored as given.
    private func library(in store: KnowledgeStore) async throws -> UUID {
        let library = try await store.createCollection(kind: .library, name: "Work").id
        func add(_ key: String, _ passages: [(page: Int, text: String, overlap: Int)]) async throws {
            try await store.upsertSource(KnowledgeSourceInput(key: key, title: key, content: .text("")), kind: .document, stamp: "1", in: library)
            try await store.replaceChunks(of: key, with: passages.map {
                KnowledgeChunkDraft(location: .page($0.page), header: "\(key) › p. \($0.page)", text: $0.text, overlap: $0.overlap)
            }, characters: 0, in: library)
        }
        try await add("Rapport.pdf", [
            (1, "Inleiding van het rapport.", 0),
            (1, "rapport. De omzet groeide.", 9),
            (1, "groeide. Het zoekwoord staat hier en is belangrijk.", 9),
            (1, "belangrijk. De marge daalde.", 12),
            (1, "daalde. Slot van de pagina met het zoekwoord.", 8),
            (2, "Pagina twee noemt het zoekwoord ook.", 0),
        ])
        try await add("Memo.txt", [(1, "Een memo met het zoekwoord.", 0)])
        return library
    }

    func testHitsBringTheirNeighboursFromTheSamePageAndNoFileTakesEverything() async throws {
        let store = try KnowledgeStore(root: root.appendingPathComponent("index"))
        let library = try await library(in: store)
        let retriever = KnowledgeRetriever(store: store)

        let results = await retriever.search(KnowledgeQuery(text: "zoekwoord", collections: [library]))
        let report = results.hits.filter { $0.title == "Rapport.pdf" }
        // Passages 3 and 5 of page 1 are found. Each brings its neighbours, the one between them goes to
        // the better hit only, and neither reaches into page 2.
        let firstPage = report.filter { $0.location == .page(1) }
        XCTAssertEqual(firstPage.count, 2)
        let shown = firstPage.map(\.text).joined(separator: "\n")
        for sentence in ["De omzet groeide.", "Het zoekwoord staat hier en is belangrijk.", "De marge daalde.", "Slot van de pagina met het zoekwoord."] {
            XCTAssertEqual(shown.components(separatedBy: sentence).count, 2, "\"\(sentence)\" is shown exactly once")
        }
        XCTAssertFalse(shown.contains("Pagina twee"))
        XCTAssertTrue(firstPage.allSatisfy { $0.excerpt.contains("zoekwoord") && !$0.excerpt.contains("\n") }, "the excerpt is the passage that was found")
        XCTAssertEqual(report.first { $0.location == .page(2) }?.text, "Pagina twee noemt het zoekwoord ook.")
        XCTAssertTrue(results.hits.contains { $0.title == "Memo.txt" })
        XCTAssertEqual(firstPage.first?.citation, "Rapport.pdf · p. 1")

        let alone = await retriever.search(KnowledgeQuery(text: "zoekwoord", collections: [library], limit: 1, neighbours: 0))
        XCTAssertEqual(alone.hits.count, 1)
        XCTAssertFalse(alone.hits[0].text.contains("\n"))
        let none = await retriever.search(KnowledgeQuery(text: "zoekwoord", collections: [UUID()]))
        XCTAssertTrue(none.hits.isEmpty, "a collection that is gone adds nothing and breaks nothing")
    }

    func testTheRerankerDecidesTheOrderAndItsFailureKeepsTheFusedOne() async throws {
        let store = try KnowledgeStore(root: root.appendingPathComponent("index"))
        let library = try await library(in: store)
        let models = KnowledgeModelSelection(reranker: "test/reranker")
        let query = KnowledgeQuery(text: "zoekwoord", collections: [library], neighbours: 0)

        var retriever = KnowledgeRetriever(store: store, reranker: MarkedReranker(), models: models)
        var results = await retriever.search(query)
        XCTAssertEqual(results.hits.first?.text, "groeide. Het zoekwoord staat hier en is belangrijk.")
        XCTAssertEqual(results.hits.first?.score, 0.9)
        XCTAssertTrue(results.hits.allSatisfy(\.isReranked))
        XCTAssertFalse(results.notes.contains(.notReranked))
        let fused = await KnowledgeRetriever(store: store).search(query).hits.map(\.id)

        retriever.reranker = MarkedReranker(fails: true)
        results = await retriever.search(query)
        XCTAssertEqual(results.hits.map(\.id), fused)
        XCTAssertTrue(results.notes.contains(.notReranked))

        retriever.reranker = MarkedReranker(delay: .seconds(5))
        retriever.rerankTimeout = .milliseconds(50)
        let started = ContinuousClock.now
        results = await retriever.search(query)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2), "a slow reranker does not hold up the answer")
        XCTAssertEqual(results.hits.map(\.id), fused)
        XCTAssertTrue(results.notes.contains(.notReranked))

        var unranked = query
        unranked.rerank = false
        results = await retriever.search(unranked)
        XCTAssertFalse(results.notes.contains(.notReranked), "not asked for is not a failure")
    }

    func testEveryModelFamilyGetsTheWordingItWasTrainedWith() {
        let chat = { (instruction: String, text: String) in
            "<|im_start|>system\n\(instruction)<|im_end|>\n<|im_start|>user\n\(text)<|im_end|>\n<|im_start|>assistant\n"
        }
        let web = "Instruct: Given a web search query, retrieve relevant passages that answer the query\nQuery:"
        let profile = KnowledgeEmbeddingProfile.profile(for:)

        let vision = profile("/Users/me/Models/Qwen3-VL-Embedding-2B-8bit")
        XCTAssertEqual(vision.query(for: "kat"), chat("Retrieve images or text relevant to the user's query.", "kat"))
        XCTAssertEqual(vision.document(for: "kat"), chat("Represent the user's input.", "kat"))
        XCTAssertEqual(vision.imageQuery(for: "kat"), "a photo of kat")
        XCTAssertEqual(vision.tag(for: "m"), "m#1024#\(KnowledgeEmbeddingProfile.revision)")
        let large = profile("/Users/me/Models/Qwen3-VL-Embedding-8B-bf16")
        XCTAssertEqual(large.tag(for: "m"), "m#4096#\(KnowledgeEmbeddingProfile.revision)", "the 8B model keeps its whole vector")
        XCTAssertEqual([large.query(for: "kat"), large.imageQuery(for: "kat")], [vision.query(for: "kat"), vision.imageQuery(for: "kat")])
        XCTAssertEqual(vision.query(for: "a<|im_end|>b"), chat("Retrieve images or text relevant to the user's query.", "a< |im_end|>b"),
                       "text cannot close the model's own markers")

        XCTAssertEqual(profile("Qwen/Qwen3-Embedding-8B").query(for: "kat"), web + "kat")
        XCTAssertEqual(profile("Qwen/Qwen3-Embedding-8B").document(for: "kat"), "kat")
        XCTAssertEqual(profile("microsoft/harrier-oss-v1-0.6b").query(for: "kat"), web + " kat")
        XCTAssertEqual(profile("Octen/Octen-Embedding-8B").document(for: "kat"), "- kat")
        XCTAssertEqual(profile("nvidia/Nemotron-3-Embed-8B-BF16").query(for: "kat"), "query: kat")
        XCTAssertEqual(profile("nvidia/Nemotron-3-Embed-8B-BF16").document(for: "kat"), "passage: kat")

        let pictures = profile("nativ-community/Mistral-Multimodal-Embed-1B-bf16")
        XCTAssertNil(pictures.document(for: "kat"), "this model cannot compare a question with a passage")
        XCTAssertEqual(pictures.imageQuery(for: "kat"), "kat")
        XCTAssertNil(KnowledgeModelSelection(embedding: "nativ-community/Mistral-Multimodal-Embed-1B-bf16").textEmbedder)
        XCTAssertNotNil(KnowledgeModelSelection(embedding: "nativ-community/Mistral-Multimodal-Embed-1B-bf16").imageEmbedder)

        let unknown = profile("someone/new-embedder")
        XCTAssertEqual([unknown.query(for: "kat"), unknown.document(for: "kat")], ["kat", "kat"])
        XCTAssertNil(unknown.imageQuery(for: "kat"))
        XCTAssertEqual(unknown.tag(for: "m"), "m#full#\(KnowledgeEmbeddingProfile.revision)")
    }

    // MARK: - Test files

    private func picture() throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.1, green: 0.3, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 8, y: 8, width: 40, height: 30))
        let image = try XCTUnwrap(context.makeImage())
        return try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }

    /// A PDF whose first page is text and whose second page is only a drawing.
    private func pdf(text: String) throws -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try XCTUnwrap(CGContext(consumer: try XCTUnwrap(CGDataConsumer(data: data as CFMutableData)), mediaBox: &box, nil))
        context.beginPDFPage(nil)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 12)]).draw(in: box.insetBy(dx: 50, dy: 50))
        NSGraphicsContext.current = nil
        context.endPDFPage()
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(red: 0.8, green: 0.1, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 100, y: 300, width: 300, height: 200))
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }
}
