#if DEBUG
import AppKit
import CoreText
import CryptoKit
import NativServerKit
import PDFKit

/// Runs the actual chat loop in a private, empty chat store. It can only narrow
/// the tools available to an ordinary chat. Consent is handled by ChatViewModel.
@MainActor
enum StudioChatToolQualification {
    private static let name = "studio_qualification_pdf"

    struct Restriction {
        let modelID: String
        let release: StudioToolRelease
        let fields: [String: String]

        @MainActor
        func prepare(_ settings: inout NativSettings) throws {
            guard settings.isToolEnabled(release.name), StudioToolCatalog.shared.version(release.name) == release.id,
                  let host = settings.serverBaseURL.host, ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) else {
                throw StudioToolFailure.disabled
            }
            // Only the request copy changes. Never send personalization or
            // instructions from the user's chats as part of this fixture.
            settings.setModelID(modelID, for: .language)
            settings.personalization = NativPersonalization()
            settings.systemPrompt = ""
            settings.skills = []
        }

        func matches(_ calls: [MLXChatToolCall]) -> Bool {
            guard calls.count == 1, let fn = calls.first?.function, fn.name == release.name, let arguments = fn.arguments,
                  let values = try? JSONDecoder().decode([String: String].self, from: Data(arguments.utf8)),
                  values == fields else { return false }
            return true
        }

        @MainActor
        func validate(_ calls: [MLXChatToolCall], round: Int, advertised: [MLXChatToolDefinition]?) throws {
            if calls.isEmpty { return }
            guard round == 0, advertised == [release.definition], matches(calls),
                  StudioToolCatalog.shared.version(release.name) == release.id else {
                throw StudioProblem("De modelaanroep wijkt af van de toegestane PDF-controle.")
            }
        }
    }

    static func run(using store: StudioStore, folder: URL) async throws -> String {
        let root = store.url.deletingLastPathComponent().appending(path: "Qualification")
        guard CommandLine.arguments.contains("--amsi-studio-chat-tool"),
              folder.deletingLastPathComponent().resolvingSymlinksInPath().path == root.standardizedFileURL.path,
              folder.lastPathComponent.range(of: #"\A[0-9A-F]{8}\z"#, options: .regularExpression) != nil,
              let model = store.model, let modelID = StudioQualification.languageModel(model), !modelID.isEmpty else {
            throw StudioProblem("De afgeschermde chatproef of het gekozen MLX-model ontbreekt.")
        }
        let work = folder.appending(path: "chat-tool")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        var report = [
            "mac": StudioSync.localName, "start": Date.now.ISO8601Format(), "model": modelID,
            "tool": name, "state": "Geblokkeerd", "route": "ChatViewModel.send"
        ]
        let output = work.appending(path: "evidence.json")
        do {
            let catalog = StudioToolCatalog.shared
            let previous = try testedRelease(in: root)
            report["softwareTrial"] = previous.trial
            report["softwarePDF"] = previous.pdf
            report["version"] = previous.version
            guard let release = catalog.current.first(where: { $0.name == name }),
                  release.id == previous.version, release.manifest.draft.parameters == ["text": .string, "sentence": .string],
                  release.manifest.draft.output == .boolean, release.manifest.draft.source != nil,
                  !catalog.blocked(name), model.clientSettings.isToolEnabled(name),
                  !model.clientSettings.customTools.contains(where: { $0.toolName == name }),
                  store.mcp?.handlesTool(named: name) != true else { throw StudioToolFailure.disabled }
            try release.verifyDigest()
            report["origin"] = release.manifest.host
            report["localNode"] = catalog.host
            report["testedOnInstall"] = String(release.manifest.draft.tests.count)
            report["peerCopies"] = String(catalog.peers.values.filter { $0.contains(release.id) }.count)

            let sentence = "Amsi chat " + String(UUID().uuidString.prefix(8))
            let file = work.appending(path: "Tweede document.pdf")
            let bytes = try makePDF(text: "Controle " + sentence, file: file)
            let text = try extract(bytes)
            guard text == "Controle " + sentence, digest(bytes) != previous.pdf else {
                throw StudioProblem("Het tweede PDF-document is niet uniek of de tekst is gewijzigd.")
            }
            report["pdf"] = file.lastPathComponent
            report["sha256"] = digest(bytes)
            report["bytes"] = String(bytes.count)
            report["sentence"] = sentence

            let models = try await LocalModelLibrary.availableModels(searchPaths: model.clientSettings.localModelSearchPaths)
            guard let selected = models.first(where: { $0.isEligibleForLanguageModelPicker && $0.represents(modelID) }),
                  selected.capabilities.contains(.tools) else {
                throw StudioProblem("Het geselecteerde model is niet beschikbaar voor toolaanroepen in de chat.")
            }
            let sessions = work.appending(path: "Chat")
            let chat = ChatViewModel(
                projectStore: ChatProjectStore(storageURL: work.appending(path: "projects.json")),
                sessionDirectory: sessions,
                searchLibrary: ChatSearchLibrary(storageURL: work.appending(path: "search.sqlite"))
            )
            chat.mcpHost = store.mcp
            let restriction = Restriction(modelID: modelID, release: release, fields: ["text": text, "sentence": sentence])
            chat.pdfQualification = restriction
            let deadline = ContinuousClock.now + .seconds(180)
            while chat.isLoadingSessions || model.isModelLoading {
                guard .now < deadline else { throw StudioProblem("De proefchat of het taalmodel is nog bezig.") }
                try await Task.sleep(for: .milliseconds(200))
            }
            guard chat.messages.isEmpty, let session = chat.currentSessionID, chat.knowledgeLibraryIDs(for: session).isEmpty,
                  chat.currentAccessMode == .standard else { throw StudioProblem("Geen lege standaardchat voor de proef.") }
            report["session"] = session.uuidString
            chat.draft = """
            Controleer met de tool \(name) of de zin voorkomt in de uit de tweede PDF gelezen tekst.
            Roep de tool precies één keer aan met deze letterlijke waarden zonder aanhalingstekens of regeleinden.
            text = \(text)
            sentence = \(sentence)
            Geef daarna alleen de uitkomst van de tool.
            """
            chat.send(using: model, languageModelSupportsTools: true, languageModelSupportsVision: false)
            defer { if chat.hasPendingRequests { chat.cancel() } }
            while chat.hasPendingRequests {
                guard .now < deadline else { throw StudioProblem("De chatproef heeft de tijdslimiet bereikt.") }
                guard !chat.messages.contains(where: { $0.toolStatus == .awaitingConsent }) else {
                    throw StudioProblem("De chat vraagt toestemming. De proef kan die niet namens je geven.")
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            guard let saved = ChatSessionStore(chatDirectory: sessions).loadSession(id: session) else {
                throw StudioProblem("Het afzonderlijke chatgesprek is niet bewaard.")
            }
            let calls = saved.messages.flatMap(\.toolCalls)
            let results = saved.messages.filter { $0.role == .tool }
            report["calls"] = String(calls.count)
            report["results"] = String(results.count)
            guard restriction.matches(calls), results.count == 1, let result = results.first,
                  result.toolName == name, result.toolStatus == .succeeded, result.content == "true",
                  let callID = calls.first?.id, result.toolCallID == callID,
                  let answer = saved.messages.last, answer.role == .assistant, !answer.isStreaming, !answer.isInterrupted,
                  !answer.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  catalog.version(name) == release.id, try SafeLocalFileReader().readSynchronously(url: file).data == bytes else {
                throw StudioProblem("De chat heeft de PDF-controle niet aantoonbaar afgerond met dezelfde toolversie.")
            }
            report["toolCall"] = callID
            report["result"] = result.content
            report["state"] = "Geslaagd"
        } catch {
            report["failure"] = error.localizedDescription
            try JSONEncoder().encode(report).write(to: output, options: .atomic)
            throw error
        }
        report["finish"] = Date.now.ISO8601Format()
        try JSONEncoder().encode(report).write(to: output, options: .atomic)
        return "Tweede PDF via gewone chat gecontroleerd · \(report["version"] ?? "") · chat-tool/evidence.json"
    }

    private static func testedRelease(in root: URL) throws -> (trial: String, version: String, pdf: String) {
        let reader = SafeLocalFileReader(maximumBytes: 256 * 1024)
        let trials = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let reports = trials.compactMap { folder -> (URL, [String: String])? in
            guard folder.lastPathComponent.range(of: #"\A[0-9A-F]{8}\z"#, options: .regularExpression) != nil,
                  let bytes = try? reader.readSynchronously(url: folder.appending(path: "software/software.json")).data,
                  let result = try? JSONDecoder().decode([String: String].self, from: bytes),
                  result["pdfTool"] != nil, result["finish"] != nil else { return nil }
            // macOS may alternate the localized computer name and DNS label.
            if let node = result["nodeID"] {
                guard node == StudioSync.nodeID else { return nil }
            } else if result["mac"] != StudioSync.localName { return nil }
            return (folder, result)
        }
        guard let (folder, result) = reports.max(by: { ($0.1["finish"] ?? "") < ($1.1["finish"] ?? "") }),
              let version = result["pdfTool"], let sentence = result["sentence"] else {
            throw StudioProblem("Voer eerst de softwareproef met PDF-controle op deze Mac uit.")
        }
        let dir = folder.appending(path: "software")
        let source = try reader.readSynchronously(url: dir.appending(path: "Notities.swift")).data
        let original = try reader.readSynchronously(url: dir.appending(path: "after.pdf")).data
        let trace = try reader.readSynchronously(url: dir.appending(path: "after-controls.txt")).data
        guard digest(source) == result["afterSource"], try extract(original) == sentence,
              String(decoding: trace, as: UTF8.self).split(separator: "\n").last == "PDFKit · 1 · \(digest(original))" else {
            throw StudioProblem("De bron of PDF van de softwareproef is gewijzigd.")
        }
        return (folder.lastPathComponent, version, digest(original))
    }

    private static func makePDF(text: String, file: URL) throws -> Data {
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let buffer = NSMutableData()
        guard let sink = CGDataConsumer(data: buffer), let context = CGContext(consumer: sink, mediaBox: &box, nil)
        else { throw StudioProblem("Het tweede PDF-document kon niet worden gemaakt.") }
        context.beginPDFPage(nil)
        context.textPosition = CGPoint(x: 42, y: 764)
        let line = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 16)])
        CTLineDraw(CTLineCreateWithAttributedString(line), context)
        context.endPDFPage()
        context.closePDF()
        try (buffer as Data).write(to: file, options: .withoutOverwriting)
        return try SafeLocalFileReader().readSynchronously(url: file).data
    }

    private static func extract(_ data: Data) throws -> String {
        guard let pdf = PDFDocument(data: data), pdf.pageCount == 1, let text = pdf.page(at: 0)?.string else {
            throw StudioProblem("De PDF bevat geen leesbare pagina.")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
#endif
