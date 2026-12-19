import SwiftUI

struct StudioToolCatalogView: View {
    private let catalog = StudioToolCatalog.shared
    @State private var message = ""
    @State private var testing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            toggle("Tools maken en ontvangen", name: StudioToolSchema.make)
            toggle("Inventaris tonen in chat", name: StudioToolSchema.list)
            Text("De instellingen gelden op deze Mac voor chat en teams. De teamregels blijven gelden. Functies verwerken alleen de opgegeven gegevens.")
                .foregroundStyle(.secondary)
            if !catalog.warning.isEmpty { Text(catalog.warning).foregroundStyle(.orange) }
            ForEach(catalog.current) { release in
                Divider()
                toggle(release.name, name: release.name)
                Text(release.manifest.draft.summary)
                Text("Versie \(release.manifest.revision) · \(release.manifest.draft.tests.count) controles geslaagd")
                    .foregroundStyle(.secondary)
                DisclosureGroup("Herkomst en werking") {
                    VStack(alignment: .leading, spacing: 6) {
                        let origin = StudioSync.hostNames[release.manifest.host] ?? release.manifest.host
                        Text("Gemaakt op \(origin)")
                        Text(release.id).font(.caption2.monospaced()).textSelection(.enabled)
                        ForEach(StudioSync.hostNames.keys.sorted(), id: \.self) { host in
                            let status = status(on: host, release: release)
                            Text("\(StudioSync.hostNames[host] ?? host) · \(status)")
                        }
                        let draft = release.manifest.draft
                        ForEach(draft.parameters.keys.sorted(), id: \.self) { key in
                            Text("\(key) · \(draft.parameters[key]?.rawValue ?? "—")")
                        }
                        Text("Resultaat · \(draft.output.rawValue)")
                        Text(draft.source ?? draft.steps?.joined(separator: " → ") ?? "")
                            .font(.caption.monospaced()).textSelection(.enabled)
                        ForEach(catalog.publication.reversed().filter {
                            $0.name == release.name && $0.id != release.id
                        }) { previous in
                            Button("Herstel versie \(previous.manifest.revision)") {
                                testing = true
                                Task {
                                    defer { testing = false }
                                    do {
                                        try await catalog.restore(previous)
                                        message = "De herstelde versie is opnieuw getest en actief."
                                    } catch { message = error.localizedDescription }
                                }
                            }.disabled(testing || catalog.blocked(StudioToolSchema.make))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if !catalog.rejected.isEmpty {
                DisclosureGroup("Afgekeurde versies") {
                    ForEach(catalog.rejected) { rejected in
                        VStack(alignment: .leading) {
                            Text(rejected.candidate.name).bold()
                            Text(rejected.reason)
                            Text(rejected.candidate.manifest.draft.source ?? "")
                                .font(.caption.monospaced()).textSelection(.enabled)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            if !message.isEmpty { Text(message) }
        }
        .font(.caption)
        .controlSize(.small)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func status(on host: String, release: StudioToolRelease) -> String {
        if host == catalog.host { return catalog.blocked(release.name) ? "Geblokkeerd" : "Beschikbaar" }
        guard let versions = catalog.peers[host] else { return "Wacht op verbinding" }
        return versions.contains(release.id) ? "Ontvangen" : "Wacht op synchronisatie"
    }

    private func toggle(_ label: String, name: String) -> some View {
        Toggle(label, isOn: Binding(
            get: { !catalog.blocked(name) },
            set: { enabled in
                do { try catalog.block(name, !enabled) }
                catch { message = error.localizedDescription }
            }
        ))
    }
}
