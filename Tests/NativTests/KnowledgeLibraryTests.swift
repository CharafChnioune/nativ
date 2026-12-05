import XCTest

final class KnowledgeLibraryTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("library-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func write(_ path: String, _ text: String = "Some text about the budget.") throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    // MARK: - Linked folders

    func testAFolderScanTakesTheUsersFilesAndLeavesOutSecretsAndGeneratedFiles() throws {
        for path in ["Notes/plan.md", "report.pdf", "data.csv", "photo.png", "clip.mov", "song.mp3", "main.swift",
                     ".hidden.txt", "node_modules/lib/index.js", ".git/config", "id_rsa", "server.pem", ".env.local", "blob.bin", "Empty.txt"] {
            try write(path, path == "Empty.txt" ? "" : "content of \(path)")
        }
        let scan = KnowledgeFolders.scan(root)

        XCTAssertTrue(scan.isReachable)
        XCTAssertEqual(scan.leftOut, 0)
        XCTAssertEqual(Set(scan.files.map(\.url.lastPathComponent)),
                       ["plan.md", "report.pdf", "data.csv", "photo.png", "clip.mov", "song.mp3", "main.swift"])
        XCTAssertTrue(scan.files.allSatisfy { $0.stamp == KnowledgeIngestion.stamp(ofFileAt: $0.url) },
                      "the scan and the indexer agree on what an unchanged file is")
        XCTAssertFalse(KnowledgeFolders.scan(root.appendingPathComponent("gone")).isReachable)
    }

    func testTheNewestFilesWinWhenAFolderHasTooMany() throws {
        let old = try write("old.txt")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -86_400)], ofItemAtPath: old.path)
        try write("new.txt")
        let scan = KnowledgeFolders.scan(root)
        XCTAssertEqual(scan.files.map(\.url.lastPathComponent), ["new.txt", "old.txt"])
    }

    func testChangesReadNewAndChangedFilesMoveMovedOnesAndForgetDeletedOnes() {
        let folder = root.path
        let file = { (name: String, stamp: String) in KnowledgeFolders.File(url: URL(fileURLWithPath: folder + "/" + name), stamp: stamp, modified: Date()) }
        let known: [String: (stamp: String, state: KnowledgeSourceState)] = [
            folder + "/same.txt": ("1", .ready), folder + "/edited.txt": ("1", .ready), folder + "/deleted.txt": ("1", .ready),
            folder + "/a/moved.txt": ("7", .ready), folder + "/back.txt": ("3", .missing),
        ]
        let scan = KnowledgeFolders.Scan(files: [
            file("same.txt", "1"), file("edited.txt", "2"), file("new.txt", "1"), file("b/moved.txt", "7"), file("back.txt", "3"),
        ])

        let changes = KnowledgeFolders.changes(known: known, scan: scan)

        XCTAssertEqual(Set(changes.read.map(\.lastPathComponent)), ["edited.txt", "new.txt", "back.txt"])
        XCTAssertEqual(changes.moved.map(\.from), [folder + "/a/moved.txt"])
        XCTAssertEqual(changes.moved.map(\.to.path), [folder + "/b/moved.txt"])
        XCTAssertEqual(changes.remove, [folder + "/deleted.txt"])
        XCTAssertTrue(changes.missing.isEmpty)
    }

    func testFilesThatVanishAllAtOnceAreKeptAndMarkedNotForgotten() {
        let known = Dictionary(uniqueKeysWithValues: (1...40).map { ("/f/\($0).txt", (stamp: "1", state: KnowledgeSourceState.ready)) })
        let few = KnowledgeFolders.Scan(files: (1...10).map { KnowledgeFolders.File(url: URL(fileURLWithPath: "/f/\($0).txt"), stamp: "1", modified: Date()) })

        var changes = KnowledgeFolders.changes(known: known, scan: few)
        XCTAssertTrue(changes.remove.isEmpty, "30 of 40 files gone at once looks like a disk that was unplugged")
        XCTAssertEqual(changes.missing.count, 30)

        changes = KnowledgeFolders.changes(known: known, scan: KnowledgeFolders.Scan(isReachable: false))
        XCTAssertEqual(changes.missing.count, 40)
        XCTAssertTrue(changes.remove.isEmpty && changes.read.isEmpty)

        let most = KnowledgeFolders.Scan(files: (1...38).map { KnowledgeFolders.File(url: URL(fileURLWithPath: "/f/\($0).txt"), stamp: "1", modified: Date()) })
        changes = KnowledgeFolders.changes(known: known, scan: most)
        XCTAssertEqual(changes.remove.count, 2, "a few deleted files are simply forgotten")
    }

    func testFoldersThatHoldEverythingAreRefused() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        for refused in [URL(fileURLWithPath: "/"), URL(fileURLWithPath: "/Users"), home, home.appendingPathComponent("Library"), URL(fileURLWithPath: "/System")] {
            XCTAssertNotNil(KnowledgeFolders.refusal(for: refused), refused.path)
        }
        XCTAssertNil(KnowledgeFolders.refusal(for: home.appendingPathComponent("Documents/Werk")))
        XCTAssertNil(KnowledgeFolders.refusal(for: root))
    }

    func testAFolderIsRecordedMovedFilesKeepTheirPassagesAndUnlinkingForgetsItsFiles() async throws {
        let store = try KnowledgeStore(root: root.appendingPathComponent("index"))
        let library = try await store.createCollection(kind: .library, name: "Werk").id
        let folder = root.appendingPathComponent("Werk").path
        let old = try write("Werk/a/plan.md", "Het plan voor de verhuizing.")
        try await store.addFolder(folder, to: library)
        try await store.addFolder(folder, to: library)
        let folders = try await store.folders(in: library)
        XCTAssertEqual(folders, [folder])

        let indexer = KnowledgeIndexer(store: store)
        try await indexer.add([KnowledgeSourceInput(key: old.path, title: "plan.md", folder: folder, content: .file(old))], to: library)
        _ = await indexer.wait(for: library, timeout: .seconds(10))
        var files = try await store.files(inFolder: folder, in: library)
        XCTAssertEqual(Array(files.keys), [old.path])
        XCTAssertEqual(files[old.path]?.state, .ready)

        let moved = root.appendingPathComponent("Werk/b/plan.md")
        try await store.relocate(old.path, to: moved, in: library)
        files = try await store.files(inFolder: folder, in: library)
        XCTAssertEqual(Array(files.keys), [moved.path])
        let source = try await store.source(moved.path, in: library)
        XCTAssertEqual(source?.chunkCount, 1, "a moved file is not read again")
        XCTAssertEqual(source?.path, moved.path)

        try await store.markMissing([moved.path], in: library)
        let missing = try await store.source(moved.path, in: library)
        XCTAssertEqual(missing?.state, .missing)
        let hits = try await store.lexical("\"verhuizing\"", in: library, limit: 5)
        XCTAssertEqual(hits.count, 1, "a missing file stays searchable")

        try await store.removeFolder(folder, from: library)
        let left = try await store.sources(in: library)
        let leftFolders = try await store.folders(in: library)
        XCTAssertTrue(left.isEmpty && leftFolders.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.deletingLastPathComponent().path), "the user's folder is never touched")
    }

    // MARK: - Web pages and recordings

    func testAWebPageKeepsItsTextAndDropsNavigationScriptsAndForms() {
        let html = """
            <html><head><title> Vakantieregeling 2027 </title><style>p { color: red }</style></head>
            <body><nav><a href="/">Home</a> <a href="/menu">Menu</a></nav>
            <header>Logo en zoekbalk</header>
            <main><h1>Vakantie</h1><p>Medewerkers krijgen <b>25 dagen</b> vakantie per jaar.</p>
            <ul><li>Aanvragen via HR</li><li>Minimaal twee weken vooraf</li></ul>
            <script>trackVisitor()</script><form><input name="q"></form></main>
            <footer>© 2027 Bedrijf</footer></body></html>
            """
        let page = KnowledgeWebFetcher.readable(html: Data(html.utf8))
        XCTAssertEqual(page.title, "Vakantieregeling 2027")
        XCTAssertEqual(page.text, "Vakantie\nMedewerkers krijgen 25 dagen vakantie per jaar.\n• Aanvragen via HR\n• Minimaal twee weken vooraf")
    }

    func testOnlyPublicWebAddressesAreFetched() async {
        for address in ["http://localhost:8080/admin", "http://192.168.1.1/", "http://10.0.0.5", "file:///etc/passwd", "ftp://example.com",
                        "http://router.local/", "http://[::1]/", "https://user:secret@example.com"] {
            do {
                _ = try await KnowledgeWebFetcher.fetch(address)
                XCTFail("\(address) must be refused")
            } catch {
                XCTAssertEqual(error as? KnowledgeWebFetcher.Failure, .notPublic, address)
            }
        }
    }

    func testARecordingBecomesTimedTurnsWithNamesAndADictationNeverDoes() {
        var diarization = AudioDiarization(
            modelID: "test", revision: nil, segments: [.init(start: 0, end: 9, speaker: 0), .init(start: 9, end: 15, speaker: 1)])
        diarization.transcriptSegments = [
            .init(start: 0, end: 9, speakers: [0], text: "Zullen we beginnen met de begroting?"),
            .init(start: 9, end: 15, speakers: [1], text: "Ja, die is rond."),
        ]
        diarization.speakerNames = ["0": "Mark"]
        let meeting = AudioTranscriptionRecord(
            id: "r1", recordedAt: Date(timeIntervalSince1970: 1_800_000_000), updatedAt: Date(), durationSeconds: 15,
            transcript: "Zullen we beginnen met de begroting? Ja, die is rond.", modelID: nil, applicationName: "Teams",
            kind: .meeting, title: "Weekoverleg", audioFileName: nil, summary: nil, diarization: diarization)

        let input = KnowledgeRecordingsSync.input(for: meeting)
        XCTAssertEqual(input?.key, "r1")
        XCTAssertTrue(input?.title.hasPrefix("Weekoverleg (") == true)
        XCTAssertEqual(input?.metadata["application"], "Teams")
        guard case .records(let turns) = input?.content else { return XCTFail("a recording is stored as turns") }
        XCTAssertEqual(turns.map(\.speaker), ["Mark", "Speaker 2"])
        XCTAssertEqual(turns.map(\.start), [0, 9])
        let passages = KnowledgeChunker.chunks(title: "Weekoverleg", records: turns)
        XCTAssertEqual(passages.first?.text, "Mark: Zullen we beginnen met de begroting?\nSpeaker 2: Ja, die is rond.")

        let dictation = AudioTranscriptionRecord(
            id: "d1", recordedAt: Date(), updatedAt: Date(), durationSeconds: 3, transcript: "Stuur de offerte morgen.", modelID: nil,
            applicationName: "Mail", kind: .dictation, title: nil, audioFileName: nil, summary: nil)
        XCTAssertNil(KnowledgeRecordingsSync.input(for: dictation))

        let note = AudioTranscriptionRecord(
            id: "n1", recordedAt: Date(), updatedAt: Date(), durationSeconds: 600,
            transcript: String(repeating: "Een lange gedachte over het project zonder sprekers. ", count: 120), modelID: nil,
            applicationName: nil, kind: .voiceNote, title: nil, audioFileName: nil, summary: nil)
        guard case .records(let plain) = KnowledgeRecordingsSync.input(for: note)?.content else { return XCTFail() }
        XCTAssertTrue(KnowledgeChunker.chunks(title: "Note", records: plain).allSatisfy { $0.text.count <= KnowledgeChunker.maximum },
                      "a transcript without speakers is still cut into passages")
    }
}
