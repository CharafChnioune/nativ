import Foundation

/// The planning of a document as a Microsoft Project XML file: phases as summary tasks, the tasks with their
/// dates, milestones and what each comes after.
enum ProjectPlanWriter {
    struct Plan {
        var name: String
        var tasks: [PlanTask]
        var skipsWeekends: Bool
    }

    /// The gantt diagrams of a document. A line that cannot be read stops the export and is named.
    static func plans(of draft: DocumentDraft) throws -> [Plan] {
        try draft.diagrams(["gantt"]).map { name, block in
            let source = block.mermaid ?? ""
            return Plan(
                name: name, tasks: try ProjectPlan.tasks(fromGantt: source),
                skipsWeekends: source.range(of: #"(?m)^\s*excludes\s+weekends"#, options: [.regularExpression, .caseInsensitive]) != nil)
        }
    }

    static func data(title: String, plans: [Plan]) -> Data {
        let calendar = ProjectPlan.calendar
        // Project counts in working days. A planning that counts every day gets a calendar that does too.
        let weekends = plans.allSatisfy(\.skipsWeekends)

        struct Row {
            var name: String
            var level: Int
            var task: PlanTask?
            var start: Date
            var last: Date
            var uid = 0
            var after: [Int] = []
        }
        var rows: [Row] = []
        func summary(_ name: String, level: Int, over tasks: [PlanTask]) {
            guard let start = tasks.map(\.start).min(), let last = tasks.map({ ProjectPlan.span(of: $0).last }).max() else { return }
            rows.append(Row(name: name, level: level, task: nil, start: start, last: last, uid: rows.count + 1))
        }
        for plan in plans {
            let base = plans.count > 1 ? 2 : 1
            if plans.count > 1 { summary(plan.name, level: 1, over: plan.tasks) }
            var places: [Int: Int] = [:]
            var section = ""
            for (index, task) in plan.tasks.enumerated() {
                if task.section != section, !task.section.isEmpty {
                    summary(task.section, level: base, over: plan.tasks.filter { $0.section == task.section })
                }
                section = task.section
                places[index] = rows.count + 1
                rows.append(Row(
                    name: task.name, level: task.section.isEmpty ? base : base + 1, task: task, start: task.start,
                    last: ProjectPlan.span(of: task).last, uid: rows.count + 1,
                    after: task.after.compactMap { places[$0] }))
            }
        }

        func moment(_ date: Date, _ time: String) -> String { ProjectPlan.day(date) + "T" + time }
        var tasks = ""
        for row in rows {
            let milestone = row.task?.milestone == true
            var days = 0
            if let task = row.task, !milestone {
                var day = task.start
                while day < task.end, days < 10_000 {
                    if !weekends || !calendar.isDateInWeekend(day) { days += 1 }
                    day = calendar.date(byAdding: .day, value: 1, to: day)!
                }
            }
            tasks += "<Task><UID>\(row.uid)</UID><ID>\(row.uid)</ID><Name>\(WordXML.escape(row.name))</Name>"
                + "<Manual>0</Manual><OutlineLevel>\(row.level)</OutlineLevel>"
                + "<Start>\(moment(row.start, "08:00:00"))</Start>"
                + "<Finish>\(moment(row.last, milestone ? "08:00:00" : "17:00:00"))</Finish>"
            if row.task != nil {
                tasks += "<Duration>PT\(days * 8)H0M0S</Duration><DurationFormat>7</DurationFormat>"
            }
            tasks += "<Milestone>\(milestone ? 1 : 0)</Milestone><Summary>\(row.task == nil ? 1 : 0)</Summary>"
            if row.task != nil {
                // Start no earlier than the planned day: Project keeps the date and still follows the links.
                tasks += "<ConstraintType>4</ConstraintType><ConstraintDate>\(moment(row.start, "08:00:00"))</ConstraintDate>"
            }
            tasks += row.after.map { "<PredecessorLink><PredecessorUID>\($0)</PredecessorUID><Type>1</Type></PredecessorLink>" }.joined()
                + "</Task>"
        }

        let working = "<WorkingTimes><WorkingTime><FromTime>08:00:00</FromTime><ToTime>12:00:00</ToTime></WorkingTime>"
            + "<WorkingTime><FromTime>13:00:00</FromTime><ToTime>17:00:00</ToTime></WorkingTime></WorkingTimes>"
        // Day 1 is Sunday, day 7 Saturday.
        let week = (1...7).map { day in
            weekends && (day == 1 || day == 7)
                ? "<WeekDay><DayType>\(day)</DayType><DayWorking>0</DayWorking></WeekDay>"
                : "<WeekDay><DayType>\(day)</DayType><DayWorking>1</DayWorking>\(working)</WeekDay>"
        }.joined()
        let start = rows.map(\.start).min() ?? Date()
        let xml = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"#
            + "<Project xmlns=\"http://schemas.microsoft.com/project\"><SaveVersion>14</SaveVersion>"
            + "<Name>\(WordXML.escape(title))</Name><Title>\(WordXML.escape(title))</Title>"
            + "<ScheduleFromStart>1</ScheduleFromStart><StartDate>\(moment(start, "08:00:00"))</StartDate>"
            + "<CalendarUID>1</CalendarUID><DefaultStartTime>08:00:00</DefaultStartTime><DefaultFinishTime>17:00:00</DefaultFinishTime>"
            + "<MinutesPerDay>480</MinutesPerDay><MinutesPerWeek>\(weekends ? 2_400 : 3_360)</MinutesPerWeek><DurationFormat>7</DurationFormat>"
            + "<Calendars><Calendar><UID>1</UID><Name>Standard</Name><IsBaseCalendar>1</IsBaseCalendar>"
            + "<WeekDays>\(week)</WeekDays></Calendar></Calendars><Tasks>\(tasks)</Tasks></Project>"
        return Data(xml.utf8)
    }
}
