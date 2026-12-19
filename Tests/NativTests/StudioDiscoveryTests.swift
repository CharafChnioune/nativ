import XCTest

final class StudioDiscoveryTests: XCTestCase {
    private let id = "mlx-community/Qwen3-4B-4bit"
    private let revision = String(repeating: "a", count: 40)

    private func data(_ replacements: [String: Any] = [:]) throws -> Data {
        var document: [String: Any] = [
            "id": id, "sha": revision, "library_name": "mlx", "private": false, "gated": false,
            "createdAt": "2026-01-01", "tags": ["mlx", "safetensors"], "pipeline_tag": "text-generation",
            "cardData": ["base_model": ["Qwen/Qwen3-4B"]],
            "siblings": [["rfilename": "model.safetensors", "size": 2_263_022_529],
                         ["rfilename": "README.md", "size": 500]],
            "safetensors": ["parameters": ["U32": 87], "total": 87]
        ]
        for (key, value) in replacements { document[key] = value }
        return try JSONSerialization.data(withJSONObject: document)
    }

    private func detail(_ replacements: [String: Any] = [:]) throws -> StudioDiscovery.Metadata {
        try StudioDiscovery.Metadata(data(replacements), expected: id, requireMLX: true)
    }

    func testOnlyPublicHubIDsAndBoundedLists() throws {
        XCTAssertEqual(try StudioDiscovery.Request("studio_mlx_search", #"{"query":"Qwen3-4B"}"#), .lookup("Qwen3-4B"))
        XCTAssertEqual(try StudioDiscovery.Request("studio_mlx_card", #"{"repo_id":"mlx-community/Qwen3-4B-4bit"}"#), .read([id]))
        for input in [
            #"{"repo_id":"https://huggingface.co/user/model"}"#, #"{"repo_id":"owner/../model"}"#,
            #"{"repo_id":"owner/name?token=test"}"#, #"{"repo_id":"user/repo","token":"ignored"}"#,
            #"{"repo_ids":[]}"#, #"{"repo_ids":["a/b","a/B"]}"#,
            #"{"repo_ids":["a/b","a/c","a/d","a/e","a/f"]}"#
        ] { XCTAssertThrowsError(try StudioDiscovery.Request("studio_mlx_card", input)) }
        XCTAssertThrowsError(try StudioDiscovery.Request("studio_mlx_search", #"{"query":"private@example.org"}"#))
        XCTAssertThrowsError(try StudioDiscovery.Request("web_search", #"{"query":"Qwen3"}"#))
    }

    func testRejectsPrivateGatedMutableAndWrongFormatVariants() throws {
        XCTAssertThrowsError(try detail(["private": true]))
        XCTAssertThrowsError(try detail(["gated": "manual"]))
        XCTAssertThrowsError(try detail(["sha": "main"]))
        XCTAssertThrowsError(try detail(["id": "mlx-community/Other"]))
        XCTAssertThrowsError(try detail(["library_name": "gguf"]))
        XCTAssertThrowsError(try detail(["siblings": [["rfilename": "adapter_model.safetensors"]]]))
    }

    func testPackedTensorsAreNotParameterCountsAndWeightsUseBinaryUnits() throws {
        let metadata = try detail()
        XCTAssertEqual(metadata.base, "Qwen/Qwen3-4B")
        XCTAssertEqual(metadata.bytes, 2_263_022_529)
        XCTAssertNil(metadata.tensorParameters)
        let native = try detail(["safetensors": ["parameters": ["BF16": 4_022_468_096], "total": 4_022_468_096]])
        XCTAssertEqual(native.tensorParameters, 4_022_468_096)
        XCTAssertEqual(StudioDiscovery.weightGiB(parameters: 8_589_934_592, bits: 4), 4)
        XCTAssertNil(StudioDiscovery.weightGiB(parameters: -1, bits: 8))
        XCTAssertNil(StudioDiscovery.weightGiB(parameters: 10, bits: nil))
    }

    func testIndependentParameterSourceAndConflictingPrecision() throws {
        let release = StudioDiscovery.Source(repo_id: id, revision: revision, url: "https://huggingface.co/" + id,
            created: "2026-01-01", updated: nil, excerpt: "MLX", truncated: false)
        func examine(_ config: String) throws -> StudioDiscovery.Page {
            StudioDiscovery.describe(detail: try detail(), variant: release, original: nil, originalCount: 4_022_468_096,
                                     config: Data(config.utf8), configURL: "config.json", notes: [])
        }
        let clear = try examine(#"{"quantization":{"bits":4}}"#)
        XCTAssertEqual(clear.bits, 4)
        XCTAssertEqual(clear.parameters, 4_022_468_096)
        XCTAssertEqual(try XCTUnwrap(clear.theoretical_gib), 4_022_468_096.0 / 2 / 1_073_741_824, accuracy: 1e-10)
        let disagreement = try examine(#"{"quantization":{"bits":8}}"#)
        XCTAssertNil(disagreement.theoretical_gib)
        XCTAssertTrue(disagreement.notes.contains { $0.contains("4 bits") && $0.contains("8 bits") })
        let mixed = try examine(#"{"quantization":{"bits":4,"layers.2":{"bits":8}}}"#)
        XCTAssertNil(mixed.theoretical_gib)
    }
}
