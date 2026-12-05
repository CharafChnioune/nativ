import XCTest

@MainActor
final class ArtifactSearchIndexTests: XCTestCase {
    private let mistral = "nativ-community/Mistral-Multimodal-Embed-1B-bf16"

    /// A unit vector whose similarity to `[1, 0]` is `score`.
    private func vector(scoring score: Float) -> [Float] { [score, (1 - score * score).squareRoot()] }

    func testOnlyMeasuredModelsLeaveTheBuiltInProfile() {
        XCTAssertEqual(ArtifactSearchIndex.profile(for: mistral), .contrastive)
        XCTAssertEqual(ArtifactSearchIndex.profile(for: "/Users/me/Models/mistral-multimodal-embed-1B-MLX"), .contrastive)
        XCTAssertEqual(ArtifactSearchIndex.profile(for: ArtifactSearchIndex.defaultModelID), .init())
        XCTAssertFalse(ArtifactSearchIndex.hasMeasuredProfile("mlx-community/Qwen3-Embedding-0.6B-4bit"))
    }

    func testEachProfileJudgesScoresOnItsOwnScale() {
        let picture = UUID(), otherPicture = UUID(), document = UUID(), otherDocument = UUID()
        let vectors: [UUID: ArtifactSearchIndex.StoredVectors] = [
            picture: .init(visual: [vector(scoring: 0.23)]),
            otherPicture: .init(visual: [vector(scoring: 0.15)]),
            document: .init(text: [vector(scoring: 0.61)]),
            otherDocument: .init(text: [vector(scoring: 0.55)])
        ]
        func ranked(_ profile: ArtifactSearchIndex.Profile, text: [Float]) -> [UUID] {
            ArtifactSearchIndex.rank(vectors, visual: [1, 0], text: text, profile: profile, limit: 10)
        }

        // A contrastive match scores low in absolute terms; text never counts for such a model.
        XCTAssertNil(ArtifactSearchIndex.Profile.contrastive.textPrefix)
        XCTAssertEqual(ranked(.contrastive, text: []), [picture])
        // The built-in model's thresholds drop that picture and keep both documents.
        XCTAssertEqual(ranked(.init(), text: [1, 0]), [document, otherDocument])
    }

    func testBroadQueriesKeepPicturesNearTheBestOne() {
        func found(_ scores: [Float]) -> [Float] {
            let ids = scores.map { _ in UUID() }
            let vectors = Dictionary(uniqueKeysWithValues: zip(ids, scores).map {
                ($0, ArtifactSearchIndex.StoredVectors(visual: [vector(scoring: $1)]))
            })
            return ArtifactSearchIndex.rank(vectors, visual: [1, 0], text: [], profile: .contrastive, limit: 10)
                .map { scores[ids.firstIndex(of: $0)!] }
        }

        // A clear match: only what is close to it comes along.
        XCTAssertEqual(found([0.24, 0.195, 0.18, 0.15]), [0.24, 0.195])
        // Several clear matches all stay, however far apart.
        XCTAssertEqual(found([0.30, 0.21, 0.17]), [0.30, 0.21])
        // No clear match (a broad query): everything near the best one above the floor.
        XCTAssertEqual(found([0.19, 0.18, 0.165, 0.15]), [0.19, 0.18, 0.165])
        // Nothing reaches the floor.
        XCTAssertEqual(found([0.15, 0.11]), [])
    }

    func testAnotherModelStartsTheIndexOver() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stored = "{\"\(UUID().uuidString)\":{\"visual\":[[1,0]],\"text\":[]}}"

        // A file from before the model was recorded belongs to the built-in model.
        let legacy = directory.appendingPathComponent("legacy.json")
        try Data(stored.utf8).write(to: legacy)
        var index = ArtifactSearchIndex(storageURL: legacy)
        index.adopt(ArtifactSearchIndex.defaultModelID)
        XCTAssertTrue(index.hasIndex)
        index.adopt(mistral)
        XCTAssertFalse(index.hasIndex)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))

        let current = directory.appendingPathComponent("current.json")
        try Data("{\"model\":\"\(mistral)\",\"vectors\":\(stored)}".utf8).write(to: current)
        index = ArtifactSearchIndex(storageURL: current)
        index.adopt(mistral)
        XCTAssertEqual(index.indexedCount, 1)
        index.adopt(ArtifactSearchIndex.defaultModelID)
        XCTAssertEqual(index.indexedCount, 0)
    }
}
