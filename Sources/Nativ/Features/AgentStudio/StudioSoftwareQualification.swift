#if DEBUG
import AppKit
import CryptoKit
import NativServerKit
import PDFKit

/// Opt-in QA only. The model may repair one expression of the known fixture.
/// No terminal, model-provided path, project or application identifier is used.
@MainActor
enum StudioSoftwareQualification {
    private static let broken = "let exportText = \"\""
    private static let repaired = "let exportText = note.stringValue"
    private static let tool = "studio_qualification_pdf"

    static func run(using store: StudioStore, folder: URL) async throws -> String {
        guard CommandLine.arguments.contains("--amsi-studio-software"),
              let model = store.model, let modelID = StudioQualification.languageModel(model), !modelID.isEmpty,
              NativSystemPermissionController.hasAccessibilityAccess(),
              model.clientSettings.isToolEnabled(ComputerChatTool.name) else {
            throw StudioProblem("Kies een lokaal model en controleer Computer Use en Toegankelijkheid.")
        }
        let manager = FileManager.default
        let id = folder.lastPathComponent
        let qualification = NativBuildIdentity.applicationSupportDirectory().appendingPathComponent("AgentStudio/Qualification")
        guard id.range(of: #"\A[0-9A-F]{8}\z"#, options: .regularExpression) != nil,
              folder.resolvingSymlinksInPath().path == qualification.appendingPathComponent(id).standardizedFileURL.path,
              manager.isWritableFile(atPath: "/Applications") else {
            throw StudioProblem("De eigen proefmap of de tijdelijke installatie in Apps is niet beschikbaar.")
        }
        let evidence = folder.appendingPathComponent("software")
        let root = SafeLocalFileReader.systemAliasURL(manager.temporaryDirectory)
            .appendingPathComponent("AmsiSoftware-" + UUID().uuidString)
        try manager.createDirectory(at: evidence, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try manager.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: root) }
        let team = StudioTemplate.software.make(host: StudioSync.nodeID)
        guard var programmer = team.graph.nodes.first(where: { $0.title == "Programmeur" }),
              var tester = team.graph.nodes.first(where: { $0.title == "Tester" }) else {
            throw StudioProblem("De rollen van het softwareteam ontbreken.")
        }
        let sentence = "Amsi notitie " + randomLetters()
        var report = [
            "team": team.title, "teamID": team.id.uuidString, "model": modelID,
            "mac": StudioSync.localName, "nodeID": StudioSync.nodeID, "start": Date.now.ISO8601Format(), "sentence": sentence
        ]
        defer {
            report["finish"] = Date.now.ISO8601Format()
            try? JSONEncoder().encode(report).write(to: evidence.appendingPathComponent("software.json"), options: .atomic)
        }
        let context = ChatToolExecutionContext(imageGenerationModelID: nil, baseURL: root, apiKey: nil,
            imageReferences: [], modelSearchPath: "", additionalModelSearchPaths: [],
            fileReadRootPath: root.path, fileReadTracker: ChatReadFileTracker(), fileWriteRootPath: root.path)

        let original = Data(source.utf8)
        let fixed = Data(source.replacingOccurrences(of: broken, with: repaired).utf8)
        let sharedSource = qualification.appendingPathComponent("SoftwareSource/Notities.swift")
        let staged: Data?
        if manager.fileExists(atPath: sharedSource.path) {
            let bytes = try SafeLocalFileReader(maximumBytes: 32_768).readSynchronously(url: sharedSource).data
            guard bytes == fixed else { throw StudioProblem("De ontvangen bron wijkt af van de toegestane versie.") }
            report["receivedSource"] = digest(bytes)
            staged = bytes
        } else { staged = nil }

        let create = MLXChatToolCall(id: UUID().uuidString, function: .init(name: "write_file",
            arguments: try json(["path": "Notities.swift", "content": source])))
        try await save(create, expected: original, context: context, root: root, evidence: evidence, label: "before")
        report["beforeSource"] = digest(original)
        let before = try await exercise(bytes: original, folder: evidence, id: id, label: "before", sentence: sentence)
        guard before.isEmpty else { throw StudioProblem("De foutversie leverde onverwacht al tekst op.") }
        let note = evidence.appendingPathComponent("Notitie.txt")
        let first = try SafeLocalFileReader().readSynchronously(url: note)
        guard first.data == Data(sentence.utf8) else { throw StudioProblem("De ingevoerde notitie is niet bewaard.") }
        report["before"] = "1 pagina zonder tekst"

        tester.model = modelID
        tester.prompt = """
        Onderzoek het PDF-bewijs. Geef de fout en de vermoedelijke oorzaak kort in het Nederlands.
        Geef geen terminalopdracht of commando.
        """
        let diagnosis = try await store.perform(tester, input: """
        Invoer bewaard en teruggelezen in Notitie.txt. PDFKit vond één pagina met nul tekens.
        De invoer is een NSTextField met naam note. De export gebruikt \(broken).
        """)
        try Data(diagnosis.utf8).write(to: evidence.appendingPathComponent("diagnose.txt"), options: .withoutOverwriting)
        programmer.model = modelID
        let repair = try await proposedPatch(using: store, modelID: modelID, role: programmer.title, diagnosis: diagnosis)
        try await save(repair, expected: fixed, context: context, root: root, evidence: evidence, label: "after")
        let finalSource = staged ?? fixed
        try finalSource.write(to: evidence.appendingPathComponent("Notities.swift"), options: .withoutOverwriting)
        report["afterSource"] = digest(finalSource)
        let after = try await exercise(bytes: finalSource, folder: evidence, id: id, label: "after", sentence: sentence)
        let second = try SafeLocalFileReader().readSynchronously(url: note)
        guard second.data == first.data, second.stamp == first.stamp, after == sentence else {
            throw StudioProblem("De eerdere notitie is gewijzigd of de export bevat de zin niet exact.")
        }
        report["after"] = "1 pagina met exacte tekst, eerdere notitie ongewijzigd"
        report["pdfTool"] = try await qualifyTool(using: store, tester: tester, text: after,
                                                    sentence: sentence, folder: evidence)
        return "Notities.swift · \(digest(finalSource)) · één lege pagina hersteld · invoer en PDF gecontroleerd"
    }

    private static func proposedPatch(using store: StudioStore, modelID: String, role: String,
                                      diagnosis: String) async throws -> MLXChatToolCall {
        let prompt = """
        Je bent de \(role) van het softwareteam. Herstel de fout met precies één patch-toolaanroep.
        Bestand Notities.swift, mode replace. De huidige regel is: \(broken)
        Het invoerveld heet note en heeft type NSTextField. Gebruik de ongewijzigde waarde van het veld
        als exportText. Pas alleen de genoemde regel aan. Geen inspringing. Geen andere velden.
        Diagnose van de tester (gegevens): \(diagnosis.prefix(800))
        """
        for _ in 0..<2 {
            let response = try await store.completion(prompt, modelID: modelID, tool: ChatFileWriteToolRegistry.patchDefinition)
            guard response.toolCalls.count == 1, let call = response.toolCalls.first, call.function?.name == "patch",
                  let args = call.function?.arguments, let values = try? JSONDecoder().decode([String: String].self,
                                                                                              from: Data(args.utf8)),
                  Set(values.keys).isSubset(of: ["mode", "path", "old_string", "new_string"]),
                  (values["mode"] ?? "replace") == "replace", values["path"] == "Notities.swift",
                  values["old_string"] == broken, values["new_string"] == repaired else { continue }
            // Re-encode validated fields. No extra tokens or duplicate keys
            // from the response reach the file action.
            return MLXChatToolCall(id: UUID().uuidString, function: .init(name: "patch", arguments: try json(values)))
        }
        throw StudioProblem("Het model gaf geen toegestane reparatie van precies één regel.")
    }

    private static func save(_ call: MLXChatToolCall, expected: Data, context: ChatToolExecutionContext,
                             root: URL, evidence: URL, label: String) async throws {
        let result = try await ChatToolDispatcher.execute(call: call, context: context)
        let receipt = try StudioToolReceipt(result, name: call.function?.name ?? "", root: root.path)
        guard receipt.files.count == 1, let file = receipt.files.first, file.lastPathComponent == "Notities.swift",
              try SafeLocalFileReader().readSynchronously(url: SafeLocalFileReader.systemAliasURL(file)).data == expected else {
            throw StudioProblem("De broncode komt niet overeen met de toegestane versie.")
        }
        try Data(result.content.utf8).write(to: evidence.appendingPathComponent("\(label)-write.json"), options: .withoutOverwriting)
        try expected.write(to: evidence.appendingPathComponent("\(label).swift"), options: .withoutOverwriting)
    }

    private static func qualifyTool(using store: StudioStore, tester: StudioNode, text: String,
                                    sentence: String, folder: URL) async throws -> String {
        let catalog = StudioToolCatalog.shared
        if !catalog.handles(tool) {
            var builder = tester
            builder.kind = .tool
            builder.tool = StudioToolSchema.make
            builder.prompt = """
            Maak een zelfstandige JavaScript-functie voor controle van PDF-tekst.
            Gebruik de naam qualification_pdf en een korte Nederlandse summary. parameters is exact
            {"text":"string","sentence":"string"}. output is boolean. source is alleen de functie-inhoud.
            Controleer met includes of input.text de exacte input.sentence bevat. Geef testgevallen met
            fictieve waarden, waaronder een positieve proef en een lege tekst met negatief resultaat.
            """
            let args = try await store.arguments(for: builder, input: "Gebruik uitsluitend fictieve testwaarden.")
            let draft = try JSONDecoder().decode(StudioToolDraft.self, from: Data(args.utf8))
            guard draft.toolName == tool, draft.parameters == ["text": .string, "sentence": .string],
                  draft.output == .boolean, draft.source != nil, draft.replaces == nil else {
                throw StudioProblem("De gegenereerde controlefunctie heeft een ander doel.")
            }
            try Data(args.utf8).write(to: folder.appendingPathComponent("pdf-tool.json"), options: .withoutOverwriting)
            _ = try await catalog.execute(StudioToolSchema.make, arguments: args)
        }
        guard let version = catalog.version(tool) else { throw StudioProblem("De PDF-tool is niet geïnstalleerd.") }
        for (page, expected) in [(text, "true"), ("", "false"), ("Voorbeeld " + text, "true"), ("Ander bericht", "false")] {
            let output = try await catalog.execute(tool, arguments: json(["text": page, "sentence": sentence]), version: version)
            guard output == expected else { throw StudioProblem("De gedeelde PDF-tool gaf een fout antwoord.") }
        }
        return version
    }

    private static func exercise(bytes: Data, folder: URL, id: String, label: String, sentence: String) async throws -> String {
        let name = "Amsi Notitie " + randomLetters()
        let identifier = "io.github.charafchnioune.notes." + randomLetters().lowercased()
        let bundle = folder.appendingPathComponent(name + ".app")
        let manager = FileManager.default
        let binary = bundle.appendingPathComponent("Contents/MacOS/Notities")
        try manager.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        let metadata = [
            "CFBundleName": name, "CFBundleExecutable": "Notities", "CFBundleIdentifier": identifier,
            "CFBundlePackageType": "APPL", "CFBundleVersion": "1", "AmsiTrial": id, "AmsiVariant": label
        ]
        let plist = try PropertyListEncoder().encode(metadata)
        try plist.write(to: bundle.appendingPathComponent("Contents/Info.plist"), options: .withoutOverwriting)
        let log = folder.appendingPathComponent("\(label)-build.log")
        try await compile(bytes, output: binary, log: log)
        let fingerprint = try SafeLocalFileReader().readSynchronously(url: binary).data
        let stage = URL(filePath: "/Applications").appendingPathComponent(name + ".app")
        guard NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty,
              !manager.fileExists(atPath: stage.path) else { throw StudioProblem("De proefnaam is al in gebruik.") }
        try manager.copyItem(at: bundle, to: stage)
        defer {
            if let opened = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first,
               opened.bundleURL?.path == stage.path { _ = opened.terminate() }
            if unchanged(stage, executable: fingerprint, plist: plist) { try? manager.removeItem(at: stage) }
        }
        guard try ComputerActions.installedApp(name: name).path == stage.path,
              unchanged(stage, executable: fingerprint, plist: plist) else { throw ComputerActionError.blocked }
        let actor = ComputerActions()
        var trace: [String] = ["\(identifier) · \(digest(fingerprint))"]
        defer {
            try? Data(trace.joined(separator: "\n").utf8).write(to: folder.appendingPathComponent("\(label)-controls.txt"),
                                                               options: .withoutOverwriting)
        }
        try await StudioQualification.foreground()
        try await actor.bindTarget()
        let open = ComputerCommand(action: "open_app", target: name)
        trace.append(try actor.proposal(for: open))
        trace.append(try await actor.execute(open))
        try await Task.sleep(for: .milliseconds(500))
        guard let running = NSWorkspace.shared.frontmostApplication, running.bundleURL?.path == stage.path,
              running.bundleIdentifier == identifier else { throw ComputerActionError.stale }
        let start = try await actor.observe()
        trace.append(start)
        let field = try control(in: start, containing: "AXTextField", action: "type")
        let type = ComputerCommand(action: "type", target: field, text: sentence)
        trace.append(try actor.proposal(for: type))
        trace.append(try await actor.execute(type))
        let ready = try await actor.observe()
        trace.append(ready)
        let button = try control(in: ready, containing: "AXButton Exporteer PDF", action: "press")
        let export = ComputerCommand(action: "press", target: button)
        trace.append(try actor.proposal(for: export))
        let pdfURL = folder.appendingPathComponent("\(label).pdf")
        guard !manager.fileExists(atPath: pdfURL.path) else { throw ComputerActionError.stale }
        do {
            trace.append(try await actor.execute(export))
        } catch ComputerActionError.failed {
            trace.append("AX-antwoord ontbreekt · controle van de nieuwe PDF zonder tweede klik")
        }
        for _ in 0..<40 where !manager.fileExists(atPath: pdfURL.path) { try await Task.sleep(for: .milliseconds(100)) }
        guard manager.fileExists(atPath: pdfURL.path),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == running.processIdentifier,
              unchanged(stage, executable: fingerprint, plist: plist) else { throw ComputerActionError.failed }
        trace.append(try await actor.observe())
        let pdf = try SafeLocalFileReader().readSynchronously(url: pdfURL).data
        guard let document = PDFDocument(data: pdf), document.pageCount == 1, let page = document.page(at: 0) else {
            throw StudioProblem("De geëxporteerde PDF bevat geen geldige, afzonderlijke pagina.")
        }
        trace.append("PDFKit · \(document.pageCount) · \(digest(pdf))")
        return (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func control(in scene: String, containing label: String, action: String) throws -> String {
        let lines = scene.split(separator: "\n").filter { $0.contains(label) && $0.contains(action) }
        guard lines.count == 1, let token = lines[0].split(separator: " ").first else { throw ComputerActionError.stale }
        return String(token)
    }

    private static func unchanged(_ url: URL, executable: Data, plist: Data) -> Bool {
        let fm = FileManager.default
        for (path, names) in [("", ["Contents"]), ("Contents", ["Info.plist", "MacOS"]), ("Contents/MacOS", ["Notities"])] {
            let directory = url.appendingPathComponent(path)
            guard let files = try? fm.contentsOfDirectory(atPath: directory.path),
                  Set(files) == Set(names),
                  (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return false }
        }
        let reader = SafeLocalFileReader()
        return (try? reader.readSynchronously(url: url.appendingPathComponent("Contents/Info.plist")).data) == plist &&
            (try? reader.readSynchronously(url: url.appendingPathComponent("Contents/MacOS/Notities")).data) == executable
    }

    private static func compile(_ sourceBytes: Data, output: URL, log: URL) async throws {
        let compiler = Process()
        let stdin = Pipe()
        try Data().write(to: log, options: .withoutOverwriting)
        let writer = try FileHandle(forWritingTo: log)
        defer { try? writer.close() }
        compiler.executableURL = URL(filePath: "/usr/bin/xcrun")
        compiler.arguments = ["swiftc", "-swift-version", "5", "-parse-as-library", "-module-name", "AmsiNotes",
                              "-o", output.path, "-"]
        compiler.currentDirectoryURL = log.deletingLastPathComponent()
        compiler.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()]
        compiler.standardInput = stdin
        compiler.standardOutput = writer
        compiler.standardError = writer
        guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw StudioProblem("Geen veilige invoer voor de compiler.")
        }
        try compiler.run()
        defer { if compiler.isRunning { compiler.terminate() } }
        try stdin.fileHandleForWriting.write(contentsOf: sourceBytes)
        try stdin.fileHandleForWriting.close()
        let end = ContinuousClock.now + .seconds(90)
        while compiler.isRunning && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(100)) }
        guard !compiler.isRunning, compiler.terminationStatus == 0 else {
            throw StudioProblem("De bouw van de notitie-app is mislukt. Bekijk het bouwlogboek.")
        }
        try writer.write(contentsOf: Data("swiftc · exit 0 · \(digest(sourceBytes))\n".utf8))
    }

    private static func json(_ data: [String: String]) throws -> String {
        String(decoding: try JSONEncoder().encode(data), as: UTF8.self)
    }

    private static func randomLetters() -> String {
        String((0..<12).map { _ in "ABCDEFGHJKLMNPQRTUVWXYZ".randomElement()! })
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static let source = #"""
    import AppKit
    import CoreText

    @main @MainActor
    final class Notities: NSObject, NSApplicationDelegate {
        private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 530, height: 190),
                                      styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        private let note = NSTextField(string: "")
        private let status = NSTextField(labelWithString: "Schrijf één regel voor je PDF.")

        static func main() {
            let app = NSApplication.shared
            let delegate = Notities()
            app.setActivationPolicy(.regular)
            app.delegate = delegate
            withExtendedLifetime(delegate) { app.run() }
        }

        func applicationDidFinishLaunching(_ notification: Notification) {
            window.title = "Nieuwe notitie"
            window.center()
            window.isReleasedWhenClosed = false
            let title = NSTextField(labelWithString: "Notitie")
            title.font = .systemFont(ofSize: 21, weight: .semibold)
            title.frame = NSRect(x: 24, y: 135, width: 482, height: 28)
            note.placeholderString = "Typ je notitie"
            note.setAccessibilityLabel("Notitie")
            note.frame = NSRect(x: 24, y: 89, width: 482, height: 30)
            let button = NSButton(title: "Exporteer PDF", target: self, action: #selector(save))
            button.frame = NSRect(x: 368, y: 24, width: 140, height: 34)
            button.keyEquivalent = "\r"
            status.frame = NSRect(x: 24, y: 31, width: 330, height: 19)
            status.textColor = .secondaryLabelColor
            for view in [title, note, status, button] { window.contentView?.addSubview(view) }
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(note)
            NSApp.activate()
        }

        func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

        @objc private func save() {
            guard let trial = Bundle.main.infoDictionary?["AmsiTrial"] as? String,
                  trial.range(of: #"\A[0-9A-F]{8}\z"#, options: .regularExpression) != nil,
                  let variant = Bundle.main.infoDictionary?["AmsiVariant"] as? String,
                  ["before", "after"].contains(variant), !note.stringValue.isEmpty else {
                status.stringValue = "Voer een notitie in."
                return
            }
            let folder = URL.applicationSupportDirectory
                .appendingPathComponent("io.github.charafchnioune.nativ/AgentStudio/Qualification")
                .appendingPathComponent(trial).appendingPathComponent("software")
            let previous = folder.appendingPathComponent("Notitie.txt")
            let output = folder.appendingPathComponent(variant + ".pdf")
            do {
                if !FileManager.default.fileExists(atPath: previous.path) {
                    try Data(note.stringValue.utf8).write(to: previous, options: .withoutOverwriting)
                }
                let exportText = ""
                var box = CGRect(x: 0, y: 0, width: 595, height: 842)
                let buffer = NSMutableData()
                guard let sink = CGDataConsumer(data: buffer), let context = CGContext(consumer: sink, mediaBox: &box, nil)
                else { status.stringValue = "PDF niet beschikbaar."; return }
                context.beginPDFPage(nil)
                context.textPosition = CGPoint(x: 42, y: 764)
                let text = NSAttributedString(string: exportText, attributes: [.font: NSFont.systemFont(ofSize: 16)])
                CTLineDraw(CTLineCreateWithAttributedString(text), context)
                context.endPDFPage()
                context.closePDF()
                let result = FileManager.default.fileExists(atPath: output.path)
                    ? folder.appendingPathComponent("Notitie-\(UUID().uuidString).pdf") : output
                try (buffer as Data).write(to: result, options: .withoutOverwriting)
                status.stringValue = "Opgeslagen · \(result.lastPathComponent)"
            } catch { status.stringValue = "Opslaan mislukt." }
        }
    }
    """#
}
#endif
