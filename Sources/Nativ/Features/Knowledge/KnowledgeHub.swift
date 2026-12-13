import Foundation
import Observation

/// The one place the app talks to Knowledge. It owns the index, keeps the background work supplied with
/// the right server and models, and removes what belonged to a deleted chat.
///
/// Until `start` is called nothing is read or written, which keeps tests and previews off the user's index.
@MainActor
@Observable
final class KnowledgeHub {
    static let shared = KnowledgeHub()

    private(set) var store: KnowledgeStore?
    private(set) var indexer: KnowledgeIndexer?
    private(set) var models = KnowledgeModelSelection()
    private(set) var collections: [KnowledgeCollection] = []
    /// How far each collection is, as last reported by the background work.
    private(set) var progress: [UUID: KnowledgeProgress] = [:]
    private(set) var isServerRunning = false

    @ObservationIgnored private weak var model: NativModel?
    @ObservationIgnored private var server: KnowledgeServer?
    @ObservationIgnored private var installed: [KnowledgeModelCatalog.Installed] = []
    @ObservationIgnored private var searchPaths: LocalModelSearchPaths?
    @ObservationIgnored private var libraryObserver: NSObjectProtocol?

    /// Opens the index and starts following the app: its server, its settings and its installed models.
    func start(model: NativModel, root: URL? = nil, chats: Set<UUID>? = nil) {
        guard store == nil else { return }
        let directory = root ?? NativBuildIdentity.applicationSupportDirectory().appendingPathComponent("Knowledge", isDirectory: true)
        guard let store = try? KnowledgeStore(root: directory) else {
            NSLog("Nativ Knowledge could not open its index at %@", directory.path)
            return
        }
        let indexer = KnowledgeIndexer(store: store)
        self.store = store
        self.indexer = indexer
        self.model = model
        KnowledgeChatEvents.onDeleted = { [weak self] id in self?.deleteChat(id) }
        libraryObserver = NotificationCenter.default.addObserver(
            forName: .localModelLibraryDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.searchPaths = nil
                await self?.refresh()
            }
        }
        Task {
            await indexer.observeProgress { id, progress in
                Task { @MainActor in KnowledgeHub.shared.progress[id] = progress }
            }
            // A chat deleted while the app was closed leaves nothing behind. Without a readable list of chats nothing is swept.
            if let chats = chats ?? Self.existingChats() { _ = try? await store.sweep(keepingChats: chats) }
            await reloadCollections()
            follow()
            await refresh()
            await syncFolders()
            recordings.start()
        }
    }

    /// The IDs of the chats on disk, or `nil` when their folder cannot be read.
    private static func existingChats() -> Set<UUID>? {
        let folder = ChatSessionStore().sessionURL(for: UUID()).deletingLastPathComponent()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        return Set(names.filter { $0.hasSuffix(".json") }.compactMap { UUID(uuidString: ($0 as NSString).deletingPathExtension) })
    }

    /// A search over the index with the models and server of this moment; `nil` before `start`.
    var retriever: KnowledgeRetriever? {
        guard let store else { return nil }
        return KnowledgeRetriever(store: store, embedder: server, reranker: models.reranker == nil ? nil : server,
                                  models: models, prepareCollections: { [indexer] collections in
            for collection in collections {
                _ = await indexer?.wait(for: collection, timeout: .milliseconds(500))
            }
        })
    }

    func collection(_ id: UUID) -> KnowledgeCollection? {
        collections.first { $0.id == id }
    }

    var libraries: [KnowledgeCollection] {
        collections.filter { $0.kind == .library }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func reloadCollections() async {
        collections = (try? await store?.collections()) ?? []
    }

    // MARK: - Libraries

    /// What the last look at a linked folder found.
    struct FolderReport: Equatable {
        var files = 0
        var leftOut = 0
        var isReachable = true
    }

    private(set) var folderReports: [String: FolderReport] = [:]
    @ObservationIgnored private lazy var watcher = KnowledgeFolderWatcher { [weak self] folder in
        Task { await self?.syncFolder(folder) }
    }

    @discardableResult
    func createLibrary(named name: String) async -> UUID? {
        let id = try? await store?.createCollection(kind: .library, name: name).id
        await reloadCollections()
        return id
    }

    func renameLibrary(_ id: UUID, to name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        try? await store?.renameCollection(id, to: name)
        await reloadCollections()
    }

    /// Deletes the library's index. Its files stay where they are; chats and projects simply stop finding it.
    func deleteLibrary(_ id: UUID) async {
        guard collection(id)?.kind == .library || collection(id)?.kind == .recordings else { return }
        try? await store?.deleteCollection(id)
        progress[id] = nil
        await reloadCollections()
        await watchFolders()
    }

    /// Adds files to a library and links folders. Returns why a folder was refused, if any was.
    func add(_ urls: [URL], to library: UUID) async -> [String] {
        guard let store, let indexer else { return [] }
        var refusals: [String] = []
        var files: [KnowledgeSourceInput] = []
        for url in urls.map(\.standardizedFileURL) {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                if let refusal = KnowledgeFolders.refusal(for: url) {
                    refusals.append(refusal)
                    continue
                }
                try? await store.addFolder(url.path, to: library)
                await syncFolder(url.path, in: [library], priority: .background)
            } else {
                files.append(KnowledgeSourceInput(key: url.path, title: url.lastPathComponent, content: .file(url)))
            }
        }
        try? await indexer.add(files, to: library)
        await watchFolders()
        return refusals
    }

    func remove(_ keys: [String], from library: UUID) async {
        try? await indexer?.remove(keys, from: library)
    }

    func unlinkFolder(_ path: String, from library: UUID) async {
        try? await store?.removeFolder(path, from: library)
        folderReports[path] = nil
        await watchFolders()
    }

    func retryFailed(in library: UUID) async {
        try? await indexer?.retryFailed(in: library)
    }

    /// Fetches a web page and adds its text to a library. Fetching it again later replaces the text.
    func addWebPage(_ address: String, to library: UUID) async throws {
        let page = try await KnowledgeWebFetcher.fetch(address)
        try await indexer?.add([KnowledgeSourceInput(
            key: page.url, title: page.title, kind: .web, metadata: ["url": page.url], content: .text(page.text))], to: library)
    }

    /// Fetches every web page of a library again. Returns the pages that could not be fetched.
    func refreshWebPages(in library: UUID) async -> [String] {
        var failed: [String] = []
        for source in (try? await store?.sources(in: library)) ?? [] where source.kind == .web {
            do { try await addWebPage(source.metadata["url"] ?? source.key, to: library) } catch { failed.append(source.title) }
        }
        return failed
    }

    /// Meetings and voice notes, while the user has switched them on.
    @ObservationIgnored private(set) lazy var recordings = KnowledgeRecordingsSync(hub: self)

    /// Libraries a chat or project can use: the user's own and, when switched on, the recordings.
    var searchable: [KnowledgeCollection] {
        libraries + collections.filter { $0.kind == .recordings }
    }

    /// Looks at a linked folder again and brings the libraries that link it up to date.
    func syncFolder(_ folder: String, in libraries: [UUID]? = nil, priority: KnowledgeIndexer.Priority = .discovery) async {
        guard let store, let indexer else { return }
        var linking: [UUID] = []
        for library in libraries ?? collections.map(\.id) where (try? await store.folders(in: library))?.contains(folder) == true {
            linking.append(library)
        }
        guard !linking.isEmpty else { return }
        let scan = await Task.detached(priority: .utility) { KnowledgeFolders.scan(URL(fileURLWithPath: folder)) }.value
        folderReports[folder] = FolderReport(files: scan.files.count, leftOut: scan.leftOut, isReachable: scan.isReachable)
        for library in linking {
            guard let known = try? await store.files(inFolder: folder, in: library) else { continue }
            let changes = KnowledgeFolders.changes(known: known, scan: scan)
            for move in changes.moved { try? await store.relocate(move.from, to: move.to, in: library) }
            try? await store.markMissing(changes.missing, in: library)
            try? await indexer.remove(changes.remove, from: library)
            try? await indexer.add(changes.read.map {
                KnowledgeSourceInput(key: $0.path, title: $0.lastPathComponent, folder: folder, content: .file($0))
            }, to: library, priority: priority)
        }
    }

    /// Looks at every linked folder, and follows them from now on.
    func syncFolders() async {
        guard let store else { return }
        for library in collections where library.kind == .library {
            for folder in (try? await store.folders(in: library.id)) ?? [] { await syncFolder(folder, in: [library.id]) }
        }
        await watchFolders()
    }

    private func watchFolders() async {
        guard let store else { return }
        var folders: [String] = []
        for library in collections where library.kind == .library {
            folders += (try? await store.folders(in: library.id)) ?? []
        }
        watcher.watch(folders)
    }

    // MARK: - Chats

    private func deleteChat(_ id: UUID) {
        guard let store else { return }
        Task {
            guard (try? await store.collection(id))?.kind == .chat else { return }
            try? await store.deleteCollection(id)
            progress[id] = nil
            await reloadCollections()
        }
    }

    // MARK: - Following the app

    /// Re-reads everything the background work depends on and passes it on.
    func refresh() async {
        guard let model, let indexer else { return }
        let settings = model.settings.normalized()
        let paths = settings.localModelSearchPaths
        if paths != searchPaths, let found = try? await LocalModelLibrary.availableModels(searchPaths: paths) {
            searchPaths = paths
            installed = found.map {
                // The server's Whisper cannot run without its tokenizer files, which some copies lack.
                let complete = $0.snapshotURL.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("preprocessor_config.json").path) }
                return KnowledgeModelCatalog.Installed(
                    id: $0.repoID, embeds: $0.capabilities.contains(.embeddings), reranks: $0.capabilities.contains(.reranking),
                    transcribes: $0.capabilities.contains(.speechToText) && complete != false)
            }
        }
        isServerRunning = model.isRunning
        let server = model.activeServerBaseURL.map {
            KnowledgeServer(baseURL: $0, apiKey: model.generationConnection()?.apiKey)
        }
        self.server = server
        models = KnowledgeModelCatalog.select(from: installed, preferred: settings.embeddingModelID, preferredSpeech: settings.speechToTextModelID)
        // Indexing shares the computer with the chat model: it steps aside while an answer is being written.
        await indexer.setPaused(model.inferenceActivityInProgress || model.isUnloadingIdleModels)
        await indexer.configure(embedder: server, transcriber: server, models: models)
    }

    private func follow() {
        guard let model else { return }
        withObservationTracking {
            _ = model.activeServerBaseURL
            _ = model.settings
            _ = model.inferenceActivityInProgress
            _ = model.isUnloadingIdleModels
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.follow()
                await self?.refresh()
            }
        }
    }
}
