import Foundation

/// What Nativ knows about one meeting recording besides its audio: where it took
/// place, who the meeting app showed, and what was done with that knowledge.
/// Stored next to the recording as `<recordID>.meeting.json` and deleted with it.
struct MeetingContext: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var version = MeetingContext.currentVersion
    let recordID: String
    var createdAt = Date()
    var appName: String?
    var windowTitle: String?
    var calendar: CalendarEvent?
    var evidence: MeetingEvidence?
    var levels: MeetingTrackLevels?
    /// Profiles the user said were present ("Who was there?").
    var participantProfileIDs: [String] = []
    var hints: [MeetingNameHint] = []
    var dismissed: [Dismissal] = []
    var log: [MeetingNamingLogEntry] = []

    struct CalendarEvent: Codable, Equatable, Sendable {
        var title: String
        var start: Date
        var end: Date
        /// Display names only; no e-mail addresses, rooms or declined invitees.
        var attendees: [String]
    }

    /// "This voice is not that person", valid for one segmentation of the recording.
    struct Dismissal: Codable, Equatable, Sendable {
        var speakerID: Int
        var nameKey: String
        var fingerprint: Data
    }

    var isEmpty: Bool {
        appName == nil && windowTitle == nil && calendar == nil && levels == nil
            && (evidence?.isEmpty ?? true) && participantProfileIDs.isEmpty && hints.isEmpty
    }

    /// A recording title better than "Recording · date", when the meeting has a real one.
    var suggestedTitle: String? {
        if let title = calendar?.title.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return String(title.prefix(120))
        }
        return Self.meetingTitle(fromWindowTitle: windowTitle)
    }

    /// Browser and app window titles wrap the meeting name in product names and
    /// often are only a join code; return the meeting's own name or nothing.
    static func meetingTitle(fromWindowTitle title: String?) -> String? {
        guard var text = title?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        let products = ["Microsoft Teams", "Google Meet", "Meet", "Zoom Meeting", "Zoom", "Webex", "Slack",
                        "Google Chrome", "Chrome", "Safari", "Microsoft Edge", "Arc", "Brave", "Firefox"]
        var changed = true
        while changed {
            changed = false
            for separator in [" | ", " - ", " – ", " — ", ": "] {
                for product in products {
                    if text.hasSuffix(separator + product) {
                        text = String(text.dropLast(separator.count + product.count))
                        changed = true
                    } else if text.hasPrefix(product + separator) {
                        text = String(text.dropFirst(separator.count + product.count))
                        changed = true
                    }
                }
            }
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let generic: Set<String> = ["meeting", "vergadering", "call", "gesprek", "huddle", "untitled", "new tab"]
        let lowered = text.lowercased()
        let isJoinCode = lowered.range(of: #"^[a-z0-9]{3,4}([- ][a-z0-9]{3,4}){1,3}$"#, options: .regularExpression) != nil
        guard text.count >= 3, !isJoinCode, !generic.contains(lowered),
              !products.contains(where: { $0.lowercased() == lowered }) else { return nil }
        return String(text.prefix(120))
    }
}

/// A name the conversation itself points at ("Hi, I'm Mark"). Anchored to a time
/// instead of a speaker number so it survives a new diarization.
struct MeetingNameHint: Codable, Equatable, Sendable {
    var name: String
    var quote: String
    /// A moment inside a turn spoken by the named person.
    var time: Double
}

/// One automatic or confirmed naming step, with what is needed to take it back.
struct MeetingNamingLogEntry: Codable, Equatable, Identifiable, Sendable {
    enum Action: Codable, Equatable, Sendable {
        /// A label on this recording only.
        case labeled
        case linked(profileID: String)
        case created(profileID: String)
        case renamed(profileID: String, from: String)
    }

    var id = UUID()
    var date = Date()
    var speakerID: Int
    var fingerprint: Data
    var name: String
    /// What the name was based on.
    var sources: [MeetingSpeakerCandidate.Source]
    var action: Action
    var confirmedByUser = false
}

enum MeetingContextError: LocalizedError {
    case unreadable

    var errorDescription: String? {
        String(localized: "This recording's meeting details could not be read safely and were left unchanged.")
    }
}

@MainActor
final class MeetingContextStore: ObservableObject {
    static let shared = MeetingContextStore()

    /// Changes whenever a context is written or removed, so views can refresh.
    @Published private(set) var revision = 0

    private let directory: URL?
    private var cache: [String: MeetingContext] = [:]
    private var missing = Set<String>()
    private var unreadable = Set<String>()

    init(directory: URL? = nil) {
        self.directory = directory ?? Self.defaultDirectory
    }

    private static var defaultDirectory: URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                     appropriateFor: nil, create: true)
            .appendingPathComponent(NativBuildIdentity.applicationSupportDirectoryName, isDirectory: true)
            .appendingPathComponent("Audio Library", isDirectory: true)
    }

    static let pathExtension = "meeting.json"

    func url(for recordID: String) -> URL? {
        guard !recordID.isEmpty, !recordID.contains("/"), recordID != ".", recordID != ".." else { return nil }
        return directory?.appendingPathComponent(recordID).appendingPathExtension(Self.pathExtension)
    }

    func context(for recordID: String) -> MeetingContext? {
        if let cached = cache[recordID] { return cached }
        guard !missing.contains(recordID), !unreadable.contains(recordID), let url = url(for: recordID) else { return nil }
        guard let data = try? Data(contentsOf: url) else {
            missing.insert(recordID)
            return nil
        }
        // A file from a newer build, or a damaged one, is neither used nor overwritten.
        guard let context = try? Self.decoder.decode(MeetingContext.self, from: data),
              context.version == MeetingContext.currentVersion, context.recordID == recordID else {
            unreadable.insert(recordID)
            return nil
        }
        cache[recordID] = context
        return context
    }

    func save(_ context: MeetingContext) throws {
        guard !unreadable.contains(context.recordID), let url = url(for: context.recordID) else {
            throw MeetingContextError.unreadable
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.encoder.encode(context).write(to: url, options: .atomic)
        cache[context.recordID] = context
        missing.remove(context.recordID)
        revision &+= 1
    }

    /// Changes an existing context. Returns nil when the recording has none.
    @discardableResult
    func update(_ recordID: String, _ change: (inout MeetingContext) -> Void) throws -> MeetingContext? {
        guard var context = context(for: recordID) else {
            if unreadable.contains(recordID) { throw MeetingContextError.unreadable }
            return nil
        }
        let before = context
        change(&context)
        if context != before { try save(context) }
        return context
    }

    /// Like `update`, but starts an empty context for recordings that have none yet.
    @discardableResult
    func updateOrCreate(_ recordID: String, _ change: (inout MeetingContext) -> Void) throws -> MeetingContext {
        if unreadable.contains(recordID) { throw MeetingContextError.unreadable }
        var context = context(for: recordID) ?? MeetingContext(recordID: recordID)
        let before = context
        change(&context)
        if context != before { try save(context) }
        return context
    }

    /// Also removes a file this build could not read: the recording it belonged to is gone.
    func remove(recordID: String) {
        if let url = url(for: recordID) { try? FileManager.default.removeItem(at: url) }
        cache[recordID] = nil
        unreadable.remove(recordID)
        missing.insert(recordID)
        revision &+= 1
    }

    private static let encoder: JSONEncoder = {
        // Dates keep their native numeric form, so a saved context reads back exactly equal.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder = JSONDecoder()
}

/// The fork's settings for naming speakers. Plain UserDefaults, like `AudioCapturePreferences`.
enum MeetingNamingPreferences {
    static let readMeetingWindowKey = "audio.meetingNames.readMeetingWindow"
    static let readScreenKey = "audio.meetingNames.readScreen"
    static let applyAutomaticallyKey = "audio.meetingNames.applyAutomatically"
    static let rememberVoicesKey = "audio.meetingNames.rememberVoices"
    static let useCalendarKey = "audio.meetingNames.useCalendar"
    static let suggestFromConversationKey = "audio.meetingNames.suggestFromConversation"
    static let stopWhenMeetingEndsKey = "audio.meetingNames.stopWhenMeetingEnds"
    static let ownerNameKey = "audio.meetingNames.ownerName"
    static let ownerProfileIDKey = "audio.meetingNames.ownerProfileID"
    /// Development only: maps a host, bundle id or app name to a provider, e.g. "host:localhost:8765=teams.web".
    static let debugProviderOverrideKey = "audio.meetingNames.debugProviderOverride"

    static func registerDefaults(_ defaults: UserDefaults = .standard) {
        defaults.register(defaults: [
            readMeetingWindowKey: false,
            readScreenKey: false,
            applyAutomaticallyKey: true,
            rememberVoicesKey: true,
            useCalendarKey: false,
            suggestFromConversationKey: true,
            stopWhenMeetingEndsKey: false,
        ])
    }

    static var readMeetingWindow: Bool { UserDefaults.standard.bool(forKey: readMeetingWindowKey) }
    static var readScreen: Bool { UserDefaults.standard.bool(forKey: readScreenKey) }
    static var applyAutomatically: Bool { UserDefaults.standard.bool(forKey: applyAutomaticallyKey) }
    static var rememberVoices: Bool { UserDefaults.standard.bool(forKey: rememberVoicesKey) }
    static var useCalendar: Bool { UserDefaults.standard.bool(forKey: useCalendarKey) }
    static var suggestFromConversation: Bool { UserDefaults.standard.bool(forKey: suggestFromConversationKey) }
    static var stopWhenMeetingEnds: Bool { UserDefaults.standard.bool(forKey: stopWhenMeetingEndsKey) }
    static var debugProviderOverride: String? { UserDefaults.standard.string(forKey: debugProviderOverrideKey) }

    /// The name the user typed for themselves, if any.
    static func explicitOwnerName(_ defaults: UserDefaults = .standard) -> String? {
        let stored = defaults.string(forKey: ownerNameKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return stored.isEmpty ? nil : stored
    }
}
