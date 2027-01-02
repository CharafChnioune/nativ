import XCTest

final class KnowledgeSearchMathTests: XCTestCase {
    func testWordQueryQuotesEveryTokenSoOperatorsStayInert() {
        XCTAssertEqual(KnowledgeFTSQuery.make("Coördinatie van de begroting, de BEGROTING!"), "\"coordinatie\"* OR \"van\" OR \"de\" OR \"begroting\"*")
        XCTAssertEqual(KnowledgeFTSQuery.make("NOT (a OR b) \"quoted\" NEAR*"), "\"not\" OR \"or\" OR \"quoted\"* OR \"near\"")
        XCTAssertNil(KnowledgeFTSQuery.make("  !! ? "))
    }

    func testWordQueryMatchesAcrossDiacriticsAndPlurals() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let database = try KnowledgeDatabase(url: url)
        try database.execute("CREATE VIRTUAL TABLE docs USING fts5(text, tokenize='unicode61 remove_diacritics 2')")
        try database.execute("INSERT INTO docs VALUES (?)", [.text("De coördinatie van de begrotingen loopt via Utrecht.")])
        try database.execute("INSERT INTO docs VALUES (?)", [.text("Pinguïns kunnen niet vliegen.")])

        func matches(_ query: String) throws -> Int64 {
            try database.rows("SELECT count(*) FROM docs WHERE docs MATCH ?", [.text(XCTUnwrap(KnowledgeFTSQuery.make(query)))])[0][0].int
        }
        XCTAssertEqual(try matches("coordinatie begroting"), 1)
        XCTAssertEqual(try matches("pinguin"), 1)
        XCTAssertEqual(try matches("kwartaalcijfers"), 0)
    }

    func testAWordMatchIsSolidWhenItCoversTheRarePartOfTheQuestion() {
        let tokens = KnowledgeFTSQuery.tokens(of: "Wat is de begroting van Utrecht?")
        XCTAssertEqual(tokens, ["wat", "is", "de", "begroting", "van", "utrecht"])
        // Of 1,000 passages nearly all contain the small words; 20 mention a budget and 3 mention Utrecht.
        let weights = zip(tokens, [900, 950, 990, 20, 940, 3]).map { KnowledgeFTSQuery.weight(matches: $1, of: 1_000) }
        XCTAssertGreaterThan(weights[5], weights[3])
        XCTAssertGreaterThan(weights[3], 10 * weights[2])

        let coverage = { KnowledgeFTSQuery.coverage(of: tokens, weights: weights, in: $0) }
        XCTAssertLessThan(coverage("Wat is de reden van het uitstel?"), 0.1, "sharing only small words is no match")
        XCTAssertGreaterThan(coverage("De BEGROTINGEN van Utrecht zijn openbaar."), 0.9, "capitals and plurals do not matter")
        XCTAssertEqual(coverage("Begroting 2027"), weights[3] / weights.reduce(0, +), accuracy: 1e-9)
        XCTAssertEqual(coverage(""), 0)
        XCTAssertEqual(KnowledgeFTSQuery.coverage(of: [], weights: [], in: "tekst"), 0)
    }

    func testVectorsSurviveStorageCutToSizeAndAtUnitLength() throws {
        let vector: [Float] = [3, 4, 12, 0.5, -2, 1]
        let stored = try XCTUnwrap(KnowledgeVectorCodec.encode(vector, dimensions: 3))
        XCTAssertEqual(stored.count, 3 * 2, "float16, three dimensions")
        let restored = KnowledgeVectorCodec.decode(stored)
        XCTAssertEqual(restored.count, 3)
        for (value, expected) in zip(restored, [3.0 / 13, 4.0 / 13, 12.0 / 13] as [Float]) {
            XCTAssertEqual(value, expected, accuracy: 1e-3)
        }
        XCTAssertEqual(restored.reduce(0) { $0 + $1 * $1 }, 1, accuracy: 1e-3)

        XCTAssertNil(KnowledgeVectorCodec.encode([0, 0, 0]))
        XCTAssertNil(KnowledgeVectorCodec.encode([1, .nan]))
        XCTAssertNil(KnowledgeVectorCodec.encode([]))
        // A slice that does not start at offset zero, and a truncated blob, still decode.
        XCTAssertEqual(KnowledgeVectorCodec.decode((Data([0xFF]) + stored).dropFirst()), restored)
        XCTAssertEqual(KnowledgeVectorCodec.decode(stored.dropLast()), Array(restored.prefix(2)))
        XCTAssertEqual(KnowledgeVectorCodec.decode(Data()), [])
    }

    func testFusionRewardsAgreementAndHonoursWeights() {
        // What both lists found outranks what only one list put first.
        XCTAssertEqual(KnowledgeFusion.rank([["a", "b", "c"], ["d", "b", "a"]]).map(\.id), ["a", "b", "d", "c"])
        // With word search counting for a quarter, its favourite no longer outranks the vector list.
        XCTAssertEqual(KnowledgeFusion.rank([["a", "b"], ["z", "y"]], weights: [1, 0.25]).map(\.id), ["a", "b", "z", "y"])
        // Equal scores keep the order of first appearance.
        XCTAssertEqual(KnowledgeFusion.rank([["x"], ["y"]]).map(\.id), ["x", "y"])
    }

    func testPartialWordMatchesBreakTextAndScanTiesWithoutChangingRanksOrAdmittingWeakHits() {
        let lists = [[String](), ["report", "appendix"], ["scan", "photo"]]
        let partial = ["report": 0.01, "scan": 0.43, "appendix": 0.49, "unrelated": 0.48]
        let results = KnowledgeFusion.rank(lists, coverage: partial)
        XCTAssertEqual(results.map(\.id), ["scan", "report", "appendix", "photo"])
        XCTAssertEqual(results.map(\.score), KnowledgeFusion.rank(lists).map(\.score))
        XCTAssertEqual(KnowledgeFusion.rank(lists, coverage: ["report": 0.2, "scan": 0.2]).first?.id, "report")
    }

    func testMatrixReturnsTheClosestRowsAboveTheFloor() {
        var matrix = KnowledgeMatrix(dimensions: 2)
        matrix.append(id: 10, vector: [1, 0])
        matrix.append(id: 20, vector: [0.6, 0.8])
        matrix.append(id: 30, vector: [0, 1])
        matrix.append(id: 40, vector: [1, 0, 0])   // wrong size: ignored

        XCTAssertEqual(matrix.count, 3)
        XCTAssertEqual(matrix.top(2, for: [1, 0]).map(\.id), [10, 20])
        XCTAssertEqual(matrix.top(2, for: [1, 0]).map(\.score), [1, 0.6])
        XCTAssertEqual(matrix.top(5, for: [1, 0], floor: 0.5).map(\.id), [10, 20])
        XCTAssertEqual(matrix.top(5, for: [1, 0, 0]).count, 0, "a query of another size matches nothing")

        var bySource = KnowledgeMatrix(dimensions: 2)
        bySource.append(id: 1, source: 7, vector: [1, 0])
        bySource.append(id: 2, source: 8, vector: [0.8, 0.6])
        XCTAssertEqual(bySource.top(5, for: [1, 0], sources: [8]).map(\.id), [2])
    }

    func testShortlistMatchesStableFullSortWithTiesFiltersAndSparseMatches() {
        var matrix = KnowledgeMatrix(dimensions: 2)
        for i in 0..<3072 {
            let score = Float((i * 13) % 37 - 18) / 20
            matrix.append(id: Int64(4000 - i), source: Int64(i % 7), vector: [score, 1])
        }
        let query: [Float] = [1, 0]
        for sources: Set<Int64>? in [nil, [], [2, 5]] {
            for floor: Float in [-1, 0.9, 1] {
                let all = matrix.top(matrix.count, for: query, floor: floor, sources: sources)
                for count in [1, 20, 50, 100, 101] {
                    let top = matrix.top(count, for: query, floor: floor, sources: sources)
                    XCTAssertEqual(top.map(\.id), all.prefix(count).map(\.id))
                    XCTAssertEqual(top.map(\.score), all.prefix(count).map(\.score))
                }
            }
        }
    }

    func testSelectionSpreadsOverSourcesAndMergesNeighbours() {
        let ranked = ["a1", "a2", "a3", "a4", "b1", "a5", "c1"]
        XCTAssertEqual(KnowledgeSelection.diversify(ranked, limit: 6, perSource: 3) { String($0.prefix(1)) },
                       ["a1", "a2", "a3", "b1", "c1", "a4"])
        XCTAssertEqual(KnowledgeSelection.diversify(["a1", "a2"], limit: 5, perSource: 1) { String($0.prefix(1)) }, ["a1", "a2"],
                       "a chat with one document is not starved")

        // Neighbours count only while they are in the same part of the file, and never across a gap.
        let pages = [1, 2, 2, 2, 3, 2]
        XCTAssertEqual(Array(KnowledgeSelection.run(around: 2, in: pages) { $0 == 2 }), [2, 2, 2])
        XCTAssertEqual(Array(KnowledgeSelection.run(around: 0, in: pages) { $0 == 1 }), [1])
        XCTAssertEqual(Array(KnowledgeSelection.run(around: 9, in: pages) { _ in true }), [])
    }
}
