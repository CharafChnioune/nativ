import Combine
import CryptoKit
import Foundation

struct TranslationModelArtifact: Codable, Equatable, Sendable {
    /// Path inside the repository, such as "8bit/audio_tokenizer/model.safetensors".
    let filename: String
    let size: Int64
    /// As the Hub lists the file: SHA-256 for a large file, the git blob id for a small one.
    let digest: String

    func validate() throws {
        // No hidden or parent components: stamps and partial downloads beside a file start with a dot.
        guard filename.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }),
              filename.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "/-_.".contains($0)) }), size > 0,
              [40, 64].contains(digest.count), digest.allSatisfy({ $0.isHexDigit }) else {
            throw TranslationModelStoreError.invalidManifest
        }
    }
}

struct TranslationModelInstallation: Sendable {
    /// The folder the speech helper loads: the one that holds the model's config.json.
    let directory: URL
    let files: [(url: URL, artifact: TranslationModelArtifact)]
}

struct TranslationModelManifest: Decodable, Sendable {
    struct Model: Codable, Equatable, Sendable {
        let repository: String
        let revision: String
        /// Per precision, the files of one MLX model folder.
        let artifacts: [String: [TranslationModelArtifact]]

        /// The download size of one precision.
        func bytes(_ quantization: String) -> Int64? { artifacts[quantization].map { $0.reduce(0) { $0 + $1.size } } }

        /// Files are on disk at the expected sizes. Start still verifies them before loading.
        func isDownloaded(in cache: URL, quantization: String) -> Bool {
            guard let installation = try? installation(in: cache, quantization: quantization) else { return false }
            return installation.files.allSatisfy { url, artifact in
                ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value == artifact.size
            }
        }

        func validate() throws {
            guard repository.split(separator: "/").count == 2,
                  repository.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "/-_.".contains($0)) }),
                  !repository.contains(".."), revision.count == 40,
                  revision.allSatisfy({ $0.isHexDigit }), !artifacts.isEmpty else {
                throw TranslationModelStoreError.invalidManifest
            }
            for files in artifacts.values {
                guard Set(files.map(\.filename)).count == files.count else { throw TranslationModelStoreError.invalidManifest }
                for artifact in files { try artifact.validate() }
            }
        }

        func installation(in cache: URL, quantization: String) throws -> TranslationModelInstallation {
            try validate()
            // The model folder is where the shallowest config.json sits; the speech codec has its own one level down.
            guard let files = artifacts[quantization],
                  let config = files.map(\.filename).filter({ $0 == "config.json" || $0.hasSuffix("/config.json") })
                      .min(by: { $0.count < $1.count }) else {
                throw TranslationModelStoreError.invalidManifest
            }
            let root = cache.appendingPathComponent("nativ-translation", isDirectory: true)
                .appendingPathComponent(repository.replacingOccurrences(of: "/", with: "--"), isDirectory: true)
                .appendingPathComponent(revision, isDirectory: true)
            return .init(directory: root.appendingPathComponent(config).deletingLastPathComponent(),
                         files: files.map { (url: root.appendingPathComponent($0.filename), artifact: $0) })
        }
    }
    let model: Model
}

enum TranslationModelStoreError: LocalizedError {
    case invalidManifest, missingManifest, downloadFailed, integrityFailure, missingInstallation

    var errorDescription: String? {
        switch self {
        case .invalidManifest: String(localized: "The translation model manifest is invalid. Rebuild or update this fork.")
        case .missingManifest: String(localized: "The bundled translation model manifest is missing. Rebuild this fork.")
        case .downloadFailed: String(localized: "The model download failed. Check the connection and retry.")
        case .integrityFailure: String(localized: "Model verification failed. The incomplete download was removed; retry preparation.")
        case .missingInstallation: String(localized: "Download the selected model first.")
        }
    }
}

/// The destination and URLSession temporary download may live on different volumes.
/// The shared capacity service combines reservations when they are on the same volume.
struct TranslationDownloadReservations: Sendable {
    private let destination = UUID()
    private let temporary = UUID()
    private let onRelease: @Sendable (UUID) -> Void

    init(totalBytes: Int64, largestArtifactBytes: Int64, cachePath: String, temporaryPath: String,
         reserve: @Sendable (UUID, Int64, String) throws -> Void, release: @escaping @Sendable (UUID) -> Void) throws {
        onRelease = release
        try reserve(destination, totalBytes, cachePath)
        do {
            try reserve(temporary, largestArtifactBytes, temporaryPath)
        } catch {
            release(destination)
            throw error
        }
    }

    func release() { onRelease(temporary); onRelease(destination) }
}

/// Uses the same cache volume and admission-control service as normal Nativ downloads.
/// The dedicated directory keeps the speech model apart from the models of the Models page.
@MainActor
final class TranslationModelStore: ObservableObject {
    @Published private(set) var completedBytes: Int64 = 0
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var isPreparing = false
    @Published private(set) var isInstalled = false
    @Published private(set) var message: String?

    private var task: Task<TranslationModelInstallation, Error>?
    private var preparationID = UUID()
    private let reserve: @Sendable (UUID, Int64, String) throws -> Void
    private let release: @Sendable (UUID) -> Void

    init(reserve: @escaping @Sendable (UUID, Int64, String) throws -> Void,
         release: @escaping @Sendable (UUID) -> Void) {
        self.reserve = reserve
        self.release = release
    }

    static func bundledManifest(bundle: Bundle = .main) throws -> TranslationModelManifest {
        guard let url = bundle.url(forResource: "TranslationSpeechModel", withExtension: "json") else {
            throw TranslationModelStoreError.missingManifest
        }
        let manifest = try JSONDecoder().decode(TranslationModelManifest.self, from: Data(contentsOf: url))
        try manifest.model.validate()
        return manifest
    }

    func prepare(manifest: TranslationModelManifest, cache: URL, quantization: String,
                 download: Bool) async throws -> TranslationModelInstallation {
        cancel()
        let id = UUID()
        preparationID = id
        isPreparing = true
        isInstalled = false
        message = String(localized: "Verifying model artifacts…")
        completedBytes = 0
        totalBytes = 0
        let reserve = reserve
        let release = release
        let reportProgress: @Sendable (Int64, Int64) -> Void = { [weak self] received, total in
            guard let self else { return }
            Task { @MainActor in
                guard self.preparationID == id else { return }
                self.completedBytes = received
                self.totalBytes = total
                self.message = String(localized: "Preparing model…")
            }
        }
        let operation = Task { @concurrent in
            try await Self.install(manifest: manifest, cache: cache, quantization: quantization,
                                   download: download, reserve: reserve, release: release,
                                   progress: reportProgress)
        }
        task = operation
        do {
            let result = try await withTaskCancellationHandler {
                try await operation.value
            } onCancel: { operation.cancel() }
            guard preparationID == id else { throw CancellationError() }
            try Task.checkCancellation()
            isInstalled = true
            isPreparing = false
            message = String(localized: "Model artifacts verified")
            task = nil
            return result
        } catch {
            if preparationID == id {
                isPreparing = false
                message = error is CancellationError ? String(localized: "Preparation cancelled") : error.localizedDescription
                task = nil
            }
            throw error
        }
    }

    func cancel() {
        preparationID = UUID()
        task?.cancel()
        task = nil
        isPreparing = false
    }

    nonisolated static func verify(file: URL, artifact: TranslationModelArtifact) throws -> Bool {
        try artifact.validate()
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        var freshURL = file
        freshURL.removeAllCachedResourceValues()
        let values = try freshURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              Int64(values.fileSize ?? -1) == artifact.size else { return false }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        // A git blob id is the SHA-1 of a short header followed by the content.
        let found = artifact.digest.count == 40
            ? try digest(Insecure.SHA1(), header: Data("blob \(artifact.size)\u{0}".utf8), of: handle)
            : try digest(SHA256(), of: handle)
        return found == artifact.digest.lowercased()
    }

    private nonisolated static func digest<Hash: HashFunction>(_ hash: Hash, header: Data = Data(), of handle: FileHandle) throws -> String {
        var hash = hash
        hash.update(data: header)
        while true {
            // FileHandle returns autoreleased storage on macOS. Drain each
            // chunk so a multi-gigabyte model never accumulates in a caller's pool.
            let hasChunk = try autoreleasepool { () throws -> Bool in
                try Task.checkCancellation()
                guard let data = try handle.read(upToCount: 1_048_576), !data.isEmpty else { return false }
                hash.update(data: data)
                return true
            }
            if !hasChunk { break }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Hashing 2–3 GB took a few seconds at every Start. An installed file is hashed once; afterwards a
    /// stamp beside it is trusted while the file's size, modification date and file number are unchanged.
    nonisolated static func verifyInstalled(file: URL, artifact: TranslationModelArtifact) throws -> Bool {
        if let stamp = try? Data(contentsOf: stampURL(for: file)),
           let saved = try? JSONDecoder().decode(TranslationVerifiedStamp.self, from: stamp),
           let current = TranslationVerifiedStamp(file: file, digest: artifact.digest), saved == current,
           current.size == artifact.size {
            return true
        }
        guard try verify(file: file, artifact: artifact) else { return false }
        recordVerified(file: file, artifact: artifact)
        return true
    }

    nonisolated static func recordVerified(file: URL, artifact: TranslationModelArtifact) {
        guard let stamp = TranslationVerifiedStamp(file: file, digest: artifact.digest),
              let data = try? JSONEncoder().encode(stamp) else { return }
        try? data.write(to: stampURL(for: file), options: .atomic)
    }

    nonisolated static func stampURL(for file: URL) -> URL {
        file.deletingLastPathComponent().appendingPathComponent("." + file.lastPathComponent + ".verified")
    }

    @concurrent private static func install(
        manifest: TranslationModelManifest, cache: URL, quantization: String, download: Bool,
        reserve: @Sendable (UUID, Int64, String) throws -> Void, release: @escaping @Sendable (UUID) -> Void,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> TranslationModelInstallation {
        let installation = try manifest.model.installation(in: cache, quantization: quantization)
        var missing: [(URL, TranslationModelArtifact)] = []
        for pair in installation.files where try !verifyInstalled(file: pair.url, artifact: pair.artifact) { missing.append(pair) }
        guard !missing.isEmpty else { return installation }
        guard download else {
            // A file of the full size that fails its hash still counts as downloaded (`isDownloaded`), so Start
            // would fail forever with no Download button. Removing it brings that button back.
            let corrupt = missing.filter { url, artifact in
                ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value == artifact.size
            }
            for (url, _) in corrupt {
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.removeItem(at: stampURL(for: url))
            }
            throw corrupt.isEmpty ? TranslationModelStoreError.missingInstallation : .integrityFailure
        }
        let directory = installation.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let total = missing.reduce(Int64(0)) { $0 + $1.1.size }
        let reservations = try TranslationDownloadReservations(
            totalBytes: total, largestArtifactBytes: missing.map { $0.1.size }.max() ?? 0,
            cachePath: directory.path, temporaryPath: FileManager.default.temporaryDirectory.path,
            reserve: reserve, release: release)
        defer { reservations.release() }
        var completed: Int64 = 0
        for (destination, artifact) in missing {
            try Task.checkCancellation()
            let base = completed
            let delegate = TranslationDownloadProgress { progress(min(base + $0, total), total) }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 60
            configuration.timeoutIntervalForResource = 7_200
            let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let url = URL(string: "https://huggingface.co/\(manifest.model.repository)/resolve/\(manifest.model.revision)/\(artifact.filename)")!
            let (temporary, response) = try await session.download(from: url)
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw TranslationModelStoreError.downloadFailed
            }
            guard try verify(file: temporary, artifact: artifact) else { throw TranslationModelStoreError.integrityFailure }
            try Task.checkCancellation()
            // Stage on the destination volume before the atomic rename, including
            // when the model cache is on an external drive.
            let folder = destination.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let staged = folder.appendingPathComponent(".\(UUID().uuidString).partial")
            defer { try? FileManager.default.removeItem(at: staged) }
            try FileManager.default.copyItem(at: temporary, to: staged)
            try Task.checkCancellation()
            guard try verify(file: staged, artifact: artifact) else { throw TranslationModelStoreError.integrityFailure }
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged)
            } else {
                try FileManager.default.moveItem(at: staged, to: destination)
            }
            recordVerified(file: destination, artifact: artifact)
            completed += artifact.size
            progress(completed, total)
        }
        return installation
    }
}

/// What a verified file looked like; any change to it means hashing again.
private struct TranslationVerifiedStamp: Codable, Equatable {
    let digest: String
    let size: Int64
    let modified: Double
    let fileNumber: UInt64

    init?(file: URL, digest: String) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970,
              let fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value else { return nil }
        self.digest = digest.lowercased(); self.size = size; self.modified = modified; self.fileNumber = fileNumber
    }
}

/// Immutable callback; URLSession owns serialization of its delegate calls.
private final class TranslationDownloadProgress: NSObject, URLSessionDownloadDelegate, Sendable {
    private let progress: @Sendable (Int64) -> Void
    init(progress: @escaping @Sendable (Int64) -> Void) { self.progress = progress }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) { progress(totalBytesWritten) }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
}
