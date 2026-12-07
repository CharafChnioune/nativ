import Foundation
import XCTest

final class TranslationOmniCatalogTests: XCTestCase {
    private static let revision = String(repeating: "d", count: 40)
    private static func sha(_ character: Character) -> String { String(repeating: character, count: 64) }

    private static func listing(_ id: String, architecture: String = "lfm3", task: String? = "any-to-any",
                                files: [String], downloads: Int = 100, gated: String = "false") -> String {
        let siblings = files.map { #"{"rfilename":"\#($0)"}"# }.joined(separator: ",")
        let pipeline = task.map { #""pipeline_tag":"\#($0)","# } ?? ""
        return #"{"id":"\#(id)","sha":"\#(revision)","downloads":\#(downloads),\#(pipeline)"private":false,"gated":\#(gated),"gguf":{"architecture":"\#(architecture)"},"siblings":[\#(siblings)],"cardData":{"license":"other","license_name":"lfm1.0"}}"#
    }

    private static let listings = "[" + [
        listing("LiquidAI/LFM3-Omni-2B-GGUF", files: ["LFM3-Omni-2B-Q8_0.gguf", "LFM3-Omni-2B-Q4_K_M.gguf", "mmproj-LFM3-Omni-2B-Q8_0.gguf"], downloads: 5000),
        listing("someone/LFM3-Omni-2B-abliterated-GGUF", files: ["LFM3-Omni-2B-abliterated-Q8_0.gguf", "mmproj-LFM3-Omni-2B-BF16.gguf"], downloads: 10),
        listing("LiquidAI/LFM3-VL-2B-GGUF", task: "image-text-to-text", files: ["LFM3-VL-2B-Q8_0.gguf", "mmproj-LFM3-VL-2B-Q8_0.gguf"]),
        listing("LiquidAI/d1-Omni-2B-GGUF", task: nil, files: ["d1-Omni-2B-Q8_0.gguf", "mmproj-d1-Omni-2B-Q8_0.gguf"]),
        listing("someone/LFM3-Omni-2B-noprojector-GGUF", files: ["LFM3-Omni-2B-Q8_0.gguf"]),
        listing("someone/LFM3-Omni-2B-gated-GGUF", files: ["LFM3-Omni-2B-Q8_0.gguf", "mmproj-Q8_0.gguf"], gated: #""manual""#),
        listing("ggml-org/Qwen2.5-Omni-3B-GGUF", architecture: "qwen2vl", files: ["Qwen2.5-Omni-3B-Q8_0.gguf", "mmproj-Qwen2.5-Omni-3B-Q8_0.gguf"]),
    ].joined(separator: ",") + "]"

    private static func blobs(_ files: [(String, Character)]) -> Data {
        let siblings = files.map { name, hash in
            #"{"rfilename":"\#(name)","size":1000,"lfs":{"sha256":"\#(sha(hash))","size":1000}}"#
        }.joined(separator: ",")
        return Data(#"{"sha":"\#(revision)","siblings":[{"rfilename":"README.md","size":10},\#(siblings)]}"#.utf8)
    }

    private func decodedListings() throws -> [TranslationOmniCatalog.Listing] {
        try JSONDecoder().decode([TranslationOmniCatalog.Listing].self, from: Data(Self.listings.utf8))
    }

    func testOnlySpeakingLFM3BuildsWithAProjectorAreOffered() throws {
        let candidates = try decodedListings().filter(TranslationOmniCatalog.isCandidate).map(\.id)
        XCTAssertEqual(Set(candidates), ["LiquidAI/LFM3-Omni-2B-GGUF", "someone/LFM3-Omni-2B-abliterated-GGUF"])
    }

    func testManifestUsesTheHubHashesAtTheListedRevision() throws {
        let listing = try XCTUnwrap(try decodedListings().first)
        let blobs = try JSONDecoder().decode(TranslationOmniCatalog.Blobs.self, from: Self.blobs([
            ("LFM3-Omni-2B-Q8_0.gguf", "a"), ("LFM3-Omni-2B-Q4_K_M.gguf", "b"), ("mmproj-LFM3-Omni-2B-Q8_0.gguf", "c"),
            ("mmproj-LFM3-Omni-2B-F16.gguf", "e")]))
        let model = try XCTUnwrap(TranslationOmniCatalog.model(listing: listing, blobs: blobs))
        XCTAssertEqual(model.revision, Self.revision)
        XCTAssertEqual(model.quantizations, ["Q8_0", "Q4_K_M"])
        XCTAssertEqual(model.artifacts["Q8_0"], .init(filename: "LFM3-Omni-2B-Q8_0.gguf", size: 1000, sha256: Self.sha("a")))
        XCTAssertEqual(model.artifacts["projector"]?.filename, "mmproj-LFM3-Omni-2B-Q8_0.gguf", "A Q8 projector is preferred")
        XCTAssertEqual(model.license, "lfm1.0")
        XCTAssertNoThrow(try model.model.validate())
        XCTAssertNoThrow(try model.model.installation(in: URL(fileURLWithPath: "/tmp"), quantization: "Q8_0"))
    }

    func testAmbiguousFilesAndSimilarPrecisionNamesAreNotConfused() throws {
        let listing = try XCTUnwrap(try decodedListings().first)
        // Two different Q8_0 models in one repository: neither is guessed. "F16" must not match "BF16".
        let blobs = try JSONDecoder().decode(TranslationOmniCatalog.Blobs.self, from: Self.blobs([
            ("model-v6-Q8_0.gguf", "a"), ("model-v10-Q8_0.gguf", "b"), ("model-BF16.gguf", "c"), ("mmproj-BF16.gguf", "e")]))
        let model = try XCTUnwrap(TranslationOmniCatalog.model(listing: listing, blobs: blobs))
        XCTAssertEqual(model.quantizations, ["BF16"])
        XCTAssertEqual(model.artifacts["projector"]?.filename, "mmproj-BF16.gguf")
        XCTAssertTrue(TranslationOmniCatalog.names("F16", in: "x-F16.gguf"))
        XCTAssertFalse(TranslationOmniCatalog.names("F16", in: "x-BF16.gguf"))
    }

    func testUncensoredBuildsComeFirstThenDownloads() async throws {
        let fetched = FetchLog()
        let catalog = TranslationOmniCatalog(fetch: { url in
            await fetched.add(url)
            if url.path.hasSuffix("/api/models") { return Data(Self.listings.utf8) }
            if url.path.contains("abliterated") {
                return Self.blobs([("LFM3-Omni-2B-abliterated-Q8_0.gguf", "a"), ("mmproj-LFM3-Omni-2B-BF16.gguf", "b")])
            }
            return Self.blobs([("LFM3-Omni-2B-Q8_0.gguf", "a"), ("LFM3-Omni-2B-Q4_K_M.gguf", "b"), ("mmproj-LFM3-Omni-2B-Q8_0.gguf", "c")])
        })
        let models = try await catalog.scan()
        XCTAssertEqual(models.map(\.repository), ["someone/LFM3-Omni-2B-abliterated-GGUF", "LiquidAI/LFM3-Omni-2B-GGUF"])
        XCTAssertTrue(models[0].isUncensored)
        XCTAssertTrue(TranslationOmniCatalog.isUncensored("abliter8-ai/lfm3-2b-omni-abliter8-gguf"))
        // Three searches, then a file list only for the two candidates.
        let urls = await fetched.urls
        XCTAssertEqual(urls.count, 5)
        XCTAssertEqual(urls.filter { $0.query?.contains("blobs=true") == true }.count, 2)
    }

    func testAFailedScanKeepsThePreviousList() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        let working = TranslationOmniCatalog(fetch: { url in
            url.path.hasSuffix("/api/models") ? Data(Self.listings.utf8)
                : Self.blobs([("LFM3-Omni-2B-Q8_0.gguf", "a"), ("mmproj-LFM3-Omni-2B-Q8_0.gguf", "c")])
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

    func testARefusedRepositoryIsSkippedButALostConnectionFailsTheScan() async throws {
        let standard = Self.blobs([("LFM3-Omni-2B-Q8_0.gguf", "a"), ("mmproj-LFM3-Omni-2B-Q8_0.gguf", "c")])
        func catalog(failing error: URLError.Code) -> TranslationOmniCatalog {
            .init(fetch: { url in
                if url.path.hasSuffix("/api/models") { return Data(Self.listings.utf8) }
                if url.path.contains("abliterated") { throw URLError(error) }
                return standard
            })
        }
        let refused = try await catalog(failing: .badServerResponse).scan()
        XCTAssertEqual(refused.map(\.repository), ["LiquidAI/LFM3-Omni-2B-GGUF"])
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
