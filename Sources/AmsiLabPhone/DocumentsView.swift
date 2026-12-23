import QuickLook
import SwiftUI

/// A template of the owner, as the Mac's "New document" offers it.
private struct Template: Identifiable {
    let id: String
    let name: String
    /// What the template asks for, in the Mac's own words.
    let about: String

    init?(_ row: [String: Any]) {
        guard let id = row["id"] as? String else { return nil }
        self.id = id
        name = row["name"] as? String ?? ""
        about = row["about"] as? String ?? ""
    }
}

/// A document on the Mac, as its list shows it.
private struct Made: Identifiable {
    let id: String
    var title: String
    var template: String
    var at: Date
    /// `filling`, `ready` or `problem`.
    var state: String

    init?(_ row: [String: Any]) {
        guard let id = row["id"] as? String else { return nil }
        self.id = id
        title = row["title"] as? String ?? ""
        template = row["template"] as? String ?? ""
        at = (row["date"] as? String).flatMap { try? Date($0, strategy: .iso8601) } ?? .distantPast
        state = row["state"] as? String ?? "ready"
    }
}

/// Documents of the Mac: the owner picks a template and types or says what must be in it, the agents on the Mac
/// fill it in, and the file opens here.
struct DocumentsView: View {
    @Environment(Mac.self) private var mac
    @State private var templates: [Template] = []
    @State private var rows: [Made] = []
    @State private var template = ""
    @State private var title = ""
    @State private var text = ""
    @State private var starting = false
    @State private var deleting: Made?
    @State private var problem = ""

    var body: some View {
        List {
            Section {
                if !templates.isEmpty {
                    Picker("Template", selection: $template) {
                        ForEach(templates) { Text(verbatim: $0.name).tag($0.id) }
                    }
                    if let about = templates.first(where: { $0.id == template })?.about, !about.isEmpty {
                        Text(verbatim: about).font(.caption).foregroundStyle(.secondary)
                    }
                }
                TextField("Title (optional)", text: $title)
                Words(text: $text, placeholder: "What should the document say?", problem: $problem)
                Button { Task { await start() } } label: {
                    HStack {
                        Text("Make the document")
                        if starting { Spacer(); ProgressView() }
                    }
                }
                .disabled(starting || template.isEmpty || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !mac.hands)
                .accessibilityIdentifier("make-document")
                if !mac.hands {
                    Text("Scan a new code on the Mac, then make the document: Amsi Lab was restarted.").font(.footnote).foregroundStyle(.secondary)
                }
                if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red) }
            } header: {
                Text("New document")
            } footer: {
                Text("The Mac fills the template with what you type or say. Speak for a minute at a time. Templates are added on the Mac.")
            }
            Section("On the Mac") {
                if rows.isEmpty { Text("No documents yet.").foregroundStyle(.secondary) }
                ForEach(rows) { row in
                    NavigationLink { DocumentPage(row: row) } label: {
                        HStack {
                            Image(systemName: "doc.richtext").foregroundStyle(.secondary).frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: row.title).lineLimit(1)
                                Text(verbatim: row.template + " · " + row.at.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            if row.state == "filling" { Spacer(); ProgressView().controlSize(.small) }
                            if row.state == "problem" {
                                Spacer()
                                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityLabel("Not filled in")
                            }
                        }
                    }
                    // Not a destructive button: the row stays until the owner has said yes.
                    .swipeActions {
                        if mac.hands { Button { deleting = row } label: { Label("Delete", systemImage: "trash") }.tint(.red) }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Documents")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top) { Offline() }
        .refreshable { await load() }
        .confirmationDialog("Delete “\(deleting?.title ?? "")” on the Mac?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { row in
            Button("Delete", role: .destructive) { Task { await delete(row) } }
        }
        // The agents write for minutes: the list follows them.
        .task {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(rows.contains(where: { $0.state == "filling" }) ? 3 : 15))
            }
        }
    }

    private func load() async {
        guard let answer = try? await mac.json("GET", "/mac/documents") else { return }
        templates = (answer["templates"] as? [[String: Any]] ?? []).compactMap(Template.init)
        rows = (answer["documents"] as? [[String: Any]] ?? []).compactMap(Made.init)
        // The first template until the owner picks one, and again when the picked one is gone from the Mac.
        if !templates.contains(where: { $0.id == template }) { template = templates.first?.id ?? "" }
    }

    private func delete(_ row: Made) async {
        do {
            try await mac.json("DELETE", "/mac/documents/\(row.id.plain)", signed: true)
            problem = ""
        } catch {
            problem = error.localizedDescription
        }
        await load()
    }

    /// Makes the document on the Mac and gives the words to its Writer. The phone signs it: it acts on the Mac.
    private func start() async {
        starting = true
        defer { starting = false }
        do {
            var asked: [String: Any] = ["template": template, "text": text]
            let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { asked["title"] = name }
            try await mac.json("POST", "/mac/documents", asked, signed: true)
            text = ""
            title = ""
            problem = ""
            await load()
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// One document: how far the Mac is with it, what the Writer answered and still asks, the file, and a field for
/// more words.
private struct DocumentPage: View {
    let row: Made
    @Environment(Mac.self) private var mac
    @State private var all: [String: Any] = [:]
    @State private var problem = ""
    @State private var file: URL?
    @State private var opening = false
    @State private var more = ""
    @State private var sending = false
    /// Counts the words sent from this page: each one starts the following of the state again.
    @State private var turn = 0

    private var state: String { all["state"] as? String ?? row.state }
    private var questions: [String] { all["questions"] as? [String] ?? [] }

    var body: some View {
        List {
            Section {
                LabeledContent("Template", value: row.template)
                LabeledContent("Changed", value: ((all["date"] as? String).flatMap { try? Date($0, strategy: .iso8601) } ?? row.at).formatted(date: .abbreviated, time: .shortened))
                if state == "filling" {
                    // The Mac says which agent works and how far it is; nothing while the document waits its turn.
                    let activity = all["activity"] as? String ?? ""
                    Label(activity.isEmpty ? String(localized: "The Mac is filling this document.") : activity, systemImage: "hourglass").foregroundStyle(.secondary)
                }
                if let trouble = all["problem"] as? String, !trouble.isEmpty { Text(verbatim: trouble).font(.footnote).foregroundStyle(.red) }
                if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red) }
            }
            if let answer = all["answer"] as? String, !answer.isEmpty {
                Section("Answer") { Text(Self.marked(answer)).textSelection(.enabled) }
            }
            if !questions.isEmpty {
                Section("Open questions") { ForEach(questions, id: \.self) { Text(verbatim: $0) } }
            }
            Section {
                Button { Task { await open() } } label: {
                    HStack {
                        Text("Open the document")
                        if opening { Spacer(); ProgressView() }
                    }
                }
                .disabled(opening)
                .accessibilityIdentifier("open-document")
            } footer: {
                if state == "filling" { Text("The file holds what is filled in so far.") }
            }
            Section {
                Words(text: $more, placeholder: "Answer a question, or say what must change", problem: $problem)
                Button("Send to the Mac") { Task { await add() } }
                    .disabled(sending || more.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !mac.hands)
                if !mac.hands {
                    Text("Scan a new code on the Mac, then send your words: Amsi Lab was restarted.").font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text("More for this document")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(all["title"] as? String ?? row.title)
        .navigationBarTitleDisplayMode(.inline)
        .quickLookPreview($file)
        .task(id: turn) {
            while !Task.isCancelled {
                await load()
                if state != "filling" { break }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    /// The Writer's own marks (bold, lists) as the Mac shows them; a text that is not Markdown stays as it is.
    private static func marked(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }

    /// A look that fails says nothing: the next one comes in three seconds, and the page keeps what it had.
    private func load() async {
        guard let answer = try? await mac.json("GET", "/mac/documents/\(row.id.plain)") else { return }
        all = answer
    }

    /// More words for the Writer of this document. The phone signs it: it acts on the Mac.
    private func add() async {
        sending = true
        defer { sending = false }
        do {
            try await mac.json("POST", "/mac/documents/\(row.id.plain)", ["text": more], signed: true)
            more = ""
            problem = ""
            turn += 1
        } catch {
            problem = error.localizedDescription
        }
    }

    /// Brings the file to the phone under its own name and shows it.
    private func open() async {
        opening = true
        defer { opening = false }
        do {
            file = try await mac.download("/mac/documents/\(row.id.plain)/file", named: "document.docx")
            problem = ""
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// A field for the owner's words with the microphone beside it: what is said is heard on the phone, or by the Mac,
/// and added to the text.
private struct Words: View {
    @Binding var text: String
    let placeholder: LocalizedStringKey
    @Binding var problem: String
    @Environment(Mac.self) private var mac
    @Environment(Local.self) private var local
    @Environment(Player.self) private var player
    @State private var recorder = Recorder()
    @State private var listening = false

    var body: some View {
        HStack(alignment: .top) {
            TextField(placeholder, text: $text, axis: .vertical).lineLimit(3...10)
            if listening {
                ProgressView().frame(width: 32, height: 32)
            } else {
                Button { Task { await talk() } } label: {
                    Image(systemName: recorder.recording ? "stop.circle.fill" : "mic").font(.system(size: 17, weight: .medium))
                        .foregroundStyle(recorder.recording ? Color.red : Color.accentColor).frame(width: 32, height: 32)
                }
                // In a list a plain button takes every tap on its row: this one takes its own.
                .buttonStyle(.borderless)
                .accessibilityLabel(recorder.recording ? "Stop recording" : "Speak")
            }
        }
        .onDisappear { _ = recorder.stop() }
    }

    private func talk() async {
        problem = ""
        guard recorder.recording else {
            player.stop()
            if !(await recorder.start(onEnd: { await talk() })) { problem = String(localized: "Allow the microphone for Amsi Lab in Settings.") }
            return
        }
        guard let wav = recorder.stop() else { return }
        listening = true
        defer { listening = false }
        do {
            let heard = try await local.hear(wav, or: mac)
            if !heard.isEmpty { text = text.isEmpty ? heard : text + " " + heard }
        } catch {
            problem = error.localizedDescription
        }
    }
}
