import CoreServices
import Foundation
import UniformTypeIdentifiers

/// Linked folders: what in them is indexed, and how a library follows their changes.
enum KnowledgeFolders {
    /// The newest files of a folder are indexed up to this number.
    static let maximumFiles = 5_000
    /// A walk stops here, so a folder full of generated files cannot keep the app busy.
    static let maximumVisited = 200_000
    /// When more than this share of a folder's files disappears at once, and more than `massCount`,
    /// nothing is removed: an unplugged disk or an unfinished move looks exactly like that.
    static let massShare = 0.5
    static let massCount = 20

    /// Folders that hold the whole computer or the system; linking them would index everything.
    static func refusal(for folder: URL) -> String? {
        let path = folder.standardizedFileURL.resolvingSymlinksInPath().path
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.resolvingSymlinksInPath().path
        let refused = ["/", "/Users", "/Volumes", "/System", "/Applications", "/Library", "/private", home, home + "/Library"]
        guard refused.contains(path) else { return nil }
        return String(localized: "“\(folder.lastPathComponent.isEmpty ? path : folder.lastPathComponent)” holds too much to search through. Choose a folder inside it.")
    }

    /// Directory names that hold generated or third-party files, never the user's own writing.
    private static let skippedDirectories: Set<String> = [
        "node_modules", ".git", ".svn", ".hg", "build", "dist", "DerivedData", "Pods", "Carthage", ".build", "venv", ".venv",
        "__pycache__", ".tox", ".mypy_cache", ".pytest_cache", "target", ".gradle", ".idea", ".next", ".nuxt", "vendor",
    ]
    /// Files that hold secrets: they are never read, whatever folder they are in.
    private static let secretExtensions: Set<String> = ["pem", "key", "p12", "pfx", "keychain", "kdbx", "gpg", "asc", "ovpn", "mobileprovision"]
    private static let secretNames: Set<String> = ["id_rsa", "id_ed25519", "id_ecdsa", "id_dsa", ".env", ".netrc", ".npmrc", ".pypirc", "credentials"]
    /// Text files people write, beyond the document formats the app reads.
    private static let textExtensions: Set<String> = [
        "txt", "md", "markdown", "rst", "org", "tex", "json", "jsonl", "xml", "html", "htm", "css", "js", "jsx", "ts", "tsx",
        "swift", "py", "rb", "rs", "go", "java", "kt", "kts", "c", "h", "cc", "cpp", "cxx", "hpp", "m", "mm", "cs", "php",
        "sh", "bash", "zsh", "fish", "sql", "yaml", "yml", "toml", "ini", "cfg", "conf", "log", "tsv", "vtt", "srt", "r", "scala", "lua",
    ]

    struct File: Equatable, Sendable {
        let url: URL
        let stamp: String
        let modified: Date
    }

    struct Scan: Equatable, Sendable {
        var files: [File] = []
        /// Files left out because the folder has more than `maximumFiles`.
        var leftOut = 0
        var isReachable = true
    }

    /// The files of a folder worth indexing, newest first. Hidden files, packages, generated folders,
    /// secrets, files that are not on this Mac yet and files that are too large are left out.
    static func scan(_ folder: URL) -> Scan {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return Scan(isReachable: false)
        }
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .ubiquitousItemDownloadingStatusKey,
        ]
        guard let walk = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return Scan(isReachable: false) }
        var files: [File] = []
        var visited = 0
        while let url = walk.nextObject() as? URL, visited < maximumVisited {
            visited += 1
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if values.isDirectory == true {
                if skippedDirectories.contains(url.lastPathComponent) { walk.skipDescendants() }
                continue
            }
            guard values.isRegularFile == true, let size = values.fileSize, size > 0, isIndexable(url, size: Int64(size)) else { continue }
            // An iCloud file that is not downloaded would be fetched just to be read; it is indexed once it is here.
            if let status = values.ubiquitousItemDownloadingStatus, status != .current { continue }
            // The same stamp the indexer records, so an unchanged file is recognised as unchanged.
            guard let stamp = KnowledgeIngestion.stamp(ofFileAt: url) else { continue }
            files.append(File(url: url, stamp: stamp, modified: values.contentModificationDate ?? .distantPast))
        }
        files.sort { $0.modified > $1.modified }
        let leftOut = max(0, files.count - maximumFiles)
        return Scan(files: Array(files.prefix(maximumFiles)), leftOut: leftOut)
    }

    static func isIndexable(_ url: URL, size: Int64) -> Bool {
        let name = url.lastPathComponent.lowercased()
        let fileExtension = url.pathExtension.lowercased()
        if secretNames.contains(name) || secretExtensions.contains(fileExtension) || name.hasPrefix(".env") { return false }
        switch KnowledgeIngestion.kind(ofFileAt: url) {
        case .image: return size <= KnowledgeIngestion.maximumDocumentBytes && fileExtension != "svg" && fileExtension != "ico"
        case .audio, .video: return size <= KnowledgeIngestion.maximumMediaBytes
        case .document, .web, .records:
            guard size <= KnowledgeIngestion.maximumDocumentBytes else { return false }
            if ChatDocumentFormat.forFileExtension(fileExtension) != nil || textExtensions.contains(fileExtension) { return true }
            return UTType(filenameExtension: fileExtension).map { $0.conforms(to: .text) || $0.conforms(to: .sourceCode) } ?? false
        }
    }

    struct Changes: Equatable, Sendable {
        /// New files and files whose content changed.
        var read: [URL] = []
        /// Files that are gone and should be forgotten.
        var remove: [String] = []
        /// Files that are gone but kept and marked, because too many went at once.
        var missing: [String] = []
        /// Files that moved within the folder: same name and content, a new place. Nothing is read again.
        var moved: [(from: String, to: URL)] = []

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.read == rhs.read && lhs.remove == rhs.remove && lhs.missing == rhs.missing
                && lhs.moved.map(\.from) == rhs.moved.map(\.from) && lhs.moved.map(\.to) == rhs.moved.map(\.to)
        }
    }

    /// What has to happen to a library after a scan of one of its folders.
    static func changes(known: [String: (stamp: String, state: KnowledgeSourceState)], scan: Scan) -> Changes {
        var changes = Changes()
        guard scan.isReachable else {
            changes.missing = known.filter { $0.value.state != .missing }.keys.sorted()
            return changes
        }
        let found = Dictionary(scan.files.map { ($0.url.path, $0) }, uniquingKeysWith: { first, _ in first })
        var gone = known.keys.filter { found[$0] == nil }.sorted()
        for file in scan.files {
            if let entry = known[file.url.path] {
                // A file that came back unchanged is made searchable again by recording it.
                if entry.stamp != file.stamp || entry.state == .missing { changes.read.append(file.url) }
                continue
            }
            let name = file.url.lastPathComponent
            if let index = gone.firstIndex(where: { (($0 as NSString).lastPathComponent == name) && known[$0]?.stamp == file.stamp }) {
                changes.moved.append((gone.remove(at: index), file.url))
            } else {
                changes.read.append(file.url)
            }
        }
        if gone.count > massCount, Double(gone.count) > Double(known.count) * massShare {
            changes.missing = gone.filter { known[$0]?.state != .missing }
        } else {
            changes.remove = gone
        }
        return changes
    }
}

/// Notices changes in linked folders. Many changes in a short time lead to one look at the folder:
/// after five quiet seconds, or after a minute of continuous change.
@MainActor
final class KnowledgeFolderWatcher {
    private var stream: FSEventStreamRef?
    private var watched: [String] = []
    private var changed: [String: (first: Date, last: Date)] = [:]
    private var timer: Timer?
    private let onChange: (String) -> Void

    init(onChange: @escaping (String) -> Void) {
        self.onChange = onChange
    }

    /// Follows exactly these folders from now on.
    func watch(_ folders: [String]) {
        let folders = Array(Set(folders)).sorted()
        guard folders != watched else { return }
        stop()
        watched = folders
        guard !folders.isEmpty else { return }
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<KnowledgeFolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let changed = (unsafeBitCast(paths, to: NSArray.self) as? [String]) ?? []
            MainActor.assumeIsolated { watcher.noticed(Array(changed.prefix(count))) }
        }
        stream = FSEventStreamCreate(
            nil, callback, &context, folders as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 2,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot))
        guard let stream else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.settle() }
        }
    }

    func stop() {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        stream = nil
        timer?.invalidate()
        timer = nil
        watched = []
    }

    private func noticed(_ paths: [String]) {
        let now = Date()
        for path in paths {
            // With "watch root" a change to the folder itself (renamed, unmounted) is reported too.
            for folder in watched where path == folder || path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/") || folder.hasPrefix(path) {
                changed[folder] = (changed[folder]?.first ?? now, now)
            }
        }
    }

    private func settle() {
        let now = Date()
        for (folder, times) in changed where now.timeIntervalSince(times.last) >= 5 || now.timeIntervalSince(times.first) >= 60 {
            changed[folder] = nil
            onChange(folder)
        }
    }
}
