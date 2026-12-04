import EventKit
import Foundation

/// Looks up the calendar event a recording belongs to: its title names the recording
/// and its invitees are candidates for the voices. Opt-in; only display names are kept.
enum MeetingCalendar {
    struct Candidate: Equatable, Sendable {
        var title: String
        var start: Date
        var end: Date
        var isAllDay = false
        var isCancelled = false
        var attendees: [String] = []
    }

    /// The event most likely being recorded: one in progress, else one starting within ten
    /// minutes. Nil when nothing fits or two fit equally well.
    static func pick(_ events: [Candidate], now: Date) -> MeetingContext.CalendarEvent? {
        let fitting = events.filter { event in
            !event.isAllDay && !event.isCancelled && event.end > event.start
                && event.start <= now.addingTimeInterval(600) && event.end >= now.addingTimeInterval(-300)
        }
        func isRunning(_ event: Candidate) -> Bool { event.start <= now && now <= event.end }
        let ranked = fitting.sorted { lhs, rhs in
            if isRunning(lhs) != isRunning(rhs) { return isRunning(lhs) }
            // Of two running events the one that began last is the more specific; of two upcoming ones the nearest.
            return isRunning(lhs) ? lhs.start > rhs.start : lhs.start < rhs.start
        }
        guard let best = ranked.first else { return nil }
        if let next = ranked.dropFirst().first, isRunning(next) == isRunning(best), next.start == best.start,
           next.title != best.title {
            return nil
        }
        let title = best.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        var seen = Set<String>()
        let attendees = best.attendees.compactMap { MeetingNameNormalizer.normalize($0) }
            .filter { $0.kind == .person && seen.insert($0.key).inserted }.map(\.name)
        return .init(title: String(title.prefix(200)), start: best.start, end: best.end, attendees: Array(attendees.prefix(100)))
    }

    static var hasAccess: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }

    /// Shows the system prompt. Only ever called from the switch the user flips.
    static func requestAccess() async -> Bool {
        (try? await EKEventStore().requestFullAccessToEvents()) ?? false
    }

    static func currentEvent(now: Date = Date()) -> MeetingContext.CalendarEvent? {
        guard hasAccess else { return nil }
        let store = EKEventStore()
        let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-6 * 3600),
                                                 end: now.addingTimeInterval(3600), calendars: nil)
        let candidates = store.events(matching: predicate).map { event in
            Candidate(title: event.title ?? "", start: event.startDate, end: event.endDate, isAllDay: event.isAllDay,
                      isCancelled: event.status == .canceled,
                      attendees: (event.attendees ?? []).compactMap { participant in
                          // People who are coming, by display name. No rooms, no e-mail addresses.
                          guard participant.participantType == .person || participant.participantType == .unknown,
                                participant.participantStatus != .declined,
                                let name = participant.name, !name.contains("@") else { return nil }
                          return name
                      })
        }
        return pick(candidates, now: now)
    }
}
