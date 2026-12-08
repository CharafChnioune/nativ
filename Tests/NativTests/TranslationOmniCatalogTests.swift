import Foundation
import XCTest

final class TranslationOmniCatalogTests: XCTestCase {
    private static let revision = String(repeating: "d", count: 40)
    private static func sha(_ character: Character) -> String { String(repeating: character, count: 64) }
    private static func blob(_ character: Character) -> String { String(repeating: character, count: 40) }

    /// The files of one MLX model folder, as the Hub lists them.
    private static func folder(_ prefix: String = "") -> [String] {
        ["config.json", "tokenizer.json", "chat_template.jinja", "model.safetensors",
         "audio_tokenizer/config.json", "audio_tokenizer/model.safetensors"].map { prefix + $0 }
    }

    private static func listing(_ id: String, files: [String], downloads: Int = 100, gated: String = "false") -> String {
        let siblings = files.map { #"{"rfilename":"\#($0)"}"# }.joined(separator: ",")
        return #"{"id":"\#(id)","sha":"\#(revision)","downloads":\#(downloads),"private":false,"gated":\#(gated),"siblings":[\#(siblings)],"cardData":{"license":"other","license_name":"lfm1.0"}}"#
    }

    private static let listings = "[" + [
        listing("LiquidAI/LFM3-Omni-2B-MLX-8bit", files: folder(), downloads: 5000),
        listing("someone/lfm3-2b-omni-abliterated-mlx", files: folder("8bit/") + folder("4bit/"), downloads: 10),
        listing("LiquidAI/LFM3-VL-2B-MLX-8bit", files: ["config.json", "tokenizer.json", "model.safetensors"]),
        listing("LiquidAI/LFM3-d1-Omni-2B-MLX-8bit", files: folder()),
        listing("LiquidAI/LFM3-Audio-2B-MLX-8bit", files: folder()),
        listing("someone/LFM3-Omni-2B-silent-MLX-8bit", files: ["config.json", "tokenizer.json", "model.safetensors"]),
        listing("someone/LFM3-Omni-2B-gated-MLX-8bit", files: folder(), gated: #""manual""#),
        listing("mlx-community/Qwen2.5-Omni-3B-8bit", files: folder()),
    ].joined(separator: ",") + "]"

    /// Weights carry a SHA-256, small files only their git blob id.
    private static func blobs(_ files: [String], extra: String = "") -> Data {
        let siblings = files.map { name in
            name.hasSuffix(".safetensors")
                ? #"{"rfilename":"\#(name)","size":15,"blobId":"\#(blob("e"))","lfs":{"sha256":"\#(sha("a"))","size":1000}}"#
                : #"{"rfilename":"\#(name)","size":10,"blobId":"\#(blob("b"))"}"#
        }.joined(separator: ",")
        return Data(#"{"sha":"\#(revision)","siblings":[{"rfilename":"README.md","size":10,"blobId":"\#(blob("f"))"},\#(extra)\#(siblings)]}"#.utf8)
    }

    private func decoded(_ data: Data) throws -> TranslationOmniCatalog.Blobs {
        try JSONDecoder().decode(TranslationOmniCatalog.Blobs.self, from: data)
    }

    private func decodedListings() throws -> [TranslationOmniCatalog.Listing] {
        try JSONDecoder().decode([TranslationOmniCatalog.Listing].self, from: Data(Self.listings.utf8))
    }

    func testOnlyLFM3OmniBuildsWithASpeechCodecAreOffered() throws {
        let candidates = try decodedListings().filter(TranslationOmniCatalog.isCandidate).map(\.id)
        XCTAssertEqual(Set(candidates), ["LiquidAI/LFM3-Omni-2B-MLX-8bit", "someone/lfm3-2b-omni-abliterated-mlx"])
    }

    func testManifestHoldsEachPrecisionFolderWithTheHubDigestsAndNoScripts() throws {
        let listing = try XCTUnwrap(try decodedListings().first { $0.id.hasPrefix("someone/lfm3") })
        let unwanted = ["8bit/modeling_lfm3.py", "8bit/README.md", "8bit/audio_tokenizer/notes.txt", "8bit/extra/config.json",
                        "ip409-edit/record.json", "6bit/config.json"]
        let model = try XCTUnwrap(TranslationOmniCatalog.model(
            listing: listing, blobs: try decoded(Self.blobs(Self.folder("8bit/") + Self.folder("4bit/") + unwanted))))
        XCTAssertEqual(model.revision, Self.revision)
        XCTAssertEqual(model.quantizations, ["8bit", "4bit"], "a 6bit folder with only a config is no model")
        XCTAssertEqual(Set(model.artifacts["8bit"]?.map(\.filename) ?? []), Set(Self.folder("8bit/")))
        XCTAssertTrue(model.artifacts["8bit"]?.contains(.init(filename: "8bit/model.safetensors", size: 1000, digest: Self.sha("a"))) == true)
        XCTAssertTrue(model.artifacts["8bit"]?.contains(.init(filename: "8bit/config.json", size: 10, digest: Self.blob("b"))) == true)
        XCTAssertEqual(model.model.bytes("8bit"), 2040)
        XCTAssertEqual(model.license, "lfm1.0")
        XCTAssertTrue(model.isUncensored)
        XCTAssertNoThrow(try model.model.validate())
        XCTAssertEqual(try model.model.installation(in: URL(fileURLWithPath: "/tmp"), quantization: "4bit").directory.lastPathComponent, "4bit")
    }

    func testARepositoryThatIsOneModelTakesItsPrecisionFromItsName() throws {
        let listing = try XCTUnwrap(try decodedListings().first)
        let model = try XCTUnwrap(TranslationOmniCatalog.model(listing: listing, blobs: try decoded(Self.blobs(Self.folder()))))
        XCTAssertEqual(model.quantizations, ["8bit"])
        XCTAssertEqual(Set(model.artifacts["8bit"]?.map(\.filename) ?? []), Set(Self.folder()))
        XCTAssertEqual(try model.model.installation(in: URL(fileURLWithPath: "/tmp"), quantization: "8bit").directory.lastPathComponent, Self.revision)
        XCTAssertTrue(TranslationOmniCatalog.names("8bit", in: "LiquidAI/LFM3-Omni-2B-MLX-8bit"))
        XCTAssertFalse(TranslationOmniCatalog.names("4bit", in: "x-24bit"))
        XCTAssertFalse(TranslationOmniCatalog.names("bf16", in: "x-nbf16"))
    }

    func testAModelWithoutItsCodecWeightsOrWithAnUnlistedDigestIsNotOffered() throws {
        let listing = try XCTUnwrap(try decodedListings().first)
        let silent = Self.folder().filter { $0 != "audio_tokenizer/model.safetensors" }
        XCTAssertNil(TranslationOmniCatalog.model(listing: listing, blobs: try decoded(Self.blobs(silent))))
        // A file the Hub lists without any digest cannot be verified after download.
        let unlisted = #"{"rfilename":"generation_config.json","size":10},"#
        XCTAssertNil(TranslationOmniCatalog.model(listing: listing, blobs: try decoded(Self.blobs(Self.folder(), extra: unlisted))))
        // An older codec folder name is read too.
        let older = Self.folder().map { $0.replacingOccurrences(of: "audio_tokenizer", with: "audio_detokenizer") }
        XCTAssertNotNil(TranslationOmniCatalog.model(listing: listing, blobs: try decoded(Self.blobs(older))))
    }

    func testUncensoredBuildsComeFirstThenDownloads() async throws {
        let fetched = FetchLog()
        let catalog = TranslationOmniCatalog(fetch: { url in
            await fetched.add(url)
            if url.path.hasSuffix("/api/models") { return Data(Self.listings.utf8) }
            return url.path.contains("abliterated") ? Self.blobs(Self.folder("8bit/") + Self.folder("4bit/")) : Self.blobs(Self.folder())
        })
        let models = try await catalog.scan()
        XCTAssertEqual(models.map(\.repository), ["someone/lfm3-2b-omni-abliterated-mlx", "LiquidAI/LFM3-Omni-2B-MLX-8bit"])
        XCTAssertTrue(models[0].isUncensored)
        XCTAssertTrue(TranslationOmniCatalog.isUncensored("abliter8-ai/lfm3-2b-omni-abliter8-mlx"))
        // Two searches for MLX builds only, then a file list only for the two candidates.
        let urls = await fetched.urls
        XCTAssertEqual(urls.count, 4)
        XCTAssertEqual(urls.filter { $0.query?.contains("blobs=true") == true }.count, 2)
        XCTAssertEqual(urls.filter { $0.query?.contains("filter=mlx") == true }.count, 2)
    }

    func testAFailedScanKeepsThePreviousList() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        let working = TranslationOmniCatalog(fetch: { url in
            url.path.hasSuffix("/api/models") ? Data(Self.listings.utf8) : Self.blobs(Self.folder())
        })
        let first = await TranslationOmniModels(catalog: working, url: file)
        await first.refresh()
        let found = await first.models.count
        XCTAssertGreaterThan(found, 0)
        let offline = await TranslationOmniModels(catalog: .init(fetch: { _ in throw URLError(.notConnectedToInternet) }), url: file)
        await offline.refresh()
        let kept = await offline.models.count
        let failed = await offline.failed
        XCTAssertEqual(kept, found)
        XCTAssertTrue(failed)
    }

    /// A list saved while the app still ran GGUF builds has another shape: it is not shown, and a scan follows.
    func testAListSavedForGGUFBuildsIsDroppedAndScannedAgain() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        let saved = #"{"refreshedAt":0,"models":[{"repository":"someone/LFM3-Omni-2B-GGUF","revision":"\#(Self.revision)","downloads":1,"architecture":"lfm3","artifacts":{"Q8_0":{"filename":"m.gguf","size":1,"sha256":"\#(Self.sha("a"))"}}}]}"#
        try Data(saved.utf8).write(to: file)
        let models = await TranslationOmniModels(catalog: .init(fetch: { url in
            url.path.hasSuffix("/api/models") ? Data(Self.listings.utf8) : Self.blobs(Self.folder())
        }), url: file)
        let shown = await models.models
        XCTAssertTrue(shown.isEmpty)
        await models.refreshIfStale()
        let scanned = await models.models.map(\.repository)
        XCTAssertEqual(scanned, ["LiquidAI/LFM3-Omni-2B-MLX-8bit"], "the folder layout the fake Hub answers fits only the flat repository")
    }

    func testARefusedRepositoryIsSkippedButALostConnectionFailsTheScan() async throws {
        func catalog(failing error: URLError.Code) -> TranslationOmniCatalog {
            .init(fetch: { url in
                if url.path.hasSuffix("/api/models") { return Data(Self.listings.utf8) }
                if url.path.contains("abliterated") { throw URLError(error) }
                return Self.blobs(Self.folder())
            })
        }
        let refused = try await catalog(failing: .badServerResponse).scan()
        XCTAssertEqual(refused.map(\.repository), ["LiquidAI/LFM3-Omni-2B-MLX-8bit"])
        do {
            _ = try await catalog(failing: .networkConnectionLost).scan()
            XCTFail("A half-fetched list must not replace the previous one")
        } catch let error as URLError { XCTAssertEqual(error.code, .networkConnectionLost) }
    }

    func testAScanCancelledByLeavingThePageIsNotAFailure() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        let models = await TranslationOmniModels(catalog: .init(fetch: { _ in
            try await Task.sleep(for: .seconds(30))
            return Data()
        }), url: file)
        let scan = Task { await models.refresh() }
        scan.cancel()
        await scan.value
        let failed = await models.failed
        XCTAssertFalse(failed)
    }
}

private actor FetchLog {
    private(set) var urls: [URL] = []
    func add(_ url: URL) { urls.append(url) }
}
