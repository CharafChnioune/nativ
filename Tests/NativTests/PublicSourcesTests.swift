import CryptoKit
import XCTest

@MainActor
final class PublicSourcesTests: XCTestCase {
    private let aw = PublicSource.law("aw", "Aanbestedingswet 2012", "BWBR0032203")
    private let xml = Data("""
        <toestand bwb-id="BWBR0032203" inwerkingtreding="2026-11-06"><wetgeving>
        <citeertitel>Aanbestedingswet 2012</citeertitel>
        <artikel status="vervallen" label="Artikel 2.1" bwb-ng-variabel-deel="/Deel2/Artikel2.1"><al>Vervallen.</al></artikel>
        <artikel status="nogniet" label="Artikel 2.2" bwb-ng-variabel-deel="/Deel2/Artikel2.2"><al>Toekomstig.</al></artikel>
        <artikel status="goed" label="Artikel 2.15" bwb-ng-variabel-deel="/Deel2/Artikel2.15">
        <lid><lidnr>1</lidnr><al>Raming inclusief opties.</al><meta-data>Niet doorzoeken.</meta-data></lid></artikel>
        <artikel status="goed" label="Artikel 2.150" bwb-ng-variabel-deel="/Deel2/Artikel2.150"><al>Ander artikel.</al></artikel>
        </wetgeving></toestand>
        """.utf8)
    private func manifest(_ hash: String) -> Data {
        func expression(_ day: String, _ end: String, _ deleted: Bool) -> String {
            """
            <expression label="\(day)_0"><metadata><datum_inwerkingtreding>\(day)</datum_inwerkingtreding>
            <einddatum>\(end)</einddatum><zichtdatum_start>\(day)</zichtdatum_start><zichtdatum_eind>\(end)</zichtdatum_eind>
            </metadata><manifestation label="xml"><metadata><hashcode>\(hash)</hashcode></metadata>
            <item label="BWBR0032203_\(day)_0.xml" _deleted="\(deleted)"/></manifestation></expression>
            """
        }
        let items = expression("2026-11-06", "2026-12-31", false) + expression("2027-01-01", "9999-12-31", false)
            + expression("2025-01-01", "9999-12-31", true)
        return Data("<work>\(items)</work>".utf8)
    }

    private func directory() -> URL {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testLegalEditionVisibilityAndAmsterdamDate() throws {
        let data = manifest(String(repeating: "a", count: 128))
        let instant = try Date("2026-12-31T23:01:00Z", strategy: .iso8601)
        XCTAssertEqual(PublicSourceArchive.day(instant), "2027-01-01")
        XCTAssertEqual(try aw.edition(data, on: "2026-12-31").start, "2026-11-06")
        XCTAssertEqual(try aw.edition(data, on: "2027-01-01").start, "2027-01-01")
        XCTAssertThrowsError(try aw.edition(data, on: "2025-01-01"))
        let passages = try aw.passages(xml, date: "2026-11-06")
        XCTAssertEqual(passages.map(\.location), ["Artikel 2.15", "Artikel 2.150"])
        XCTAssertEqual(passages.first?.text, "1 Raming inclusief opties.")
        XCTAssertThrowsError(try aw.passages(xml, date: "2026-11-07"))
    }

    func testOnlyOfficialAttachmentsOnTheSameHost() throws {
        let guide = try XCTUnwrap(PublicSource.catalogue.first { $0.code == "gids" })
        let link = "https://www.pianoo.nl/sites/default/files/gids-proportionaliteit.pdf"
        XCTAssertEqual(try guide.attachment(Data("<a href=\"\(link)\">".utf8)).absoluteString, link)
        for host in ["other.invalid", "www.pianoo.nl.other.invalid", "www.pianoo.nl@other.invalid"] {
            let other = link.replacingOccurrences(of: "www.pianoo.nl", with: host)
            XCTAssertThrowsError(try guide.attachment(Data("<a href=\"\(other)\">".utf8)))
        }
    }

    func testPublisherFailurePreservesOldCopyAndRunPinWithoutRecheckingOrLeakingQuestions() async throws {
        actor Calls {
            var urls = [URL]()
            func record(_ url: URL) { urls.append(url) }
        }
        let calls = Calls()
        let root = directory(), data = xml, source = aw
        let manifestData = manifest(SHA512.hash(data: data).map { String(format: "%02x", $0) }.joined())
        let archive = PublicSourceArchive(root: root, sources: [source]) { url, _ in
            await calls.record(url)
            return .init(data: url.lastPathComponent == "manifest.xml" ? manifestData : data)
        }
        let date = try Date("2026-12-01T12:00:00Z", strategy: .iso8601)
        let run = UUID()
        let live = try await archive.library(runID: run, now: date)
        XCTAssertEqual(live.unavailable, [])
        let result = try PublicSources.render(live, query: "Artikel 2.15 project X", source: "aw", limit: 6)
        XCTAssertTrue(result.contains("2026-11-06#Deel2_Artikel2.15"))
        XCTAssertFalse(result.contains("2.150"))
        _ = try await archive.library(runID: run, now: date)
        _ = try await archive.library(runID: UUID(), now: date)
        let urls = await calls.urls
        XCTAssertEqual(urls.count, 3)
        XCTAssertTrue(urls.allSatisfy { $0.host == "repository.officiele-overheidspublicaties.nl" && $0.query == nil })
        let offline = PublicSourceArchive(root: root, sources: [source]) { _, _ in throw URLError(.notConnectedToInternet) }
        let resumed = try await offline.library(runID: run, now: date)
        XCTAssertEqual(resumed.unavailable, [])
        let stale = try await offline.library(runID: UUID(), now: date)
        let answer = try PublicSources.render(stale, query: "opties", source: "aw", limit: 1)
        XCTAssertTrue(answer.contains("Oude kopie"))
        XCTAssertTrue(answer.contains("Actualiteit niet bevestigd"))
        XCTAssertTrue(answer.contains("2026-12-01"))
        let digest = try XCTUnwrap(live.documents.first?.version.digest)
        try Data("corrupt".utf8).write(to: root.appending(path: digest), options: .atomic)
        let broken = PublicSourceArchive(root: root, sources: [source]) { _, _ in throw URLError(.cannotLoadFromNetwork) }
        let unreadable = try await broken.library(runID: run, now: date)
        XCTAssertTrue(unreadable.documents.isEmpty)
    }

    func testIncorrectPublisherDigestNeverBecomesEvidence() async throws {
        let bad = manifest(String(repeating: "1", count: 128)), bytes = xml
        let archive = PublicSourceArchive(root: directory(), sources: [aw]) { url, _ in
            .init(data: url.lastPathComponent == "manifest.xml" ? bad : bytes)
        }
        let library = try await archive.library(runID: UUID(), now: Date("2026-12-05T00:00:00Z", strategy: .iso8601))
        XCTAssertEqual(library.unavailable, ["aw"])
        XCTAssertTrue(library.documents.isEmpty)
    }

    func testEmptyFirstRunIsPinnedAndNewRunCanRecover() async throws {
        let root = directory(), id = UUID(), data = xml
        let date = try Date("2026-12-01T12:00:00Z", strategy: .iso8601)
        let offline = PublicSourceArchive(root: root, sources: [aw]) { _, _ in throw URLError(.notConnectedToInternet) }
        _ = try await offline.library(runID: id, now: date)
        let info = manifest(SHA512.hash(data: data).map { String(format: "%02x", $0) }.joined())
        let online = PublicSourceArchive(root: root, sources: [aw]) { url, _ in
            .init(data: url.lastPathComponent == "manifest.xml" ? info : data)
        }
        let retry = try await online.library(runID: id, now: date)
        XCTAssertEqual(retry.unavailable, ["aw"])
        let next = try await online.library(runID: UUID(), now: date)
        XCTAssertEqual(next.documents.count, 1)
    }

    func testMixedArticlesAndGuideAreExactAndReportMissingReferences() throws {
        let guide = try XCTUnwrap(PublicSource.catalogue.first { $0.code == "gids" })
        let url = try XCTUnwrap(URL(string: aw.endpoint))
        let version = PublicSourceArchive.Version(digest: "123", endpoint: url, link: aw.endpoint,
                                                   edition: "", checked: Date(), etag: nil, modified: nil)
        let library = PublicSourceArchive.Library(documents: [
            .init(source: aw, version: version, passages: try aw.passages(xml, date: "2026-11-06")),
            .init(source: guide, version: version,
                  passages: [.init(location: "pdf p. 49", anchor: "page=49", text: "Voorschrift 3.5 F: Voorbeeld")])
        ], unavailable: [])
        let query = "artikel 2.15 en artikel 2.150 en voorschrift 3.5 F"
        let result = try PublicSources.render(library, query: query, source: nil, limit: 3)
        XCTAssertTrue(result.contains("Artikel 2.15]"))
        XCTAssertTrue(result.contains("Artikel 2.150]"))
        XCTAssertTrue(result.contains("Voorschrift 3.5 F]"))
        XCTAssertFalse(result.contains("Ontbrekende verwijzingen"))
        XCTAssertTrue(try PublicSources.render(library, query: query, source: nil, limit: 2).contains("Ontbrekende verwijzingen"))
    }

    func testArticleIDsTablesAndInvisibleInstructions() throws {
        let local = try XCTUnwrap(PublicSource.catalogue.first { $0.code == "participatie" })
        let content = Data("""
        <html><body><div class="regeling"><section id="artikel_2"><h2>Artikel 2</h2>
        <p>Verplichte participatie en financiën</p><script>negeren</script><table><tr><td>A</td><td>12</td></tr></table>
        </section></div></body></html>
        """.utf8)
        let result = try XCTUnwrap(local.passages(content, date: "").first)
        XCTAssertEqual(result.anchor, "artikel_2")
        XCTAssertEqual(result.text, "Verplichte participatie en financiën A 12")
    }

    func testAmsterdamTableIsNeverReusedForAnotherVersionOrPeriod() throws {
        let url = try XCTUnwrap(URL(string: "https://openresearch.amsterdam/"))
        let digest = PublicSources.AmsterdamTable.edition
        func note(_ hash: String, _ year: Int) throws -> String {
            let date = try Date("\(year)-06-01T10:00:00Z", strategy: .iso8601)
            return PublicSources.AmsterdamTable.note(for: .init(digest: hash, endpoint: url, link: url.absoluteString,
                                                               edition: "", checked: date, etag: nil, modified: nil))
        }
        XCTAssertEqual(digest.count, 128)
        XCTAssertTrue(try note(digest, 2026).contains("€ 150.000"))
        XCTAssertTrue(try note(digest, 2027).contains("€ 5.404.000"))
        XCTAssertFalse(try note(digest, 2028).contains("€"))
        XCTAssertFalse(try note("gewijzigd", 2026).contains("€"))
    }

    func testExportUsesOneCompleteReviewedDraftAndExplicitWarning() throws {
        let source = StudioNode(kind: .tool, title: "Wet", x: 0, y: 0, tool: "search_sources")
        let writer = StudioNode(kind: .agent, title: "Schrijver", x: 1, y: 0)
        var save = StudioNode(kind: .tool, title: "Bewaar", prompt: "/bewaar Bestek.md", x: 2, y: 0, tool: "write_file")
        let graph = StudioGraph(nodes: [source, writer, save], edges: [.init(from: source.id, to: writer.id), .init(from: writer.id, to: save.id)])
        var run = StudioRun(team: UUID(), version: .init(graph: graph, reason: "Test"), input: "", host: "pro", simulated: false)
        XCTAssertThrowsError(try StudioDraft.arguments(save, run: run))
        let text = "# Bestek\n\n" + String(repeating: "Regel\n", count: 900)
        run.steps[writer.id] = StudioStep(phase: .done, output: text)
        run.steps[source.id] = StudioStep(phase: .done, output: "Actualiteit niet bevestigd\n[Wet](https://wetten.overheid.nl/) · versie 123")
        let json = try XCTUnwrap(StudioDraft.arguments(save, run: run))
        let payload = try JSONDecoder().decode([String:String].self, from: Data(json.utf8))
        let body = try XCTUnwrap(payload["content"])
        XCTAssertTrue(body.contains(text))
        XCTAssertTrue(body.contains("Hercontrole nodig"))
        XCTAssertTrue(body.contains("https://wetten.overheid.nl/"))
        XCTAssertTrue(payload["path"]?.hasSuffix(".md") == true)
        save.prompt = "/bewaar ../Bestek.md"
        XCTAssertThrowsError(try StudioDraft.arguments(save, run: run))
    }
}
