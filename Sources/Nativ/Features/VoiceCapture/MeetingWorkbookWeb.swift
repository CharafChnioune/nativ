import AppKit

/// Works on an action list on SharePoint in a Chrome window on Amsi's own screen, with the user's own session there.
/// The app decides every key. No model steers here, so the shared list gets exactly the cells the user was shown.
@MainActor
enum MeetingWorkbookWeb {
    /// Until the first trial on a copy of a list has passed, the SharePoint route is offered only with this switch on:
    /// `defaults write io.github.charafchnioune.nativ amsi.actions.sharePointTrial -bool YES`.
    static var offered: Bool { UserDefaults.standard.bool(forKey: "amsi.actions.sharePointTrial") }

    private static let hands = AmsiHands()

    private static func open(_ address: URL) async throws -> (pid: pid_t, area: CGRect) {
        guard NativSystemPermissionController.hasAccessibilityAccess() else {
            throw DocumentProblem(String(localized: "Amsi Lab needs the Accessibility permission to work in its own window. Allow it in System Settings > Privacy & Security > Accessibility."))
        }
        let area = try await AmsiDisplay.shared.open()
        let opened = try await hands.open(AmsiSafety.app(named: "Google Chrome"), document: address, into: area)
        guard opened.result.hasSuffix("on this screen") else {
            throw DocumentProblem(String(localized: "Chrome did not open a window on Amsi's screen."))
        }
        return (opened.pid, area)
    }

    /// Closes the Chrome window Amsi worked in. Left open, the workbook would show the user as present to colleagues.
    static func close() async {
        guard let area = AmsiDisplay.shared.bounds else { return }
        for chrome in NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome") {
            await hands.closeWindows(chrome.processIdentifier, in: area)
        }
    }

    /// Fetches the file as it is now. Chrome saves it in Downloads; the copy is read from there and moved to the Trash.
    static func download(_ address: URL) async throws -> (data: Data, name: String) {
        let started = Date().addingTimeInterval(-1)
        // A link that names the file gets only that file: the user may be downloading another workbook just now.
        let name = address.pathExtension.lowercased() == "xlsx" ? address.deletingPathExtension().lastPathComponent : ""
        _ = try await open(MeetingWorkbook.downloadAddress(address))
        for _ in 0..<120 {
            try await Task.sleep(for: .milliseconds(500))
            // Off the main thread: the first look into Downloads can wait for the user's answer to macOS.
            if let file = await Task.detached(operation: { arrived(named: name, since: started) }).value { return file }
        }
        throw DocumentProblem(String(localized: "The file did not arrive from SharePoint. Check that you are signed in there in Chrome."))
    }

    private nonisolated static func arrived(named name: String, since started: Date) -> (data: Data, name: String)? {
        let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for file in files where file.pathExtension.lowercased() == "xlsx" && file.lastPathComponent.hasPrefix(name) {
            guard let made = try? file.resourceValues(forKeys: [.creationDateKey]).creationDate, made >= started,
                  let data = try? Data(contentsOf: file), (try? MeetingWorkbook.tabs(of: data)) != nil else { continue }
            try? FileManager.default.trashItem(at: file, resultingItemURL: nil)
            // Chrome numbers a name it already has in Downloads: "list (2).xlsx" is "list.xlsx".
            return (data, file.lastPathComponent.replacingOccurrences(
                of: #" \(\d+\)(?=\.xlsx$)"#, with: "", options: [.regularExpression, .caseInsensitive]))
        }
        return nil
    }

    /// Types the cells into the workbook in Excel for the web.
    static func type(_ cells: [TemplateCell], on sheet: String, at address: URL, named name: String) async throws {
        // The tab's name is typed as keys, and it comes from the file: a name Excel would refuse is not typed at all.
        guard MeetingWorkbook.typable(sheet) else {
            throw DocumentProblem(String(localized: "The name of the tab cannot be typed safely. Rename the tab in Excel, then link the file again."))
        }
        let (pid, area) = try await open(address)
        // The user watches the typing in the window on Amsi's screen, and its Pause and Stop hold here too.
        AmsiScreen.shared.stopped = false
        AmsiScreen.shared.paused = false
        AmsiScreen.shared.target = pid
        AmsiScreen.shared.show()
        // The grid takes keys once the workbook is on screen: its name is in the window's title then. A sign-in page
        // never gets that title, so nothing is typed there.
        // The start of the name: a window title is listed up to 60 characters.
        let stem = String((name as NSString).deletingPathExtension.lowercased().prefix(40))
        var shown = false
        for _ in 0..<90 where !shown {
            try await Task.sleep(for: .seconds(1))
            shown = await hands.controls(in: area).windows.contains { $0.lowercased().contains(stem) }
        }
        guard shown else {
            throw DocumentProblem(String(localized: "The workbook did not open in Amsi's window. Sign in to SharePoint in Chrome, then update again."))
        }
        try await Task.sleep(for: .seconds(5))
        for cell in cells {
            // Between two cells, never inside one: a cell half typed would stay open in the workbook.
            while AmsiScreen.shared.paused, !AmsiScreen.shared.stopped { try await Task.sleep(for: .milliseconds(300)) }
            guard !AmsiScreen.shared.stopped else {
                throw DocumentProblem(String(localized: "Stopped. What was typed so far is in the file. Update the list again for the rest."))
            }
            for stroke in MeetingWorkbook.strokes(for: cell, sheet: sheet) {
                try await hands.aimKeys(pid, in: area)
                // The address bar has the keys: what is typed there goes to a search engine, so nothing more is typed.
                guard await !hands.typesIntoBrowserField(pid) else {
                    throw DocumentProblem(String(localized: "The keys did not go to the workbook. Nothing more was typed. Look at the list on SharePoint, then update again."))
                }
                switch stroke {
                case .key(let combo): try await hands.key(combo, pid: pid)
                case .text(let text): try await hands.type(text, pid: pid)
                }
                try await Task.sleep(for: .milliseconds(450))
            }
        }
        // Excel for the web saves by itself, a moment after the last key.
        try await Task.sleep(for: .seconds(6))
    }
}
