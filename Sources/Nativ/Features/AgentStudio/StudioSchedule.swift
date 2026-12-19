import Foundation

enum StudioCatchUp: String, Codable, CaseIterable, Sendable {
    case latest, all

    var title: String {
        switch self {
        case .latest: "Alleen de laatste"
        case .all: "Elke gemiste dag"
        }
    }
}

struct StudioSlot: Equatable, Sendable {
    let date: Date
    let merged: Bool

    /// Both Macs derive the same identifier, including when their local time zones differ.
    func id(for teamID: UUID) -> String {
        "\(teamID.uuidString)/\(Int64(date.timeIntervalSince1970))"
    }
}

struct StudioSchedule: Codable, Equatable, Sendable {
    var enabled = false
    var hour = 9
    var minute = 0
    var timeZone = TimeZone.current.identifier
    var catchUp: StudioCatchUp = .latest
    var takeover = true
    var cursor = Date()
    var workHost: String?

    var valid: Bool {
        (0..<24).contains(hour) && (0..<60).contains(minute) && TimeZone(identifier: timeZone) != nil
    }

    /// Record the returned slots and this cursor in the same transaction. The caller
    /// resets the cursor when enabling or rescheduling and reconciles completed slots
    /// with the paired Mac before enqueuing any work.
    mutating func due(now: Date) -> [StudioSlot] {
        guard enabled, valid, cursor < now, let zone = TimeZone(identifier: timeZone) else { return [] }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone

        func fireDate(_ day: Date) -> Date? {
            // Once per civil day. The first repeated minute wins in autumn. A
            // non-existent minute in spring moves to the first real minute.
            calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day,
                          matchingPolicy: .nextTime, repeatedTimePolicy: .first)
        }

        guard let today = fireDate(now) else { return [] }
        let last: Date
        if today <= now {
            last = today
        } else {
            guard let yesterday = fireDate(calendar.startOfDay(for: now).addingTimeInterval(-1)) else { return [] }
            last = yesterday
        }
        guard last > cursor else { return [] }

        // Even a very old cursor is processed in bounded batches. For .latest
        // the earlier batches are entirely merged, never one actual run per batch.
        var slots = [StudioSlot]()
        var day = calendar.startOfDay(for: cursor)
        while day <= last, slots.count < 366 {
            guard let date = fireDate(day), date <= last else { break }
            if date > cursor {
                slots.append(StudioSlot(date: date, merged: catchUp == .latest && date < last))
            }
            guard let tomorrow = calendar.dateInterval(of: .day, for: day)?.end, tomorrow > day else { break }
            day = tomorrow
        }
        if let latest = slots.last { cursor = latest.date }
        return slots
    }
}
