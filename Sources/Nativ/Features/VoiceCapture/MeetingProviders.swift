import Foundation

/// How one kind of meeting window is read. Parsers are pure functions over a copied
/// accessibility tree: no parser here has been confirmed against every app version or
/// language, so each one prefers structure (roles, DOM classes, ids) over visible text
/// and reports less rather than guessing.
struct MeetingProvider: Sendable {
    let id: String
    /// Seconds between looks.
    let period: Double
    /// How long this app's speaking marker typically trails the voice.
    let markerLag: Double
    /// False for apps Nativ has no reader for: only the screen fallback can name speakers there.
    let readsAccessibility: Bool
    /// Whether speaking is signalled through DOM classes, which some browsers only expose on request.
    let needsDOMClasses: Bool
    let parse: @Sendable (MeetingAXNode) -> MeetingReading
    /// Elements worth re-reading between full looks: participants and captions.
    let isFocus: @Sendable (MeetingAXNode) -> Bool

    static let teamsWeb = MeetingProvider(
        id: "teams.web", period: 0.5, markerLag: 0.3, readsAccessibility: true, needsDOMClasses: true,
        parse: MeetingParsers.teams,
        isFocus: { MeetingParsers.teamsTileName($0) != nil || MeetingCaptionParser.isRegion($0) })
    // Meet's speaking marker is not known yet, so there are no classes worth asking the browser for.
    static let meetWeb = MeetingProvider(
        id: "meet.web", period: 1, markerLag: 0.5, readsAccessibility: true, needsDOMClasses: false,
        parse: MeetingParsers.meet,
        isFocus: { MeetingParsers.isParticipantList($0) || MeetingCaptionParser.isRegion($0) })
    static let generic = MeetingProvider(
        id: "generic", period: 1, markerLag: 0.8, readsAccessibility: false, needsDOMClasses: false,
        parse: { _ in MeetingReading(inMeeting: true, hasSpeakingMarker: false) }, isFocus: { _ in false })

    static func named(_ id: String) -> MeetingProvider? {
        [teamsWeb, meetWeb, generic].first { $0.id == id }
    }
}

/// Visible words the parsers look for, English and Dutch together. A meeting app's
/// language can differ from the Mac's, so every list is matched as a whole.
enum MeetingStrings {
    static let teamsSelfTilePrefixes = ["myself video", "myself", "mijn video", "ikzelf"]
    static let captionRegions = ["captions", "live captions", "closed captions", "ondertiteling", "ondertitels",
                                 "liveondertiteling", "live-ondertiteling", "live ondertiteling"]
    static let participantLists = ["participants", "people", "in call", "in this call", "in the meeting", "contributors",
                                   "deelnemers", "personen", "in gesprek", "in dit gesprek", "in de vergadering", "bijdragers"]
    static let leaveCall = ["leave call", "leave", "hang up", "end call", "oproep verlaten", "gesprek verlaten",
                            "verlaten", "ophangen", "oproep beëindigen"]

    static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func matches(_ text: String?, anyOf words: [String]) -> Bool {
        guard let text else { return false }
        let value = folded(text)
        return words.contains { value == folded($0) }
    }

    static func hasPrefix(_ text: String?, anyOf words: [String]) -> Bool {
        guard let text else { return false }
        let value = folded(text)
        return words.contains { value.hasPrefix(folded($0)) }
    }
}

enum MeetingParsers {
    // MARK: Microsoft Teams (web app; the desktop app shows the same page)

    static let teamsSpeakingClass = "vdi-frame-occlusion"

    /// A participant tile is a menu item or image whose label begins with the name shown inside it.
    static func teamsTileName(_ node: MeetingAXNode) -> String? {
        guard node.role == "AXMenuItem" || node.role == "AXImage", let label = node.label, !label.isEmpty else { return nil }
        // The inner text keeps "Jansen, Sarah" whole; a label cut at its first comma would not.
        return node.texts.first { text in text.count >= 2 && text.count <= 80 && label.hasPrefix(text) }
    }

    static func teams(_ root: MeetingAXNode) -> MeetingReading {
        var reading = MeetingReading()
        var sawClasses = false
        root.walk { node in
            // Some browsers answer with an empty list for every element until asked for more.
            if node.classes?.isEmpty == false { sawClasses = true }
            if MeetingStrings.hasPrefix(node.label, anyOf: MeetingStrings.teamsSelfTilePrefixes),
               node.role == "AXMenuItem" || node.role == "AXImage" {
                reading.inMeeting = true
                return false
            }
            guard let name = teamsTileName(node) else { return true }
            reading.inMeeting = true
            if !reading.roster.contains(name) { reading.roster.append(name) }
            // The frame around a speaking participant is a direct child carrying this class.
            if node.children?.contains(where: { $0.hasClass(teamsSpeakingClass) }) == true {
                reading.speaking.append(name)
            }
            if node.children?.contains(where: { $0.classes?.isEmpty == false }) == true { sawClasses = true }
            return false
        }
        if root.first(where: { $0.id == "hangup-button" }) != nil { reading.inMeeting = true }
        reading.hasSpeakingMarker = sawClasses
        reading.captions = MeetingCaptionParser.captions(in: root)
        if !reading.captions.isEmpty { reading.inMeeting = true }
        return reading
    }

    // MARK: Google Meet

    /// Class names Meet puts on a speaking tile are not known yet. Until a saved
    /// meeting window supplies them this stays empty and Meet yields names and captions only.
    static let meetSpeakingClasses: [String] = []

    static func isParticipantList(_ node: MeetingAXNode) -> Bool {
        node.role == "AXList" && MeetingStrings.matches(node.text, anyOf: MeetingStrings.participantLists)
    }

    static func meet(_ root: MeetingAXNode) -> MeetingReading {
        var reading = MeetingReading(hasSpeakingMarker: !meetSpeakingClasses.isEmpty)
        if root.first(where: { $0.role == "AXButton" && MeetingStrings.matches($0.text, anyOf: MeetingStrings.leaveCall) }) != nil {
            reading.inMeeting = true
        }
        // The People panel, when open, lists every participant as a row labelled with the name.
        for list in root.all(where: isParticipantList) {
            for row in list.children ?? [] {
                guard let name = row.label ?? row.title ?? row.texts.first, !name.isEmpty else { continue }
                if !reading.roster.contains(name) { reading.roster.append(name) }
                if !meetSpeakingClasses.isEmpty,
                   row.first(where: { node in meetSpeakingClasses.contains { node.hasClass($0) } }) != nil {
                    reading.speaking.append(name)
                }
            }
        }
        reading.captions = MeetingCaptionParser.captions(in: root)
        if !reading.roster.isEmpty || !reading.captions.isEmpty { reading.inMeeting = true }
        return reading
    }
}

/// Reads a meeting app's own live captions: every line names its speaker.
enum MeetingCaptionParser {
    /// Captions are only read from a region the page itself labels as captions.
    /// A chat panel has the same shape, and a chat author is not a speaker.
    static func isRegion(_ node: MeetingAXNode) -> Bool {
        guard node.role != "AXButton", node.role != "AXCheckBox", node.role != "AXMenuItem",
              node.role != "AXStaticText", node.children?.isEmpty == false else { return false }
        return MeetingStrings.matches(node.label, anyOf: MeetingStrings.captionRegions)
            || MeetingStrings.matches(node.title, anyOf: MeetingStrings.captionRegions)
            || node.id.map { MeetingStrings.folded($0).contains("caption") } == true
            || node.hasClass(containing: "closed-caption")
    }

    static func region(in root: MeetingAXNode) -> MeetingAXNode? {
        root.first(where: isRegion)
    }

    static func captions(in root: MeetingAXNode) -> [MeetingReading.Caption] {
        guard let region = region(in: root) else { return [] }
        return rows(of: region).compactMap(caption)
    }

    /// The repeated elements of a list, however deeply the page wraps them.
    static func rows(of region: MeetingAXNode) -> [MeetingAXNode] {
        var node = region
        for _ in 0..<16 {
            let parts = (node.children ?? []).filter { !$0.texts.isEmpty }
            if parts.isEmpty { return [] }
            if parts.count == 1, !parts[0].isText {
                node = parts[0]
                continue
            }
            // Parts that each hold a name and a text are the rows. Otherwise this element
            // is a single row and its parts are the name and the text.
            let lines = parts.filter { $0.texts.count >= 2 || avatarName(in: $0) != nil }
            return lines.count * 2 >= parts.count ? lines : [node]
        }
        return []
    }

    private static func avatarName(in row: MeetingAXNode) -> String? {
        row.first { $0.role == "AXImage" && $0.text.map(looksLikeName) == true }?.text
    }

    /// A caption sentence is also "text with letters"; a name is short and does not end like a sentence.
    static func looksLikeName(_ text: String) -> Bool {
        guard text.count <= MeetingNameNormalizer.maximumLength, MeetingNameNormalizer.normalize(text) != nil,
              text.split(separator: " ").count <= 5, let last = text.last else { return false }
        return !"!?…;".contains(last)
    }

    /// The first short run that reads as a name is the speaker; the rest is what they said.
    static func caption(_ row: MeetingAXNode) -> MeetingReading.Caption? {
        let texts = row.texts
        if texts.count >= 2, looksLikeName(texts[0]) {
            return .init(name: texts[0], text: texts.dropFirst().joined(separator: " "))
        }
        // Some apps put the name on an avatar image instead of in a text run.
        if let name = avatarName(in: row), !texts.isEmpty {
            return .init(name: name, text: texts.joined(separator: " "))
        }
        if let line = texts.first, let colon = line.firstIndex(of: ":") {
            let name = String(line[..<colon])
            let text = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if looksLikeName(name), !text.isEmpty { return .init(name: name, text: text) }
        }
        return nil
    }
}

/// Which apps and web addresses are meetings, and which provider reads them.
enum MeetingHost {
    enum Engine: String, Codable, Sendable { case chromium, webkit, gecko, electron, native }

    struct App: Equatable, Sendable {
        let name: String
        let engine: Engine
        /// Set for meeting apps; nil for browsers, where the page decides.
        let provider: String?
    }

    private static let apps: [(prefix: String, app: App)] = [
        ("com.microsoft.teams", App(name: "Microsoft Teams", engine: .electron, provider: "teams.web")),
        ("us.zoom.xos", App(name: "Zoom", engine: .native, provider: "generic")),
        ("com.cisco.webexmeetingsapp", App(name: "Webex", engine: .native, provider: "generic")),
        ("com.webex.meetingmanager", App(name: "Webex", engine: .native, provider: "generic")),
        ("com.tinyspeck.slackmacgap", App(name: "Slack", engine: .electron, provider: "generic")),
        ("com.hnc.Discord", App(name: "Discord", engine: .electron, provider: "generic")),
        ("net.whatsapp.WhatsApp", App(name: "WhatsApp", engine: .native, provider: "generic")),
        ("com.apple.FaceTime", App(name: "FaceTime", engine: .native, provider: "generic")),
        ("com.google.Chrome", App(name: "Google Chrome", engine: .chromium, provider: nil)),
        ("com.microsoft.edgemac", App(name: "Microsoft Edge", engine: .chromium, provider: nil)),
        ("com.brave.Browser", App(name: "Brave", engine: .chromium, provider: nil)),
        ("company.thebrowser.Browser", App(name: "Arc", engine: .chromium, provider: nil)),
        ("com.vivaldi.Vivaldi", App(name: "Vivaldi", engine: .chromium, provider: nil)),
        ("org.chromium.Chromium", App(name: "Chromium", engine: .chromium, provider: nil)),
        ("com.apple.Safari", App(name: "Safari", engine: .webkit, provider: nil)),
        ("org.mozilla.firefox", App(name: "Firefox", engine: .gecko, provider: nil)),
    ]

    /// Prefix match, so "com.google.Chrome.canary" and "com.apple.SafariTechnologyPreview" are covered.
    static func app(bundleID: String) -> App? {
        apps.first { bundleID == $0.prefix || bundleID.hasPrefix($0.prefix) }?.app
    }

    struct Site: Equatable, Sendable {
        let name: String
        let provider: String
    }

    /// `address` is "host/first-path-component", as kept in `MeetingAXNode.url`.
    static func site(address: String) -> Site? {
        let parts = address.lowercased().split(separator: "/", maxSplits: 1).map(String.init)
        guard let host = parts.first else { return nil }
        let path = parts.count > 1 ? parts[1] : ""
        func isHost(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        if isHost("teams.microsoft.com") || isHost("teams.live.com") || isHost("teams.cloud.microsoft") {
            return Site(name: "Microsoft Teams", provider: "teams.web")
        }
        if host == "meet.google.com" { return Site(name: "Google Meet", provider: "meet.web") }
        // Only Zoom's web client is a meeting; the rest of zoom.us is a website.
        if isHost("zoom.us"), path == "wc" { return Site(name: "Zoom", provider: "generic") }
        if isHost("webex.com") { return Site(name: "Webex", provider: "generic") }
        if host == "app.slack.com" { return Site(name: "Slack", provider: "generic") }
        if host == "web.whatsapp.com" { return Site(name: "WhatsApp", provider: "generic") }
        if host == "meet.jit.si" || isHost("whereby.com") { return Site(name: host, provider: "generic") }
        return nil
    }

    /// Reduces a web address to what Nativ keeps: the host, plus a first path word such as
    /// "wc" that tells a web client from a website. Meeting codes and everything after are dropped.
    static func address(of url: URL) -> String? {
        guard let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return nil }
        let first = url.pathComponents.first { $0 != "/" } ?? ""
        let port = url.port.map { ":\($0)" } ?? ""
        let isPlainWord = !first.isEmpty && first.count <= 12 && first.allSatisfy { $0.isLetter && $0.isASCII }
        return isPlainWord ? host + port + "/" + first.lowercased() : host + port
    }

    static func titleSuggestsMeeting(_ title: String) -> Bool {
        let value = MeetingStrings.folded(title)
        return ["microsoft teams", "google meet", "meet -", "meet –", "zoom", "webex", "huddle"].contains { value.contains($0) }
            || value.hasPrefix("meet ")
    }

    /// Development override, e.g. "host:localhost:8765=teams.web" or "bundle:com.example.Sim=meet.web".
    /// Lets a simulated meeting page stand in for a real service.
    static func overriddenSite(address: String?, bundleID: String, overrides: String?) -> Site? {
        for entry in (overrides ?? "").split(separator: ",") {
            let parts = entry.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, MeetingProvider.named(parts[1]) != nil else { continue }
            if parts[0].hasPrefix("host:"), let address,
               address.lowercased().hasPrefix(parts[0].dropFirst(5).lowercased()) {
                return Site(name: "Meeting simulator", provider: parts[1])
            }
            if parts[0].hasPrefix("bundle:"), bundleID == String(parts[0].dropFirst(7)) {
                return Site(name: "Meeting simulator", provider: parts[1])
            }
        }
        return nil
    }
}

/// One window that might be a meeting, as seen without reading its content.
struct MeetingWindowCandidate: Equatable, Sendable {
    var processID: Int32
    var bundleID: String
    var title: String?
    /// "host/first-path-component" of the page in a browser window, when it could be read.
    var address: String?
    var usesMicrophone = false
    var isFrontmost = false
    var isMinimized = false
}

struct MeetingTarget: Equatable, Sendable {
    var processID: Int32
    var bundleID: String
    var appName: String
    var provider: String
    var engine: MeetingHost.Engine
    var host: String?
    var title: String?
}

enum MeetingLocator {
    /// Windows worth a closer look. Asking a browser for its page content switches on its
    /// accessibility support for every tab, so that is only done for a browser that holds
    /// the microphone or whose window title already names a meeting product.
    static func shortlist(_ candidates: [MeetingWindowCandidate]) -> [MeetingWindowCandidate] {
        candidates.filter { candidate in
            guard let app = MeetingHost.app(bundleID: candidate.bundleID) else { return false }
            if app.provider != nil { return true }
            return candidate.usesMicrophone || candidate.title.map(MeetingHost.titleSuggestsMeeting) == true
        }
    }

    static func target(for candidate: MeetingWindowCandidate, overrides: String? = nil) -> MeetingTarget? {
        guard let app = MeetingHost.app(bundleID: candidate.bundleID) else { return nil }
        let host = candidate.address?.split(separator: "/").first.map(String.init)
        if let site = MeetingHost.overriddenSite(address: candidate.address, bundleID: candidate.bundleID, overrides: overrides)
            ?? candidate.address.flatMap(MeetingHost.site) {
            return MeetingTarget(processID: candidate.processID, bundleID: candidate.bundleID, appName: site.name,
                                 provider: site.provider, engine: app.engine, host: host, title: candidate.title)
        }
        if let provider = app.provider {
            return MeetingTarget(processID: candidate.processID, bundleID: candidate.bundleID, appName: app.name,
                                 provider: provider, engine: app.engine, host: nil, title: candidate.title)
        }
        // A browser page that could not be read: the title is all there is.
        if candidate.address == nil, candidate.usesMicrophone, let title = candidate.title,
           MeetingHost.titleSuggestsMeeting(title) {
            let value = MeetingStrings.folded(title)
            let name = value.contains("teams") ? "Microsoft Teams" : value.contains("zoom") ? "Zoom"
                : value.contains("webex") ? "Webex" : value.contains("meet") ? "Google Meet" : app.name
            return MeetingTarget(processID: candidate.processID, bundleID: candidate.bundleID, appName: name,
                                 provider: "generic", engine: app.engine, host: nil, title: title)
        }
        return nil
    }

    static func inputBundle(_ bundleID: String, belongsTo appID: String) -> Bool {
        let bundle = bundleID.lowercased()
        let app = appID.lowercased()
        if bundle == app || bundle.hasPrefix(app + ".") { return true }
        if app == "com.apple.facetime" { return ["com.apple.avconferenced", "com.apple.avconference"].contains(bundle) }
        return app.hasPrefix("com.apple.safari") && ["com.apple.webkit.gpu", "com.apple.webkit.webcontent"].contains(bundle)
    }

    /// The foreground may be Notes while a call is running. An open meeting
    /// page alone is insufficient to offer recording.
    static func suggestion(for candidates: [MeetingWindowCandidate]) -> MeetingTarget? {
        choose(candidates.filter(\.usesMicrophone))
    }

    /// The window most likely to be the call the user is in.
    static func choose(_ candidates: [MeetingWindowCandidate], overrides: String? = nil) -> MeetingTarget? {
        candidates.compactMap { candidate -> (score: Int, target: MeetingTarget)? in
            guard let target = target(for: candidate, overrides: overrides) else { return nil }
            let score = (candidate.usesMicrophone ? 100 : 0) + (candidate.isFrontmost ? 10 : 0)
                + (target.provider == "generic" ? 0 : 5) - (candidate.isMinimized ? 20 : 0)
            return (score, target)
        }.max { $0.score == $1.score ? $0.target.processID > $1.target.processID : $0.score < $1.score }?.target
    }
}
