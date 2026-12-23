import SwiftUI

/// A music or video runtime on the Mac, as `/mac/status` gives it.
private struct MacRuntime: Identifiable {
    let kind, profile, name, state, note: String
    /// The Mac is repairing it now.
    let working: Bool
    let progress: Double?
    /// The size of the model's files: the most a Repair has to download.
    var id: String { kind + "/" + profile }
    var repairable: Bool { !working && state == "outdated" }

    init?(_ row: [String: Any]) {
        guard let kind = row["kind"] as? String, let profile = row["profile"] as? String, let state = row["state"] as? String else { return nil }
        self.kind = kind
        self.profile = profile
        self.state = state
        name = row["name"] as? String ?? profile
        note = row["note"] as? String ?? ""
        working = row["working"] as? Bool ?? false
        progress = row["progress"] as? Double
    }

    var label: String {
        if working { return String(localized: "Repairing…") }
        switch state {
        case "ready": return String(localized: "Ready")
        case "outdated": return String(localized: "Needs repair after the update")
        case "missing": return String(localized: "Not installed on the Mac")
        default: return String(localized: "Unavailable")
        }
    }
}

/// The Mac from the phone: its model server and chat model, its memory, what it is busy with, and its music and
/// video runtimes. Repair of a runtime is the one thing here that acts on the Mac.
struct MacStatusView: View {
    @Environment(Mac.self) private var mac
    @State private var all: [String: Any] = [:]
    /// The runtime whose Repair waits for a yes: one that is not on the Mac is downloaded again.
    @State private var sending = false
    @State private var problem = ""

    private var runtimes: [MacRuntime] { (all["runtimes"] as? [[String: Any]] ?? []).compactMap(MacRuntime.init) }
    private var busy: [String] { all["busy"] as? [String] ?? [] }
    private var loading: Double? { all["loading"] as? Double }
    /// Something on the Mac is under way: the page then follows it closely.
    private var active: Bool { loading != nil || !busy.isEmpty || runtimes.contains(where: \.working) }

    var body: some View {
        List {
            if all.isEmpty {
                ProgressView()
            } else {
                Section {
                    LabeledContent("Model server") { Text(all["server"] as? Bool == true ? "Running" : "Stopped") }
                    LabeledContent("Chat model") {
                        if let loading {
                            VStack(alignment: .trailing, spacing: 4) {
                                Text(verbatim: name(all["chosen"]))
                                ProgressView(value: min(max(loading, 0), 1)).frame(width: 120)
                            }
                        } else {
                            Text(verbatim: name(all["model"]))
                        }
                    }
                    LabeledContent("Version", value: [all["version"] as? String ?? "", String((all["revision"] as? String ?? "").prefix(8))]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                }
                if let memory = all["memory"] as? [String: Any] {
                    Section("Memory") {
                        LabeledContent("Available for new tasks", value: size(memory["available"]))
                        LabeledContent("Reserved", value: size(memory["reserved"]))
                        LabeledContent("MLX limit", value: size(memory["limit"]))
                    }
                }
                Section("Busy with") {
                    if busy.isEmpty { Text("Nothing right now.").foregroundStyle(.secondary) }
                    ForEach(busy, id: \.self) { what in
                        HStack {
                            Text(verbatim: doing(what))
                            Spacer()
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                Section {
                    if runtimes.isEmpty { Text("No music or video model is set up on the Mac.").foregroundStyle(.secondary) }
                    ForEach(runtimes) { row in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Image(systemName: row.kind == "video" ? "film" : "music.note").foregroundStyle(.secondary).frame(width: 28)
                                Text(verbatim: row.name).lineLimit(1)
                                Spacer()
                                if row.working {
                                    ProgressView().controlSize(.small)
                                } else if row.repairable {
                                    Button("Repair") { Task { await repair(row) } }
                                    .buttonStyle(.bordered)
                                    .disabled(!mac.hands || sending)
                                }
                            }
                            Text(verbatim: row.label).font(.caption).foregroundStyle(row.state == "ready" && !row.working ? Color.secondary : Color.orange)
                            if let part = row.progress { ProgressView(value: min(max(part, 0), 1)) }
                            if !row.working, !row.note.isEmpty { Text(verbatim: row.note).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red) }
                } header: {
                    Text("Music and video")
                } footer: {
                    if !mac.hands, runtimes.contains(where: \.repairable) {
                        Text("Amsi Lab has restarted since this phone was paired. Scan a new code on the Mac to repair.")
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Mac")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top) { Offline() }
        .refreshable { await load() }
        // A model that loads or a Repair that runs takes seconds to minutes: the page follows it.
        .task {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(active ? 3 : 15))
            }
        }
    }

    private func load() async {
        guard let answer = try? await mac.json("GET", "/mac/status") else { return }
        all = answer
    }

    private func repair(_ row: MacRuntime) async {
        problem = ""
        sending = true
        defer { sending = false }
        do {
            try await mac.json("POST", "/mac/status/repair", ["kind": row.kind, "profile": row.profile], signed: true)
            await load()
        } catch {
            problem = error.localizedDescription
        }
    }

    /// A chat model by the name the Mac's menu gives it.
    private func name(_ id: Any?) -> String {
        guard let id = id as? String, !id.isEmpty else { return String(localized: "None loaded") }
        return mac.models.first { $0.id == id }?.name ?? id
    }

    private func size(_ bytes: Any?) -> String {
        (bytes as? Int64 ?? 0).formatted(.byteCount(style: .memory))
    }

    private func doing(_ what: String) -> String {
        switch what {
        case "chat": String(localized: "Generating an answer")
        case "amsi": String(localized: "Amsi is working on a task")
        case "recording": String(localized: "Reading a recording")
        case "music": String(localized: "Making music")
        case "video": String(localized: "Making a video")
        default: what
        }
    }
}
