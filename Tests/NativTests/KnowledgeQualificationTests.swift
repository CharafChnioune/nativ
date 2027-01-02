import AppKit
import XCTest

/// Real files through a real model server: only run on request.
///
///     TEST_RUNNER_NATIV_KNOWLEDGE_SERVER=http://127.0.0.1:8080
///     TEST_RUNNER_NATIV_KNOWLEDGE_EMBEDDING=<embedding model id or folder>
///     TEST_RUNNER_NATIV_KNOWLEDGE_RERANKER=<reranker>           (optional)
///     TEST_RUNNER_NATIV_KNOWLEDGE_SPEECH=<speech model>         (optional; audio and video need it)
///     TEST_RUNNER_NATIV_KNOWLEDGE_PHOTO=<a photo of a bird>     (optional)
///     TEST_RUNNER_NATIV_KNOWLEDGE_FFMPEG=<ffmpeg>               (optional; makes the video)
final class KnowledgeQualificationTests: XCTestCase {
    private var root: URL!

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func testRealFilesAreFoundThroughTheRealServer() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let server = environment["NATIV_KNOWLEDGE_SERVER"].flatMap(URL.init(string:)),
              let embedding = environment["NATIV_KNOWLEDGE_EMBEDDING"] else {
            throw XCTSkip("Set NATIV_KNOWLEDGE_SERVER and NATIV_KNOWLEDGE_EMBEDDING to qualify Knowledge against a real model server.")
        }
        root = FileManager.default.temporaryDirectory.appendingPathComponent("knowledge-qualification-" + UUID().uuidString)
        let files = root.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)

        var expected: [(question: String, file: String, modalities: Set<KnowledgeModality>)] = []
        try report(to: files.appendingPathComponent("jaarverslag.pdf"))
        expected.append(("Hoeveel geld verdiende het filiaal in het noorden van het land?", "jaarverslag.pdf", [.text, .image]))
        try scan(to: files.appendingPathComponent("rooster.pdf"))
        expected.append(("Wie maakt op dinsdag het kantoor schoon?", "rooster.pdf", [.text, .image]))
        if let photo = environment["NATIV_KNOWLEDGE_PHOTO"] {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: photo), to: files.appendingPathComponent("vakantiefoto.jpg"))
            expected.append(("een roofvogel", "vakantiefoto.jpg", [.image]))
        }
        let speech = environment["NATIV_KNOWLEDGE_SPEECH"]
        if speech != nil {
            try run("/usr/bin/say", ["-v", "Xander", "-o", files.appendingPathComponent("memo.aiff").path,
                                     "Dit is een spraaknotitie. De verhuizing naar het nieuwe kantoor in Amersfoort is gepland op vijftien maart. Neem je laptop mee."])
            expected.append(("Wanneer verhuizen we naar Amersfoort?", "memo.aiff", [.text]))
            if let ffmpeg = environment["NATIV_KNOWLEDGE_FFMPEG"] {
                let slide = root.appendingPathComponent("slide.png")
                try slidePicture(to: slide)
                let narration = root.appendingPathComponent("narration.wav")
                try run("/usr/bin/say", ["-v", "Xander", "--file-format=WAVE", "--data-format=LEI16@22050", "-o", narration.path,
                                         "Welkom bij de presentatie. Het budget voor volgend jaar komt uit op twaalf miljoen euro."])
                try run(ffmpeg, ["-loglevel", "error", "-loop", "1", "-i", slide.path, "-i", narration.path, "-shortest", "-r", "5",
                                 "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", files.appendingPathComponent("presentatie.mp4").path])
                expected.append(("Hoe hoog is het budget volgens de presentatie?", "presentatie.mp4", [.text, .image]))
            }
        }

        let client = KnowledgeServer(baseURL: server, apiKey: environment["NATIV_INFERENCE_TEST_KEY"])
        let models = KnowledgeModelSelection(embedding: embedding, reranker: environment["NATIV_KNOWLEDGE_RERANKER"], speech: speech)
        let store = try KnowledgeStore(root: root.appendingPathComponent("index"))
        let indexer = KnowledgeIndexer(store: store)
        await indexer.configure(embedder: client, transcriber: client, models: models)
        let library = try await store.createCollection(kind: .library, name: "Qualification").id
        let inputs = try FileManager.default.contentsOfDirectory(at: files, includingPropertiesForKeys: nil).map {
            KnowledgeSourceInput(key: $0.path, title: $0.lastPathComponent, content: .file($0))
        }
        let started = ContinuousClock.now
        try await indexer.add(inputs, to: library)
        let progress = await indexer.wait(for: library, timeout: .seconds(900))
        print("Knowledge qualification: indexed \(progress?.sources ?? 0) files, \(progress?.chunks ?? 0) passages in \(ContinuousClock.now - started)")
        XCTAssertEqual(progress?.isComplete, true)
        for source in try await store.sources(in: library, textTag: models.textTag, imageTag: models.imageTag) {
            print("  \(source.title): \(source.state) \(source.error) \(source.chunkCount) passages, \(source.embeddedCount) with vectors")
            XCTAssertEqual(source.state, .ready, source.title)
        }

        let retriever = KnowledgeRetriever(store: store, embedder: client, reranker: models.reranker == nil ? nil : client, models: models)
        for check in expected {
            let asked = ContinuousClock.now
            let results = await retriever.search(KnowledgeQuery(text: check.question, collections: [library], limit: 3, modalities: check.modalities))
            let found = results.hits.map { "\($0.citation) (\(String(format: "%.2f", $0.score))\($0.isReranked ? " reranked" : ""))" }
            print("  \(check.question) -> \(found.joined(separator: " | ")) in \(ContinuousClock.now - asked)\(results.notes.isEmpty ? "" : " notes: \(results.notes)")")
            XCTAssertEqual(results.hits.first?.title, check.file, check.question)
        }
    }

    // MARK: - Files

    private func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "\(tool) \(arguments.prefix(3))")
    }

    /// Sixty pages about branches of a company; only page 37 says what the Groningen branch earned.
    private func report(to url: URL) throws {
        let cities = ["Utrecht", "Rotterdam", "Den Haag", "Eindhoven", "Tilburg", "Breda", "Nijmegen", "Arnhem", "Zwolle", "Leiden"]
        let topics = ["klantenservice", "logistiek", "personeelszaken", "inkoop", "ICT", "marketing"]
        try pdf(to: url, pages: (1...60).map { page in
            if page == 37 {
                return "Hoofdstuk 37. De vestiging in Groningen behaalde in 2026 een omzet van 4,2 miljoen euro, vooral dankzij nieuwe klanten in de zorg."
            }
            let city = cities[page % cities.count], topic = topics[page % topics.count]
            return "Hoofdstuk \(page). De vestiging in \(city) had in 2026 \(page * 3) medewerkers en opende een nieuwe afdeling voor \(topic). "
                + String(repeating: "De samenwerking tussen de teams verliep volgens plan en de doelen voor het jaar zijn gehaald. ", count: 8)
        })
    }

    private func pdf(to url: URL, pages: [String]) throws {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let context = try XCTUnwrap(CGContext(consumer: try XCTUnwrap(CGDataConsumer(data: data as CFMutableData)), mediaBox: &box, nil))
        for text in pages {
            context.beginPDFPage(nil)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 13)]).draw(in: box.insetBy(dx: 60, dy: 60))
            NSGraphicsContext.current = nil
            context.endPDFPage()
        }
        context.closePDF()
        try (data as Data).write(to: url)
    }

    /// A PDF whose only page is a picture of a printed rota: no text layer, as from a scanner.
    private func scan(to url: URL) throws {
        let picture = try rendered(size: CGSize(width: 1240, height: 1754), background: .white, text: """
            Schoonmaakrooster kantoor Utrecht

            Maandag: Anna
            Dinsdag: Bram
            Woensdag: Chris
            Donderdag: Dewi
            """, fontSize: 48)
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let context = try XCTUnwrap(CGContext(consumer: try XCTUnwrap(CGDataConsumer(data: data as CFMutableData)), mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.draw(picture, in: box)
        context.endPDFPage()
        context.closePDF()
        try (data as Data).write(to: url)
    }

    private func slidePicture(to url: URL) throws {
        let picture = try rendered(size: CGSize(width: 1280, height: 720), background: NSColor(red: 0.1, green: 0.2, blue: 0.4, alpha: 1),
                                   text: "Begroting 2027\nTotaal: 12 miljoen euro", fontSize: 64, color: .white)
        try XCTUnwrap(NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:])).write(to: url)
    }

    private func rendered(size: CGSize, background: NSColor, text: String, fontSize: CGFloat, color: NSColor = .black) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(background.cgColor)
        context.fill(CGRect(origin: .zero, size: size))
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: color])
            .draw(in: CGRect(origin: .zero, size: size).insetBy(dx: 80, dy: 80))
        NSGraphicsContext.current = nil
        return try XCTUnwrap(context.makeImage())
    }
}
