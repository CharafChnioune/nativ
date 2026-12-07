import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The Knowledge page: libraries of the user's own files, folders and web pages.
struct KnowledgeView: View {
    let model: NativModel
    @ObservedObject var projects: ChatProjectStore
    @State private var hub = KnowledgeHub.shared
    @State private var selection: UUID?
    @State private var newName = ""
    @State private var isNaming = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                List(selection: $selection) {
                    Section("Libraries") {
                        ForEach(hub.libraries) { library in
                            Label(library.name, systemImage: "books.vertical").tag(library.id)
                        }
                    }
                    if hub.recordings.isEnabled {
                        Section("Audio") {
                            Label("Recordings", systemImage: "waveform").tag(KnowledgeCollection.recordingsID)
                        }
                    }
                }
                .listStyle(.sidebar)
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        newName = ""
                        isNaming = true
                    } label: {
                        Label("New Library", systemImage: "plus")
                    }
                    Toggle("Search my recordings", isOn: Binding(
                        get: { hub.recordings.isEnabled },
                        set: { enabled in Task { await hub.recordings.setEnabled(enabled) } }
                    ))
                    .help("Meetings and voice notes with a transcript become a library that chats can search. Dictations are never included.")
                }
                .padding(12)
            }
            .frame(width: 230)
            Divider()
            VStack(spacing: 0) {
                KnowledgeModelStatus(model: model, hub: hub)
                Divider()
                if let selection, let library = hub.collection(selection) {
                    KnowledgeLibraryDetail(library: library, hub: hub, projects: projects)
                        .id(library.id)
                } else {
                    ContentUnavailableView {
                        Label("Your own knowledge", systemImage: "books.vertical")
                    } description: {
                        Text("Make a library of files, folders and web pages, then connect it to a chat or a project. The AI searches it and shows where every answer comes from.")
                    } actions: {
                        Button("New Library") {
                            newName = ""
                            isNaming = true
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Knowledge")
        .alert("New Library", isPresented: $isNaming) {
            TextField("Name", text: $newName)
            Button("Create") {
                let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                Task { selection = await hub.createLibrary(named: name.isEmpty ? String(localized: "Library") : name) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .task {
            await hub.reloadCollections()
            if selection == nil { selection = hub.libraries.first?.id }
        }
    }
}

/// Which models search the libraries, and the downloads that are missing.
private struct KnowledgeModelStatus: View {
    let model: NativModel
    let hub: KnowledgeHub
    @ObservedObject private var downloads = HuggingFaceDownloadManager.shared

    static let embedding = (id: "mlx-community/Qwen3-VL-Embedding-2B-bf16", size: Int64(4_270_000_000))
    static let reranker = (id: "mlx-community/Qwen3-VL-Reranker-2B-bf16", size: Int64(4_270_000_000))
    /// Whisper with its tokenizer files: the server's speech runtime needs both.
    static let speech = (id: "mlx-community/whisper-large-v3-turbo-asr-fp16", size: Int64(1_620_000_000))

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            row(
                name: hub.models.embedding, missing: "Files are searched by their words only. A search model also finds them by meaning, in any language, and finds pictures.",
                install: Self.embedding, label: "Install Search Model", prepare: true)
            row(
                name: hub.models.reranker, missing: "A reranker reads the best results again and puts the most relevant first.",
                install: Self.reranker, label: "Install Reranker", prepare: false)
            row(
                name: hub.models.speech, missing: "A speech model turns the sound of audio and video into searchable text.",
                install: Self.speech, label: "Install Speech Model", prepare: false)
            if !hub.isServerRunning {
                Label("The server is stopped. Files are read, but searching by meaning starts when it runs.", systemImage: "pause.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func row(
        name: String?, missing: LocalizedStringKey, install: (id: String, size: Int64), label: LocalizedStringKey, prepare: Bool
    ) -> some View {
        if let name {
            Label(LocalModel.displayTitle(for: name), systemImage: "checkmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            HStack(alignment: .firstTextBaseline) {
                Text(missing)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if downloads.isDownloading(install.id) {
                    ProgressView(value: downloads.progress(for: install.id))
                        .frame(width: 120)
                } else {
                    Button {
                        download(install, prepare: prepare)
                    } label: {
                        Text(label) + Text(" (\(ByteCountFormatter.string(fromByteCount: install.size, countStyle: .file)))")
                    }
                    .disabled(downloads.capacityBlocker(sizeBytes: install.size, cachePath: model.settings.modelSearchPath) != nil)
                    .help(downloads.capacityBlocker(sizeBytes: install.size, cachePath: model.settings.modelSearchPath) ?? "")
                }
            }
        }
    }

    /// `prepare` marks a download as the embedding model it is; a reranker has the same model type and must stay as it is.
    private func download(_ install: (id: String, size: Int64), prepare: Bool) {
        let settings = model.settings.normalized()
        downloads.download(
            repoID: install.id, sizeBytes: install.size, cachePath: settings.modelSearchPath,
            volumeIdentifier: settings.externalModelCache?.volumeIdentifier, token: model.effectiveHuggingFaceToken
        ) {
            if prepare { EmbeddingModelPreparer.prepare(repoID: install.id, searchPath: settings.modelSearchPath) }
            NotificationCenter.default.post(name: .localModelLibraryDidChange, object: nil)
        }
    }
}

private struct KnowledgeLibraryDetail: View {
    let library: KnowledgeCollection
    let hub: KnowledgeHub
    @ObservedObject var projects: ChatProjectStore

    @State private var sources: [KnowledgeSource] = []
    @State private var folders: [String] = []
    @State private var query = ""
    @State private var results: KnowledgeResults?
    @State private var isSearching = false
    @State private var message: String?
    @State private var webAddress = ""
    @State private var isAddingWebPage = false
    @State private var isRenaming = false
    @State private var newName = ""
    @State private var isConfirmingDelete = false
    @State private var isTargeted = false

    private var isRecordings: Bool { library.kind == .recordings }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if let message {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            search
            List {
                if !folders.isEmpty {
                    Section("Folders that grow with the library") {
                        ForEach(folders, id: \.self) { folder in folderRow(folder) }
                    }
                }
                Section(sources.isEmpty ? "No files yet" : "Files") {
                    if sources.isEmpty, !isRecordings {
                        Text("Drop files or folders here, or use Add Files or Folders.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(sources) { source in sourceRow(source) }
                }
            }
            .overlay {
                if isTargeted {
                    RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: 2)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $isTargeted) { providers in
                Task { await add(await Self.urls(from: providers)) }
                return true
            }
        }
        .padding(16)
        .task(id: hub.progress[library.id]) { await reload() }
        .alert("Add Web Page", isPresented: $isAddingWebPage) {
            TextField("https://", text: $webAddress)
            Button("Add") {
                let address = webAddress
                Task {
                    do {
                        try await hub.addWebPage(address, to: library.id)
                        message = nil
                    } catch {
                        message = error.localizedDescription
                    }
                    await reload()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The page is fetched by this Mac and its text is added to the library. Fetch it again with Refresh Web Pages.")
        }
        .alert("Rename Library", isPresented: $isRenaming) {
            TextField("Name", text: $newName)
            Button("Rename") { Task { await hub.renameLibrary(library.id, to: newName) } }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete “\(library.name)”?", isPresented: $isConfirmingDelete) {
            Button("Delete Library", role: .destructive) { Task { await hub.deleteLibrary(library.id) } }
        } message: {
            Text("Only the search index is deleted. Your files, folders and recordings stay where they are.")
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(library.name).font(.title2.bold())
                Text(status).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if !isRecordings {
                Button {
                    choose()
                } label: {
                    Label("Add Files or Folders…", systemImage: "plus")
                }
                Button {
                    webAddress = ""
                    isAddingWebPage = true
                } label: {
                    Label("Add Web Page…", systemImage: "globe")
                }
            }
            Menu {
                if sources.contains(where: { $0.kind == .web }) {
                    Button("Refresh Web Pages") {
                        Task {
                            let failed = await hub.refreshWebPages(in: library.id)
                            message = failed.isEmpty ? nil : String(localized: "Could not fetch: \(failed.joined(separator: ", "))")
                        }
                    }
                }
                if sources.contains(where: { $0.state == .failed }) {
                    Button("Try Failed Files Again") { Task { await hub.retryFailed(in: library.id) } }
                }
                if !projects.projects.isEmpty {
                    Menu("Use in Project") {
                        ForEach(projects.projects) { project in
                            Toggle(project.name, isOn: Binding(
                                get: { project.libraryIDs?.contains(library.id) == true },
                                set: { on in
                                    var ids = project.libraryIDs ?? []
                                    ids.removeAll { $0 == library.id }
                                    if on { ids.append(library.id) }
                                    projects.setLibraryIDs(ids, for: project.id)
                                }
                            ))
                        }
                    }
                }
                if !isRecordings {
                    Divider()
                    Button("Rename…") {
                        newName = library.name
                        isRenaming = true
                    }
                    Button("Delete Library…", role: .destructive) { isConfirmingDelete = true }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("Actions")
        }
    }

    private var status: String {
        let progress = hub.progress[library.id]
        let ready = sources.filter { $0.state == .ready }.count
        var parts = [String(localized: "\(ready) of \(sources.count) files ready")]
        let failed = sources.filter { $0.state == .failed }.count
        if failed > 0 { parts.append(String(localized: "\(failed) could not be read")) }
        let missing = sources.filter { $0.state == .missing }.count
        if missing > 0 { parts.append(String(localized: "\(missing) no longer found")) }
        if let progress, progress.chunks > 0, progress.embedded < progress.chunks {
            parts.append(String(localized: "indexing by meaning: \(progress.embedded) of \(progress.chunks) passages"))
        }
        return parts.joined(separator: " · ")
    }

    private var search: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("Try a search in this library…", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await runSearch() } }
                if isSearching { ProgressView().controlSize(.small) }
            }
            if let results {
                if results.hits.isEmpty {
                    Text("Nothing found.").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(results.hits.prefix(5)) { hit in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(hit.citation).font(.callout.bold())
                        Text(hit.excerpt.isEmpty ? hit.text : hit.excerpt)
                            .font(.callout)
                            .lineLimit(3)
                            .foregroundStyle(.secondary)
                    }
                }
                if results.notes.contains(.lexicalOnly) {
                    Text("Searched by words only: no search model is available right now.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func folderRow(_ folder: String) -> some View {
        HStack {
            Image(systemName: "folder")
            VStack(alignment: .leading) {
                Text((folder as NSString).lastPathComponent)
                Text(folderStatus(folder)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder)]) }
                .buttonStyle(.link)
            Button("Unlink") { Task { await hub.unlinkFolder(folder, from: library.id); await reload() } }
                .buttonStyle(.link)
        }
    }

    private func folderStatus(_ folder: String) -> String {
        guard let report = hub.folderReports[folder] else { return folder }
        if !report.isReachable { return String(localized: "Not reachable. Its files stay searchable until it is back.") }
        if report.leftOut > 0 { return String(localized: "\(report.files) newest files indexed, \(report.leftOut) older ones left out") }
        return String(localized: "\(report.files) files")
    }

    private func sourceRow(_ source: KnowledgeSource) -> some View {
        HStack {
            Image(systemName: Self.symbol(for: source.kind))
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(source.title).lineLimit(1)
                Text(Self.state(of: source)).font(.caption).foregroundStyle(source.state == .failed ? .orange : .secondary)
            }
            Spacer()
            if let url = source.fileURL, FileManager.default.fileExists(atPath: url.path) {
                Button("Open") { NSWorkspace.shared.open(url) }.buttonStyle(.link)
            } else if let link = source.metadata["url"], let url = URL(string: link) {
                Button("Open") { NSWorkspace.shared.open(url) }.buttonStyle(.link)
            }
            if source.folder == nil, !isRecordings {
                Button {
                    Task { await hub.remove([source.key], from: library.id); await reload() }
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .help("Remove from the library. The file itself is not touched.")
                .accessibilityLabel("Remove")
            }
        }
    }

    static func symbol(for kind: KnowledgeSourceKind) -> String {
        switch kind {
        case .document: "doc.text"
        case .image: "photo"
        case .video: "film"
        case .audio, .records: "waveform"
        case .web: "globe"
        }
    }

    static func state(of source: KnowledgeSource) -> String {
        switch source.state {
        case .pending: String(localized: "Waiting to be read")
        case .missing: String(localized: "No longer found; still searchable")
        case .ready:
            source.error == "no_speech_model"
                ? String(localized: "Pictures searchable; install a speech model to search what is said")
                : String(localized: "\(source.chunkCount) passages")
        case .failed: reason(source.error)
        }
    }

    static func reason(_ code: String) -> String {
        switch code {
        case "password": String(localized: "Protected with a password")
        case "empty": String(localized: "No text, speech or picture found")
        case "too_large": String(localized: "Too large")
        case "unsupported": String(localized: "This kind of file cannot be read")
        case "no_speech_model": String(localized: "Install a speech model to read audio")
        default: String(localized: "Could not be read")
        }
    }

    private func reload() async {
        guard let store = hub.store else { return }
        sources = ((try? await store.sources(in: library.id)) ?? []).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        folders = (try? await store.folders(in: library.id)) ?? []
    }

    private func runSearch() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let retriever = hub.retriever else { return }
        isSearching = true
        results = await retriever.search(KnowledgeQuery(text: text, collections: [library.id], limit: 5))
        isSearching = false
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Add")
        panel.message = String(localized: "Files are linked, not copied. A folder keeps growing with the library.")
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task { await add(urls) }
    }

    private func add(_ urls: [URL]) async {
        let refusals = await hub.add(urls, to: library.id)
        message = refusals.isEmpty ? nil : refusals.joined(separator: "\n")
        await reload()
    }

    private static func urls(from providers: [NSItemProvider]) async -> [URL] {
        var urls: [URL] = []
        for provider in providers {
            if let item = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier),
               let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                urls.append(url)
            }
        }
        return urls
    }
}
