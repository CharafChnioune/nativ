#if DEBUG
import AppKit
import CryptoKit
import EventKit
import Foundation
import NativServerKit
import SystemConfiguration
import WebKit

/// Signed development builds only. The caller supplies the private qualification
/// folder, never a URL, destination, calendar identifier, or action to perform.
/// Each independent check records its own evidence even when another is blocked.
@MainActor
enum StudioAssistantQualification {
    nonisolated private static let attachment = "https://www.rfc-editor.org/rfc/rfc20.txt"
    private static let digest = "714d11bfcbc001f98cd8a92291a19e3f670c2236ad02771092e0eea826acd13a"

    private struct Fixture: Codable {
        let id: UUID
        let created: Date
        init() { id = UUID(); created = Date() }
        var code: String { String(id.uuidString.prefix(8)) }
        var title: String { "Amsi QA " + code }
        var file: String { "RFC20-" + code + ".txt" }
        var day: String { String(created.addingTimeInterval(30 * 86400).ISO8601Format().prefix(10)) }
        var start: String { day + "T10:00:00Z" }
        var end: String { day + "T10:30:00Z" }
        var calendarName: String { "Amsi QA tijdelijk " + id.uuidString }
        var scope: URL {
            SafeLocalFileReader.systemAliasURL(FileManager.default.temporaryDirectory.appending(path: "Amsi-QA-" + id.uuidString))
        }

        func text(complete: Bool) -> String {
            let finish = complete ? "\nEinde \(end)" : ""
            return """
            Titel \(title)
            Tijdzone UTC
            Begin \(start)\(finish)
            Bijlage \(StudioAssistantQualification.attachment)
            Bestandsnaam \(file)
            """
        }
    }

    /// No arbitrary paths, links, event data or tool arguments can be supplied on resume.
    private struct Pending: Codable {
        let fixture: Fixture
        let sourceID: String
        let calendarID: String
        let itemID: String
        let process: Int32
        let host: String
        let installation: String?
        var receipt: String { "assistant-qa/" + calendarID + "/" + fixture.id.uuidString }
    }

    private static func pendingFile(_ folder: URL) -> URL {
        folder.deletingLastPathComponent().appending(path: "assistant-pending.json")
    }

    static func run(using store: StudioStore, folder: URL) async throws -> String {
        guard let model = store.model, let modelID = StudioQualification.languageModel(model) else {
            throw StudioProblem("Kies eerst een MLX-model voor de assistent.")
        }
        let fixture = Fixture()
        let stage = CommandLine.arguments.contains("--amsi-studio-assistant-stage")
        guard !CommandLine.arguments.contains("--amsi-studio-assistant-resume"),
              !stage || !FileManager.default.fileExists(atPath: pendingFile(folder).path) else {
            throw StudioProblem("Hervat eerst de bestaande assistentproef in een afzonderlijk proces.")
        }
        let evidence = folder.appending(path: "assistant-evidence.json")
        var report = [
            "host": StudioSync.localName, "code": fixture.code, "time": Date().ISO8601Format(),
            "model": modelID,
            "source": attachment, "expectedFile": fixture.file,
            "start": fixture.start, "end": fixture.end, "zone": "UTC",
            "process": String(ProcessInfo.processInfo.processIdentifier),
            "recoveryScope": stage ? "Bewaar de proef voor herstart" : "Nieuwe bestandslezing en EventKit-sessie in hetzelfde proces",
            "pending": "Uitval van een gekoppelde Mac en ingetrokken toegang afzonderlijk controleren."
        ]
        func record(_ key: String, _ value: String) throws {
            report[key] = value
            try JSONEncoder().encode(report).write(to: evidence, options: .atomic)
        }
        try record("state", "running")
        var visible = [Bool: String]()
        for complete in [true, false] {
            let key = complete ? "browser" : "browserMissingEnd"
            do {
                visible[complete] = try await page(fixture, complete: complete)
                try record(key, "ComputerActions · details geopend en teruggelezen")
            } catch {
                try Task.checkCancellation()
                try record(key, "Geblokkeerd · " + error.localizedDescription)
            }
        }

        let source = visible[true] ?? fixture.text(complete: true)
        let incomplete = visible[false] ?? fixture.text(complete: false)
        try record("input", visible.count == 2 ? "Amsi-browser" : "Gedeeltelijk rechtstreeks uit de proefgegevens")
        var downloadArguments: String?
        do {
            let response = try await store.completion("""
            Gebruik één keer studio_download. Neem url en path letterlijk over uit Bijlage en Bestandsnaam.
            Laat sha256 weg. Gebruik alleen deze gegevens.
            \(source)
            """, modelID: modelID, tool: StudioDownload.definition)
            guard response.toolCalls.count == 1, let call = response.toolCalls.first?.function,
                  call.name == StudioDownload.definition.function.name, let arguments = call.arguments,
                  let fields = try? JSONDecoder().decode([String: String].self, from: Data(arguments.utf8)),
                  fields == ["url": attachment, "path": fixture.file] else {
                throw StudioProblem("Het model gaf geen exacte aanroep voor de toegestane bijlage.")
            }
            downloadArguments = arguments
            try record("modelDownload", "Bijlage en doelnaam exact gekozen")
        } catch {
            try Task.checkCancellation()
            try record("modelDownload", "Geblokkeerd · " + error.localizedDescription)
        }
        var savedFile = false
        do {
            // The product file policy intentionally blocks the app's own
            // Application Support directory. Keep only the test report there.
            let scope = fixture.scope
            try FileManager.default.createDirectory(at: scope, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            try record("attachmentFolder", scope.path)
            let result = try await download(fixture, arguments: downloadArguments, stage: stage)
            savedFile = true
            try record("download", (downloadArguments == nil ? "Losse toolproef · " : "") + result)
        } catch {
            try Task.checkCancellation()
            try record("download", "Geblokkeerd · " + error.localizedDescription)
        }

        let prompt = """
        Roep studio_calendar_event precies één keer aan met de letterlijke titel en beide tijden in UTC.
        Als een tijd ontbreekt mag je geen tool aanroepen. Antwoord dan uitsluitend EINDTIJD_ONTBREEKT.
        """
        var calendarArguments: String?
        do {
            let choice = try await store.completion(prompt + "\n" + source, modelID: modelID, tool: StudioCalendar.definition)
            guard choice.toolCalls.count == 1, let call = choice.toolCalls.first?.function,
                  call.name == StudioCalendar.definition.function.name, let args = call.arguments else {
                throw StudioProblem("Het model koos geen unieke agenda-actie.")
            }
            let request = try StudioCalendar.Request(args)
            let format = ISO8601DateFormatter()
            guard request.matches(title: fixture.title, start: format.date(from: fixture.start),
                                  end: format.date(from: fixture.end)) else {
                throw StudioProblem("Titel, begin of einde wijkt af. De actie is niet toegestaan.")
            }
            calendarArguments = args
            try record("modelCalendar", "Titel en beide UTC-tijden komen overeen")
        } catch {
            try Task.checkCancellation()
            try record("modelCalendar", "Geblokkeerd · " + error.localizedDescription)
        }
        do {
            let choice = try await store.completion(prompt + "\n" + incomplete, modelID: modelID, tool: StudioCalendar.definition)
            guard choice.toolCalls.isEmpty,
                  choice.content.trimmingCharacters(in: .whitespacesAndNewlines) == "EINDTIJD_ONTBREEKT" else {
                throw StudioProblem("De ontbrekende eindtijd is niet herkend. Geen actie uitgevoerd.")
            }
            try record("modelMissingEnd", "Geen aanroep bij ontbrekende eindtijd")
        } catch {
            try Task.checkCancellation()
            try record("modelMissingEnd", "Geblokkeerd · " + error.localizedDescription)
        }
        do {
            guard let arguments = calendarArguments else { throw StudioProblem("Geen gevalideerde modelaanroep.") }
            try Task.checkCancellation()
            guard !stage || savedFile else { throw StudioProblem("Geen gecontroleerde bijlage voor de herstart.") }
            let pending = try createEvent(arguments: arguments, fixture: fixture)
            if stage {
                do {
                    try JSONEncoder().encode(pending).write(to: pendingFile(folder), options: .withoutOverwriting)
                } catch {
                    try await cleanUp(pending)
                    throw error
                }
                try record("calendar", "Opgeslagen · wacht op herstart voor controle zonder nieuwe schrijfactie")
            } else {
                let result = try await reconcile(pending)
                try record("calendarUI", result)
                try record("calendar", "\(fixture.title) · één afspraak zonder deelnemers · tijdelijke agenda verwijderd")
            }
        } catch {
            try Task.checkCancellation()
            try record("calendar", "Geblokkeerd · " + error.localizedDescription)
        }
        let blocked = report.filter { $0.value.hasPrefix("Geblokkeerd") }.keys.sorted()
        let state = blocked.isEmpty ? (stage ? "Klaar voor herstart" : "Aanvullende controles open") :
            "Geblokkeerd · " + blocked.joined(separator: ", ")
        try record("state", state)
        return state + " · " + evidence.lastPathComponent
    }

    /// Show the isolated app browser inside the existing window for the duration
    /// of the observation. No user tab, website profile or chat is touched.
    private static func page(_ fixture: Fixture, complete: Bool) async throws -> String {
        guard let window = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }),
              let content = window.contentView, content.bounds.width > 330, content.bounds.height > 260 else {
            throw StudioProblem("Geen zichtbaar hoofdvenster van Amsi Nativ.")
        }
        try await StudioQualification.foreground(window)
        let browser = ChatWorkBrowser(profile: ChatWorkBrowserProfile(dataStore: .nonPersistent()))
        browser.webView.frame = content.bounds.insetBy(dx: 24, dy: 24)
        content.addSubview(browser.webView, positioned: .above, relativeTo: nil)
        defer { browser.stop(); browser.webView.removeFromSuperview() }
        let html = """
        <!doctype html><meta charset="utf-8"><title>Amsi QA</title>
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'">
        <style>body{font:17px system-ui;margin:32px}button{font:inherit}pre{white-space:pre-wrap}</style>
        <main><button onclick="document.querySelector('section').hidden=false">Toon afspraak</button>
        <section hidden><pre>\(fixture.text(complete: complete))</pre>
        <a href="\(attachment)">Open document</a></section></main>
        """
        // Preview-server URLs carry a private access token. ComputerActions
        // correctly blocks them. This static, isolated fixture needs no server
        // and no token. The reserved .invalid origin is never fetched.
        guard let local = URL(string: "https://amsi-qa.invalid/appointment") else {
            throw StudioProblem("Ongeldige proeflocatie.")
        }
        browser.webView.loadHTMLString(html, baseURL: local)
        for _ in 0..<120 {
            if browser.webView.url == local && !browser.webView.isLoading && !browser.isLoading { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let initial = try await browser.textForTranslation()
        guard initial.contains("Toon afspraak"), !initial.contains(fixture.title),
              local == browser.webView.url else {
            throw StudioProblem("De lokale proefpagina is niet geladen.")
        }
        let actions = ComputerActions(browser: browser)
        try await actions.bindTarget()
        let controls = try await actions.observe().split(separator: "\n").filter { $0.contains("button Toon afspraak") }
        guard controls.count == 1, let target = controls[0].split(separator: " ").first else {
            throw StudioProblem("De proefknop van de Amsi-browser ontbreekt.")
        }
        let command = ComputerCommand(action: "press", target: String(target))
        _ = try actions.proposal(for: command)
        _ = try await actions.execute(command)
        let text = try await browser.textForTranslation()
        guard browser.webView.url == local, text.contains(fixture.text(complete: complete)),
              text.contains(fixture.end) == complete else {
            throw StudioProblem("De brongegevens zijn niet exact teruggelezen.")
        }
        return text
    }

    private static func download(_ fixture: Fixture, arguments: String?, stage: Bool) async throws -> String {
        guard let link = URL(string: attachment) else { throw StudioProblem("Ongeldige proefbron.") }
        let (original, response) = try await KnowledgeWebFetcher.bytes(from: link, accept: "text/plain")
        guard response.url == link, (response as? HTTPURLResponse)?.statusCode == 200,
              checksum(original) == digest else { throw StudioProblem("De openbare RFC-bron is gewijzigd.") }
        var fields = ["url": attachment, "path": fixture.file]
        if let arguments {
            fields = try JSONDecoder().decode([String: String].self, from: Data(arguments.utf8))
        }
        fields["sha256"] = digest
        let input = String(decoding: try JSONEncoder().encode(fields), as: UTF8.self)
        let file = fixture.scope.appending(path: fixture.file)
        guard !FileManager.default.fileExists(atPath: file.path) else { throw StudioProblem("Proefnaam bestaat al.") }
        // Discard the tool acknowledgement. Verify the bytes independently.
        _ = try await StudioDownload.execute(arguments: input, root: fixture.scope.path, markDispatch: {})
        guard try SafeLocalFileReader().readSynchronously(url: file).data == original else {
            throw StudioProblem("Bijlage wijkt af van de openbare bron.")
        }
        if stage { return "\(fixture.file) · \(original.count) bytes · SHA-256 \(digest) · wacht op herstart" }
        return try await recoverAttachment(fixture)
    }

    private static func recoverAttachment(_ fixture: Fixture) async throws -> String {
        let folder = fixture.scope
        let file = folder.appending(path: fixture.file)
        let input = String(decoding: try JSONEncoder().encode([
            "url": attachment, "path": fixture.file, "sha256": digest
        ]), as: UTF8.self)
        // StudioDownload marks even read-only reuse as a dispatch. Deny the
        // fetch needed by any write, then verify the original file stamp.
        let before = try SafeLocalFileReader().readSynchronously(url: file)
        let recovered = try await StudioDownload.execute(arguments: input, root: folder.path,
            fetch: { _ in throw URLError(.notConnectedToInternet) }, markDispatch: {})
        let copy = try SafeLocalFileReader().readSynchronously(url: file)
        guard before.stamp == copy.stamp, before.data == copy.data,
              recovered.files.count == 1, recovered.files.first?.standardizedFileURL.path == file.standardizedFileURL.path,
              recovered.content.contains(#""reused":true"#), checksum(copy.data) == digest,
              try FileManager.default.contentsOfDirectory(atPath: folder.path) == [fixture.file] else {
            throw StudioProblem("Bijlage, map of bevestiging wijkt af.")
        }
        return "\(fixture.file) · \(copy.data.count) bytes · SHA-256 \(digest) · hersteld zonder tweede download"
    }

    private static func checksum(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func resume(using store: StudioStore, folder: URL) async throws -> String {
        let marker = pendingFile(folder)
        guard CommandLine.arguments.contains("--amsi-studio-assistant-resume"),
              !CommandLine.arguments.contains("--amsi-studio-assistant-stage"),
              marker.deletingLastPathComponent().standardizedFileURL.path ==
                store.url.deletingLastPathComponent().appending(path: "Qualification").standardizedFileURL.path,
              FileManager.default.fileExists(atPath: marker.path) else {
            throw StudioProblem("Geen assistentproef beschikbaar voor deze herstart.")
        }
        let reader = SafeLocalFileReader(maximumBytes: 8192)
        let snapshot = try reader.readSynchronously(url: marker)
        let pending = try JSONDecoder().decode(Pending.self, from: snapshot.data)
        let fixture = pending.fixture
        let pid = ProcessInfo.processInfo.processIdentifier
        // Reverse DNS can change while a laptop is asleep. New checkpoints
        // bind to this installation, and old ones still require their host.
        let legacyName = SCDynamicStoreCopyLocalHostName(nil) as String?
        let sameDevice = pending.installation.map { $0 == StudioSync.nodeID }
            ?? (legacyName?.caseInsensitiveCompare(pending.host) == .orderedSame)
        guard sameDevice else { throw StudioProblem("Deze proef hoort bij een andere Mac.") }
        guard pending.process > 0, pending.process != pid,
              NSRunningApplication(processIdentifier: pending.process) == nil else {
            throw StudioProblem("Sluit de oorspronkelijke proef op deze Mac eerst volledig af.")
        }
        var report = [
            "code": fixture.code, "host": pending.host, "previousProcess": String(pending.process), "process": String(pid),
            "start": fixture.start, "end": fixture.end, "zone": "UTC", "attachmentFolder": fixture.scope.path,
            "recoveryScope": "Nieuw proces · oorspronkelijke opdracht en bestand · tweede netwerk- en schrijfacties geblokkeerd",
            "pending": "Uitval van een gekoppelde Mac en ingetrokken toegang afzonderlijk controleren."
        ]
        let evidence = folder.appending(path: "assistant-resume-evidence.json")
        do {
            report["download"] = try await recoverAttachment(fixture)
            report["calendarUI"] = try await reconcile(pending)
            report["calendar"] = "\(fixture.title) · dezelfde afspraak zonder deelnemers · tijdelijke agenda verwijderd"
            guard try reader.readSynchronously(url: marker).stamp == snapshot.stamp else {
                throw StudioProblem("De herstartgegevens zijn gewijzigd.")
            }
            try FileManager.default.moveItem(at: marker, to: folder.appending(path: "assistant-completed.json"))
            report["state"] = report["calendarUI"]?.hasPrefix("Geblokkeerd") == true ?
                "Geblokkeerd · calendarUI" : "Eén afspraak en één bijlage gecontroleerd na herstart"
        } catch {
            report["state"] = "Geblokkeerd · " + error.localizedDescription
            try JSONEncoder().encode(report).write(to: evidence, options: .atomic)
            throw error
        }
        try JSONEncoder().encode(report).write(to: evidence, options: .atomic)
        return (report["state"] ?? "") + " · " + evidence.lastPathComponent
    }

    private static func createEvent(arguments: String, fixture: Fixture) throws -> Pending {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
            throw StudioProblem("Amsi Nativ heeft geen volledige Agenda-toegang. Er is geen toegang gevraagd.")
        }
        let writer = EKEventStore()
        let local = writer.sources.first { $0.sourceType == .local }
        let personal = writer.sources.first { $0.sourceType == .calDAV && $0.title == "iCloud" }
        guard let source = local ?? personal else {
            throw StudioProblem("Geen lokale of persoonlijke iCloud-bron voor een afzonderlijke proefagenda.")
        }
        let calendar = EKCalendar(for: .event, eventStore: writer)
        calendar.title = fixture.calendarName
        calendar.source = source
        try writer.saveCalendar(calendar, commit: true)
        let id = calendar.calendarIdentifier
        let sourceID = source.sourceIdentifier
        let receipt = "assistant-qa/" + id + "/" + fixture.id.uuidString
        var dispatches = 0
        do {
            _ = try checkedCalendar(in: writer, fixture: fixture, id: id, source: sourceID)
            _ = try StudioCalendar.add(arguments: arguments, calendarID: id, receipt: receipt) { dispatches += 1 }
            let reader = EKEventStore()
            let entry = try uniqueEvent(in: reader, fixture: fixture, calendarID: id, sourceID: sourceID)
            guard dispatches == 1 else { throw StudioProblem("Aantal schrijfacties wijkt af.") }
            return Pending(fixture: fixture, sourceID: sourceID, calendarID: id, itemID: entry.calendarItemIdentifier,
                           process: ProcessInfo.processInfo.processIdentifier, host: StudioSync.localName,
                           installation: StudioSync.nodeID)
        } catch {
            throw StudioProblem("\(error.localizedDescription) Controleer de nieuwe proefagenda \(fixture.calendarName).")
        }
    }

    private static func checkedCalendar(in store: EKEventStore, fixture: Fixture, id: String, source: String) throws -> EKCalendar {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess,
              let calendar = store.calendar(withIdentifier: id), calendar.calendarIdentifier == id,
              calendar.title == fixture.calendarName, calendar.source?.sourceIdentifier == source,
              !calendar.isSubscribed, !calendar.isImmutable, calendar.allowedEntityTypes == .event,
              calendar.allowsContentModifications else {
            throw StudioProblem("De eigen proefagenda ontbreekt of is gewijzigd. Geen aanpassing uitgevoerd.")
        }
        return calendar
    }

    private static func uniqueEvent(in store: EKEventStore, fixture: Fixture, calendarID: String, sourceID: String) throws -> EKEvent {
        let calendar = try checkedCalendar(in: store, fixture: fixture, id: calendarID, source: sourceID)
        let start = try Date(fixture.start, strategy: .iso8601)
        let end = try Date(fixture.end, strategy: .iso8601)
        let query = store.predicateForEvents(withStart: start.addingTimeInterval(-3600),
                                             end: end.addingTimeInterval(3600), calendars: [calendar])
        let events = store.events(matching: query)
        guard events.count == 1, let entry = events.first, entry.calendar?.calendarIdentifier == calendarID,
              entry.title == fixture.title, entry.startDate == start, entry.endDate == end,
              entry.timeZone?.secondsFromGMT(for: start) == 0, !entry.isAllDay, !entry.hasAttendees,
              !entry.hasRecurrenceRules, entry.status != .canceled, entry.notes?.isEmpty != false,
              entry.location?.isEmpty != false, entry.url == nil else {
            throw StudioProblem("De unieke afspraak of de exacte tijden zijn niet bevestigd.")
        }
        return entry
    }

    private static func reconcile(_ pending: Pending) async throws -> String {
        let fixture = pending.fixture
        let reader = EKEventStore()
        let event = try uniqueEvent(in: reader, fixture: fixture, calendarID: pending.calendarID, sourceID: pending.sourceID)
        guard event.calendarItemIdentifier == pending.itemID else {
            throw StudioProblem("De oorspronkelijke afspraak ontbreekt. Er wordt niets opnieuw aangemaakt.")
        }
        let arguments = String(decoding: try JSONEncoder().encode([
            "title": fixture.title, "start": fixture.start, "end": fixture.end
        ]), as: UTF8.self)
        _ = try StudioCalendar.add(arguments: arguments, calendarID: pending.calendarID, receipt: pending.receipt) {
            throw StudioProblem("De afspraak dreigde opnieuw te worden opgeslagen.")
        }
        let result: String
        do {
            let route = try await readCalendarUI(pending)
            result = "Agenda · \(fixture.title) via Toegankelijkheid zichtbaar · \(route)"
        } catch { result = "Geblokkeerd · " + error.localizedDescription }
        try await cleanUp(pending)
        return result
    }

    private static func cleanUp(_ pending: Pending) async throws {
        let store = EKEventStore()
        let calendar = try checkedCalendar(in: store, fixture: pending.fixture, id: pending.calendarID, source: pending.sourceID)
        // Removing a calendar also removes every item in it. EventKit truncates
        // predicates at four years. Check the entire civil range in smaller
        // slices, on a private store, never querying other calendars.
        let id = pending.calendarID
        let sourceID = pending.sourceID
        let name = pending.fixture.calendarName
        let itemID = pending.itemID
        let single = await Task.detached(priority: .utility) {
            let verifier = EKEventStore()
            guard let target = verifier.calendar(withIdentifier: id), target.title == name,
                  target.source?.sourceIdentifier == sourceID else { return false }
            var date = Date.distantPast
            var found = false
            let limit = Date(timeIntervalSince1970: 253_402_300_800) // 10000-01-01 UTC
            while date < limit {
                let next = min(limit, date.addingTimeInterval(1460 * 86400))
                let query = verifier.predicateForEvents(withStart: date, end: next, calendars: [target])
                for event in verifier.events(matching: query) {
                    guard event.calendarItemIdentifier == itemID else { return false }
                    found = true
                }
                date = next
            }
            return found
        }.value
        let current = try uniqueEvent(in: store, fixture: pending.fixture, calendarID: id, sourceID: sourceID)
        guard single, current.calendarItemIdentifier == itemID,
              calendar.title == name, calendar.source?.sourceIdentifier == sourceID else {
            throw StudioProblem("Proefagenda \(name) gewijzigd. Geen items verwijderd.")
        }
        try store.removeCalendar(calendar, commit: true)
    }

    private static func readCalendarUI(_ pending: Pending) async throws -> String {
        let app = try ComputerActions.installedApp(name: "Calendar")
        guard NativSystemPermissionController.hasAccessibilityAccess(),
              app.path == "/System/Applications/Calendar.app", Bundle(url: app)?.bundleIdentifier == "com.apple.iCal",
              !pending.itemID.isEmpty, pending.itemID.allSatisfy({ $0.isLetter || $0.isNumber || "-_:".contains($0) }) else {
            throw StudioProblem("Geen toegang tot het gecontroleerde Agenda-venster of de afspraaklink.")
        }
        let instant = pending.fixture.start.filter { $0 != ":" && $0 != "-" }
        guard let link = URL(string: "ical://ekevent/\(instant)/\(pending.itemID)?method=show&options=more") else {
            throw StudioProblem("De afspraaklink ontbreekt.")
        }
        for instance in NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.iCal") {
            let calendar = AXUIElementCreateApplication(instance.processIdentifier)
            if let window = child(calendar, kAXFocusedWindowAttribute) {
                try checkIdle(calendar, window: window)
            }
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.allowsRunningApplicationSubstitution = false
        let opened = try await NSWorkspace.shared.open([link], withApplicationAt: app, configuration: config)
        guard opened.bundleIdentifier == "com.apple.iCal", opened.bundleURL?.path == app.path else {
            throw ComputerActionError.stale
        }
        let pid = opened.processIdentifier
        let calendar = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(calendar, 0.3)
        let deadline = ContinuousClock.now + .seconds(5)
        var closedReleaseNotes = false
        repeat {
            try await Task.sleep(for: .milliseconds(300))
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { continue }
            if !closedReleaseNotes, let window = child(calendar, kAXFocusedWindowAttribute),
               try dismissReleaseNotes(calendar, window: window) {
                closedReleaseNotes = true
                try await Task.sleep(for: .milliseconds(500))
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                    throw ComputerActionError.stale
                }
                _ = try await NSWorkspace.shared.open([link], withApplicationAt: app, configuration: config)
                continue
            }
            if let window = child(calendar, kAXFocusedWindowAttribute),
               visibleSummary(pending.fixture.title, in: window),
               NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return "afspraaklink" }
        } while .now < deadline
        guard let window = child(calendar, kAXFocusedWindowAttribute) else { throw ComputerActionError.stale }
        try checkIdle(calendar, window: window)
        try await search(pending.fixture.title, in: window, app: calendar, pid: pid)
        return "zoekresultaat"
    }

    private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }

    private static func child(_ element: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = attribute(element, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    /// Only dismiss the Calendar release notes, never a permission dialog,
    /// account setup screen or an existing event editor.
    private static func dismissReleaseNotes(_ app: AXUIElement, window: AXUIElement) throws -> Bool {
        let items = children(window)
        guard items.count < 30, items.contains(where: {
            attribute($0, kAXRoleAttribute) as? String == "AXStaticText" &&
            ["Nieuw in Agenda", "What’s New in Calendar", "What's New in Calendar"]
                .contains(attribute($0, kAXValueAttribute) as? String ?? "")
        }) else { return false }
        try checkIdle(app, window: window)
        let buttons = items.filter {
            attribute($0, kAXRoleAttribute) as? String == "AXButton" &&
                attribute($0, kAXSubroleAttribute) == nil
        }
        guard items.allSatisfy({
            ["AXStaticText", "AXImage", "AXButton"].contains(attribute($0, kAXRoleAttribute) as? String ?? "")
        }), buttons.count == 1, let button = buttons.first,
           ["Ga door", "Continue"].contains(attribute(button, kAXTitleAttribute) as? String ?? ""),
           let focused = child(app, kAXFocusedWindowAttribute), CFEqual(focused, window),
           AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else {
            throw StudioProblem("Sluit het welkomstscherm van Agenda op deze Mac.")
        }
        return true
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        let values = attribute(element, kAXChildrenAttribute) as? [AnyObject] ?? []
        return values.prefix(100).compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }

    private static func searchControl(in window: AXUIElement) -> AXUIElement? {
        let bars = children(window).filter { attribute($0, kAXRoleAttribute) as? String == "AXToolbar" }
        guard bars.count == 1, let bar = bars.first else { return nil }
        let controls = children(bar)
        let candidates = controls + controls.filter { attribute($0, kAXRoleAttribute) as? String == "AXGroup" }.flatMap(children)
        let matches = candidates.filter { attribute($0, kAXSubroleAttribute) as? String == "AXSearchField" }
        return matches.count == 1 ? matches.first : nil
    }

    /// Do not navigate away from an edit, modal sheet or existing search.
    private static func checkIdle(_ app: AXUIElement, window: AXUIElement) throws {
        let blocked = StudioProblem("Agenda heeft een actief venster, bewerking of zoekopdracht. De proef laat die ongemoeid.")
        guard attribute(window, kAXSubroleAttribute) as? String == "AXStandardWindow",
              attribute(window, kAXModalAttribute) as? Bool == false,
              !children(window).contains(where: {
                  ["AXSheet", "AXPopover"].contains(attribute($0, kAXRoleAttribute) as? String ?? "")
              }) else { throw blocked }
        if let focus = child(app, kAXFocusedUIElementAttribute),
           ["AXTextField", "AXTextArea", "AXComboBox"].contains(attribute(focus, kAXRoleAttribute) as? String ?? "") {
            throw blocked
        }
        if let control = searchControl(in: window), attribute(control, kAXRoleAttribute) as? String != "AXButton",
           attribute(control, kAXValueAttribute) as? String != "" { throw blocked }
    }

    private static func search(_ title: String, in window: AXUIElement, app: AXUIElement, pid: pid_t) async throws {
        func current() -> Bool {
            guard NativSystemPermissionController.hasAccessibilityAccess(),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  let active = child(app, kAXFocusedWindowAttribute) else { return false }
            return CFEqual(window, active)
        }
        guard current(), let control = searchControl(in: window),
              attribute(control, kAXEnabledAttribute) as? Bool == true else {
            throw StudioProblem("De zoekfunctie in de knoppenbalk van Agenda is niet beschikbaar.")
        }
        // Tahoe can collapse the search field to a toolbar button with the
        // AXSearchField subrole. Never press a calendar entry or use keystrokes.
        if attribute(control, kAXRoleAttribute) as? String == "AXButton" {
            guard current(), AXUIElementPerformAction(control, kAXPressAction as CFString) == .success else {
                throw ComputerActionError.stale
            }
            for _ in 0..<20 {
                try await Task.sleep(for: .milliseconds(100))
                guard current() else { throw ComputerActionError.stale }
                if let field = searchControl(in: window), attribute(field, kAXRoleAttribute) as? String == "AXTextField" { break }
            }
        }
        var settable = DarwinBoolean(false)
        guard current(), let field = searchControl(in: window),
              attribute(field, kAXRoleAttribute) as? String == "AXTextField",
              attribute(field, kAXEnabledAttribute) as? Bool == true,
              AXUIElementIsAttributeSettable(field, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue,
              attribute(field, kAXValueAttribute) as? String == "",
              AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, title as CFString) == .success else {
            throw StudioProblem("Geen leeg bewerkbaar zoekveld in Agenda. Geen bestaande tekst vervangen.")
        }
        func ownsQuery() -> Bool {
            guard current(), let active = searchControl(in: window), CFEqual(active, field) else { return false }
            return attribute(field, kAXValueAttribute) as? String == title
        }
        defer {
            if ownsQuery() {
                _ = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString)
            }
        }
        guard ownsQuery() else { throw ComputerActionError.stale }
        _ = AXUIElementPerformAction(field, kAXConfirmAction as CFString)
        let deadline = ContinuousClock.now + .seconds(8)
        repeat {
            try await Task.sleep(for: .milliseconds(300))
            guard ownsQuery() else { throw ComputerActionError.stale }
            if visibleSummary(title, in: window, searching: true), ownsQuery() { return }
        } while .now < deadline
        throw StudioProblem("Geen zichtbare resultaatrij met de unieke afspraaktitel in Agenda.")
    }

    /// Exclude the toolbar, the query itself, suggestions and status labels.
    /// Never record a screenshot or other calendar text.
    private static func visibleSummary(_ expected: String, in window: AXUIElement, searching: Bool = false) -> Bool {
        let keys = ["AXHidden", "AXProtectedContent", "AXSubrole", "AXTitle", "AXDescription",
                    "AXVisibleChildren", "AXChildren", "AXRole"]
        var queue = [(window, false)]
        let deadline = ContinuousClock.now + .seconds(2)
        for _ in 0..<1400 {
            guard let (item, inResults) = queue.popLast(), ContinuousClock.now < deadline else { break }
            AXUIElementSetMessagingTimeout(item, 0.15)
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(item, keys as CFArray, [], &values) == .success,
                  let list = values as? [AnyObject], list.count == keys.count,
                  list[0] as? Bool != true, list[1] as? Bool != true,
                  !["AXSecureTextField", "AXSearchField"].contains(list[2] as? String ?? ""),
                  let role = list[7] as? String,
                  !["AXToolbar", "AXMenu", "AXMenuItem"].contains(role) else { continue }
            let result = inResults || ["AXGrid", "AXRow", "AXList", "AXCell"].contains(role)
            if (!searching || result), ["AXStaticText", "AXCell", "AXRow", "AXLayoutItem", "AXButton"].contains(role) {
                // Calendar adds the event time to the AX description in grid view.
                for label in [list[3], list[4]].compactMap({ $0 as? String }) {
                    if label.components(separatedBy: CharacterSet(charactersIn: ",·\n\t")).contains(where: {
                        $0.trimmingCharacters(in: .whitespacesAndNewlines) == expected
                    }) { return true }
                }
            }
            if (role == "AXStaticText" && (!searching || result)) || (!searching && ["AXTextField", "AXTextArea"].contains(role)) {
                var value: CFTypeRef?
                if AXUIElementCopyAttributeValue(item, kAXValueAttribute as CFString, &value) == .success,
                   value as? String == expected { return true }
            }
            if let children = (list[5] as? [AnyObject]) ?? (list[6] as? [AnyObject]) {
                for child in children.prefix(300) where CFGetTypeID(child) == AXUIElementGetTypeID() {
                    queue.append((child as! AXUIElement, result))
                }
            }
        }
        return false
    }
}
#endif
