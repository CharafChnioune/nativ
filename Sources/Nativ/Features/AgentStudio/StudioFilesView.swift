import SwiftUI

struct StudioFilesView: View {
    let store: StudioStore
    let run: StudioRun

    private var project: [StudioFile] { (store.library.files ?? []).filter { $0.project == run.team } }
    private var pinned: Bool { store.library.offlineTeams?.contains(run.team) == true }
    private var transfers: StudioTransfers { store.transfers }

    var body: some View {
        let files = project.filter { $0.run == run.id }
        if !files.isEmpty {
            GroupBox("Bestanden") {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(files) { file in row(file, files: files) }
                    Divider()
                    Toggle("Houd het hele project offline beschikbaar", isOn: Binding(get: { pinned }, set: { value in
                        perform { try await store.offline(value, project: run.team) }
                    }))
                    if pinned {
                        let count = project.filter { transfers.verified($0) != nil }.count
                        if count == project.count {
                            Label("Alle \(count) bestanden lokaal gecontroleerd", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        } else { Text("\(count) van \(project.count) bestanden gecontroleerd") }
                        Text("Voor modellen en externe tools kan een verbinding nodig zijn.").font(.caption)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }.onAppear { store.refreshTransfers() }
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        Task { do { try await action() } catch { store.report(error) } }
    }

    @ViewBuilder private func row(_ file: StudioFile, files: [StudioFile]) -> some View {
        let source = StudioSync.hostNames[file.source] ?? "Onbekende Mac"
        let conflict = files.contains { $0.id != file.id && $0.name == file.name && $0.node == file.node &&
            $0.parent == file.parent && $0.final == file.final && $0.digest != file.digest }
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label(file.name, systemImage: file.final ? "doc.badge.checkmark" : "doc")
                Spacer()
                if transfers.verified(file) != nil {
                    Button("Toon in Finder") {
                        perform {
                            let url = try await store.localFile(file)
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                    }
                    if !pinned, !file.final, file.source != StudioSync.nodeID,
                       transfers.status(file, on: file.source)?.complete == true {
                        Button("Lokale kopie vrijgeven") { perform { try await store.releaseCache(file) } }
                    }
                } else if let done = transfers.progress[file.id] {
                    ProgressView(value: Double(done), total: Double(file.bytes)).frame(width: 80)
                } else if transfers.conflicts.contains(file.id) {
                    Button("Bewaar als nieuwe versie") { perform { try await store.saveChange(file) } }
                } else {
                    Button(transfers.issues[file.id] == nil ? "Haal op" : "Hervat") {
                        perform { _ = try await store.localFile(file) }
                    }
                }
            }
            Text("\(file.final ? "Eindresultaat" : "Bron") · \(source) · \(ByteCountFormatter.string(fromByteCount: file.bytes, countStyle: .file)) · \(file.id.uuidString.prefix(8))")
                .font(.caption).foregroundStyle(.secondary).help(file.digest)
            if file.destination != StudioSync.nodeID {
                let destination = StudioSync.hostNames[file.destination] ?? "Werk-Mac"
                if let state = transfers.status(file, on: file.destination) {
                    if state.complete {
                        Label("Gecontroleerd op \(destination)", systemImage: "checkmark.circle").font(.caption)
                    } else {
                        Text("\(destination) · \(state.transferred * 100 / file.bytes)% ontvangen").font(.caption)
                    }
                } else {
                    Text(file.final ? "Wacht op \(destination)" : "Op aanvraag voor \(destination)").font(.caption)
                }
            }
            if let issue = transfers.issues[file.id] { Text(issue).font(.caption).foregroundStyle(.orange) }
            if conflict { Text("Twee wijzigingen naast elkaar bewaard.").font(.caption).foregroundStyle(.orange) }
        }
    }
}
