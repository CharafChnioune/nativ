#if DEBUG
import AppKit
import EventKit
import NativServerKit

/// Local opt-in smoke test for signed development builds. A fresh TextEdit
/// document is the only allowed target. Never open a user's project or accept
/// a command, tool arguments or a file name from the launcher.
@MainActor
enum StudioQualification {
    // Keep the paired test on one model across machines without rewriting
    // the user's chat preference or trying to load a 95B model on a 16GB Air.
    private static var pairedTestModel: String?
    static func foreground(_ target: NSWindow? = nil) async throws {
        guard let window = target ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) else {
            throw StudioProblem("Geen zichtbaar venster van de proefversie.")
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        if !NSApp.isActive {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            config.allowsRunningApplicationSubstitution = false
            let activated = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config)
            guard activated.processIdentifier == ProcessInfo.processInfo.processIdentifier else { throw ComputerActionError.stale }
        }
        for _ in 0..<50 {
            if NSApp.isActive, NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier,
               window.isKeyWindow { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw StudioProblem("Het proefvenster staat niet op de voorgrond.")
    }

    static func languageModel(_ model: NativModel) -> String? {
        pairedTestModel ?? model.clientSettings.languageModelID
    }

    private static func resolvePeerModel(for store: StudioStore) async -> String? {
        guard let model = store.model else { return nil }
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        repeat {
            let list = LocalModelLibrary.includingPeers([])
            let online = Set(AmsiNetwork.shared.devices.filter {
                $0.online && AmsiNetwork.shared.paired[$0.id] != nil
            }.flatMap { $0.catalog?.models.map(\.id) ?? [] })
            // The first catalog can arrive before the other Mac has completed
            // its outbound handshake. Wait for a reciprocal Studio exchange.
            if StudioSync.connectedCount > 0, StudioSync.primaryOnline,
               let id = list.first(where: { entry in
                entry.isEligibleForLanguageModelPicker && online.contains(entry.repoID) &&
                    entry.repoID.localizedCaseInsensitiveContains("Huihui-Qwen4-35B-A3B-abliterated-4bit")
            })?.repoID { return id }
            if Task.isCancelled || !model.isRunning { return nil }
            try? await Task.sleep(for: .seconds(2))
        } while .now < deadline
        return nil
    }
    static func start(_ store: StudioStore) {
        guard CommandLine.arguments.contains("--amsi-studio-check"),
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        Task {
            try? await Task.sleep(for: .seconds(3))
            let root = store.url.deletingLastPathComponent().appendingPathComponent("Qualification")
            let id = String(UUID().uuidString.prefix(8))
            let folder = root.appendingPathComponent(id)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            var report: [String: String] = [
                "id": id, "host": StudioSync.localName, "date": Date().ISO8601Format(),
                "version": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "",
                "revision": Bundle.main.infoDictionary?["NativForkRevision"] as? String ?? "development",
                "application": Bundle.main.bundleIdentifier ?? "",
                "physicalBytes": String(ProcessInfo.processInfo.physicalMemory),
                "freeBytes": String((try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity ?? 0),
                "os": ProcessInfo.processInfo.operatingSystemVersionString,
                "ax": String(NativSystemPermissionController.hasAccessibilityAccess()),
                "screen": String(NativSystemPermissionController.hasScreenCaptureAccess()),
                "calendar": String(describing: EKEventStore.authorizationStatus(for: .event).rawValue),
                "enabled": ["computer_use", "web_search", "web_read", "generate_music", "generate_video",
                            "write_file", "read_file", "terminal", "generate_image"].filter {
                    store.model?.clientSettings.isToolEnabled($0) == true
                }.joined(separator: ","),
                "model": store.model?.clientSettings.languageModelID ?? "—"
            ]
            let flags = CommandLine.arguments.filter { $0.hasPrefix("--amsi-studio-") }
            if flags.contains("--amsi-studio-events"), Set(flags).isSubset(of: ["--amsi-studio-events", "--amsi-studio-check"]),
               !CommandLine.arguments.contains("--amsi-event-run-team") {
                do { report["events"] = try await StudioEventQualification.run(using: store, folder: folder) }
                catch { report["events"] = error.localizedDescription }
                try? JSONEncoder().encode(report).write(to: folder.appendingPathComponent("events.json"), options: .atomic)
                return
            }
            do {
                guard NativSystemPermissionController.hasAccessibilityAccess() else {
                    throw StudioProblem("Toegankelijkheid ontbreekt voor Amsi Nativ.")
                }
                try await checkEditor(in: folder, id: id)
                report["readback"] = "passed"
            } catch { report["readback"] = error.localizedDescription }
            do {
                let arguments = #"{"name":"qualification_equality","summary":"Controleer twee proefwaarden","parameters":{"left":"string","right":"string"},"output":"boolean","source":"return input.left === input.right;","tests":[{"input":{"left":"A","right":"A"},"expected":true},{"input":{"left":"A","right":"B"},"expected":false}]}"#
                if !StudioToolCatalog.shared.handles("studio_qualification_equality") {
                    _ = try await StudioToolCatalog.shared.execute("studio_make_tool", arguments: arguments)
                }
                report["sandbox"] = try await StudioToolCatalog.shared.execute("studio_qualification_equality",
                    arguments: #"{"left":"context","right":"context"}"#)
            } catch { report["sandbox"] = error.localizedDescription }
            try? JSONEncoder().encode(report).write(to: folder.appendingPathComponent("preflight.json"), options: .atomic)
            if CommandLine.arguments.contains("--amsi-studio-assistant"),
               EKEventStore.authorizationStatus(for: .event) == .notDetermined {
                // Only the OS can decide access. Other checks remain available during the prompt.
                Task {
                    let events = EKEventStore()
                    _ = try? await events.requestFullAccessToEvents()
                }
            }
            if let model = store.model, !model.isRunning { model.startServer() }
            for _ in 0..<90 where store.model?.activeServerBaseURL == nil {
                try? await Task.sleep(for: .seconds(1))
            }
            await store.refreshMediaProfiles()
            if CommandLine.arguments.contains("--amsi-studio-paired") {
                pairedTestModel = await resolvePeerModel(for: store)
                guard let pairedTestModel else {
                    report["blocked"] = "Het gedeelde proefmodel van de Pro is niet beschikbaar."
                    report["paired"] = String(StudioSync.connectedCount)
                    report["models"] = LocalModelLibrary.includingPeers([]).filter(\.isEligibleForLanguageModelPicker)
                        .map(\.repoID).joined(separator: ",")
                    try? JSONEncoder().encode(report).write(to: folder.appendingPathComponent("paired.json"), options: .atomic)
                    return
                }
                report["model"] = pairedTestModel
            }
            report["localMedia"] = store.mediaProfiles.map(\.id).joined(separator: ",")
            report["mediaIssues"] = store.mediaIssues.joined(separator: " · ")
            report["paired"] = String(StudioSync.connectedCount)
            report["calendarAfter"] = String(EKEventStore.authorizationStatus(for: .event).rawValue)
            @MainActor func trial(_ name: String, _ operation: @MainActor () async throws -> String) async {
                guard CommandLine.arguments.contains("--amsi-studio-" + name) else { return }
                report["started"] = Date().ISO8601Format()
                do { report[name] = try await operation() }
                catch { report[name] = error.localizedDescription }
                report["finished"] = Date().ISO8601Format()
                report["paired"] = String(StudioSync.connectedCount)
                report["calendarAfter"] = String(EKEventStore.authorizationStatus(for: .event).rawValue)
                try? JSONEncoder().encode(report).write(to: folder.appendingPathComponent(name + ".json"), options: .atomic)
            }
            await trial("assistant-resume") { try await StudioAssistantQualification.resume(using: store, folder: folder) }
            await trial("review-replay") { try await StudioLearningReplay.run(using: store, folder: folder) }
            await trial("canvas") { try await StudioCanvasQualification.run(using: store, folder: folder) }
            await trial("events") { try await StudioEventQualification.run(using: store, folder: folder) }
            await trial("research") { try await StudioResearchQualification.run(using: store, folder: folder) }
            await trial("software") { try await StudioSoftwareQualification.run(using: store, folder: folder) }
            await trial("chat-tool") { try await StudioChatToolQualification.run(using: store, folder: folder) }
            await trial("assistant") { try await StudioAssistantQualification.run(using: store, folder: folder) }
            await trial("learning") { try await StudioLearningQualification.run(using: store, folder: folder) }
            await trial("creative") { try await StudioCreativeQualification.run(using: store, folder: folder) }
            await trial("idle") { try await StudioIdleQualification.run(using: store, folder: folder) }
        }
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    private static func testField(_ file: URL) throws -> AXUIElement {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == "com.apple.TextEdit",
              let window = attribute(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute),
              CFGetTypeID(window) == AXUIElementGetTypeID(),
              let document = attribute(window as! AXUIElement, kAXDocumentAttribute) as? String,
              let current = URL(string: document), current.isFileURL,
              current.resolvingSymlinksInPath().path == file.resolvingSymlinksInPath().path
        else { throw StudioProblem("Het voorste document is niet het proefbestand.") }
        var elements = [window as! AXUIElement]
        var fields = [AXUIElement]()
        for _ in 0..<90 {
            guard let element = elements.popLast() else { break }
            if attribute(element, kAXRoleAttribute) as? String == "AXTextArea" { fields.append(element) }
            else { elements += attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
        }
        guard fields.count == 1, let field = fields.first else { throw StudioProblem("Geen uniek tekstveld.") }
        return field
    }

    static func checkDocument(_ file: URL, contains text: String) async throws {
        for _ in 0..<60 {
            if let field = try? testField(file), let contents = attribute(field, kAXValueAttribute) as? String,
               contents.contains(text) { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw StudioProblem("De geopende vergelijking kon niet in Teksteditor worden teruggelezen.")
    }

    private static func checkEditor(in folder: URL, id: String) async throws {
        try await foreground()
        let file = folder.appendingPathComponent("Amsi-\(id).txt")
        try Data().write(to: file, options: .withoutOverwriting)
        let editor = URL(filePath: "/System/Applications/TextEdit.app")
        _ = try await NSWorkspace.shared.open([file], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
        for _ in 0..<40 {
            if (try? testField(file)) != nil { break }
            try await Task.sleep(for: .milliseconds(125))
        }
        let field = try testField(file)
        let actor = ComputerActions()
        try await actor.bindTarget()
        let open = ComputerCommand(action: "open_app", target: "TextEdit")
        _ = try actor.proposal(for: open)
        _ = try await actor.execute(open)
        let controls = try await actor.observe()
        let lines = controls.split(separator: "\n").filter { $0.contains("AXTextArea") && $0.contains("type") }
        guard lines.count == 1, let target = lines[0].split(separator: " ").first,
              CFEqual(field, try testField(file)), attribute(field, kAXValueAttribute) as? String == "" else {
            throw StudioProblem("Het proefveld is niet leeg of niet bewerkbaar.")
        }
        let text = "Amsi proef " + id.map { String($0) }.joined(separator: " ")
        let insert = ComputerCommand(action: "type", target: String(target), text: text)
        _ = try actor.proposal(for: insert)
        _ = try await actor.execute(insert)
        guard CFEqual(field, try testField(file)), attribute(field, kAXValueAttribute) as? String == text else {
            throw StudioProblem("De tekst is niet exact teruggelezen.")
        }
    }
}
#endif
