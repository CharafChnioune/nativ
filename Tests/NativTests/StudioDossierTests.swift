import AppKit
import CoreText
import CryptoKit
import XCTest

@MainActor
final class StudioDossierTests: XCTestCase {
    private let folder = SafeLocalFileReader.systemAliasURL(FileManager.default.temporaryDirectory)
        .appendingPathComponent(UUID().uuidString)

    private func scope(path: String? = nil, enabled: Bool = true, project: UUID? = UUID()) -> ChatToolScope {
        .init(projectID: project, projectName: "Proefgebouw", rootPath: path ?? folder.path,
              projectToolsEnabled: enabled)
    }

    private func location(_ policy: StudioPolicy = StudioPolicy()) throws -> StudioDossier.Location {
        try .init(scope: scope(), policy: policy)
    }

    private func write(_ relative: String, _ text: String) throws {
        let file = folder.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func report(_ policy: StudioPolicy = StudioPolicy(), offset: Int = 0,
                        question: String = "") async throws -> String {
        let executable = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("ThirdParty/ripgrep/Tools/rg")
        let engine = RipgrepSearchEngine(locateExecutable: { executable })
        return try await StudioDossier.read(location(policy), offset: offset, question: question,
                                            search: { try await engine.search($0) }, check: {})
    }

    func testOnlyDeterministicOffsetIsAllowed() throws {
        XCTAssertEqual(try StudioDossier.offset(StudioDossier.arguments("/dossier")), 0)
        XCTAssertEqual(try StudioDossier.offset(StudioDossier.arguments(" /dossier 64 \n")), 64)
        for command in ["/dossier -2", "/dossier /tmp", "", "/dossier 2 3", "Lees mijn bestanden"] {
            XCTAssertThrowsError(try StudioDossier.arguments(command))
        }
        for args in [#"{"offset":false}"#, #"{"offset":2,"path":1}"#, #"{"offset":-1}"#, "{}"] {
            XCTAssertThrowsError(try StudioDossier.offset(args))
        }
    }

    func testAmsterdamPracticeDossierPreservesBothSidesOfConflictsAndThePriceOption() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Docs/development/oefenproject-buurthuis")
        for name in ["01-opdracht.md", "02-opname-en-raming.md", "03-concept-uitvraag.md", "04-scenario-uitvoering.md"] {
            try write(name, String(contentsOf: project.appending(path: name), encoding: .utf8))
        }
        let results = try await report(question: "Toets het bestek, de opdrachtwaarde en de oplevering.")
        XCTAssertTrue(results.contains("totaal 4 · volledig gelezen 4"))
        for term in ["€ 149.000", "Optie schilderwerk", "250 m²", "€ 20", "12 meter bij 2,8 meter", "33,6 m² netto",
                     "blijft open", "volledig leeg gebouw", "inregelrapport", "daklekkage"] {
            XCTAssertTrue(results.contains(term), term)
        }
        for number in 1...4 {
            XCTAssertTrue(results.contains("[D00\(number) "))
        }
    }

    func testNeedsExplicitProjectAndIntersectionOfAllReadRules() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try write("externe.txt", "Buiten scope")
        try write("selectie/niet.txt", "Buiten scope")
        try write("selectie/definitief/brief.md", "Inhoud")
        for choice in [nil, scope(enabled: false), scope(project: nil), scope(path: NSHomeDirectory()), scope(path: "/"),
                       scope(path: "."), scope(path: folder.appendingPathComponent("ontbreekt").path)] {
            XCTAssertThrowsError(try StudioDossier.Location(scope: choice, policy: StudioPolicy()))
        }
        var policy = StudioPolicy()
        policy.tools[StudioDossier.name] = .init(access: .automatic, folder: folder.path)
        policy.tools["read_file"] = .init(access: .automatic, folder: folder.appendingPathComponent("selectie").path)
        policy.tools["search_files"] = .init(access: .automatic, folder: folder.appendingPathComponent("selectie/definitief").path)
        let result = try await report(policy)
        XCTAssertTrue(result.contains("totaal 1 · volledig gelezen 1"))
        XCTAssertTrue(result.contains("selectie/definitief/brief.md"))
        XCTAssertFalse(result.contains("Buiten scope"))
        try write("ander/brief.txt", "Ongewenst")
        policy.tools["read_file"]?.folder = folder.appendingPathComponent("ander").path
        XCTAssertThrowsError(try location(policy))
        policy.tools["read_file"]?.folder = "/"
        XCTAssertThrowsError(try location(policy))
    }

    func testNeverBypassesToolOrAgentPermissions() throws {
        let node = StudioNode(kind: .tool, title: "Dossier", x: 0, y: 0, tool: StudioDossier.name, target: "pro")
        let owner = UUID()
        var policy = StudioPolicy()
        func decision() -> StudioAccess {
            policy.access(node: node, agents: [owner], host: "pro", arguments: #"{"offset":0}"#)
        }
        let tools = [StudioDossier.name] + StudioDossier.requiredTools
        for name in tools { policy.tools[name] = .init(access: .automatic) }
        XCTAssertEqual(decision(), .automatic)
        for name in tools {
            policy.tools[name]?.access = .ask
            XCTAssertEqual(decision(), .ask)
            policy.tools[name]?.access = .deny
            XCTAssertEqual(decision(), .deny)
            policy.tools[name] = .init(access: .automatic, host: "air")
            XCTAssertEqual(decision(), .deny)
            policy.tools[name] = .init(access: .automatic)
        }
        policy.agents[owner] = .deny
        XCTAssertEqual(decision(), .deny)
    }

    func testRealInventoryReportsDigestsAndReadablePDFPagesConservatively() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = "Bestek verwijst naar NEN 2767."
        try write("bestek.txt", text)
        try write("NEN-EN-ISO 1234.pdf", "Testinhoud die weg moet")
        try write("bijlage.md", "Nederlandse norm NEN 1234\nTestinhoud die weg moet")
        try write("leeg.csv", "")
        try write("schets.dwg", "Testinhoud die weg moet")
        let file = folder.appendingPathComponent("rapport.pdf")
        var rect = CGRect(x: 0, y: 0, width: 400, height: 300)
        let context = try XCTUnwrap(CGContext(file as CFURL, mediaBox: &rect, nil))
        context.beginPDFPage(nil)
        context.textPosition = .init(x: 16, y: 60)
        let string = NSAttributedString(string: "Opname dak", attributes: [.font: NSFont.systemFont(ofSize: 14)])
        CTLineDraw(CTLineCreateWithAttributedString(string), context)
        context.endPDFPage()
        context.beginPDFPage(nil)
        context.endPDFPage()
        context.closePDF()
        let result = try await report()
        XCTAssertTrue(result.contains("project Proefgebouw · totaal 6 · volledig gelezen 1 · deels gelezen 1 · onleesbaar 1 · overgeslagen 3 · meer resultaten nee"), result)
        let digest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertTrue(result.contains("bestek.txt · SHA-256 \(digest)"))
        XCTAssertTrue(result.contains("regel 1] \(text)"))
        XCTAssertTrue(result.contains("1/2 tekstdelen"))
        XCTAssertTrue(result.contains("p. 1] Opname dak"))
        XCTAssertTrue(result.contains("overgeslagen · NEN-norm"))
        XCTAssertFalse(result.contains("Testinhoud"))
        XCTAssertFalse(result.contains(folder.path))
    }

    func testSearchResultsCannotExpandScopeAndTruncatedInventoryIsExplicit() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try write("a.txt", "Bestek")
        try write(".map/verborgen.txt", "Niet vrijgegeven")
        try write("credentials.json", "Niet vrijgegeven")
        let link = folder.appendingPathComponent("koppeling.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder.appendingPathComponent("a.txt"))
        let paths = ["a.txt", ".map/verborgen.txt", "credentials.json", "koppeling.txt"].map {
            folder.appendingPathComponent($0).path
        } + ["/verboden/dossier.txt"]
        let result = try await StudioDossier.read(location(), offset: 0, question: "", search: { _ in
            .init(filePaths: paths, scanTruncated: true, hadSearchErrors: true)
        }, check: {})
        XCTAssertTrue(result.contains("totaal minstens 5 · volledig gelezen 1"))
        XCTAssertTrue(result.contains("overgeslagen 4 · meer resultaten onbekend"))
        XCTAssertTrue(result.contains("afgekapt"))
        XCTAssertTrue(result.contains("niet alle mappen"))
        for hidden in ["Niet vrijgegeven", "credentials.json", "verborgen.txt", "koppeling.txt", "verboden"] {
            XCTAssertFalse(result.contains(hidden))
        }
    }

    func testStablePaginationAndRelevantExcerptWithClipping() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        for n in 1...64 { try write(String(format: "%02d.txt", n), "Regel \(n)") }
        try write("65.txt", String(repeating: "achtergrond\n", count: 2_000) + "instapdatum juli")
        let first = try await report()
        XCTAssertTrue(first.contains("totaal 65 · volledig gelezen 64"))
        XCTAssertTrue(first.contains("overgeslagen 1 · meer resultaten ja · vervolg /dossier 64"))
        XCTAssertTrue(first.contains("D064 · 64.txt"))
        XCTAssertFalse(first.contains("D065"))
        let second = try await report(offset: 64, question: "instapdatum")
        XCTAssertTrue(second.contains("D065 · 65.txt"))
        XCTAssertTrue(second.contains("meer resultaten nee"))
        XCTAssertTrue(second.contains("weergave ingekort"))
        XCTAssertTrue(second.contains("instapdatum juli"))
        XCTAssertFalse(second.contains("D064"))
    }

    func testRevocationCancelsReadingAndEmptyProjectIsExplicit() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let empty = try await report()
        XCTAssertTrue(empty.contains("geen bestanden gevonden"))
        try write("bron.txt", "Interne proef")
        let path = folder.appendingPathComponent("bron.txt").path
        var checks = 0
        do {
            _ = try await StudioDossier.read(location(), offset: 0, question: "", search: { _ in
                .init(filePaths: [path])
            }) {
                checks += 1
                if checks == 3 { throw CancellationError() }
            }
            XCTFail("Geen dossier na intrekking")
        } catch is CancellationError {
            XCTAssertEqual(checks, 3)
        }
    }
}
