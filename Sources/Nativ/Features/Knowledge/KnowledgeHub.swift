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
            // A chat deleted while the app was closed, or by another window's crash, leaves nothing behind.
            if let chats { _ = try? await store.sweep(keepingChats: chats) }
            await reloadCollections()
            follow()
            await refresh()
        }
    }

    /// A search over the index with the models and server of this moment; `nil` before `start`.
    var retriever: KnowledgeRetriever? {
        guard let store else { return nil }
        return KnowledgeRetriever(store: store, embedder: server, reranker: models.reranker == nil ? nil : server, models: models)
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
        if paths != searchPaths, let found = try? await LocalModelDiscovery.scan(searchPaths: paths) {
            searchPaths = paths
            installed = found.map {
                KnowledgeModelCatalog.Installed(
                    id: $0.repoID, embeds: $0.capabilities.contains(.embeddings), reranks: $0.capabilities.contains(.reranking),
                    transcribes: $0.capabilities.contains(.speechToText))
            }
        }
        isServerRunning = model.isRunning
        let server = KnowledgeServer(
            baseURL: model.activeServerBaseURL ?? settings.serverBaseURL,
            apiKey: model.generationConnection()?.apiKey ?? settings.serverAPIKey)
        self.server = server
        models = KnowledgeModelCatalog.select(from: installed, preferred: settings.embeddingModelID)
        // Indexing shares the computer with the chat model: it steps aside while an answer is being written.
        await indexer.setPaused(model.inferenceActivityInProgress || model.modelSwitchInProgress)
        await indexer.configure(embedder: server, transcriber: server, models: models)
    }

    private func follow() {
        guard let model else { return }
        withObservationTracking {
            _ = model.isRunning
            _ = model.settings
            _ = model.inferenceActivityInProgress
            _ = model.modelSwitchInProgress
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.follow()
                await self?.refresh()
            }
        }
    }
}
