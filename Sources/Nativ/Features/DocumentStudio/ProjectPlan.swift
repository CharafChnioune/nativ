import Foundation

/// One task of a planning.
struct PlanTask: Equatable, Sendable {
    var section: String
    var name: String
    var start: Date
    /// The moment the task ends: for a task of five days, the start of the sixth.
    var end: Date
    var milestone = false
    /// The places in the list of the tasks this one comes after.
    var after: [Int] = []
}

/// Reads the tasks from the Mermaid gantt source the agents write, so that a planning can also go to a
/// spreadsheet. A line that is not understood is refused by name: a planning is not guessed at.
enum ProjectPlan {
    static let taskLimit = 500

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    static func tasks(fromGantt source: String) throws -> [PlanTask] {
        var tasks: [PlanTask] = []
        var ids: [String: Int] = [:]
        var section = ""
        var format = "yyyy-MM-dd"
        var skipsWeekends = false
        var inclusiveEnd = false
        for raw in source.components(separatedBy: .newlines) {
            let line = raw.trimmed
            if line.isEmpty || line.hasPrefix("%%") || line == "gantt" { continue }
            let word = line.prefix { !$0.isWhitespace }.lowercased()
            let rest = String(line.dropFirst(word.count)).trimmed
            switch word {
            case "title", "axisformat", "tickinterval", "todaymarker", "weekday", "weekend", "acctitle:", "accdescr:", "accdescr",
                "displaymode", "topaxis", "click":
                continue
            case "inclusiveenddates":
                inclusiveEnd = true
                continue
            case "dateformat":
                format = rest.replacingOccurrences(of: "YYYY", with: "yyyy").replacingOccurrences(of: "DD", with: "dd")
                    .replacingOccurrences(of: "YY", with: "yy")
                guard format.allSatisfy({ "yMd-./ ".contains($0) }) else { throw refusal(line) }
                continue
            case "excludes":
                guard rest.lowercased() == "weekends" else { throw refusal(line) }
                skipsWeekends = true
                continue
            case "section":
                section = rest
                continue
            default:
                break
            }
            guard let colon = line.firstIndex(of: ":") else { throw refusal(line) }
            var parts = line[line.index(after: colon)...].split(separator: ",").map { String($0).trimmed }
            var milestone = false
            while let first = parts.first, ["done", "active", "crit", "milestone", "vert"].contains(first) {
                if first == "milestone" { milestone = true }
                parts.removeFirst()
            }
            guard (1...3).contains(parts.count), tasks.count < taskLimit else { throw refusal(line) }
            let id = parts.count == 3 ? parts.removeFirst() : nil

            var after: [Int] = []
            let start: Date
            if parts.count == 2 {
                let text = parts.removeFirst()
                if text.hasPrefix("after ") {
                    after = try text.dropFirst(6).split(separator: " ").map { name in
                        guard let index = ids[String(name)] else { throw refusal(line) }
                        return index
                    }
                    guard let latest = after.map({ tasks[$0].end }).max() else { throw refusal(line) }
                    start = latest
                } else {
                    guard let day = date(text, format: format) else { throw refusal(line) }
                    start = day
                }
            } else {
                // Without a start a task follows the one before it.
                guard let previous = tasks.last else { throw refusal(line) }
                start = previous.end
                after = [tasks.count - 1]
            }
            var end: Date
            if let length = duration(parts[0], from: start, skippingWeekends: skipsWeekends) {
                end = length
            } else if let day = date(parts[0], format: format) {
                end = inclusiveEnd ? calendar.date(byAdding: .day, value: 1, to: day)! : day
            } else {
                throw refusal(line)
            }
            guard end >= start else { throw refusal(line) }
            if milestone { end = start }
            let name = String(line[..<colon]).trimmed
            if let id { ids[id] = tasks.count }
            tasks.append(PlanTask(section: section, name: name.isEmpty ? line : name, start: start, end: end,
                                  milestone: milestone, after: after))
        }
        guard !tasks.isEmpty else { throw DocumentProblem("The planning has no tasks.") }
        return tasks
    }

    private static func refusal(_ line: String) -> DocumentProblem {
        DocumentProblem(String(localized: "This line of the planning is not understood: \(String(line.prefix(120)))"))
    }

    private static func date(_ text: String, format: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = .gmt
        formatter.dateFormat = format
        formatter.isLenient = false
        return formatter.date(from: text)
    }

    /// The end of a task of this length, such as 20d or 3w. Nil when the text is no length.
    private static func duration(_ text: String, from start: Date, skippingWeekends: Bool) -> Date? {
        guard text.range(of: #"^\d{1,4}[dwMy]$"#, options: .regularExpression) != nil,
            let unit = text.last, let count = Int(text.dropLast())
        else { return nil }
        switch unit {
        case "M": return calendar.date(byAdding: .month, value: count, to: start)
        case "y": return calendar.date(byAdding: .year, value: count, to: start)
        default:
            let days = unit == "w" ? count * 7 : count
            guard skippingWeekends else { return calendar.date(byAdding: .day, value: days, to: start) }
            var date = start
            var left = min(days, 4_000)
            while left > 0 {
                if !calendar.isDateInWeekend(date) { left -= 1 }
                date = calendar.date(byAdding: .day, value: 1, to: date)!
            }
            return date
        }
    }

    /// A day as 2027-03-14.
    static func day(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    /// The last day a task takes, and how many days it takes.
    static func span(of task: PlanTask) -> (last: Date, days: Int) {
        let days = calendar.dateComponents([.day], from: task.start, to: task.end).day ?? 0
        return days > 0 ? (calendar.date(byAdding: .day, value: -1, to: task.end)!, days) : (task.start, 0)
    }
}
