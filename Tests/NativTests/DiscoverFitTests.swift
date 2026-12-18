import XCTest

@MainActor
final class DiscoverFitTests: XCTestCase {
    private let sha = String(repeating: "a", count: 40)

    private func variant(_ bits: Int, family: String = "glm4_moe_lite", gated: Bool = false) throws -> HuggingFaceModel {
        let data = try JSONSerialization.data(withJSONObject: [
            "id": "mlx-community/GLM-4.7-Flash-\(bits)bit", "sha": sha, "library_name": "mlx",
            "tags": ["mlx", "safetensors"], "pipeline_tag": "text-generation", "gated": gated,
            "config": ["model_type": family, "quantization_config": ["bits": bits]] as [String: Any]
        ])
        return try JSONDecoder().decode(HuggingFaceModel.self, from: data)
    }

    private func query(_ mode: DiscoverFitFilter, peers: [String] = ["air"], online: Bool = true) throws -> DiscoverFitQuery {
        .init(mode: mode, candidates: try [4, 8].map { DiscoverCandidate(try variant($0)) },
              peers: peers, serverRunning: online, sharing: mode == .split, refresh: 0)
    }

    private func reply(_ input: DiscoverFitQuery, old: Bool = false, ranks: Int = 2) -> DiscoverFitReply {
        .init(results: input.candidates.enumerated().map { index, item in
            .init(repo: item.repo, revision: old ? String(repeating: "b", count: 40) : sha,
                  local: .init(state: index == 0 ? "fits" : "does_not_fit", requiredBytes: 123, rankCount: nil),
                  split: .init(state: "fits", requiredBytes: 245, rankCount: ranks))
        })
    }

    func testPrecisionAccessAndFamilyFiltersIntersect() throws {
        let four = try variant(4)
        let eight = try variant(8, gated: true)
        XCTAssertTrue(four.matchesDiscoverFilters(capabilities: [], access: .open, bits: 4, fit: .split, hasQuery: false))
        XCTAssertFalse(four.matchesDiscoverFilters(capabilities: [], access: .open, bits: 8, fit: .all, hasQuery: false))
        XCTAssertFalse(eight.matchesDiscoverFilters(capabilities: [], access: .open, bits: 8, fit: .all, hasQuery: false))
        XCTAssertTrue(eight.matchesDiscoverFilters(capabilities: [], access: .gated, bits: 8, fit: .all, hasQuery: false))
        XCTAssertFalse(try variant(4, family: "qwen3").maySupportDistributedChat)
    }

    func testSplitApprovalHasAnExactRevisionAndDownloadEstimate() throws {
        let model = try variant(4)
        var estimate = DiscoverFitReply.Estimate(state: "fits", requiredBytes: 123, rankCount: 2)
        XCTAssertNil(DiscoverSplitChoice(model, estimate: estimate))
        estimate.downloadBytes = 456
        let choice = try XCTUnwrap(DiscoverSplitChoice(model, estimate: estimate))
        XCTAssertEqual(choice.revision, sha)
        XCTAssertEqual(choice.id, model.id)
        XCTAssertEqual(choice.missing, 456)
        estimate.downloadBytes = -1
        XCTAssertNil(DiscoverSplitChoice(model, estimate: estimate))
    }

    func testServerReplyDecodesLocalAndDistributedEstimates() throws {
        let source = #"{"results":[{"repo":"org/variant","revision":"rev","split":{"state":"fits","rank_count":2,"required_bytes":20,"download_bytes":12}}]}"#
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let item = try XCTUnwrap(decoder.decode(DiscoverFitReply.self, from: Data(source.utf8)).results.first)
        XCTAssertEqual(item.split?.downloadBytes, 12)
        XCTAssertEqual(item.split?.rankCount, 2)
        XCTAssertEqual(item.split?.requiredBytes, 20)
        XCTAssertNil(item.local)
    }

    func testFitIsPerQuantizationAndPerMode() async throws {
        let checks = DiscoverFitChecks()
        let local = try query(.local)
        await checks.check(local) { _, _ in self.reply(local) }
        XCTAssertEqual(Set(checks.matches.keys), [local.candidates[0]])
        XCTAssertEqual(checks.unknown, 0)
        let split = try query(.split)
        await checks.check(split) { _, _ in self.reply(split) }
        XCTAssertEqual(checks.matches.count, 2)
        XCTAssertTrue(checks.matches.values.allSatisfy { $0.rankCount == 2 })
        await checks.check(split) { _, _ in self.reply(split, ranks: 3) }
        XCTAssertTrue(checks.matches.isEmpty)
        await checks.check(split) { _, _ in self.reply(split, ranks: 1) }
        XCTAssertTrue(checks.matches.isEmpty)
    }

    func testOfflineAndAllDoNotRequestMetadataAndClearOldFits() async throws {
        let checks = DiscoverFitChecks()
        let split = try query(.split)
        await checks.check(split) { _, _ in self.reply(split) }
        for request in try [query(.split, peers: []), query(.all), query(.local, online: false)] {
            await checks.check(request) { _, _ in
                XCTFail("No metadata request was expected")
                return .init(results: [])
            }
            XCTAssertTrue(checks.matches.isEmpty)
            XCTAssertFalse(checks.checking)
        }
    }

    func testMissingMetadataWrongRevisionAndFailedRefreshAreNotFits() async throws {
        let checks = DiscoverFitChecks()
        let local = try query(.local)
        await checks.check(local) { _, _ in self.reply(local, old: true) }
        XCTAssertEqual(checks.unknown, 2)
        XCTAssertTrue(checks.matches.isEmpty)
        await checks.check(local) { _, _ in self.reply(local) }
        await checks.check(local) { _, _ in throw URLError(.timedOut) }
        XCTAssertTrue(checks.matches.isEmpty)
        XCTAssertEqual(checks.unknown, 2)
        await checks.check(local) { _, _ in .init(results: []) }
        XCTAssertTrue(checks.matches.isEmpty)
    }

    func testLateResultCannotOverwriteNewFilter() async throws {
        let checks = DiscoverFitChecks()
        let split = try query(.split)
        let local = try query(.local)
        await checks.check(split) { _, _ in
            await checks.check(local) { _, _ in self.reply(local) }
            return self.reply(split)
        }
        XCTAssertEqual(checks.query, local)
        XCTAssertEqual(checks.matches.count, 1)
        XCTAssertFalse(checks.checking)
    }
}
