import AppKit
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

    @ObservationIgnored private weak var model: NativModel?
    @ObservationIgnored private var work: Task<Void, Never>?
    /// What the user sent while the agents were working, with the document it was sent to.
    @ObservationIgnored private var waiting: [(document: UUID, text: String)] = []

    init(library: DocumentTemplateLibrary = DocumentTemplateLibrary()) {
        self.library = library
    }

    func attach(_ model: NativModel) { self.model = model }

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
        if selectedID == id { selectedID = nil }
        do { try library.deleteDocument(id: id) } catch { errorMessage = error.localizedDescription }
    }

    // MARK: The agents

    /// A message from the user: the Writer puts it in the document, then the Designer looks at what changed.
    func send(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, var draft = document else { return }
        draft.messages.append(.init(id: UUID(), role: .user, text: text, date: Date()))
        save(draft)
        waiting.append((draft.id, text))
        startWork()
    }

    /// The Editor checks the whole document against the template.
    func review() {
        guard let id = selectedID, work == nil else { return }
        work = Task { [weak self] in
            // In the user's language, so the report comes in that language too.
            await self?.perform(.editor, on: id, input: String(localized: "Check the whole document now and report."))
            self?.finishWork()
        }
    }

    func stop() {
        work?.cancel()
        waiting = []
    }

    private func draft(_ id: UUID) -> DocumentDraft? { library.documents.first { $0.id == id } }

    private func startWork() {
        guard work == nil else { return }
        work = Task { [weak self] in
            // The agents keep working on a document while another one is on screen.
            while let self, !Task.isCancelled, let id = self.waiting.first?.document {
                let messages = self.waiting.filter { $0.document == id }.map(\.text)
                self.waiting.removeAll { $0.document == id }
                let earlier = (self.draft(id)?.messages ?? []).filter { $0.role != .activity }.dropLast(messages.count).suffix(8)
                    .map { "\($0.role == .user ? "User" : "Team"): \($0.text.prefix(1_200))" }
                let input = (earlier.isEmpty ? "" : "EARLIER IN THIS CHAT\n" + earlier.joined(separator: "\n") + "\n\n")
                    + "NEW FROM THE USER\n" + messages.joined(separator: "\n\n")
                let changed = await self.perform(.writer, on: id, input: input)
                guard !changed.isEmpty, !Task.isCancelled else { continue }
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
        if !waiting.isEmpty { startWork() }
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
        guard let model else { throw DocumentProblem(String(localized: "The model server is not available yet.")) }
        if !model.isRunning { model.startServer() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while model.activeServerBaseURL == nil && .now < deadline { try await Task.sleep(for: .milliseconds(300)) }
        guard let url = model.activeServerBaseURL else {
            throw DocumentProblem(String(localized: "The model server did not start."))
        }
        let settings = model.clientSettings
        guard let id = settings.languageModelID, !id.isEmpty else {
            throw DocumentProblem(String(localized: "Choose a chat model first."))
        }
        let generation = await ChatGeneration.load(settings: settings)
        let client = NativChatClient(
            baseURL: url, apiKey: settings.serverAPIKey,
            idleTimeout: settings.chatResponseTimeout.idleTimeout,
            resourceTimeout: settings.chatResponseTimeout.resourceTimeout)
        return { messages, tools in
            var request = generation.request(settings: settings, modelID: id, messages: messages, tools: tools, stream: true)
            // The engine ends the thinking at this many tokens: the user waits with nothing to see meanwhile.
            if request.enableThinking == true, !settings.speculativeDecodingActive {
                request.thinkingBudget = min(request.thinkingBudget ?? .max, DocumentAgent.thinkingBudget)
            }
            // A cancelled stream frees the model at once, also in the middle of a long answer.
            let completion = try await client.streamChat(request, onEvent: { [weak self] delta in
                // Every fifty tokens is enough to see that the model is writing.
                guard let count = delta.generatedTokens, count % 50 == 0 else { return }
                await MainActor.run { self?.tokens = count }
            })
            await MainActor.run { [weak self] in self?.tokens = 0 }
            return .init(content: completion.content, reasoning: completion.reasoningContent, toolCalls: completion.toolCalls)
        }
    }

    // MARK: The Word file

    /// The document as a Word file in the layout of its template. Also returns how many pictures could not be drawn.
    func wordFile(for draft: DocumentDraft) async throws -> (data: Data, missingPictures: Int) {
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
        return (try WordDocumentWriter.document(from: template, draft: draft, pictures: pictures), missing)
    }

    func saveAsWord() {
        guard let draft = document else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = Self.fileName(for: draft)
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await write(draft, to: url, open: false) }
    }

    func openInWord() {
        guard let draft = document else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AmsiDocuments/\(draft.id.uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Task { await write(draft, to: folder.appendingPathComponent(Self.fileName(for: draft)), open: true) }
    }

    private func write(_ draft: DocumentDraft, to url: URL, open: Bool) async {
        do {
            let file = try await wordFile(for: draft)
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
        questions = other.questions
        updatedAt = max(updatedAt, other.updatedAt)
    }
}
