import AVFoundation
import QuickLook
import SwiftUI

extension CharacterSet {
    /// What stays as it is when an id goes into a path: the characters no proxy rewrites. The signature is over the
    /// path as the phone wrote it, so the Mac must get it in the same letters.
    static let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
}

extension String {
    /// This id as one part of a path to the Mac.
    var plain: String { addingPercentEncoding(withAllowedCharacters: .plain) ?? self }
}

/// A recording or a meeting on the Mac, as its list shows it.
struct Recording: Identifiable, Hashable {
    let id: String
    var title: String
    var meeting: Bool
    var at: Date
    var seconds: Int
    var busy: Bool

    init?(_ row: [String: Any]) {
        guard let id = row["id"] as? String else { return nil }
        self.id = id
        title = row["title"] as? String ?? ""
        meeting = row["kind"] as? String == "meeting"
        at = (row["at"] as? String).flatMap { try? Date($0, strategy: .iso8601) } ?? .distantPast
        seconds = row["seconds"] as? Int ?? 0
        busy = row["busy"] as? Bool ?? false
    }

    /// The Mac's names for its recordings hold spaces and dots: every sign that is not a letter or a digit is written out.
    var path: String { "/mac/recordings/" + id.plain }
    var length: String { Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond)) }
}

/// A recording and the Mac's single upload slot belong to the device, also with two iPad windows.
@MainActor
@Observable
private final class PhoneRecordings {
    static let shared = PhoneRecordings()
    var meeting = true
    var destination: String?
    var starting = false
    var waiting = Tape.waiting()
    var sending: URL?
    var progress = 0.0
    var problem = ""

    /// Repeating the final request after losing its reply must not create another recording.
    func uploadID(_ file: URL) throws -> String {
        let place = file.appendingPathExtension("upload")
        if let text = try? String(contentsOf: place, encoding: .utf8), let id = UUID(uuidString: text) { return id.uuidString }
        let id = UUID().uuidString
        try Data(id.utf8).write(to: place, options: [.atomic, .completeFileProtection])
        return id
    }

    func remove(_ file: URL) {
        do {
            try FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: file.appendingPathExtension("upload"))
            LocalReader.shared.forget(file)
            waiting = Tape.waiting()
        } catch { problem = error.localizedDescription }
    }
}

/// Record here, even with the screen off. The choice of Mac is fixed when recording starts.
struct AudioView: View {
    @Environment(Mac.self) private var mac
    @Environment(Local.self) private var local
    @Environment(Player.self) private var player
    @AppStorage("recordingOnDevice") private var onDevice = false
    private let tape = Tape.shared
    private let library = PhoneRecordings.shared
    private let reader = LocalReader.shared
    @State private var rows: [Recording] = []
    @State private var listedHost: String?

    private var canSend: Bool { mac.paired && mac.online == true && mac.hands }
    private var willSend: Bool {
        canSend && (tape.recording ? library.destination == mac.host && library.sending == nil : !onDevice)
    }

    var body: some View {
        @Bindable var library = library
        NavigationStack {
            List {
                Section {
                    Picker("Kind", selection: $library.meeting) {
                        Text("Meeting").tag(true)
                        Text("Note").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .disabled(tape.recording || library.starting)
                    if canSend {
                        Toggle("Keep on this device", isOn: $onDevice).disabled(tape.recording || library.starting)
                    }
                    Button { Task { await toggle() } } label: {
                        HStack {
                            Image(systemName: tape.recording ? "stop.circle.fill" : "record.circle").font(.title2).foregroundStyle(.red)
                            if tape.recording {
                                TimelineView(.periodic(from: .now, by: 1)) { _ in
                                    Text(Duration.seconds(Int(tape.seconds)).formatted(.time(pattern: .hourMinuteSecond))).monospacedDigit()
                                }
                                Spacer()
                                Text(willSend ? "Stop and send to the Mac" : "Stop and save").foregroundStyle(.secondary)
                            } else {
                                Text(library.meeting ? "Record a meeting" : "Record a note")
                            }
                        }
                    }
                    .accessibilityIdentifier("record")
                    .disabled(library.starting)
                    if !library.problem.isEmpty { Text(library.problem).font(.footnote).foregroundStyle(.red) }
                } footer: {
                    if willSend {
                        Text("The recording continues with the screen off. The Mac transcribes and summarizes it. For meetings it also prepares an action list and draft emails.")
                    } else if local.ready.contains(.hear) {
                        Text("The recording continues with the screen off. It stays here until you choose Send. Keep Amsi Lab open while this device transcribes it.")
                    } else {
                        Text("The recording continues with the screen off. Save it here and send it later. Download Dictation in Settings to transcribe it on this device.")
                    }
                }
                if !library.waiting.isEmpty {
                    Section {
                        ForEach(library.waiting, id: \.self) { file in waiting(file) }
                    } header: {
                        Text("On this device")
                    } footer: {
                        if canSend {
                            Text("After sending, the recording and its local transcript are removed from this device.")
                        } else if mac.paired && mac.online == true {
                            Text("Scan a new code on the Mac before sending a recording.")
                        }
                    }
                }
                if mac.paired { onMac }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .principal) { Wordmark() } }
            .safeAreaInset(edge: .top) { Offline() }
            .navigationDestination(for: Recording.self) { RecordingPage(row: $0, host: listedHost) }
            .refreshable { await load() }
            // The Mac goes on reading a recording for minutes: the list follows it.
            .task(id: mac.host) {
                while !Task.isCancelled && mac.paired {
                    await load()
                    try? await Task.sleep(for: .seconds(rows.contains(where: \.busy) ? 3 : 15))
                }
            }
        }
        .id(mac.host)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in reader.cancel() }
    }

    private func waiting(_ file: URL) -> some View {
        let reading = reader.busy?.file == file
        let sending = library.sending == file
        return HStack {
            WaitingName(file: file, sending: sending)
            Spacer()
            if sending {
                ProgressView(value: library.progress).frame(width: 80)
            } else {
                ShareLink(item: file).labelStyle(.iconOnly).buttonStyle(.borderless)
                if canSend {
                    Button("Send") {
                        if let host = mac.host { Task { await send(file, to: host) } }
                    }.buttonStyle(.borderless).disabled(library.sending != nil || reading)
                }
            }
        }
        .swipeActions {
            if !reading && !sending {
                Button("Delete", role: .destructive) {
                    guard reader.busy?.file != file, library.sending != file else { return }
                    library.remove(file)
                }
            }
        }
    }

    private var onMac: some View {
        Section("On the Mac") {
            if listedHost != mac.host { ProgressView() }
            else if rows.isEmpty { Text("No recordings yet.").foregroundStyle(.secondary) }
            else {
                ForEach(rows) { row in
                    NavigationLink(value: row) {
                        HStack {
                            Image(systemName: row.meeting ? "person.2.wave.2" : "waveform").foregroundStyle(.secondary).frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: row.title).lineLimit(1)
                                Text(verbatim: row.at.formatted(date: .abbreviated, time: .shortened) + " · " + row.length).font(.caption).foregroundStyle(.secondary)
                            }
                            if row.busy { Spacer(); ProgressView().controlSize(.small) }
                        }
                    }
                }
            }
        }
    }

    private func load() async {
        guard let host = mac.host, let answer = try? await mac.json("GET", "/mac/recordings"), host == mac.host else { return }
        listedHost = host
        rows = (answer["recordings"] as? [[String: Any]] ?? []).compactMap(Recording.init)
    }

    private func toggle() async {
        guard !library.starting else { return }
        library.problem = ""
        if tape.recording {
            let destination = willSend ? library.destination : nil
            library.destination = nil
            guard let file = tape.stop() else { return }
            library.waiting = Tape.waiting()
            if let destination {
                await send(file, to: destination)
            } else if local.ready.contains(.hear) {
                reader.start(file, with: local)
            }
        } else {
            player.stop()
            library.starting = true
            library.destination = willSend ? mac.host : nil
            defer { library.starting = false }
            if !(await tape.start(meeting: library.meeting)) {
                library.problem = String(localized: "Allow the microphone for Amsi Lab in Settings.")
            }
        }
    }

    /// In parts of 8 MB, each signed. The file stays on the phone until the Mac has all of it.
    private func send(_ file: URL, to host: String) async {
        guard library.sending == nil, reader.busy?.file != file, canSend, host == mac.host else { return }
        library.sending = file
        library.progress = 0
        library.problem = ""
        defer { library.sending = nil }
        do {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let info = try file.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
            guard let size = info.fileSize, (1...(128 * (8 << 20))).contains(size) else {
                library.problem = String(localized: "The recording must contain audio and fit within 1 GB.")
                return
            }
            let upload = try library.uploadID(file)
            var part = 0
            while let data = try handle.read(upToCount: 8 << 20), !data.isEmpty {
                guard host == mac.host, canSend, UIApplication.shared.applicationState != .background else { return }
                let request = try mac.request("POST", "/mac/recordings/upload/\(upload)/\(part)", body: data, type: "application/octet-stream", signed: true)
                let (reply, _) = try await mac.data(request)
                guard let response = try JSONSerialization.jsonObject(with: reply) as? [String: Any], response["ok"] as? Bool == true else { throw URLError(.badServerResponse) }
                part += 1
                library.progress = min(1, Double(part * (8 << 20)) / Double(size))
                if response["id"] as? String != nil { break }
            }
            guard host == mac.host, canSend, UIApplication.shared.applicationState != .background else { return }
            var body: [String: Any] = ["parts": part, "kind": file.deletingLastPathComponent().lastPathComponent, "title": file.deletingPathExtension().lastPathComponent]
            body["recordedAt"] = info.creationDate?.timeIntervalSince1970
            let receipt = try await mac.json("POST", "/mac/recordings/upload/\(upload)/done", body, signed: true)
            guard receipt["ok"] as? Bool == true, let id = receipt["id"] as? String, !id.isEmpty else { throw URLError(.badServerResponse) }
            library.remove(file)
            await load()
        } catch {
            library.problem = error.localizedDescription
        }
    }
}

/// One recording: what the Mac made of it. The owner reads, accepts what belongs on the action list, and sends
/// the mails from their own mail.
private struct RecordingPage: View {
    let row: Recording
    let host: String?
    @Environment(Mac.self) private var mac
    @Environment(\.dismiss) private var dismiss
    @State private var all: [String: Any] = [:]
    @State private var problem = ""
    @State private var report: URL?
    @State private var textReport = ""
    @State private var showingReport = false
    @State private var renaming = false
    @State private var name = ""
    @State private var deleting = false

    private var busy: Bool { all["busy"] as? Bool ?? row.busy }
    private var changes: [[String: Any]] { all["changes"] as? [[String: Any]] ?? [] }
    private var mails: [[String: String]] { all["mails"] as? [[String: String]] ?? [] }

    var body: some View {
        List {
            Section {
                LabeledContent("When", value: row.at.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("Length", value: row.length)
                if busy { Label("The Mac is still reading this recording.", systemImage: "hourglass").foregroundStyle(.secondary) }
                if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red) }
            }
            if let summary = all["summary"] as? String, !summary.isEmpty {
                Section("Summary") { Text(Self.marked(summary)).textSelection(.enabled) }
            }
            if !changes.isEmpty {
                Section {
                    ForEach(changes.indices, id: \.self) { change(changes[$0]) }
                } header: {
                    Text("Action list")
                } footer: {
                    if let list = all["list"] as? String, !list.isEmpty { Text("In the list “\(list)” on the Mac.") }
                }
            }
            if !mails.isEmpty {
                Section {
                    ForEach(mails.indices, id: \.self) { mail(mails[$0]) }
                } header: {
                    Text("Draft mails")
                } footer: {
                    Text("Amsi Lab sends nothing. Open a draft in your own mail, read it, and send it yourself.")
                }
            }
            if let next = all["next"] as? [String: String], let start = next["start"].flatMap({ try? Date($0, strategy: .iso8601) }) {
                Section("Next meeting") { Text(verbatim: start.formatted(date: .complete, time: .shortened)) }
            }
            if let id = all["report"] as? String, !id.isEmpty {
                Section { Button("Open the report") { Task { await open(id) } } }
            } else if row.meeting, let transcript = all["transcript"] as? String, !transcript.isEmpty {
                Section {
                    Button("Open the report") {
                        textReport = reportText(transcript)
                        showingReport = true
                    }
                }
            }
            if let transcript = all["transcript"] as? String, !transcript.isEmpty {
                Section("Transcript") { Text(verbatim: transcript).font(.callout).textSelection(.enabled) }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle(all["title"] as? String ?? row.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Menu {
                Button("Rename") { name = all["title"] as? String ?? row.title; renaming = true }
                Button("Delete on the Mac", role: .destructive) { deleting = true }
            } label: { Image(systemName: "ellipsis.circle") }
                .disabled(!mac.hands)
        }
        .alert("Rename", isPresented: $renaming) {
            TextField("Name", text: $name)
            Button("Save") { Task { await act("POST", "/rename", ["title": name]) } }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete this recording on the Mac?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { Task { if await act("DELETE", "", nil) { dismiss() } } }
        }
        .quickLookPreview($report)
        .sheet(isPresented: $showingReport) {
            NavigationStack {
                ScrollView {
                    Text(verbatim: textReport).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding()
                }
                .navigationTitle("Meeting report")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { ShareLink(item: textReport) }
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { showingReport = false } }
                }
            }
        }
        .task {
            while !Task.isCancelled {
                await load()
                if !busy { break }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    /// With no document on the Mac, assemble a readable report here. Only accepted changes belong to the meeting.
    private func reportText(_ transcript: String) -> String {
        var sections = [all["title"] as? String ?? row.title, row.at.formatted(date: .complete, time: .shortened)]
        if let summary = all["summary"] as? String, !summary.isEmpty {
            sections.append(String(localized: "Summary") + "\n" + String(Self.marked(summary).characters))
        }
        let accepted = changes.compactMap { change -> String? in
            guard change["decision"] as? String == "accepted" else { return nil }
            let values = ["text", "owner", "due", "status", "remark"].compactMap { change[$0] as? String }.filter { !$0.isEmpty }
            return values.isEmpty ? nil : "• " + values.joined(separator: " · ")
        }
        if !accepted.isEmpty { sections.append(String(localized: "Action list") + "\n" + accepted.joined(separator: "\n")) }
        sections.append(String(localized: "Transcript") + "\n" + transcript)
        return sections.joined(separator: "\n\n").replacingOccurrences(of: #"[\w.%+\-]+@[\w.\-]+\.[\p{L}]{2,}"#, with: "…", options: .regularExpression)
    }

    /// One change for the action list, with the words it was heard in. A decided one shows what was decided.
    @ViewBuilder private func change(_ change: [String: Any]) -> some View {
        let text = change["text"] as? String ?? "", decision = change["decision"] as? String ?? ""
        let details = [change["owner"] as? String ?? "", change["due"] as? String ?? "", change["status"] as? String ?? "", change["remark"] as? String ?? ""].filter { !$0.isEmpty }
        VStack(alignment: .leading, spacing: 6) {
            Text(change["change"] as? String == "add" ? (change["kind"] as? String == "decision" ? "New decision" : "New action") : "Change").font(.caption).foregroundStyle(.secondary)
            Text(verbatim: text)
            if !details.isEmpty { Text(verbatim: details.joined(separator: " · ")).font(.footnote).foregroundStyle(.secondary) }
            if let quote = change["quote"] as? String, !quote.isEmpty { Text(verbatim: "“\(quote)”").font(.footnote).italic().foregroundStyle(.secondary) }
            if decision == "pending" {
                HStack {
                    Button("Reject", role: .destructive) { Task { await act("POST", "/changes/\((change["id"] as? String ?? "").plain)", ["ok": false]) } }
                    Button("Accept") { Task { await act("POST", "/changes/\((change["id"] as? String ?? "").plain)", ["ok": true]) } }.buttonStyle(.borderedProminent)
                }
                .buttonStyle(.bordered)
                .disabled(!mac.hands)
            } else {
                Label(decision == "accepted" ? "On the list" : "Rejected", systemImage: decision == "accepted" ? "checkmark.circle" : "xmark.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    /// A draft mail. It opens in the phone's own mail, where the owner reads and sends it.
    @ViewBuilder private func mail(_ mail: [String: String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: mail["to"] ?? "").font(.caption).foregroundStyle(.secondary)
            Text(verbatim: mail["subject"] ?? "").bold()
            Text(verbatim: mail["body"] ?? "").font(.callout).textSelection(.enabled)
            if let link = Self.mailto(mail) { Link("Open in Mail", destination: link).font(.callout) }
        }
        .padding(.vertical, 2)
    }

    /// A `mailto:` link with the draft in it. Without an address the owner fills it in.
    static func mailto(_ mail: [String: String]) -> URL? {
        var link = URLComponents()
        link.scheme = "mailto"
        link.path = mail["address"] ?? ""
        link.queryItems = [URLQueryItem(name: "subject", value: mail["subject"]), URLQueryItem(name: "body", value: mail["body"])]
        return link.url
    }

    /// The summary's own marks (bold, lists) as the Mac shows them; a text that is not Markdown stays as it is.
    static func marked(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }

    private func load() async {
        guard host == mac.host else { return }
        do {
            let result = try await mac.json("GET", row.path)
            guard host == mac.host else { return }
            all = result
            problem = ""
        } catch { problem = error.localizedDescription }
    }

    @discardableResult
    private func act(_ method: String, _ rest: String, _ body: [String: Any]?) async -> Bool {
        guard host == mac.host, mac.hands else { return false }
        do {
            try await mac.json(method, row.path + rest, body, signed: true)
            problem = ""
            if method != "DELETE" { await load() }
            return true
        } catch {
            problem = error.localizedDescription
            return false
        }
    }

    /// Brings the report to the phone under its own name and shows it.
    private func open(_ id: String) async {
        guard host == mac.host else { return }
        do {
            report = try await mac.download("/mac/documents/\(id.plain)/file", named: "report.docx")
        } catch { problem = error.localizedDescription }
    }
}
