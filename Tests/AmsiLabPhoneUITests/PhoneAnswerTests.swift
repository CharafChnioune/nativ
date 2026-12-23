import XCTest

final class PhoneAnswerTests: XCTestCase {
    func testCodeKeepsIndentationAndLiteralOperators() throws {
        let blocks = PhoneAnswer.blocks("## Code\n\n~~~swift\nif a < b {\n    run()\n}\n~~~\n\nDone.")
        XCTAssertEqual(blocks.count, 3)
        guard case .heading(2, let title) = blocks.first else { return XCTFail("Missing heading") }
        XCTAssertEqual(String(title.characters), "Code")
        XCTAssertEqual(blocks[1], .code("swift", "if a < b {\n    run()\n}"))
    }

    func testTableKeepsEmptyCellsAndEscapedPipe() throws {
        let blocks = PhoneAnswer.blocks("| A | B | C |\n| --- | --- | --- |\n| 2 | | a\\|b |\n| | 3 | end |")
        guard case .table(let rows) = blocks.first else { return XCTFail("Missing table") }
        XCTAssertEqual(rows.map { $0.map { String($0.characters) } }, [["A", "B", "C"], ["2", "", "a|b"], ["", "3", "end"]])
    }

    func testNormalReplyKeepsLineBreaks() throws {
        guard case .text(let reply) = PhoneAnswer.blocks("One\nTwo").first else { return XCTFail("Missing text") }
        XCTAssertEqual(String(reply.characters), "One\nTwo")
    }
}
