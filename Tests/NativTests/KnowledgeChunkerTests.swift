import XCTest

final class KnowledgeChunkerTests: XCTestCase {
    private func sentences(_ count: Int, tag: String) -> String {
        (1...count).map { "\(tag) sentence number \($0) explains one more detail of the subject at hand." }.joined(separator: "\n")
    }

    func testProseBreaksAtSentencesAndRepeatsTheLastSentence() {
        let chunks = KnowledgeChunker.chunks(
            title: "Report.pdf", sections: [.init(location: .page(3), text: sentences(40, tag: "Alpha"))]
        )

        XCTAssertGreaterThan(chunks.count, 1)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.text.count, KnowledgeChunker.maximum + KnowledgeChunker.overlapLimit)
            XCTAssertEqual(chunk.location, .page(3))
            XCTAssertEqual(chunk.header, "Report.pdf › p. 3")
            XCTAssertTrue(chunk.text.hasSuffix("."), "a passage ends at a sentence end")
        }
        XCTAssertEqual(chunks[0].overlap, 0)
        // The second passage opens with the closing sentence of the first, and says how much that is.
        let repeated = String(chunks[1].text.prefix(chunks[1].overlap)).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(repeated.isEmpty)
        XCTAssertTrue(chunks[0].text.hasSuffix(repeated))
        // Without the overlaps the passages are exactly the source text.
        let rebuilt = chunks.map { String($0.text.dropFirst($0.overlap)) }.joined(separator: "\n")
        XCTAssertEqual(rebuilt, sentences(40, tag: "Alpha"))
    }

    func testPassagesNeverCrossPagesSoACitationPointsAtOnePage() {
        let chunks = KnowledgeChunker.chunks(title: "Doc.pdf", sections: [
            .init(location: .page(1), text: "Title page"),
            .init(location: .page(2), text: sentences(10, tag: "Second")),
            .init(location: .page(3), text: sentences(10, tag: "Third")),
        ])

        XCTAssertEqual(chunks.map(\.location), [.page(1), .page(2), .page(3)])
        XCTAssertEqual(chunks[0].text, "Title page")
        XCTAssertEqual(chunks[1].overlap, 0, "nothing is repeated across a page break")
        XCTAssertFalse(chunks[1].text.contains("Third"))
    }

    func testMarkdownHeadingsStartPassagesAndNameThem() {
        let text = "# Guide\n\n" + sentences(8, tag: "Intro") + "\n\n## Installing\n\n" + sentences(8, tag: "Setup")
            + "\n\n#hashtag is not a heading"
        let chunks = KnowledgeChunker.chunks(title: "guide.md", sections: [.init(location: .lines(1, 23), text: text)])

        XCTAssertEqual(chunks.map(\.header), ["guide.md › lines 1-11 › Guide", "guide.md › lines 12-23 › Installing"])
        XCTAssertTrue(chunks[1].text.hasPrefix("## Installing"))
        XCTAssertEqual(chunks[1].overlap, 0, "a heading is a clean break")
        XCTAssertTrue(chunks[1].text.hasSuffix("#hashtag is not a heading"))
    }

    func testLineNumbersFollowTheSourceAcrossExtractorSections() {
        let lines = (1...80).map { "Line \($0) holds a short remark about the code base that is being described here." }
        let chunks = KnowledgeChunker.chunks(title: "notes.txt", sections: [
            .init(location: .lines(1, 40), text: lines[0..<40].joined(separator: "\n")),
            .init(location: .lines(41, 80), text: lines[40..<80].joined(separator: "\n")),
        ])

        var expectedStart = 1
        for chunk in chunks {
            guard case .lines(let first, let last) = chunk.location else { return XCTFail("line-addressed source") }
            XCTAssertEqual(first, expectedStart)
            XCTAssertTrue(String(chunk.text.dropFirst(chunk.overlap)).hasPrefix("Line \(first) "))
            XCTAssertTrue(chunk.text.contains("Line \(last) "))
            expectedStart = last + 1
        }
        XCTAssertEqual(expectedStart, 81)
        XCTAssertTrue(chunks.contains { if case .lines(let first, let last) = $0.location { first <= 40 && last > 40 } else { false } },
                      "the extractor's 40-line split is not a boundary")
    }

    func testTablesKeepRowsWholeAndCarryTheHeaderRow() {
        let rows = ["name,amount,date"] + (1...120).map { "customer \($0),\($0 * 13),2026-01-\($0 % 28 + 1)" }
        let chunks = KnowledgeChunker.chunks(
            title: "sales.csv", sections: [.init(location: .lines(1, rows.count), text: rows.joined(separator: "\n"))], style: .table
        )

        XCTAssertGreaterThan(chunks.count, 1)
        for (index, chunk) in chunks.enumerated() {
            XCTAssertEqual(chunk.overlap, 0)
            for row in chunk.text.split(separator: "\n") {
                XCTAssertEqual(row.split(separator: ",", omittingEmptySubsequences: false).count, 3, "a row is never cut")
            }
            XCTAssertEqual(chunk.header.contains("name,amount,date"), index > 0, "later passages carry the header row")
        }
    }

    func testEverySheetCarriesItsOwnHeaderRow() {
        let sheet = { (columns: String) in ([columns] + (1...80).map { "row \($0),value \($0),note \($0)" }).joined(separator: "\n") }
        let chunks = KnowledgeChunker.chunks(title: "book.xlsx", sections: [
            .init(location: .named("Sheet Sales"), text: sheet("customer,amount,remark")),
            .init(location: .named("Sheet Costs"), text: sheet("supplier,price,comment")),
        ], style: .table)

        let costs = chunks.filter { $0.location == .named("Sheet Costs") }
        XCTAssertGreaterThan(costs.count, 1)
        XCTAssertTrue(costs[0].text.hasPrefix("supplier,price,comment"))
        XCTAssertTrue(costs.dropFirst().allSatisfy { $0.header == "book.xlsx › Sheet Costs\nsupplier,price,comment" })
    }

    func testCodeBreaksAtBlankLinesWithoutOverlap() {
        let function = (1...12).map { "    let value\($0) = compute(input: \($0), factor: \($0 * 2))" }.joined(separator: "\n")
        let source = (1...8).map { "func step\($0)() {\n\(function)\n}" }.joined(separator: "\n\n")
        let chunks = KnowledgeChunker.chunks(
            title: "steps.swift", sections: [.init(location: .lines(1, source.split(separator: "\n", omittingEmptySubsequences: false).count), text: source)],
            style: .code
        )

        XCTAssertGreaterThan(chunks.count, 1)
        for chunk in chunks {
            XCTAssertEqual(chunk.overlap, 0)
            XCTAssertTrue(chunk.text.hasPrefix("func step"))
            XCTAssertTrue(chunk.text.hasSuffix("}"), "a passage ends with a whole function")
        }
    }

    func testTranscriptWindowsJoinTheSameSpeakerAndKeepTimes() {
        let chunks = KnowledgeChunker.chunks(title: "Weekly sync", records: [
            .init(text: "Good morning.", speaker: "Mark", start: 0, end: 2),
            .init(text: "Shall we start with pricing?", speaker: "Mark", start: 2, end: 5),
            .init(text: "Yes, the new price is twelve euros.", speaker: "Sarah", start: 5, end: 9),
            .init(text: "Next topic: the release.", speaker: "Mark", start: 200, end: 204),
        ])

        XCTAssertEqual(chunks.count, 2, "a gap beyond the window starts a new passage")
        XCTAssertEqual(chunks[0].text, "Mark: Good morning. Shall we start with pricing?\nSarah: Yes, the new price is twelve euros.")
        XCTAssertEqual(chunks[0].location, .time(start: 0, end: 9))
        XCTAssertEqual(chunks[0].speaker, "Mark, Sarah")
        XCTAssertEqual(chunks[0].header, "Weekly sync › 00:00:00-00:00:09 › Mark, Sarah")
        XCTAssertEqual(chunks[1].location, .time(start: 200, end: 204))
    }

    func testAnUnbrokenLineIsCutAndNothingIsLost() {
        let line = String(repeating: "x", count: 5_000)
        let chunks = KnowledgeChunker.chunks(title: "blob.txt", sections: [.init(location: .lines(1, 1), text: line)])

        XCTAssertTrue(chunks.allSatisfy { $0.text.count <= KnowledgeChunker.maximum })
        XCTAssertEqual(chunks.map(\.text).joined(), line)
    }
}
