import Combine
import Foundation
import XCTest

final class HuggingFaceCuratedModelLoaderTests: XCTestCase {
    func testBoundsFetchConcurrencyAndPreservesSuccessfulModelOrder() async throws {
        let ids = (0..<12).map { "org/model-\($0)-9B-4bit" }
        let missingID = ids[4]
        let invalidID = ids[8]
        var preparedPayloads = try Dictionary(
            uniqueKeysWithValues: ids.map { ($0, try modelData(id: $0)) }
        )
        preparedPayloads[missingID] = nil
        preparedPayloads[invalidID] = Data("not-json".utf8)
        let payloads = preparedPayloads
        let probe = CuratedFetchProbe(payloads: payloads)
        let loader = HuggingFaceCuratedModelLoader(maximumConcurrentRequests: 3) { id in
            await probe.fetch(id: id)
        }

        let models = await loader.load(ids: ids)
        let maximumConcurrency = await probe.maximumConcurrency

        XCTAssertEqual(
            models.map(\.id),
            ids.filter { $0 != missingID && $0 != invalidID }
        )
        XCTAssertEqual(maximumConcurrency, 3)
    }

    func testRepeatedCuratedModelDecodingIsStable() async throws {
        let ids = (0..<12).map { "org/model-\($0)-9B-4bit" }
        let payloads = try Dictionary(
            uniqueKeysWithValues: ids.map { ($0, try modelData(id: $0)) }
        )
        let loader = HuggingFaceCuratedModelLoader { id in
            payloads[id]
        }

        for _ in 0..<50 {
            let models = await loader.load(ids: ids)
            XCTAssertEqual(models.map(\.id), ids)
        }
    }

    func testMLXCatalogRequiresBothFormatAndAnMLXRelease() throws {
        let fixtures: [(String, [String: Any], Bool)] = [
            ("mlx-community/Ministral-3-3B-Instruct-2512-4bit", ["library_name": "vllm", "tags": ["safetensors", "mlx"]], true),
            ("lmstudio-community/GLM-4.7-Flash-MLX-8bit", ["library_name": "transformers"], true),
            ("independent/Voice", ["library_name": "mlx-audio"], true),
            ("independent/Chat", ["tags": ["MLX-VLM"]], true),
            ("independent/Chat-MLX-4bit", [:], true),
            ("independent/Chat", ["tags": ["safetensors", "text-generation"], "config": ["model_type": "qwen3"]], false),
            ("independent/Chat", ["tags": ["base_model:mlx-community/Chat"]], false),
            ("independent/NotMLX", [:], false),
            ("mlx-community/Chat-GGUF", ["tags": ["mlx", "safetensors"]], false),
            ("independent/Chat-MLX", ["tags": ["gguf", "safetensors"]], false),
            ("lmstudio-community/GLM-4.7-Flash-GGUF", ["tags": ["gguf"]], false),
            ("mlx-community/Chat-ONNX", [:], false),
            ("mlx-community/Chat-llama.cpp", [:], false),
            ("mlx-community/Chat", ["config": ["quantization_config": ["quant_method": "gptq"]]], false),
            ("independent/Chat-MLX", ["library_name": "openvino"], false),
            ("independent/Chat-MLX", ["pipeline_tag": "text-generation", "config": ["model_type": "unsupported-fixture"]], false),
            ("independent/Chat-MLX", ["siblings": [["rfilename": "pytorch_model.bin"]]], false),
            ("independent/Chat-MLX", ["siblings": [["rfilename": "adapter_model.safetensors"]]], false),
            ("mlx-community/Model-4bit", ["siblings": []], false),
        ]
        for (id, fields, expected) in fixtures {
            var payload: [String: Any] = ["id": id, "siblings": [["rfilename": "model.safetensors"]]]
            payload.merge(fields) { _, rhs in rhs }
            let data = try JSONSerialization.data(withJSONObject: payload)
            let model = try JSONDecoder().decode(HuggingFaceModel.self, from: data)
            XCTAssertEqual(model.isMLXCatalogEligible, expected, id)
        }
    }

    func testNemoChonkSearchFindsUntaggedNativeAndConvertedMLXReleases() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CatalogFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = HuggingFaceHubClient(session: session)
        for query in ["", "nemochonk", "NemoChonk Nano", "Mistral 5", "mlx"] {
            let page = try await client.search(query: query, sort: .downloads, capabilities: [.vision], token: nil)
            let supported = page.models.filter { $0.isMLXCatalogEligible && $0.capabilities.contains(.vision) }
            XCTAssertEqual(Set(supported.map(\.id)), Set(NemoChonkNano.allCases.map(\.rawValue)), query)
        }
        for release in NemoChonkNano.allCases {
            let page = try await client.search(query: release.rawValue, sort: .downloads, capabilities: [], token: nil)
            let model = try XCTUnwrap(page.models.first)
            XCTAssertEqual(model.id, release.rawValue)
            XCTAssertEqual(model.support, .supported)
            XCTAssertEqual(model.provider, .mistral)
            XCTAssertEqual(model.capabilities, [.text, .vision, .tools, .reasoning])
            XCTAssertEqual(model.quantizationLabel, release == .duckets ? "MXFP4 + BF16" : "MXFP4 + FP8")
            XCTAssertTrue(model.matchesDiscoverFilters(capabilities: [.text], access: .open, bits: 4, fit: .local, hasQuery: false))
            XCTAssertFalse(model.matchesDiscoverFilters(capabilities: [], access: .all, bits: 4, fit: .split, hasQuery: true))
            let stale = DiscoverFitReply.Estimate(state: "fits", requiredBytes: 123, rankCount: 2, downloadBytes: 456)
            XCTAssertNil(DiscoverSplitChoice(model, estimate: stale))
        }
    }

    func testUncensoredNanoIsDiscoverableByNameWithToolsAndLocalFit() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CatalogFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = HuggingFaceHubClient(session: session)
        for query in ["uncensored", "Mistral 5 Uncensored", "NemoChonk Nano Uncensored", "ongecensureerde Mistral"] {
            let page = try await client.search(query: query, sort: .downloads, capabilities: [.tools], token: nil)
            let matches = page.models.filter {
                $0.matchesDiscoverFilters(capabilities: [.tools], access: .open, bits: 4, fit: .local, hasQuery: true)
            }
            XCTAssertEqual(matches.map(\.id), ["OpenUncensored/NemoChonk-Nano-95B-A7B-Uncensored"], query)
        }
    }

    func testOnlyOpenUncensoredExcludesTheUnindexedEditFromDownloads() throws {
        let edit = "abliteration_edit.safetensors"
        let fixture = CatalogFixtureProtocol.release(.openUncensored)
        let files = Set(try XCTUnwrap(fixture["siblings"] as? [[String: String]]).compactMap { $0["rfilename"] })
        XCTAssertTrue(files.contains(edit))
        XCTAssertTrue(NemoChonkNano.openUncensored.acceptsHubFiles(files, modelType: nil))
        XCTAssertFalse(NemoChonkNano.mistral.acceptsHubFiles(files, modelType: nil))
        XCTAssertFalse(NemoChonkNano.openUncensored.accepts(files, modelType: nil))
        XCTAssertTrue(NemoChonkNano.openUncensored.accepts(files.subtracting([edit]), modelType: nil))
        for release in NemoChonkNano.allCases {
            let patterns = HuggingFaceDownloadFilePolicy.pythonListLiteral(repoID: release.rawValue)
            XCTAssertEqual(patterns.contains(edit), release == .openUncensored)
        }
    }

    func testNemoChonkRejectsIncompleteSnapshotsFlashAndOtherConversions() throws {
        for release in NemoChonkNano.allCases {
            let fixture = CatalogFixtureProtocol.release(release)
            let files = try XCTUnwrap(fixture["siblings"] as? [[String: String]])
            for fields: [String: Any] in [
                ["id": "mistralai/NemoChonk-Flash-422B-A24B-Preview"],
                ["id": "another/NemoChonk-Nano-MLX", "library_name": "mlx"],
                ["id": "other/MLX", "config": ["model_type": "mistral5", "vision_config": [:]] as [String: Any]],
                ["config": ["model_type": "mistral_large5"]],
                ["siblings": files.dropLast().map { $0 }],
                ["siblings": files.filter { $0["rfilename"] != "tekken.json" }],
                ["siblings": files + [["rfilename": "other.gguf"]]],
                ["siblings": files + [["rfilename": "extra.safetensors"]]],
                ["tags": ["pytorch"]],
            ] {
                let data = try JSONSerialization.data(withJSONObject: fixture.merging(fields) { _, rhs in rhs })
                let model = try JSONDecoder().decode(HuggingFaceModel.self, from: data)
                XCTAssertFalse(model.isMLXCatalogEligible, String(describing: fields))
            }
        }
    }

    func testUnsupportedNemoChonkSearchByNameAndExactIDShowsModelCardOnly() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CatalogFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = HuggingFaceHubClient(session: session)
        for query in ["nemochonk", CatalogFixtureProtocol.nanoID] {
            let page = try await client.search(query: query, sort: .downloads, capabilities: [], token: nil)
            let unsupported = page.models.filter { !$0.isMLXCatalogEligible }
            XCTAssertEqual(unsupported.map(\.id), [CatalogFixtureProtocol.nanoID])
            let model = try XCTUnwrap(unsupported.first)
            XCTAssertEqual(model.support, .unsupported)
            XCTAssertFalse(model.isMLXCatalogEligible)
            XCTAssertTrue(model.matchesDiscoverFilters(capabilities: [], access: .open, bits: 4, fit: .all, hasQuery: true))
            XCTAssertFalse(model.matchesDiscoverFilters(capabilities: [], access: .open, bits: 3, fit: .all, hasQuery: true))
            XCTAssertFalse(model.matchesDiscoverFilters(capabilities: [], access: .gated, bits: nil, fit: .all, hasQuery: true))
            XCTAssertFalse(model.matchesDiscoverFilters(capabilities: [], access: .all, bits: nil, fit: .all, hasQuery: false))
            for mode in [DiscoverFitFilter.local, .split] {
                XCTAssertFalse(model.matchesDiscoverFilters(capabilities: [], access: .all, bits: nil, fit: mode, hasQuery: true))
            }
            let fit = DiscoverFitReply.Estimate(state: "fits", requiredBytes: 123, rankCount: 2, downloadBytes: 456)
            XCTAssertNil(DiscoverSplitChoice(model, estimate: fit))
        }
    }

    func testUnknownFamiliesRequireExplicitMLXLabelsAndModelWeightsForSearch() throws {
        for fields: [String: Any] in [
            ["library_name": "transformers", "tags": ["safetensors"]],
            ["tags": ["mlx", "gguf"]], ["tags": ["mlx", "onnx"]],
            ["siblings": NSNull()], ["siblings": []],
            ["siblings": [["rfilename": "adapter_model.safetensors"]]],
        ] {
            let payload = CatalogFixtureProtocol.nano.merging(fields) { _, rhs in rhs }
            let data = try JSONSerialization.data(withJSONObject: payload)
            let model = try JSONDecoder().decode(HuggingFaceModel.self, from: data)
            XCTAssertFalse(model.isMLXSearchResult, String(describing: fields))
        }
    }

    func testQuantizationPrefersConfigurationAndPreservesFractionalUnknowns() throws {
        let samples: [(String, [String: Any], Int?)] = [
            ("Qwen-8bit", ["quantization_config": ["bits": 6], "quantization": ["bits": 4]], 6),
            ("Qwen", ["quantization": ["bits": 5]], 5),
            ("Qwen-4bit", ["quantization_config": ["bits": 3.5]], nil),
            ("Qwen-3.5bit", [:], nil), ("Qwen-6-bit", [:], 6), ("Qwen-mxfp4", [:], 4),
            ("Qwen-FP16", [:], 16), ("Qwen-bf16", [:], 16), ("Qwen-8B", [:], nil),
        ]
        for (name, config, expected) in samples {
            let data = try JSONSerialization.data(withJSONObject: ["id": "test/\(name)", "config": config])
            XCTAssertEqual(try JSONDecoder().decode(HuggingFaceModel.self, from: data).quantizationBits, expected, name)
        }
    }

    func testSplitSearchAddsThreeTargetedSourcesOnlyWhenBrowsing() throws {
        let normal = try HuggingFaceHubClient.searchURLs(query: "", sort: .trending, capabilities: [], distributedOnly: false)
        let split = try HuggingFaceHubClient.searchURLs(query: "", sort: .trending, capabilities: [], distributedOnly: true)
        let explicit = try HuggingFaceHubClient.searchURLs(query: "GLM", sort: .trending, capabilities: [], distributedOnly: true)
        XCTAssertEqual(split.count, explicit.count + 3)
        XCTAssertEqual(normal.count, explicit.count + NemoChonkNano.allCases.count)
        XCTAssertFalse(split.contains { $0.absoluteString.contains("NemoChonk") })
        XCTAssertTrue(split.contains { $0.absoluteString.contains("filter=glm4_moe_lite") })
        XCTAssertTrue(split.contains { $0.absoluteString.contains("filter=deepseek_v2") })
        XCTAssertTrue(explicit.allSatisfy { $0.absoluteString.contains("search=GLM") })
    }

    @MainActor
    func testCatalogKeepsVisiblePagesStableAcrossFailedAndSparseSources() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CatalogFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = HuggingFaceHubClient(session: session)
        let library = HuggingFaceModelLibrary(client: client)
        library.search(query: "", sort: .downloads, direction: .descending, capabilities: [],
                       predicate: { _ in true }, token: nil)
        for await searching in library.$isSearching.values where !searching { break }
        let first = library.models.map(\.id)
        XCTAssertEqual(first.count, 24)
        XCTAssertTrue(library.canGoToNextPage)
        library.goToNextPage(token: nil)
        for await searching in library.$isSearching.values where !searching { break }
        XCTAssertEqual(library.pageNumber, 2)
        XCTAssertEqual(library.models.map(\.id), ["test/Later-MLX"])
        XCTAssertFalse(library.canGoToNextPage)
        library.goToPreviousPage()
        XCTAssertEqual(library.models.map(\.id), first)

        let direct = try await client.search(query: "test/Chat-GGUF", sort: .downloads, capabilities: [], token: nil)
        XCTAssertTrue(direct.models.isEmpty)
    }

    private func modelData(id: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "id": id,
            "downloads": 100,
            "likes": 10,
            "pipeline_tag": "text-generation",
            "library_name": "mlx",
            "tags": ["text-generation"],
            "private": false,
            "gated": false,
            "safetensors": [
                "parameters": ["F16": 2_000_000]
            ]
        ])
    }
}

private final class CatalogFixtureProtocol: URLProtocol, @unchecked Sendable {
    static let nanoID = "mlx-community/NemoChonk-Nano-95B-A7B-Preview-oQ4e-mtp"
    static var nano: [String: Any] {
        [
            "id": nanoID, "sha": String(repeating: "a", count: 40),
            "library_name": "mlx", "tags": ["safetensors", "mlx"], "pipeline_tag": "image-text-to-text",
            "config": ["model_type": "mistral_large5", "architectures": ["MistralLarge5ForConditionalGeneration"],
                       "quantization_config": ["bits": 4]] as [String: Any],
            "siblings": [["rfilename": "model-00001-of-00012.safetensors"]],
        ]
    }

    static func release(_ release: NemoChonkNano) -> [String: Any] {
        let native = release != .duckets
        let prefix = native ? "consolidated" : "model"
        let count = native ? 4 : 14
        var files = ["params.json", "tekken.json", "\(prefix).safetensors.index.json"]
        if release == .openUncensored { files.append("abliteration_edit.safetensors") }
        if !native { files += ["config.json", "tokenizer_config.json"] }
        files += (1...count).map { String(format: "\(prefix)-%05d-of-%05d.safetensors", $0, count) }
        return [
            "id": release.rawValue, "sha": String(repeating: "b", count: 40),
            "config": native ? [:] : ["model_type": "mistral5"],
            "tags": native ? ["vLLM"] : ["mlx", "safetensors", "mlx-vlm", "mxfp4"],
            "siblings": files.map { ["rfilename": $0] },
        ]
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func model(_ name: String, _ downloads: Int) -> [String: Any] {
            ["id": "test/\(name)", "tags": ["safetensors"], "downloads": downloads]
        }
        let body: Any
        var status = 200
        var headers = [String: String]()
        if let nano = NemoChonkNano.allCases.first(where: { url.path.hasSuffix("/" + $0.rawValue) }) {
            body = Self.release(nano)
        } else if let search = items.first(where: { $0.name == "search" })?.value,
                  let nano = NemoChonkNano(rawValue: search),
                  !items.contains(where: { $0.name == "filter" }) {
            body = [Self.release(nano)]
        } else if url.path.hasSuffix("/" + Self.nanoID) {
            body = Self.nano
        } else if items.contains(URLQueryItem(name: "search", value: "nemochonk")) {
            body = [Self.nano, model("NemoChonk-GGUF", 100)]
        } else if url.path.hasSuffix("/Chat-GGUF") {
            body = model("Chat-GGUF", 100)
        } else if items.contains(URLQueryItem(name: "cursor", value: "next")) {
            body = [model("Later-MLX", 999), model("Chat-MLX-0", 99)]
        } else if items.contains(URLQueryItem(name: "cursor", value: "sparse")) {
            body = [model("Skip-GGUF", 1)]
            headers["Link"] = "<https://huggingface.co/api/models?cursor=next>; rel=\"next\""
        } else if items.contains(URLQueryItem(name: "filter", value: "mlx")) {
            // Fill the first page exactly, including the native Nano sources above.
            body = (0..<(24 - NemoChonkNano.allCases.count)).map { model("Chat-MLX-\($0)", $0) }
            headers["Link"] = "<https://huggingface.co/api/models?cursor=sparse>; rel=\"next\""
        } else {
            status = 503
            body = ["error": "Source unavailable"]
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: body))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private actor CuratedFetchProbe {
    private let payloads: [String: Data]
    private var activeFetches = 0
    private(set) var maximumConcurrency = 0

    init(payloads: [String: Data]) {
        self.payloads = payloads
    }

    func fetch(id: String) async -> Data? {
        activeFetches += 1
        maximumConcurrency = max(maximumConcurrency, activeFetches)
        defer { activeFetches -= 1 }

        let delayBucket = id.utf8.reduce(0) { $0 + Int($1) } % 4 + 1
        let delay = UInt64(delayBucket) * 2_000_000
        do {
            try await Task.sleep(nanoseconds: delay)
        } catch {
            return nil
        }
        return payloads[id]
    }
}
