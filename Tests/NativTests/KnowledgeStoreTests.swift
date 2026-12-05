import XCTest

final class KnowledgeStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("knowledge-" + UUID().uuidString, isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func input(_ key: String, title: String = "Doc.pdf") -> KnowledgeSourceInput {
        KnowledgeSourceInput(key: key, title: title, metadata: ["author": "Sam"], content: .file(URL(fileURLWithPath: "/files/" + key)))
    }

    private func drafts(_ texts: [String], title: String = "Doc.pdf") -> [KnowledgeChunkDraft] {
        texts.enumerated().map { KnowledgeChunkDraft(location: .page($0 + 1), header: "\(title) › p. \($0 + 1)", text: $1) }
    }

    private func library(in store: KnowledgeStore) async throws -> UUID {
        try await store.createCollection(kind: .library, name: "Work").id
    }

    func testCollectionsAreCreatedOnceAndDeletedWithTheirFolder() async throws {
        let store = try KnowledgeStore(root: root)
        let chat = UUID()
        let created = try await store.createCollection(id: chat, kind: .chat, name: "")
        let again = try await store.createCollection(id: chat, kind: .library, name: "Other")
        XCTAssertEqual(again, created, "a chat keeps the collection it already has")
        try await store.renameCollection(chat, to: "Renamed")
        let listed = try await store.collections()
        XCTAssertEqual(listed.map(\.name), ["Renamed"])

        let folder = root.appendingPathComponent("Collections/\(chat.uuidString)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("index.sqlite").path))

        try await store.deleteCollection(chat)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "nothing of a deleted chat stays on disk")
        let gone = try await store.collection(chat)
        XCTAssertNil(gone)
        do {
            _ = try await store.sources(in: chat)
            XCTFail("a deleted collection cannot be used")
        } catch {
            XCTAssertEqual(error as? KnowledgeError, .collectionNotFound(chat))
        }
    }

    func testTheStampDecidesWhetherAFileIsReadAgain() async throws {
        let store = try KnowledgeStore(root: root)
        let collection = try await library(in: store)

        var mustRead = try await store.upsertSource(input("a.pdf"), kind: .document, stamp: "v1", in: collection)
        XCTAssertTrue(mustRead)
        var source = try await store.source("a.pdf", in: collection)
        XCTAssertEqual(source?.state, .pending)
        XCTAssertEqual(source?.metadata, ["author": "Sam"])
        XCTAssertEqual(source?.path, "/files/a.pdf")

        try await store.replaceChunks(of: "a.pdf", with: drafts(["first version about tulips"]), characters: 26, in: collection)
        mustRead = try await store.upsertSource(input("a.pdf"), kind: .document, stamp: "v1", in: collection)
        XCTAssertFalse(mustRead, "an unchanged file is not read again")
        source = try await store.source("a.pdf", in: collection)
        XCTAssertEqual(source?.state, .ready)
        XCTAssertEqual(source?.chunkCount, 1)
        XCTAssertEqual(source?.characters, 26)

        mustRead = try await store.upsertSource(input("a.pdf"), kind: .document, stamp: "v2", in: collection)
        XCTAssertTrue(mustRead)
        var pending = try await store.pendingSources(in: collection, kinds: [.document])
        XCTAssertEqual(pending.map(\.key), ["a.pdf"])
        pending = try await store.pendingSources(in: collection, kinds: [.image, .video])
        XCTAssertTrue(pending.isEmpty)
        var hits = try await store.lexical("\"tulips\"", in: collection, limit: 5)
        XCTAssertEqual(hits.count, 1, "the old text stays searchable until the new text replaces it")

        // What was read from the old version is not stored once the file has changed again.
        let media = store.mediaDirectory(for: collection)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try Data([1]).write(to: media.appendingPathComponent("late.jpg"))
        var late = drafts(["read from the first version"])
        late.append(KnowledgeChunkDraft(modality: .image, location: .page(1), text: "", media: "late.jpg"))
        try await store.replaceChunks(of: "a.pdf", with: late, characters: 27, stamp: "v1", in: collection)
        hits = try await store.lexical("\"tulips\"", in: collection, limit: 5)
        XCTAssertEqual(hits.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: media.appendingPathComponent("late.jpg").path))

        try await store.replaceChunks(
            of: "a.pdf", with: drafts(["second version about roses"]), characters: 26, note: "no_speech_model", stamp: "v2", in: collection)
        hits = try await store.lexical("\"tulips\"", in: collection, limit: 5)
        XCTAssertTrue(hits.isEmpty)
        source = try await store.source("a.pdf", in: collection)
        XCTAssertEqual(source?.state, .ready)
        XCTAssertEqual(source?.error, "no_speech_model", "a note says why a ready source is only partly indexed")
        XCTAssertEqual(source?.stamp, "v2")

        // A file that disappears and comes back unchanged is usable again at once.
        try await store.setState(.missing, of: "a.pdf", in: collection)
        mustRead = try await store.upsertSource(input("a.pdf"), kind: .document, stamp: "v2", in: collection)
        XCTAssertFalse(mustRead)
        source = try await store.source("a.pdf", in: collection)
        XCTAssertEqual(source?.state, .ready)

        try await store.setState(.failed, error: "password", of: "a.pdf", in: collection)
        mustRead = try await store.upsertSource(input("a.pdf"), kind: .document, stamp: "v2", in: collection)
        XCTAssertFalse(mustRead, "a file that failed is not retried on every scan")
        let retried = try await store.retryFailedSources(in: collection)
        XCTAssertEqual(retried, 1)
        source = try await store.source("a.pdf", in: collection)
        XCTAssertEqual(source?.state, .pending)
        XCTAssertEqual(source?.error, "")
    }

    func testWordSearchRanksFiltersAndForgetsRemovedSources() async throws {
        let store = try KnowledgeStore(root: root)
        let collection = try await library(in: store)
        try await store.upsertSource(input("plan.pdf", title: "Plan.pdf"), kind: .document, stamp: "1", in: collection)
        try await store.upsertSource(input("photo.jpg", title: "Begroting.jpg"), kind: .image, stamp: "1", in: collection)

        let media = store.mediaDirectory(for: collection)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try Data([1]).write(to: media.appendingPathComponent("p1.jpg"))
        try await store.replaceChunks(of: "plan.pdf", with: drafts([
            "De begroting voor 2027 is goedgekeurd door het bestuur.",
            "Het personeelsfeest is op vrijdag.",
        ], title: "Plan.pdf"), characters: 90, in: collection)
        try await store.replaceChunks(of: "photo.jpg", with: [
            KnowledgeChunkDraft(modality: .image, location: .whole, header: "Begroting.jpg", text: "", media: "p1.jpg"),
        ], characters: 0, in: collection)

        let expression = try XCTUnwrap(KnowledgeFTSQuery.make("begroting bestuur"))
        let all = try await store.lexical(expression, in: collection, limit: 10)
        guard all.count == 2 else { return XCTFail("expected the passage and the picture, found \(all.count)") }
        let found = try await store.chunks(all.map(\.ref.id), in: collection)
        XCTAssertEqual(all.compactMap { found[$0.ref.id]?.header }, ["Plan.pdf › p. 1", "Begroting.jpg"],
                       "the passage that matches more of the question comes first; a file name alone still counts")
        XCTAssertEqual(found[all[0].ref.id]?.location, .page(1))
        XCTAssertEqual(found[all[1].ref.id]?.media, "p1.jpg")

        let frequencies = try await store.frequencies(of: ["begroting", "bestuur", "nergens"], in: collection)
        XCTAssertEqual(frequencies.total, 3)
        XCTAssertEqual(frequencies.matches, [2, 1, 0])
        let onlyText = try await store.lexical(expression, in: collection, limit: 10, modalities: [.text])
        XCTAssertEqual(onlyText.count, 1)
        let onlyPhoto = try await store.lexical(expression, in: collection, limit: 10, sources: ["photo.jpg"])
        XCTAssertEqual(onlyPhoto.map(\.ref), [all[1].ref])

        let planID = try await store.sourceID(of: "plan.pdf", in: collection)
        let pages = try await store.chunks(ofSource: XCTUnwrap(planID), ordinals: 1...5, in: collection)
        XCTAssertEqual(pages.map(\.text), ["Het personeelsfeest is op vrijdag."])

        try await store.removeSources(["plan.pdf", "photo.jpg"], in: collection)
        let after = try await store.lexical(expression, in: collection, limit: 10)
        XCTAssertTrue(after.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: media.appendingPathComponent("p1.jpg").path),
                       "the picture of a removed source is deleted")
        let left = try await store.sources(in: collection)
        XCTAssertTrue(left.isEmpty)
    }

    func testVectorsAreQueuedPerModelAndSearchedByCosine() async throws {
        let store = try KnowledgeStore(root: root)
        let collection = try await library(in: store)
        try await store.upsertSource(input("a.pdf"), kind: .document, stamp: "1", in: collection)
        try await store.upsertSource(input("b.pdf"), kind: .document, stamp: "1", in: collection)
        try await store.replaceChunks(of: "a.pdf", with: drafts(["east", "north"]), characters: 9, in: collection)
        try await store.replaceChunks(of: "b.pdf", with: drafts(["north-east"]), characters: 10, in: collection)

        var waiting = try await store.chunksAwaitingVectors(in: collection, modality: .text, tag: "m1#2", limit: 2)
        XCTAssertEqual(waiting.map(\.text), ["east", "north"], "oldest first, limited")
        waiting = try await store.chunksAwaitingVectors(in: collection, modality: .text, tag: "m1#2", limit: 10)
        let ids = Dictionary(uniqueKeysWithValues: waiting.map { ($0.text, $0.ref.id) })
        var progress = try await store.progress(of: collection, textTag: "m1#2", imageTag: "")
        XCTAssertEqual([progress.chunks, progress.embedded], [3, 0])
        XCTAssertFalse(progress.isComplete)

        // Longer vectors are cut to the stored size; a vector of zeros counts as a failure.
        try await store.setVectors([
            (id: ids["east"]!, vector: [2, 0, 9]), (id: ids["north"]!, vector: [0, 3, 9]), (id: ids["north-east"]!, vector: [0, 0, 0]),
        ], tag: "m1#2", dimensions: 2, in: collection)
        waiting = try await store.chunksAwaitingVectors(in: collection, modality: .text, tag: "m1#2", limit: 10)
        XCTAssertEqual(waiting.map(\.text), ["north-east"])
        try await store.setVectors([(id: ids["north-east"]!, vector: [5, 5])], tag: "m1#2", dimensions: 2, in: collection)
        progress = try await store.progress(of: collection, textTag: "m1#2", imageTag: "")
        XCTAssertTrue(progress.isComplete)

        var hits = try await store.dense([1, 0], in: collection, modality: .text, tag: "m1#2", limit: 2)
        XCTAssertEqual(hits.map(\.ref.id), [ids["east"]!, ids["north-east"]!])
        XCTAssertEqual(hits[0].score, 1, accuracy: 1e-3)
        XCTAssertEqual(hits[1].score, 0.7071, accuracy: 1e-3)
        hits = try await store.dense([1, 0], in: collection, modality: .text, tag: "m1#2", limit: 5, sources: ["b.pdf"])
        XCTAssertEqual(hits.map(\.ref.id), [ids["north-east"]!])
        hits = try await store.dense([1, 0], in: collection, modality: .text, tag: "m1#2", limit: 5, floor: 0.9)
        XCTAssertEqual(hits.count, 1)

        // Replacing a source drops its vectors from the search at once.
        try await store.replaceChunks(of: "b.pdf", with: drafts(["south"]), characters: 5, in: collection)
        hits = try await store.dense([1, 0], in: collection, modality: .text, tag: "m1#2", limit: 5)
        XCTAssertEqual(hits.map(\.ref.id), [ids["east"]!, ids["north"]!])

        // Another model means every passage is due again, and its vectors are searched apart.
        waiting = try await store.chunksAwaitingVectors(in: collection, modality: .text, tag: "m2#full", limit: 10)
        XCTAssertEqual(waiting.count, 3)
        hits = try await store.dense([1, 0], in: collection, modality: .text, tag: "m2#full", limit: 5)
        XCTAssertTrue(hits.isEmpty)
        let images = try await store.chunksAwaitingVectors(in: collection, modality: .image, tag: "m2#full", limit: 10)
        XCTAssertTrue(images.isEmpty)
    }

    func testAPassageThatKeepsFailingIsLeftAloneUntilTheModelChanges() async throws {
        let store = try KnowledgeStore(root: root)
        let collection = try await library(in: store)
        try await store.upsertSource(input("a.pdf"), kind: .document, stamp: "1", in: collection)
        try await store.replaceChunks(of: "a.pdf", with: drafts(["stubborn"]), characters: 8, in: collection)
        let now = Date()
        let id = try await store.chunksAwaitingVectors(in: collection, modality: .text, tag: "m1", limit: 5, now: now)[0].ref.id

        try await store.deferVectors([id], until: now.addingTimeInterval(30), in: collection)
        var waiting = try await store.chunksAwaitingVectors(in: collection, modality: .text, tag: "m1", limit: 5, now: now)
        XCTAssertTrue(waiting.isEmpty, "not before the retry time")
        waiting = try await store.chunksAwaitingVectors(in: collection, modality: .text, tag: "m1", limit: 5, now: now.addingTimeInterval(31))
        XCTAssertEqual(waiting.count, 1)

        for _ in 1..<KnowledgeStore.vectorAttempts { try await store.deferVectors([id], until: now, in: collection) }
        waiting = try await store.chunksAwaitingVectors(in: collection, modality: .text, tag: "m1", limit: 5, now: now.addingTimeInterval(31))
        XCTAssertTrue(waiting.isEmpty)
        let progress = try await store.progress(of: collection, textTag: "m1", imageTag: "")
        XCTAssertTrue(progress.isComplete, "indexing does not wait forever for a passage that gave up")

        waiting = try await store.chunksAwaitingVectors(in: collection, modality: .text, tag: "m2", limit: 5, now: now)
        XCTAssertEqual(waiting.count, 1, "a new model gets a fresh start")
    }

    func testSweepRemovesChatsWithoutAChatAndStrayFolders() async throws {
        let store = try KnowledgeStore(root: root)
        let kept = UUID(), orphan = UUID(), stray = UUID()
        try await store.createCollection(id: kept, kind: .chat, name: "")
        try await store.createCollection(id: orphan, kind: .chat, name: "")
        let work = try await library(in: store)
        let strayFolder = root.appendingPathComponent("Collections/\(stray.uuidString)")
        try FileManager.default.createDirectory(at: strayFolder, withIntermediateDirectories: true)

        let removed = try await store.sweep(keepingChats: [kept])

        XCTAssertEqual(removed, [orphan])
        let left = try await store.collections()
        XCTAssertEqual(Set(left.map(\.id)), [kept, work], "libraries are never swept")
        XCTAssertFalse(FileManager.default.fileExists(atPath: strayFolder.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Collections/\(orphan.uuidString)").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Collections/\(kept.uuidString)").path))
    }

    func testEverythingSurvivesAReopenAndANewerIndexIsRefused() async throws {
        var store: KnowledgeStore? = try KnowledgeStore(root: root)
        let collection = try await library(in: store!)
        try await store!.upsertSource(input("a.pdf"), kind: .document, stamp: "1", in: collection)
        try await store!.replaceChunks(of: "a.pdf", with: drafts(["kept across restarts"]), characters: 20, in: collection)
        try await store!.setPending(true, for: collection)
        store = nil

        let reopened = try KnowledgeStore(root: root)
        let hits = try await reopened.lexical("\"restarts\"", in: collection, limit: 5)
        XCTAssertEqual(hits.count, 1)
        let pending = try await reopened.pendingCollections()
        XCTAssertEqual(pending, [collection])

        let index = root.appendingPathComponent("Collections/\(collection.uuidString)/index.sqlite")
        try KnowledgeDatabase(url: index).execute("UPDATE metadata SET value = '99' WHERE key = 'schema'")
        let newer = try KnowledgeStore(root: root)
        do {
            _ = try await newer.sources(in: collection)
            XCTFail("an index from a newer app version is not touched")
        } catch {
            XCTAssertEqual(error as? KnowledgeError, .unsupportedSchema("99"))
        }
    }
}
