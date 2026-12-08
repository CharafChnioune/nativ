import CryptoKit
import Foundation
import XCTest

final class TranslationModelStoreTests: XCTestCase {
    private static func artifact(_ name: String, _ content: Data) -> TranslationModelArtifact {
        .init(filename: name, size: Int64(content.count), digest: SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined())
    }

    func testIncompleteOrCorruptArtifactIsNeverInstalled() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let expected = Data("complete model".utf8)
        let artifact = Self.artifact("model.safetensors", expected)
        let file = directory.appendingPathComponent(artifact.filename)
        XCTAssertFalse(try TranslationModelStore.verify(file: file, artifact: artifact))
        try Data("incomplete".utf8).write(to: file)
        XCTAssertFalse(try TranslationModelStore.verify(file: file, artifact: artifact))
        try Data(repeating: 0, count: expected.count).write(to: file)
        XCTAssertFalse(try TranslationModelStore.verify(file: file, artifact: artifact))
        try expected.write(to: file)
        XCTAssertTrue(try TranslationModelStore.verify(file: file, artifact: artifact))
    }

    /// The Hub lists small files by their git blob id; `git hash-object` gives this one for "hello\n".
    func testSmallFileIsVerifiedByItsGitBlobID() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        let artifact = TranslationModelArtifact(filename: "config.json", size: 6, digest: "ce013625030ba8dba906f756967f9e9ca394464a")
        try Data("hello\n".utf8).write(to: file)
        XCTAssertTrue(try TranslationModelStore.verify(file: file, artifact: artifact))
        try Data("hellO\n".utf8).write(to: file)
        XCTAssertFalse(try TranslationModelStore.verify(file: file, artifact: artifact))
    }

    func testVerifiedStampSkipsHashingUntilTheFileChanges() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let expected = Data("complete model".utf8)
        let artifact = Self.artifact("model.safetensors", expected)
        let file = directory.appendingPathComponent(artifact.filename)
        try expected.write(to: file)
        // Whole seconds survive setting the date back exactly.
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        XCTAssertTrue(try TranslationModelStore.verifyInstalled(file: file, artifact: artifact))
        XCTAssertTrue(FileManager.default.fileExists(atPath: TranslationModelStore.stampURL(for: file).path))
        // Same size, date and file: the stamp is trusted without hashing, so even changed bytes pass.
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data(repeating: 0x41, count: expected.count))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        XCTAssertTrue(try TranslationModelStore.verifyInstalled(file: file, artifact: artifact))
        // A new date means hashing again, which catches the changed bytes.
        try FileManager.default.setAttributes([.modificationDate: date.addingTimeInterval(5)], ofItemAtPath: file.path)
        XCTAssertFalse(try TranslationModelStore.verifyInstalled(file: file, artifact: artifact))
    }

    func testManifestRejectsPathsOutsideTheModelFolderAndAnUnpinnedRevision() throws {
        let digest = String(repeating: "a", count: 64)
        for name in ["../outside.safetensors", "8bit/../../outside.json", "/absolute.json", ".hidden.json", "8bit//config.json",
                     "8bit/", "a b.json", "8bit\\config.json", ""] {
            XCTAssertThrowsError(try TranslationModelArtifact(filename: name, size: 1, digest: digest).validate(), name)
        }
        XCTAssertThrowsError(try TranslationModelArtifact(filename: "config.json", size: 0, digest: digest).validate())
        XCTAssertThrowsError(try TranslationModelArtifact(filename: "config.json", size: 1, digest: "abc").validate())
        let valid = TranslationModelArtifact(filename: "8bit/audio_tokenizer/model.safetensors", size: 1, digest: digest)
        XCTAssertNoThrow(try valid.validate())
        let revision = String(repeating: "c", count: 40)
        XCTAssertNoThrow(try TranslationModelManifest.Model(repository: "LiquidAI/model", revision: revision, artifacts: ["8bit": [valid]]).validate())
        XCTAssertThrowsError(try TranslationModelManifest.Model(repository: "LiquidAI/model", revision: "main", artifacts: ["8bit": [valid]]).validate())
        XCTAssertThrowsError(try TranslationModelManifest.Model(repository: "LiquidAI/model", revision: revision, artifacts: [:]).validate())
        XCTAssertThrowsError(try TranslationModelManifest.Model(repository: "LiquidAI/model", revision: revision, artifacts: ["8bit": [valid, valid]]).validate())
    }

    func testLargeArtifactRetainsFullSHA256VerificationAcrossChunks() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".safetensors")
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: nil))
        defer { try? FileManager.default.removeItem(at: file) }
        let size = 128 * 1_048_576
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(size))
        let zeroChunk = Data(repeating: 0, count: 1_048_576)
        var digest = SHA256()
        for _ in 0..<128 { digest.update(data: zeroChunk) }
        let artifact = TranslationModelArtifact(filename: file.lastPathComponent, size: Int64(size),
            digest: digest.finalize().map { String(format: "%02x", $0) }.joined())
        XCTAssertTrue(try autoreleasepool { try TranslationModelStore.verify(file: file, artifact: artifact) })
        // Corruption after many chunks must still be detected without changing file size.
        try handle.seek(toOffset: UInt64(size - 1))
        try handle.write(contentsOf: Data([1]))
        XCTAssertFalse(try autoreleasepool { try TranslationModelStore.verify(file: file, artifact: artifact) })
    }

    func testAlreadyCancelledVerificationDoesNotReturnAValidHash() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".safetensors")
        let data = Data([1, 2, 3])
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let artifact = Self.artifact(file.lastPathComponent, data)
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try TranslationModelStore.verify(file: file, artifact: artifact)
        }
        do { _ = try await task.value; XCTFail("Cancelled verification must not accept an artifact") }
        catch is CancellationError {}
    }

    @MainActor
    func testCorruptFullSizeArtifactIsRemovedSoItCanBeDownloadedAgain() async throws {
        let files = FileManager.default
        let cache = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: cache) }
        let weights = Data("complete model".utf8), config = Data("{}".utf8), codec = Data("codec".utf8)
        let model = TranslationModelManifest.Model(repository: "LiquidAI/model", revision: String(repeating: "c", count: 40), artifacts: ["8bit": [
            Self.artifact("8bit/config.json", config), Self.artifact("8bit/model.safetensors", weights),
            Self.artifact("8bit/audio_tokenizer/model.safetensors", codec),
        ]])
        let installation = try model.installation(in: cache, quantization: "8bit")
        let weightsURL = installation.directory.appendingPathComponent("model.safetensors")
        let codecURL = installation.directory.appendingPathComponent("audio_tokenizer/model.safetensors")
        try files.createDirectory(at: codecURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try config.write(to: installation.directory.appendingPathComponent("config.json"))
        try Data(repeating: 0, count: weights.count).write(to: weightsURL)
        try Data("stale".utf8).write(to: TranslationModelStore.stampURL(for: weightsURL))
        try codec.write(to: codecURL)
        XCTAssertTrue(model.isDownloaded(in: cache, quantization: "8bit"), "the right size alone looks downloaded")

        let store = TranslationModelStore(reserve: { _, _, _ in }, release: { _ in })
        do {
            _ = try await store.prepare(manifest: .init(model: model), cache: cache, quantization: "8bit", download: false)
            XCTFail("A corrupt model must not be accepted")
        } catch TranslationModelStoreError.integrityFailure {}
        XCTAssertFalse(model.isDownloaded(in: cache, quantization: "8bit"), "Download is offered again")
        XCTAssertFalse(files.fileExists(atPath: weightsURL.path))
        XCTAssertFalse(files.fileExists(atPath: TranslationModelStore.stampURL(for: weightsURL).path))
        XCTAssertTrue(files.fileExists(atPath: codecURL.path), "the intact speech codec stays")

        do {
            _ = try await store.prepare(manifest: .init(model: model), cache: cache, quantization: "8bit", download: false)
            XCTFail("A missing model must not be accepted")
        } catch TranslationModelStoreError.missingInstallation {}

        try weights.write(to: weightsURL)
        let ready = try await store.prepare(manifest: .init(model: model), cache: cache, quantization: "8bit", download: false)
        XCTAssertEqual(ready.directory, installation.directory)
    }

    func testInstallLocationIsRevisionBoundAndTheModelFolderHoldsItsConfig() throws {
        func file(_ name: String) -> TranslationModelArtifact { .init(filename: name, size: 1, digest: String(repeating: "a", count: 64)) }
        let folders = TranslationModelManifest.Model(repository: "LiquidAI/model", revision: String(repeating: "c", count: 40), artifacts: [
            "8bit": ["8bit/audio_tokenizer/config.json", "8bit/audio_tokenizer/model.safetensors", "8bit/config.json", "8bit/model.safetensors"].map(file),
            "4bit": ["4bit/model.safetensors"].map(file),
        ])
        let cache = URL(fileURLWithPath: "/cache")
        let installation = try folders.installation(in: cache, quantization: "8bit")
        XCTAssertEqual(installation.directory.path, "/cache/nativ-translation/LiquidAI--model/\(folders.revision)/8bit")
        XCTAssertEqual(installation.files.map(\.url.path).sorted().last, installation.directory.path + "/model.safetensors")
        XCTAssertEqual(installation.files.count, 4)
        XCTAssertEqual(folders.bytes("8bit"), 4)
        XCTAssertThrowsError(try folders.installation(in: cache, quantization: "unknown"))
        XCTAssertThrowsError(try folders.installation(in: cache, quantization: "4bit"), "a folder without config.json is no model")
        // A repository that is one model: the folder is the revision itself.
        let flat = TranslationModelManifest.Model(repository: "LiquidAI/model-8bit", revision: folders.revision, artifacts: [
            "8bit": ["audio_tokenizer/config.json", "config.json", "model.safetensors"].map(file)])
        XCTAssertEqual(try flat.installation(in: cache, quantization: "8bit").directory.path,
                       "/cache/nativ-translation/LiquidAI--model-8bit/\(folders.revision)")
    }

    @MainActor
    func testBundledModelIsAnMLXModelWithTheDefaultPrecision() throws {
        // The same file the app carries; the test bundle has its own copy.
        let model = try TranslationModelStore.bundledManifest(bundle: Bundle(for: Self.self)).model
        let precision = LiveTranslationSettings.Value().quantization
        let installation = try model.installation(in: URL(fileURLWithPath: "/cache"), quantization: precision)
        XCTAssertEqual(installation.directory.lastPathComponent, precision)
        let names = Set(installation.files.map { String($0.url.path.dropFirst(installation.directory.path.count + 1)) })
        XCTAssertTrue(names.isSuperset(of: ["config.json", "model.safetensors", "tokenizer.json", "chat_template.jinja",
                                            "audio_tokenizer/config.json", "audio_tokenizer/model.safetensors"]))
        for files in model.artifacts.values {
            XCTAssertFalse(files.contains { $0.filename.hasSuffix(".gguf") || $0.filename.hasSuffix(".py") })
        }
        XCTAssertTrue(TranslationOmniCatalog.isUncensored(model.repository))
        XCTAssertEqual(Set(model.artifacts.keys), ["8bit", "6bit", "4bit"])
    }
}
