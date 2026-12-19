import Foundation
import XCTest

final class StudioTemplateEvidenceTests: XCTestCase {
    func testResearchRetainsOriginalPageEvidenceAtEachReview() throws {
        let graph = StudioTemplate.research.make(host: "Pro").graph
        let steps = try graph.ordered()
        let search = try XCTUnwrap(steps.first { $0.tool == "web_search" })
        let reader = try XCTUnwrap(steps.first { $0.tool == "web_read" })
        let results = try JSONSerialization.jsonObject(with: Data(search.fixture.utf8)) as? [String: [[String: String]]]
        let pages = try JSONSerialization.jsonObject(with: Data(reader.fixture.utf8)) as? [String: [[String: String]]]
        let urls = try XCTUnwrap(pages?["pages"]?.compactMap { $0["url"] })
        XCTAssertEqual(urls.count, 2)
        XCTAssertEqual(urls, results?["results"]?.compactMap { $0["url"] })
        XCTAssertTrue(graph.edges.contains { $0.from == search.id && $0.to == reader.id })
        for title in ["Rekenaar", "Broncontrole", "Redacteur"] {
            let reviewer = try XCTUnwrap(steps.first { $0.title == title })
            XCTAssertTrue(graph.edges.contains { $0.from == reader.id && $0.to == reviewer.id })
        }
    }

    func testSoftwareReviewerGetsBothWriteReceiptAndPDFTestOutput() throws {
        let team = StudioTemplate.software.make(host: "Pro")
        let steps = try team.graph.ordered()
        let writer = try XCTUnwrap(steps.first { $0.tool == "write_file" })
        let check = try XCTUnwrap(steps.first { $0.tool == "terminal" })
        let tester = try XCTUnwrap(steps.last)
        let receipts = Set(team.graph.edges.filter { $0.to == tester.id }.map(\.from))
        let delivery = try XCTUnwrap(steps.first { $0.tool == "studio_deliver" })
        XCTAssertEqual(receipts, [writer.id, check.id, delivery.id])
        let write = try JSONSerialization.jsonObject(with: Data(writer.fixture.utf8)) as? [String: Any]
        let result = try JSONSerialization.jsonObject(with: Data(check.fixture.utf8)) as? [String: Any]
        let hash = try XCTUnwrap(write?["sha256"] as? String)
        let output = try XCTUnwrap(result?["stdout"] as? String)
        XCTAssertEqual(hash.count, 64)
        XCTAssertTrue(output.contains(hash))
        XCTAssertTrue(output.contains("PDF_OK"))
        XCTAssertTrue(check.prompt.contains("PDFDocument"))
        XCTAssertTrue(check.prompt.contains("Amsi-proef-67"))
        XCTAssertEqual(team.policy.access(node: check, agents: [], host: "Pro", arguments: "{}"), .ask)
    }
}
