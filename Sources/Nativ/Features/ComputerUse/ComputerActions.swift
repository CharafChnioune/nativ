import AppKit
import WebKit

struct ComputerCommand: Codable, Equatable, Sendable {
    let action: String
    let target: String?
    let text: String?

    init(action: String, target: String? = nil, text: String? = nil) {
        self.action = action
        self.target = target
        self.text = text
    }

    static let actions = ["open_app", "press", "click", "menu", "focus", "type", "key", "scroll_up", "scroll_down", "navigate"]

    var normalized: ComputerCommand {
        action == "click" ? .init(action: "press", target: target, text: text) : self
    }
}

enum ComputerActionError: LocalizedError {
    case unavailable, stale, blocked, invalid, failed, noApp

    var errorDescription: String? {
        switch self {
        case .unavailable: String(localized: "Bring an app window or an Amsi browser tab to the front and try again.")
        case .stale: String(localized: "The target changed. Check the window and request a new action.")
        case .blocked: String(localized: "This app, page or control needs your direct input.")
        case .invalid: String(localized: "Choose an available action and a target from the current window.")
        case .failed: String(localized: "The app did not confirm the action. Check the window before trying again.")
        case .noApp: String(localized: "No unique installed app matched that name.")
        }
    }
}

enum ComputerSafety {
    /// Only open_app may also allow an explicitly verified departing process.
    static func allowedForeground(_ current: pid_t?, host: pid_t, target: pid_t, departing: pid_t? = nil) -> Bool {
        guard let current else { return false }
        return current == host || current == target || current == departing
    }

    static func plain(_ value: String, limit: Int) -> Bool {
        guard value.utf8.count <= limit, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            let properties = scalar.properties
            if properties.isBidiControl || properties.isDefaultIgnorableCodePoint { return false }
            switch properties.generalCategory {
            case .format, .control, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: return false
            case .spaceSeparator: return scalar == " "
            default: return true
            }
        }
    }

    /// Isolate ordinary right-to-left labels from the trusted verb and control ID.
    static func isolated(_ string: String) -> String { "\u{2068}" + string + "\u{2069}" }

    static func sensitive(_ value: String) -> Bool {
        let compact = value.lowercased().filter { $0.isLetter || $0.isNumber }
        let restricted = [
            "password", "wachtwoord", "passcode", "pincode", "passkey", "toegangscode", "sleutelhanger",
            "keychain", "inloggen", "aanmelden", "login", "signin", "authenticat", "securitycode",
            "beveiligingscode", "verificationcode", "verificatiecode", "onetime", "creditcard", "cardnumber",
            "kaartnummer", "betaalkaart", "privatekey", "apikey", "accesskey", "accesstoken", "recoverykey",
            "secret", "bearer", "terminal", "shell", "scripteditor", "console", "runcommand", "javascript",
        ]
        return restricted.contains(where: { compact.contains($0) }) ||
            value.range(of: #"(?i)(?:\b(?:pin|otp|mfa|2fa|cvv|cvc|iban|auth|token|cc-[a-z]+)\b|[\w.+-]+@[\w.-]+\.[a-z]+|\d(?:[\s-]*\d){5,}|[a-z0-9_=-]{32,})"#, options: .regularExpression) != nil
    }

    /// macOS inserts discretionary hyphens into localized names such as
    /// "Reken\u{00AD}machine". Strip only that layout hint from OS metadata.
    static func appName(_ name: String) -> String {
        name.replacingOccurrences(of: "\u{00AD}", with: "")
    }

    static func appAllowed(_ name: String, identifier: String) -> Bool {
        guard plain(name, limit: 120), !identifier.isEmpty, !sensitive(name + " " + identifier) else { return false }
        let id = (name + identifier).lowercased().filter { $0.isLetter || $0.isNumber }
        return !["iterm", "devwarp", "ghostty", "wezterm", "alacritty", "kitty", "powershell", "hyperterm", "tabby",
                 "bitwarden", "keepass", "dashlane", "securityagent", "loginwindow", "authorization",
                 "systempreferences", "systemsettings", "automator", "shortcuts", "xcode", "vscode",
                 "visualstudiocode", "jetbrains", "cursor", "codex", "raycast", "remotedesktop",
                 "screensharing", "scriptmenu", "applescript", "workflow", "wallet"].contains(where: id.contains)
    }

    static func launchName(_ value: String) -> Bool {
        plain(value, limit: 100) &&
            value == value.trimmingCharacters(in: .whitespaces) &&
            value.first?.isLetter == true && value.allSatisfy { $0.isLetter || $0.isNumber || " -+".contains($0) }
    }

    static func allowedMenu(_ label: String) -> Bool {
        guard plain(label, limit: 130), !sensitive(label) else { return false }
        let words = label.lowercased().filter(\.isLetter)
        return !["apple", "services", "voorzieningen", "paste", "plak", "script", "run", "voeruit",
                 "openrecent", "openrecentebestanden", "showclipboard", "toonklembord"].contains(where: words.hasPrefix)
    }

    static func navigationURL(_ value: String) throws -> URL {
        guard plain(value, limit: 512), let decoded = value.removingPercentEncoding, plain(decoded, limit: 512),
              let url = try? ChatWorkState.webURL(value),
              url.scheme?.lowercased() == "https", url.port == nil,
              let host = url.host, host.contains("."), host.last?.isLetter == true, !host.lowercased().hasSuffix(".local"),
              !sensitive(decoded) else { throw ComputerActionError.blocked }
        return url
    }
}

struct ComputerControl: Sendable {
    let id: String
    let label: String
    let actions: [String]
    var keys: [String] = []
}

struct ComputerScene: Sendable {
    var title: String
    var controls: [ComputerControl] = []
    var windowID: CGWindowID?

    var description: String {
        ([title] + controls.map {
            let keys = $0.keys.isEmpty ? "" : " keys=\($0.keys.joined(separator: ","))"
            return "\($0.id) [\($0.actions.joined(separator: ","))]\(keys) \($0.label)"
        }).joined(separator: "\n")
    }

    func review(_ request: ComputerCommand) throws -> String {
        let command = request.normalized
        guard let control = controls.first(where: { $0.id == command.target }),
              control.actions.contains(command.action) else { throw ComputerActionError.invalid }
        let target = "\(ComputerSafety.isolated(title)) · \(ComputerSafety.isolated(control.label)) [\(control.id)]"
        if command.action == "key" {
            guard let key = command.text, control.keys.contains(key) else { throw ComputerActionError.invalid }
            return String(localized: "Press") + " \(key) • \(target)"
        }
        if command.action == "type" {
            guard let text = command.text, ComputerSafety.plain(text, limit: 512),
                  !ComputerSafety.sensitive(text) else { throw ComputerActionError.blocked }
            return String(localized: "Insert text") + " • \(target)\n“\(ComputerSafety.isolated(text))”"
        }
        guard command.text == nil else { throw ComputerActionError.invalid }
        let verb: String
        switch command.action {
        case "press": verb = String(localized: "Press")
        case "menu": verb = String(localized: "Inspect menu")
        case "focus": verb = String(localized: "Focus")
        case "scroll_down": verb = String(localized: "Scroll down")
        case "scroll_up": verb = String(localized: "Scroll up")
        default: throw ComputerActionError.invalid
        }
        return "\(verb) • \(target)"
    }
}

@MainActor
final class ComputerActions {
    /// Remember only the most recent other app, never its window titles or contents.
    @MainActor private final class RecentApplication: NSObject {
        static let shared = RecentApplication()
        private(set) var last: NSRunningApplication?
        private(set) var revision = UUID()

        private override init() {
            super.init()
            let workspace = NSWorkspace.shared
            workspace.notificationCenter.addObserver(self, selector: #selector(activated),
                                                      name: NSWorkspace.didActivateApplicationNotification, object: nil)
            remember(workspace.frontmostApplication)
        }

        @objc private func activated(_ note: Notification) {
            remember(note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
        }

        private func remember(_ candidate: NSRunningApplication?) {
            guard candidate?.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            revision = UUID()
            last = candidate
        }
    }

    static func trackApplications() { _ = RecentApplication.shared }

    private let browser: ChatWorkBrowser?
    private var native: ComputerAccessibility?
    private var scene: ComputerScene?
    private var app: NSRunningApplication?
    private var pid: pid_t? { app?.processIdentifier }
    private var browserIdentity: ComputerBrowserPage.Identity?
    private var navigation: URL?
    private var revision = UUID()
    private var page: ComputerBrowserPage?
    private var reviewed: ComputerCommand?
    private var application: URL?
    private var running: NSRunningApplication?
    private var previous: (app: NSRunningApplication, revision: UUID)?
    private var foreground: pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    private var hostPID: pid_t { ProcessInfo.processInfo.processIdentifier }

    init(browser: ChatWorkBrowser? = nil) { self.browser = browser }

    func bindPreviousApplication() async throws -> String {
        try Task.checkCancellation()
        let recent = RecentApplication.shared
        guard browser == nil, app == nil || pid == hostPID, foreground == hostPID,
              let candidate = recent.last, !candidate.isTerminated, candidate.activationPolicy == .regular,
              let name = candidate.localizedName.map(ComputerSafety.appName), ComputerSafety.appAllowed(name, identifier: candidate.bundleIdentifier ?? "")
        else { throw ComputerActionError.unavailable }
        reviewed = nil
        previous = (candidate, recent.revision)
        return name
    }

    /// Only call after the user approved inspecting the named application.
    func inspectPreviousApplication() async throws -> String {
        guard let candidate = previous else { throw ComputerActionError.stale }
        previous = nil
        guard RecentApplication.shared.revision == candidate.revision, foreground == hostPID else {
            throw ComputerActionError.stale
        }
        try await returnToTarget(candidate.app)
        try bindApplication(candidate.app)
        return try await observe()
    }

    /// Chat starts without access to any other app. Only an approved open_app
    /// request binds an external process, including one that is already running.
    func bindTarget() async throws {
        try Task.checkCancellation()
        guard app == nil, browserIdentity == nil else { throw ComputerActionError.stale }
        if let browser {
            browserIdentity = try await ComputerBrowserPage.identify(browser)
        } else {
            app = .current
        }
    }

    /// Opening a verified process and reading its first window are distinct.
    /// Record the process before AX is ready so a delayed window cannot turn a
    /// successful launch into a failed tool call or retarget inspect to Amsi.
    private func bindApplication(_ front: NSRunningApplication) throws {
        try Task.checkCancellation()
        guard front.processIdentifier != hostPID, !front.isTerminated,
              ComputerSafety.appAllowed(ComputerSafety.appName(front.localizedName ?? ""), identifier: front.bundleIdentifier ?? "") else {
            throw ComputerActionError.blocked
        }
        app = front
        native = nil
    }

    /// During activation the workspace may briefly return nil or show the
    /// source while AX still considers the destination inactive. Wait only
    /// across that transition. A third process invalidates the action.
    static func waitForActivation(host: pid_t, target: pid_t, departing: pid_t?,
                                  current: () -> pid_t?, ready: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            try Task.checkCancellation()
            if let pid = current() {
                guard ComputerSafety.allowedForeground(pid, host: host, target: target, departing: departing) else {
                    throw ComputerActionError.stale
                }
                if pid == target, await ready(), current() == target { return }
            }
            try await Task.sleep(for: .milliseconds(40))
        } while ContinuousClock.now < deadline
        throw ComputerActionError.unavailable
    }

    private func returnToTarget(_ target: NSRunningApplication, departing: NSRunningApplication? = nil,
                                reader: ComputerAccessibility? = nil) async throws {
        try Task.checkCancellation()
        guard !target.isTerminated else { throw ComputerActionError.stale }
        let process = target.processIdentifier
        if foreground == hostPID {
            NSApplication.shared.yieldActivation(to: target)
            _ = target.activate(from: .current, options: [])
        }
        let source = departing?.isTerminated == false ? departing?.processIdentifier : nil
        try await Self.waitForActivation(host: hostPID, target: process, departing: source,
            current: { self.foreground }, ready: {
                guard let reader else { return true }
                return await reader.isFrontmost(pid: process)
            })
        guard !target.isTerminated else { throw ComputerActionError.stale }
    }

    private func launch(_ name: String) async throws {
        guard let application, try Self.installedApp(name: name) == application,
              let identifier = Bundle(url: application)?.bundleIdentifier,
              identifier != Bundle.main.bundleIdentifier else { throw ComputerActionError.stale }
        let active = try Self.runningApp(at: application)
        guard running?.isTerminated != true, running?.processIdentifier == active?.processIdentifier else {
            throw ComputerActionError.stale
        }
        if let active, foreground == active.processIdentifier {
            try bindApplication(active)
            return
        }
        // Full Access may leave the last app in front between two open_app calls.
        // Only accept that source after rechecking the bound process and window.
        let departing: NSRunningApplication?
        if foreground == hostPID {
            departing = nil
        } else {
            try await validateTarget()
            guard let app, foreground == app.processIdentifier else { throw ComputerActionError.stale }
            departing = app
        }
        guard foreground == (departing?.processIdentifier ?? hostPID) else {
            throw ComputerActionError.stale
        }
        try Task.checkCancellation()
        let opened: NSRunningApplication
        if let active, departing == nil || departing?.processIdentifier == active.processIdentifier {
            try await returnToTarget(active)
            opened = active
        } else {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.allowsRunningApplicationSubstitution = false
            opened = try await NSWorkspace.shared.openApplication(at: application, configuration: configuration)
            guard opened.bundleURL?.resolvingSymlinksInPath().path == application.resolvingSymlinksInPath().path,
                  opened.bundleIdentifier == identifier, active?.isTerminated != true,
                  active == nil || active?.processIdentifier == opened.processIdentifier else { throw ComputerActionError.stale }
            try await returnToTarget(opened, departing: departing)
        }
        try bindApplication(opened)
    }

    private static func runningApp(at url: URL) throws -> NSRunningApplication? {
        guard let identifier = Bundle(url: url)?.bundleIdentifier else { throw ComputerActionError.noApp }
        let candidates = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).filter { !$0.isTerminated }
        if candidates.isEmpty { return nil }
        guard candidates.count == 1, let app = candidates.first, app.activationPolicy == .regular,
              app.bundleURL?.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path else {
            throw ComputerActionError.noApp
        }
        return app
    }

    func validateTarget() async throws {
        try Task.checkCancellation()
        if let browser {
            guard let bound = browserIdentity else { throw ComputerActionError.stale }
            if let navigation { try await bound.waitForNavigation(to: navigation, in: browser) }
            let current = try await ComputerBrowserPage.identify(browser)
            guard bound.matches(current, navigation: navigation) else { throw ComputerActionError.stale }
            navigation = nil
            browserIdentity = current
        } else {
            guard let app, let pid, !app.isTerminated else { throw ComputerActionError.stale }
            guard ComputerSafety.allowedForeground(foreground, host: hostPID, target: pid) else { throw ComputerActionError.stale }
            try await native?.validate(pid: pid, allowingChat: foreground == hostPID)
            guard !app.isTerminated, ComputerSafety.allowedForeground(foreground, host: hostPID, target: pid) else {
                throw ComputerActionError.stale
            }
        }
        try Task.checkCancellation()
    }

    static func visibleBrowser(in chat: ChatViewModel) -> ChatWorkBrowser? {
        guard chat.workState.isVisible, let session = chat.currentSessionID,
              let item = chat.workState.selectedItem, item.resolvedKind == .website,
              let browser = chat.workBrowsers.existingBrowser(itemID: item.id, sessionID: session),
              ComputerBrowserPage.visible(browser) else { return nil }
        return browser
    }

    var windowID: CGWindowID? {
        guard let pid, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        return scene?.windowID
    }

    /// Re-scan after asynchronous screen capture. A different window or a newly
    /// protected field in the same process invalidates the image.
    func validatedWindowID() async throws -> CGWindowID {
        guard let id = windowID, let pid, NativSystemPermissionController.hasAccessibilityAccess() else {
            throw ComputerActionError.stale
        }
        try await validateTarget()
        let reader = ComputerAccessibility()
        try await reader.bind(pid: pid)
        let current = try await reader.observe(pid: pid, title: "")
        try await validateTarget()
        guard current.windowID == id, windowID == id else { throw ComputerActionError.stale }
        return id
    }

    func observe() async throws -> String {
        let id = UUID()
        revision = id
        reviewed = nil
        application = nil
        running = nil
        scene = nil
        page = nil
        try await validateTarget()
        if let browser {
            guard let browserIdentity else { throw ComputerActionError.stale }
            let capture = try await ComputerBrowserPage.observe(browser, boundTo: browserIdentity)
            guard revision == id else { throw ComputerActionError.stale }
            page = capture
            scene = capture.scene
            return capture.scene.description
        }
        guard let app, let pid else { throw ComputerActionError.stale }
        if pid != hostPID, native == nil, NativSystemPermissionController.hasAccessibilityAccess() {
            let reader = ComputerAccessibility()
            try await returnToTarget(app, reader: reader)
            try await reader.bind(pid: pid)
            guard !app.isTerminated, foreground == pid, revision == id else { throw ComputerActionError.stale }
            native = reader
        }
        let snapshot: ComputerScene
        if let native {
            snapshot = try await native.observe(pid: pid, title: ComputerSafety.appName(app.localizedName ?? ""), allowingChat: foreground == hostPID)
        } else {
            let message = pid == hostPID
                ? "No target selected. Use open_app by installed name to select a Mac app, even if running."
                : "App opened. No Accessibility permission. Ask the user to enable Amsi Nativ in System Settings > Privacy & Security > Accessibility, then call open_app again. Do not retry other actions."
            snapshot = ComputerScene(title: message)
        }
        try await validateTarget()
        guard revision == id else { throw ComputerActionError.stale }
        scene = snapshot
        return snapshot.description + "\nMac: open_app by installed name."
    }

    func proposal(for command: ComputerCommand) throws -> String {
        previous = nil
        reviewed = nil
        application = nil
        running = nil
        let summary: String
        switch command.action {
        case "open_app":
            guard app != nil, browser == nil else { throw ComputerActionError.stale }
            guard let name = command.target, command.text == nil,
                  ComputerSafety.launchName(name) else { throw ComputerActionError.invalid }
            let url = try Self.installedApp(name: name)
            running = try Self.runningApp(at: url)
            application = url
            summary = String(localized: "Open app") + " • \(ComputerSafety.isolated(url.path))"
        case "navigate":
            guard let host = browserIdentity?.url.host, browser != nil, let address = command.target, command.text == nil else {
                throw ComputerActionError.invalid
            }
            summary = String(localized: "Navigate") + " • Amsi browser · \(host)\n\(try ComputerSafety.navigationURL(address).absoluteString)"
        default:
            guard let scene else { throw ComputerActionError.stale }
            summary = try scene.review(command)
        }
        reviewed = command
        return summary
    }

    /// Full Access executes after preflight. Other modes wait for chat approval.
    /// In either case only the exact, preflighted command is accepted once.
    func execute(_ request: ComputerCommand) async throws -> String {
        let review = reviewed
        reviewed = nil
        scene = nil
        guard review == request, let target = request.target else { throw ComputerActionError.stale }
        let command = request.normalized
        if command.action == "open_app" {
            try Task.checkCancellation()
            try await launch(target)
            return String(localized: "Open app") + " • " + target
        }
        try await validateTarget()
        if let browser {
            if command.action == "navigate" {
                let destination = try ComputerSafety.navigationURL(target)
                try browser.navigate(destination.absoluteString)
                navigation = destination
                return String(localized: "Navigate") + " • " + destination.absoluteString
            }
            guard let page else { throw ComputerActionError.stale }
            navigation = try await page.perform(command, in: browser)
        } else {
            guard let native, let app, let pid, NativSystemPermissionController.hasAccessibilityAccess() else {
                throw ComputerActionError.blocked
            }
            try await native.checkTarget(command, pid: pid, allowingChat: foreground == hostPID)
            try await returnToTarget(app, reader: native)
            try await native.perform(command, pid: pid)
        }
        return String(localized: "Action sent. Check the result in the app.")
    }

    static func installedApp(name: String) throws -> URL {
        guard ComputerSafety.launchName(name) else { throw ComputerActionError.invalid }
        let aliases = ["rekenmachine": "Calculator", "notities": "Notes", "teksteditor": "TextEdit",
                       "agenda": "Calendar", "voorvertoning": "Preview", "herinneringen": "Reminders",
                       "muziek": "Music", "berichten": "Messages", "contacten": "Contacts"]
        let lookup = aliases[name.lowercased()] ?? name
        let manager = FileManager.default
        var matches: Set<URL> = []
        for path in ["/Applications", "/System/Applications", "/Applications/Utilities", "/System/Applications/Utilities", "/System/Library/CoreServices"] {
            let root = URL(fileURLWithPath: path, isDirectory: true)
            let apps = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isHiddenKey])
            for url in apps ?? [] where url.pathExtension == "app" {
                let base = url.deletingPathExtension().lastPathComponent
                let localized = ComputerSafety.appName(manager.displayName(atPath: url.path))
                guard [base, localized].contains(where: { $0.caseInsensitiveCompare(lookup) == .orderedSame }) else { continue }
                let resolved = url.resolvingSymlinksInPath()
                // Safari ships as a hidden link to the system cryptex. Finder uses FNDR, not APPL.
                let nativeSafari = url.path == "/Applications/Safari.app" &&
                    resolved == URL(fileURLWithPath: "/System/Cryptexes/App/System/Applications/Safari.app").resolvingSymlinksInPath()
                let finder = url.path == "/System/Library/CoreServices/Finder.app"
                guard nativeSafari || (resolved.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL
                      && (try? url.resourceValues(forKeys: [.isHiddenKey]).isHidden) == false),
                      let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
                      path != "/System/Library/CoreServices" || (finder && id == "com.apple.finder"),
                      bundle.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool != true,
                      bundle.object(forInfoDictionaryKey: "CFBundlePackageType") as? String == (finder ? "FNDR" : "APPL"),
                      ComputerSafety.appAllowed(base, identifier: id) else { continue }
                matches.insert(url)
            }
        }
        guard matches.count == 1, let url = matches.first else { throw ComputerActionError.noApp }
        return url
    }
}
