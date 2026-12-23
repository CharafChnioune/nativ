import AppKit
import Combine
import Foundation
import NativServerKit
import Observation

/// The state of the Documents section: which document is open and which agent is working on it.
@MainActor
@Observable
final class DocumentStudioStore {
    static let shared = DocumentStudioStore()

    let library: DocumentTemplateLibrary
    var selectedID: UUID?
    /// The agent that is working now, and the document it works on.
    private(set) var busy: DocumentAgentRole?
    private(set) var busyDocument: UUID?
    /// How far the reply that is being written is, in tokens: the sign that the model is at work.
    private(set) var tokens = 0
    var errorMessage: String?
    /// The document the app listens for now, and whether that is a meeting (both sides, recorded) or the
    /// microphone alone.
    private(set) var listening: (document: UUID, meeting: Bool)?
    private(set) var listeningPaused = false
    /// Between the press on a listening button and the first sound.
    private(set) var listeningStarting = false
    /// The document that the running meeting recording started as its report.
    @ObservationIgnored private var report: UUID?

    @ObservationIgnored private weak var model: NativModel?
    @ObservationIgnored private weak var extensions: NativExtensionManager?
    @ObservationIgnored private var work: Task<Void, Never>?
    /// What the user sent or said while the agents were working, with the document it belongs to.
    @ObservationIgnored private var waiting: [(document: UUID, text: String, date: Date)] = []
    /// Checks by the Editor that wait until the Writer is done.
    @ObservationIgnored private var reviews: [(document: UUID, input: String)] = []
    @ObservationIgnored private let ears = DocumentListening()
    /// Starts the Writer when a little speech has gathered and no more came.
    @ObservationIgnored private var soon: Task<Void, Never>?
    @ObservationIgnored private var recordingWatch: [AnyCancellable] = []
    @ObservationIgnored private var transcriptWatch: AnyCancellable?
    /// The recording of the meeting that was listened to, while the app still processes it.
    @ObservationIgnored private var meetingRecord: String?

    init(library: DocumentTemplateLibrary = DocumentTemplateLibrary()) {
        self.library = library
    }

    func attach(_ model: NativModel, extensions: NativExtensionManager) {
        self.model = model
        self.extensions = extensions
    }

    var document: DocumentDraft? { library.documents.first { $0.id == selectedID } }

    // MARK: Templates and documents

    func addTemplates(from urls: [URL]) {
        for url in urls {
            do { try library.addTemplate(from: url) } catch { errorMessage = "\(url.lastPathComponent): \(error.localizedDescription)" }
        }
    }

    func deleteTemplate(_ id: UUID) {
        do { try library.deleteTemplate(id: id) } catch { errorMessage = error.localizedDescription }
    }

    func createDocument(templateID: UUID, title: String) {
        do { selectedID = try library.createDocument(templateID: templateID, title: title).id } catch { errorMessage = error.localizedDescription }
    }

    func deleteDocument(_ id: UUID) {
        if busyDocument == id { stop() }
        // A report grows with a recording that the Audio page started: that recording goes on without it.
        if listening?.document == id { stopListening(recording: id != report) }
        if selectedID == id { selectedID = nil }
        do { try library.deleteDocument(id: id) } catch { errorMessage = error.localizedDescription }
    }

    // MARK: The agents

    /// A message from the user: the Writer puts it in the document, then the Designer looks at what changed.
    func send(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, var draft = document else { return }
        let now = Date()
        draft.messages.append(.init(id: UUID(), role: .user, text: text, date: now))
        save(draft)
        waiting.append((draft.id, text, now))
        startWork()
    }

    /// The Editor checks the whole document against the template.
    func finish() {
        guard let id = selectedID else { return }
        // In the user's language, so the report comes in that language too.
        check(id, input: String(localized: "Check the whole document now and report."))
    }

    /// Runs the Editor, now or as soon as the Writer is done.
    private func check(_ id: UUID, input: String) {
        guard work == nil else {
            // A second press on Finish adds nothing; a meeting's transcript keeps its own place in the row.
            if !reviews.contains(where: { $0.document == id && $0.input == input }) { reviews.append((id, input)) }
            return
        }
        work = Task { [weak self] in
            await self?.perform(.editor, on: id, input: input)
            self?.finishWork()
        }
    }

    func stop() {
        work?.cancel()
        soon?.cancel()
        soon = nil
        waiting = []
        reviews = []
    }

    private func draft(_ id: UUID) -> DocumentDraft? { library.documents.first { $0.id == id } }

    private func startWork() {
        guard work == nil else { return }
        soon?.cancel()
        soon = nil
        work = Task { [weak self] in
            var written: [UUID: [String]] = [:]
            var rounds: [UUID: Int] = [:]
            // The agents keep working on a document while another one is on screen.
            while let self, !Task.isCancelled, let first = self.waiting.first {
                let id = first.document
                let messages = self.waiting.filter { $0.document == id }.map(\.text)
                self.waiting.removeAll { $0.document == id }
                // What was typed before: what was heard before is in the document by now.
                let earlier = (self.draft(id)?.messages ?? [])
                    .filter { $0.role != .activity && $0.heard != true && $0.date < first.date }.suffix(8)
                    .map { "\($0.role == .user ? "User" : "Team"): \($0.text.prefix(1_200))" }
                let input = (earlier.isEmpty ? "" : "EARLIER IN THIS CHAT\n" + earlier.joined(separator: "\n") + "\n\n")
                    + "NEW FROM THE USER\n" + messages.joined(separator: "\n\n")
                for section in await self.perform(.writer, on: id, input: input) where written[id]?.contains(section) != true {
                    written[id, default: []].append(section)
                }
                rounds[id, default: 0] += 1
                // During a meeting the Designer waits until the Writer has caught up with what was said, for at
                // most three rounds: people who keep talking get their visuals too.
                guard let changed = written[id], !Task.isCancelled,
                    rounds[id, default: 0] >= 3 || !self.waiting.contains(where: { $0.document == id })
                else { continue }
                written[id] = nil
                rounds[id] = nil
                // Forms takes no pictures, so a questionnaire has no work for the Designer.
                if self.draft(id)?.format == .questionnaire { continue }
                await self.perform(
                    .designer, on: id,
                    input: "These sections were just written: \(changed.joined(separator: ", ")). Read each of them and add a visual where its content supports one.")
            }
            self?.finishWork()
        }
    }

    private func finishWork() {
        work = nil
        busy = nil
        busyDocument = nil
        if !waiting.isEmpty {
            startWork()
        } else if !reviews.isEmpty {
            let next = reviews.removeFirst()
            check(next.document, input: next.input)
        }
    }

    /// Runs one agent on a document. Returns the sections it changed.
    @discardableResult
    private func perform(_ role: DocumentAgentRole, on id: UUID, input: String) async -> [String] {
        guard let draft = draft(id) else { return [] }
        busy = role
        busyDocument = id
        defer {
            busy = nil
            tokens = 0
        }
        do {
            let model = try await modelCall()
            let outcome = try await DocumentAgent.run(
                role: role, draft: draft, input: input, model: model,
                check: { block, colors in
                    do {
                        _ = try await DocumentVisualRenderer.shared.picture(for: block, colors: colors)
                        return nil
                    } catch {
                        return error.localizedDescription
                    }
                },
                onChange: { [weak self] changed in await self?.keep(changed) })
            // The chat may have grown while the agent worked: only its changes to the document are taken over.
            guard var latest = self.draft(id) else { return [] }
            latest.take(contentOf: outcome.draft)
            let text: String
            if role == .designer {
                // Said by the app and not by the model: one line in the user's language.
                let titles = latest.sections.filter { outcome.changed.contains($0.id) }.map(\.title)
                text = titles.isEmpty ? "" : String(localized: "Visuals added to: \(titles.joined(separator: ", "))")
            } else {
                text = outcome.reply.isEmpty ? String(localized: "The model gave no answer.") : outcome.reply
            }
            if !text.isEmpty {
                latest.messages.append(.init(id: UUID(), role: role == .designer ? .activity : .assistant, text: text, date: Date()))
            }
            save(latest)
            return outcome.changed
        } catch is CancellationError {
            return []
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
            return []
        }
    }

    private func keep(_ changed: DocumentDraft) {
        guard var latest = library.documents.first(where: { $0.id == changed.id }) else { return }
        latest.take(contentOf: changed)
        save(latest)
    }

    private func save(_ draft: DocumentDraft) {
        do { try library.save(draft) } catch { errorMessage = error.localizedDescription }
    }

    /// A call to the chat model that is selected in the app, on this Mac's own server.
    private func modelCall() async throws -> DocumentAgent.Model {
        let (model, url) = try await server()
        let settings = model.clientSettings
        guard let id = settings.languageModelID, !id.isEmpty else {
            throw DocumentProblem(String(localized: "Choose a chat model first."))
        }
        let generation = await ChatGeneration.load(settings: settings)
        let client = NativChatClient(
            baseURL: url, apiKey: settings.serverAPIKey,
            idleTimeout: settings.chatResponseTimeout.idleTimeout,
            resourceTimeout: settings.chatResponseTimeout.resourceTimeout)
        return { [weak self] messages, tools in
            var request = generation.request(settings: settings, modelID: id, messages: messages, tools: tools, stream: true)
            request.maxTokens = min(request.maxTokens, DocumentAgent.outputLimit)
            request.automaticMaxOutput = false
            // The engine ends the thinking at this many tokens: the user waits with nothing to see meanwhile.
            if request.enableThinking == true, !settings.speculativeDecodingActive {
                request.thinkingBudget = min(request.thinkingBudget ?? .max, DocumentAgent.thinkingBudget)
            }
            // A cancelled stream frees the model at once, also in the middle of a long answer.
            let asked = request
            let progress: @Sendable (MLXChatStreamDelta) async -> Void = { [weak self] delta in
                // Every fifty tokens is enough to see that the model is writing.
                guard let count = delta.generatedTokens, count % 50 == 0 else { return }
                await MainActor.run { self?.tokens = count }
            }
            // In turn with a meeting that is listened to: see `OneAtATime`.
            let completion = try await OneAtATime.model.run { try await client.streamChat(asked, onEvent: progress) }
            await MainActor.run { [weak self] in self?.tokens = 0 }
            return .init(content: completion.content, reasoning: completion.reasoningContent, toolCalls: completion.toolCalls)
        }
    }

    /// The app's own model server, started when it was not running.
    private func server() async throws -> (NativModel, URL) {
        guard let model else { throw DocumentProblem(String(localized: "The model server is not available yet.")) }
        if !model.isRunning { model.startServer() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while model.activeServerBaseURL == nil && .now < deadline { try await Task.sleep(for: .milliseconds(300)) }
        guard let url = model.activeServerBaseURL else {
            throw DocumentProblem(String(localized: "The model server did not start."))
        }
        return (model, url)
    }

    // MARK: Speaking and listening

    /// The user speaks to the open document. The microphone alone, and nothing is recorded.
    func startSpeaking() { listen(meeting: false) }

    /// The app records the meeting on this Mac, both sides, and the open document grows from what is said.
    func startListening() { listen(meeting: true) }

    private func listen(meeting: Bool) {
        guard let id = selectedID, listening == nil, !listeningStarting else { return }
        listeningStarting = true
        Task { [weak self] in
            guard let self else { return }
            defer { listeningStarting = false }
            do {
                guard meeting else {
                    let (onTurn, onFailure) = listeners(document: id, meeting: false)
                    try await ears.startMicrophone(transcribe: try await transcriber(), onTurn: onTurn, onFailure: onFailure)
                    listening = (id, false)
                    return
                }
                guard let recordings = extensions?.meetingRecordingLibrary else {
                    throw DocumentProblem(String(localized: "Turn on the Voice Dictation extension to record a meeting."))
                }
                guard recordings.phase == .idle else {
                    throw DocumentProblem(String(localized: "Another recording is running. Stop it first."))
                }
                // One listener per recording: the recording's own (`MeetingLive`) hands its turns to this document too.
                (recordings.live.onTurn, recordings.live.onFailure) = listeners(document: id, meeting: true)
                let started = Date()
                await recordings.start(
                    .meeting, automaticallySummarize: AudioCapturePreferences.automaticallySummarize, includeSystemAudio: true)
                guard recordings.phase == .recording else {
                    (recordings.live.onTurn, recordings.live.onFailure) = (nil, nil)
                    throw DocumentProblem(
                        recordings.lastErrorMessage ?? String(localized: "The meeting recording did not start."))
                }
                listening = (id, true)
                watch(recordings, document: id, since: started)
            } catch {
                errorMessage = error.localizedDescription
            }
            // The document was deleted while listening started.
            if let current = listening, draft(current.document) == nil { stopListening() }
        }
    }

    /// What a document does with a turn that was heard, and with listening that fails.
    private func listeners(document id: UUID, meeting: Bool) -> (DocumentListening.OnTurn, DocumentListening.OnFailure) {
        ({ [weak self] speaker, text in self?.hear(text, from: speaker, document: id, meeting: meeting) },
         { [weak self] error in
             guard let self else { return }
             guard meeting else {
                 errorMessage = error.localizedDescription
                 stopListening()
                 return
             }
             // The recording is worth more than the live text: it goes on, and its transcript reaches the document.
             errorMessage = error.localizedDescription + " "
                 + String(localized: "The recording goes on. The document is brought up to date from its transcript when the meeting ends.")
             updateNow()
         })
    }

    /// A report that grows with a meeting recording that is already running: a new document from the template of
    /// the meeting's action list. The document that is open stays open.
    func startReport(templateID: UUID, title: String, recordings: AudioCaptureLibrary) -> UUID? {
        guard listening == nil, let id = try? library.createDocument(templateID: templateID, title: title).id else { return nil }
        (recordings.live.onTurn, recordings.live.onFailure) = listeners(document: id, meeting: true)
        listening = (id, true)
        report = id
        watch(recordings, document: id, since: recordings.live.started)
        return id
    }

    /// Follows the recording, which can also be paused and stopped from the menu bar and the Audio page.
    private func watch(_ recordings: AudioCaptureLibrary, document id: UUID, since started: Date) {
        meetingRecord = nil
        recordingWatch = [
            recordings.$isRecordingPaused.sink { [weak self] paused in
                Task { @MainActor in self?.listeningPaused = paused }
            },
            recordings.$phase.sink { [weak self] phase in
                guard phase != .recording else { return }
                Task { @MainActor in self?.stopListening() }
            },
        ]
        // The recording is processed as always. When its transcript is there, the Editor checks the document.
        // The library publishes on the main actor. Read at once, so that the end of `stop` sees the recording.
        transcriptWatch = recordings.$processingRecordIDs.sink { [weak self] processing in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let made = self.meetingRecord {
                    guard !processing.contains(made) else { return }
                    Task { @MainActor in self.checkAgainstTranscript(of: made, document: id) }
                } else {
                    // An older recording that is processed again is not this meeting.
                    self.meetingRecord = processing.first {
                        (AudioAnalyticsStore.shared.record(withID: $0)?.recordedAt ?? .distantPast) >= started
                    }
                }
            }
        }
    }

    func toggleListeningPause() {
        extensions?.meetingRecordingLibrary?.toggleRecordingPause()
    }

    /// Starts the Writer on what was heard so far, without waiting for more.
    func updateNow() {
        if !waiting.isEmpty { startWork() }
    }

    /// Ends listening and lets the Writer finish what was said. A meeting recording is stopped with it.
    func stopListening(recording stops: Bool = true) {
        guard let current = listening else { return }
        listening = nil
        listeningPaused = false
        recordingWatch = []
        Task {
            // The recording first: it does not run on while the last turns are written out.
            if current.meeting, stops {
                await extensions?.meetingRecordingLibrary?.stop()
                // No recording was kept: a later recording is not this meeting.
                if meetingRecord == nil { transcriptWatch = nil }
            }
            await ears.stop()
            updateNow()
        }
    }

    /// A turn that was heard: it joins the chat, and the Writer starts when a paragraph of speech has gathered.
    private func hear(_ text: String, from speaker: DocumentListening.Speaker, document id: UUID, meeting: Bool) {
        guard var draft = draft(id) else { return }
        let role: DocumentDraft.Message.Role = speaker == .me ? .user : .others
        let now = Date()
        // What one speaker says in a row is one bubble.
        if let last = draft.messages.indices.last, draft.messages[last].role == role, draft.messages[last].heard == true,
            now.timeIntervalSince(draft.messages[last].date) < 90 {
            draft.messages[last].text += " " + text
        } else {
            draft.messages.append(.init(id: UUID(), role: role, text: text, date: now, heard: true))
        }
        save(draft)
        waiting.append((id, (meeting ? (speaker == .me ? "Me: " : "Others in the meeting: ") : "") + text, now))
        // The Writer starts on a paragraph of speech, not on half a sentence.
        if waiting.reduce(0, { $0 + $1.text.count }) >= 600 {
            startWork()
        } else if soon == nil, work == nil {
            soon = Task { [weak self] in
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { return }
                self?.soon = nil
                self?.startWork()
            }
        }
    }

    /// The transcript the app made of the whole recording is more accurate than the lines heard while it ran.
    private func checkAgainstTranscript(of record: String, document id: UUID) {
        guard meetingRecord == record else { return }
        meetingRecord = nil
        transcriptWatch = nil
        guard let transcript = AudioAnalyticsStore.shared.record(withID: record)?.displayTranscript, !transcript.isEmpty
        else { return }
        // shortcut: the first 48,000 characters are checked, about an hour of talk; a longer meeting needs the
        // transcript in parts.
        check(
            id,
            input: String(localized: "The meeting has ended. Below is its full transcript, made with more care than the lines you got while it ran. Correct the document where it differs from the transcript, add what is missing, and report.")
                + "\n\nTRANSCRIPT\n" + transcript.prefix(48_000))
    }

    /// Writes one turn out, with the speech model that dictation and recordings use.
    private func transcriber() async throws -> DocumentListening.Transcribe {
        let (model, url) = try await server()
        let settings = model.settings.normalized()
        let modelID = try await LocalModelDiscovery.speechToTextModelID(
            searchPaths: LocalModelSearchPaths(primary: settings.modelSearchPath, additional: settings.additionalModelSearchPaths),
            selectedModelID: settings.speechToTextModelID)
        try await MeetingDiarizer.downloadTranscriptionModelIfNeeded(modelID, cachePath: settings.modelSearchPath)
        let client = NativAudioClient(baseURL: url, apiKey: model.generationConnection()?.apiKey, timeout: 120)
        return { audio in try await client.transcribe(audioData: audio, fileName: "turn.wav", model: modelID).text }
    }

    // MARK: The Word, PowerPoint or Excel file

    /// The document as a file in the layout of its template. Also returns how many pictures could not be drawn.
    func file(for draft: DocumentDraft) async throws -> (data: Data, missingPictures: Int) {
        if draft.format == .questionnaire { return (try FormsDocument.data(draft), 0) }
        var pictures: [String: WordDocumentWriter.Picture] = [:]
        var missing = 0
        for visual in draft.visuals {
            do {
                pictures[visual.key] = try await DocumentVisualRenderer.shared.picture(for: visual.block, colors: draft.colors)
            } catch {
                missing += 1
            }
        }
        let template = try library.templateData(for: draft)
        let data =
            switch draft.format {
            case .word: try WordDocumentWriter.document(from: template, draft: draft, pictures: pictures)
            case .powerPoint: try PowerPointWriter.presentation(from: template, draft: draft, pictures: pictures)
            case .excel, .excelMacro: try ExcelWriter.workbook(from: template, draft: draft, pictures: pictures)
            case .questionnaire: try FormsDocument.data(draft)
            }
        return (data, missing)
    }

    func saveAs() {
        guard let draft = document else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = Self.fileName(for: draft)
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await write(draft, to: url, open: false) }
    }

    /// Opens the document that is open, or the one that is named, as a file in its Office app.
    func openFile(_ id: UUID? = nil) {
        guard let draft = id.map({ id in library.documents.first { $0.id == id } }) ?? document else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AmsiDocuments/\(draft.id.uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Task { await write(draft, to: folder.appendingPathComponent(Self.fileName(for: draft)), open: true) }
    }

    /// The tables, charts and planning of the document as a workbook, for Power BI.
    func exportNumbers() {
        guard let draft = document else { return }
        let datasets = ExcelExport.datasets(of: draft)
        let name = (Self.fileName(for: draft) as NSString).deletingPathExtension
        guard !datasets.isEmpty, let url = destination(String(localized: "\(name) - numbers") + ".xlsx") else { return }
        do { try ExcelExport.workbook(datasets).write(to: url, options: .atomic) } catch { errorMessage = error.localizedDescription }
        // A planning that could not be read is not in the file: say which line stops it.
        for (_, block) in draft.diagrams(["gantt"]) {
            do { _ = try ProjectPlan.tasks(fromGantt: block.mermaid ?? "") } catch { errorMessage = error.localizedDescription }
        }
    }

    /// The flowcharts and organisation charts of the document as a Visio drawing, one page each.
    func exportVisio() {
        guard let draft = document else { return }
        let diagrams = draft.diagrams(["flowchart", "graph"])
        let name = (Self.fileName(for: draft) as NSString).deletingPathExtension
        guard !diagrams.isEmpty, let url = destination(name + ".vsdx") else { return }
        Task {
            do {
                var pages: [(name: String, drawing: VisioWriter.Drawing)] = []
                for diagram in diagrams {
                    pages.append((diagram.name, try await DocumentVisualRenderer.shared.graph(of: diagram.block, colors: draft.colors)))
                }
                try VisioWriter.data(pages).write(to: url, options: .atomic)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// The planning of the document as a Microsoft Project file.
    func exportProject() {
        guard let draft = document else { return }
        do {
            let plans = try ProjectPlanWriter.plans(of: draft)
            let name = (Self.fileName(for: draft) as NSString).deletingPathExtension
            guard !plans.isEmpty, let url = destination(name + ".xml") else { return }
            try ProjectPlanWriter.data(title: draft.title, plans: plans).write(to: url, options: .atomic)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func destination(_ name: String) -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func write(_ draft: DocumentDraft, to url: URL, open: Bool) async {
        do {
            let file = try await self.file(for: draft)
            try file.data.write(to: url, options: .atomic)
            if file.missingPictures > 0 {
                errorMessage = String(localized: "\(file.missingPictures) pictures could not be drawn and are missing from the file.")
            }
            if open { NSWorkspace.shared.open(url) }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static func fileName(for draft: DocumentDraft) -> String {
        let name = draft.title.components(separatedBy: CharacterSet(charactersIn: "/:\\\n")).joined(separator: "-")
        return "\(name.isEmpty ? "Document" : name).\(draft.format.fileExtension)"
    }
}

extension DocumentDraft {
    /// Takes over what the agents write, and keeps the chat and the title of this copy.
    mutating func take(contentOf other: DocumentDraft) {
        fields = other.fields
        sections = other.sections
        tables = other.tables
        sheets = other.sheets
        questions = other.questions
        updatedAt = max(updatedAt, other.updatedAt)
    }
}
