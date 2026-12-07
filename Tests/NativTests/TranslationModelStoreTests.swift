import CryptoKit
import Foundation
import XCTest

final class TranslationModelStoreTests: XCTestCase {
    func testIncompleteOrCorruptArtifactIsNeverInstalled() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let expected = Data("complete model".utf8)
        let artifact = TranslationModelArtifact(
            filename: "model.gguf", size: Int64(expected.count),
            sha256: SHA256.hash(data: expected).map { String(format: "%02x", $0) }.joined()
        )
        let file = directory.appendingPathComponent(artifact.filename)
        XCTAssertFalse(try TranslationModelStore.verify(file: file, artifact: artifact))
        try Data("incomplete".utf8).write(to: file)
        XCTAssertFalse(try TranslationModelStore.verify(file: file, artifact: artifact))
        try Data(repeating: 0, count: expected.count).write(to: file)
        XCTAssertFalse(try TranslationModelStore.verify(file: file, artifact: artifact))
        try expected.write(to: file)
        XCTAssertTrue(try TranslationModelStore.verify(file: file, artifact: artifact))
    }

    func testVerifiedStampSkipsHashingUntilTheFileChanges() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let expected = Data("complete model".utf8)
        let artifact = TranslationModelArtifact(
            filename: "model.gguf", size: Int64(expected.count),
            sha256: SHA256.hash(data: expected).map { String(format: "%02x", $0) }.joined())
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

    func testArtifactManifestRejectsPathTraversalAndMissingProjector() throws {
        let invalid = TranslationModelArtifact(filename: "../outside.gguf", size: 1, sha256: String(repeating: "a", count: 64))
        XCTAssertThrowsError(try invalid.validate())
        let valid = TranslationModelArtifact(filename: "model.gguf", size: 1, sha256: String(repeating: "a", count: 64))
        XCTAssertNoThrow(try valid.validate())
        XCTAssertThrowsError(try TranslationModelManifest.Model(repository: "LiquidAI/model", revision: "main", artifacts: ["Q8_0": valid]).validate())
    }

    func testLargeArtifactRetainsFullSHA256VerificationAcrossChunks() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gguf")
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
            sha256: digest.finalize().map { String(format: "%02x", $0) }.joined())
        XCTAssertTrue(try autoreleasepool { try TranslationModelStore.verify(file: file, artifact: artifact) })
        // Corruption after many chunks must still be detected without changing file size.
        try handle.seek(toOffset: UInt64(size - 1))
        try handle.write(contentsOf: Data([1]))
        XCTAssertFalse(try autoreleasepool { try TranslationModelStore.verify(file: file, artifact: artifact) })
    }

    func testAlreadyCancelledVerificationDoesNotReturnAValidHash() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gguf")
        let data = Data([1, 2, 3])
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let artifact = TranslationModelArtifact(filename: file.lastPathComponent, size: Int64(data.count),
            sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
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
        func artifact(_ name: String, _ content: Data) -> TranslationModelArtifact {
            .init(filename: name, size: Int64(content.count), sha256: SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined())
        }
        let weights = Data("complete model".utf8), projector = Data("projector".utf8)
        let model = TranslationModelManifest.Model(repository: "LiquidAI/model", revision: String(repeating: "c", count: 40),
            artifacts: ["Q8_0": artifact("model.gguf", weights), "projector": artifact("projector.gguf", projector)])
        let installation = try model.installation(in: cache, quantization: "Q8_0")
        try files.createDirectory(at: installation.modelURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0, count: weights.count).write(to: installation.modelURL)
        try Data("stale".utf8).write(to: TranslationModelStore.stampURL(for: installation.modelURL))
        try projector.write(to: installation.projectorURL)
        XCTAssertTrue(model.isDownloaded(in: cache, quantization: "Q8_0"), "the right size alone looks downloaded")

        let store = TranslationModelStore(reserve: { _, _, _ in }, release: { _ in })
        do {
            _ = try await store.prepare(manifest: .init(model: model), cache: cache, quantization: "Q8_0", download: false)
            XCTFail("A corrupt model must not be accepted")
        } catch TranslationModelStoreError.integrityFailure {}
        XCTAssertFalse(model.isDownloaded(in: cache, quantization: "Q8_0"), "Download is offered again")
        XCTAssertFalse(files.fileExists(atPath: installation.modelURL.path))
        XCTAssertFalse(files.fileExists(atPath: TranslationModelStore.stampURL(for: installation.modelURL).path))
        XCTAssertTrue(files.fileExists(atPath: installation.projectorURL.path), "the intact projector stays")

        do {
            _ = try await store.prepare(manifest: .init(model: model), cache: cache, quantization: "Q8_0", download: false)
            XCTFail("A missing model must not be accepted")
        } catch TranslationModelStoreError.missingInstallation {}
    }

    func testInstallLocationIsRevisionBoundAndContainsBothFiles() throws {
        let artifact = TranslationModelArtifact(filename: "model.gguf", size: 1, sha256: String(repeating: "a", count: 64))
        let projector = TranslationModelArtifact(filename: "projector.gguf", size: 2, sha256: String(repeating: "b", count: 64))
        let model = TranslationModelManifest.Model(repository: "LiquidAI/model", revision: String(repeating: "c", count: 40), artifacts: ["Q8_0": artifact, "projector": projector])
        try model.validate()
        let installation = try model.installation(in: URL(fileURLWithPath: "/cache"), quantization: "Q8_0")
        XCTAssertNotEqual(installation.modelURL, installation.projectorURL)
        XCTAssertTrue(installation.modelURL.path.contains(model.revision))
        XCTAssertThrowsError(try model.installation(in: URL(fileURLWithPath: "/cache"), quantization: "unknown"))
    }
}
