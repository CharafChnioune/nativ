import CryptoKit
import Foundation

/// Shared metadata contains one relative leaf name, never a path on the sender.
/// A new edit gets a new identity so a reconnect cannot replace another edit.
struct StudioFile: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let project: UUID
    let run: UUID
    let version: UUID
    let node: UUID?
    let name: String
    let bytes: Int64
    let digest: String
    let source: String
    let destination: String
    let final: Bool
    let parent: UUID?

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && name.utf8.count <= 255 &&
            name.rangeOfCharacter(from: .controlCharacters) == nil &&
            name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:")) == nil
    }

    var valid: Bool {
        Self.validName(name) && bytes > 0 && bytes <= 1 << 50 &&
            digest.utf8.count == 64 && digest.allSatisfy("0123456789abcdef".contains) &&
            !source.isEmpty && !destination.isEmpty && parent != id
    }

    func belongs(to owner: StudioRun) -> Bool {
        owner.id == run && owner.team == project && owner.version.id == version &&
            (node == nil || owner.graph.nodes.contains { $0.id == node })
    }

    func location(in root: URL) -> URL {
        root.appending(path: project.uuidString).appending(path: id.uuidString).appending(path: name)
    }
}

/// Advertise only current, verified replicas or a precise offset. A peer can
/// help restore another Mac even if the original producer is offline.
struct StudioFileAvailability: Codable, Equatable, Sendable {
    let id: UUID
    let digest: String
    let transferred: Int64
    let complete: Bool

    func matches(_ item: StudioFile) -> Bool {
        id == item.id && digest == item.digest && (0...item.bytes).contains(transferred) &&
            (!complete || transferred == item.bytes)
    }
}

/// A private, loopback-only advertisement to the embedded server.
struct StudioFileOffer: Encodable, Sendable {
    let file: StudioFile
    let path: String
}

enum StudioTransferError: LocalizedError {
    case unavailable, invalid, conflict, damaged, busy
    case capacity(Int64)
    var errorDescription: String? {
        switch self {
        case .unavailable: "De bron-Mac is niet bereikbaar. Amsi probeert het later opnieuw."
        case .invalid: "De naam, herkomst of bestandsversie klopt niet."
        case .conflict: "Het lokale bestand is gewijzigd. Bewaar je wijziging als een nieuwe versie."
        case .damaged: "De inhoudscontrole is mislukt. De onvolledige kopie blijft apart."
        case .busy: "Het bestand wordt al opgehaald."
        case .capacity(let amount):
            "Nog \(max(0.01, Double(amount) / 1e9).formatted(.number.precision(.fractionLength(2)))) GB nodig op deze Mac."
        }
    }
}

/// Serializes disk reservations. Each download is an independent stream of
/// bounded chunks, persisted before the next request. The partial file itself
/// is the restart checkpoint. Only a verified copy is given the visible name.
actor StudioFileVault {
    static let chunkSize = 1024 * 1024
    let root: URL
    private var reservations: [UUID: Int64] = [:]
    private let capacity: @Sendable (URL) throws -> Int64

    init(root: URL, capacity: @escaping @Sendable (URL) throws -> Int64 = { url in
        let stats = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        return stats.volumeAvailableCapacityForImportantUsage ?? Int64(stats.volumeAvailableCapacity ?? 0)
    }) {
        self.root = root
        self.capacity = capacity
    }

    private func prepare() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    private func reserve(_ count: Int64) throws {
        try prepare()
        let free = max(0, try capacity(root)) - reservations.values.reduce(0, +)
        let short = count + 512 * 1024 * 1024 - free
        if short > 0 { throw StudioTransferError.capacity(short) }
    }

    private func regularSize(_ url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize else {
            throw StudioTransferError.invalid
        }
        return Int64(size)
    }

    private func fileURL(_ item: StudioFile) throws -> URL {
        guard item.valid else { throw StudioTransferError.invalid }
        let url = item.location(in: root)
        guard url.resolvingSymlinksInPath().path == item.location(in: root.resolvingSymlinksInPath()).path else {
            throw StudioTransferError.invalid
        }
        return url
    }

    private func partial(_ item: StudioFile) -> URL {
        root.appending(path: ".\(item.id).\(item.digest).partial")
    }

    func remaining(_ item: StudioFile) throws -> Int64 {
        let part = partial(item)
        guard FileManager.default.fileExists(atPath: part.path) else { return item.bytes }
        let done = try regularSize(part)
        guard done <= item.bytes else { throw StudioTransferError.damaged }
        return item.bytes - done
    }

    func checkRoom(for files: [StudioFile]) throws {
        var required: Int64 = 0
        for item in files where reservations[item.id] == nil {
            let url = try fileURL(item)
            if FileManager.default.fileExists(atPath: url.path) { continue }
            let bytes = try remaining(item)
            guard bytes <= Int64.max / 2 - required else { throw StudioTransferError.invalid }
            required += bytes
        }
        if required > 0 { try reserve(required) }
    }

    private func fingerprint(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let block = try handle.read(upToCount: Self.chunkSize), !block.isEmpty {
            try Task.checkCancellation()
            hash.update(data: block)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func verify(_ item: StudioFile) throws -> URL? {
        let url = try fileURL(item)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard try regularSize(url) == item.bytes, try fingerprint(url) == item.digest else {
            throw StudioTransferError.conflict
        }
        return url
    }

    /// Only a still-identical cached copy may be discarded, after the caller
    /// has confirmed another verified replica and checked the local pin.
    func releaseCache(_ file: StudioFile, host: String, replica: StudioFileAvailability, pinned: Bool) throws {
        guard !pinned, !file.final, file.source != host, replica.complete, replica.matches(file),
              let local = try verify(file) else { throw StudioTransferError.invalid }
        try FileManager.default.removeItem(at: local)
    }

    /// Keep a user's altered copy as a separate version. Move the old path
    /// aside only after the new version is durable and has the same bytes.
    func preserveChange(_ file: StudioFile, as new: StudioFile) throws {
        let local = try fileURL(file)
        guard new.parent == file.id, new.name == file.name, file.digest != new.digest,
              try verify(new) != nil, try fingerprint(local) == new.digest else { throw StudioTransferError.conflict }
        try FileManager.default.moveItem(at: local, to: root.appending(path: ".\(file.id).\(new.id).wijziging"))
    }

    func importFile(_ file: URL, project: UUID, run: UUID, version: UUID, node: UUID?,
                    source: String, destination: String, final: Bool, parent: UUID?) throws -> StudioFile {
        guard file.isFileURL, StudioFile.validName(file.lastPathComponent) else { throw StudioTransferError.invalid }
        let count = try regularSize(file)
        guard count > 0 else { throw StudioTransferError.invalid }
        try reserve(count)
        let id = UUID()
        let temp = root.appending(path: ".\(id).import")
        try FileManager.default.copyItem(at: file, to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        guard try regularSize(temp) == count else { throw StudioTransferError.damaged }
        let item = StudioFile(id: id, project: project, run: run, version: version, node: node,
                              name: file.lastPathComponent, bytes: count, digest: try fingerprint(temp),
                              source: source, destination: destination, final: final, parent: parent)
        try install(temp, to: fileURL(item))
        return item
    }

    private func install(_ temporary: URL, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard !FileManager.default.fileExists(atPath: url.path) else { throw StudioTransferError.conflict }
        try FileManager.default.moveItem(at: temporary, to: url)
    }

    func download(_ item: StudioFile,
                  load: @Sendable (Int64) async throws -> Data,
                  progress: @Sendable (Int64) async -> Void = { _ in }) async throws -> URL {
        guard reservations[item.id] == nil else { throw StudioTransferError.busy }
        if let result = try verify(item) { return result }
        let remaining = try remaining(item)
        try reserve(remaining)
        reservations[item.id] = remaining
        defer { reservations[item.id] = nil }
        let temp = partial(item)
        if !FileManager.default.fileExists(atPath: temp.path) {
            try Data().write(to: temp, options: .withoutOverwriting)
        }
        var offset = item.bytes - remaining
        let output = try FileHandle(forWritingTo: temp)
        defer { try? output.close() }
        guard try output.seekToEnd() == UInt64(offset) else { throw StudioTransferError.damaged }
        while offset < item.bytes {
            try Task.checkCancellation()
            let chunk = try await load(offset)
            try Task.checkCancellation()
            guard Int64(chunk.count) == min(Int64(Self.chunkSize), item.bytes - offset) else {
                throw StudioTransferError.damaged
            }
            try output.write(contentsOf: chunk)
            offset += Int64(chunk.count)
            reservations[item.id] = item.bytes - offset
            await progress(offset)
        }
        try output.synchronize()
        try output.close()
        guard try regularSize(temp) == item.bytes, try fingerprint(temp) == item.digest else {
            try FileManager.default.moveItem(at: temp, to: root.appending(path: ".\(item.id).\(UUID()).beschadigd"))
            throw StudioTransferError.damaged
        }
        let url = try fileURL(item)
        try install(temp, to: url)
        return url
    }
}
