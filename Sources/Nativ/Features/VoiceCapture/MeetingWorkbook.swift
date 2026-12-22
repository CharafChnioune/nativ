import Foundation

/// The Excel file an action list lives in: which tab, where its header is, and which column holds what.
struct MeetingWorkbookLink: Codable, Equatable, Sendable {
    enum Role: String, Codable, CaseIterable, Sendable { case text, owner, due, status, done, remark, number, date }

    var path: String
    var sheet: String
    var headerRow: Int
    /// The column of each role, from 1 (column A), by the role's raw value.
    var columns: [String: Int]
    /// The header's text in those columns when the file was linked: the header is found by it after rows moved.
    var names: [String: String] = [:]
    /// The file's address on SharePoint. `path` is then the app's own copy, and changes are typed into the file there.
    var url: String?

    func column(_ role: Role) -> Int? { columns[role.rawValue] }
}

/// Keeps an action list and its Excel file in line, without touching anything else in the file.
enum MeetingWorkbook {
    typealias Role = MeetingWorkbookLink.Role
    typealias Grid = [Int: [Int: String]]

    struct Tab {
        let name: String
        let grid: Grid
    }

    /// What one round did. Without writing, `changed` and `added` count what still waits to go into the file.
    struct Report: Equatable, Sendable {
        var changed = 0
        var added = 0
        /// Items the tab has no place for, such as a decision in a list of actions: they stay in the app.
        var kept = 0
        var skipped: [String] = []
    }

    static func tabs(of data: Data) throws -> [Tab] {
        let package = try OfficePackage(data)
        return try ExcelTemplate.worksheets(in: package).map { Tab(name: $0.name, grid: try ExcelTemplate.grid(of: $0.path, in: package)) }
    }

    // MARK: Columns

    /// The names lists give their columns, in Dutch and English. A role takes a header that equals one of its
    /// names or holds one of its parts. The order matters: "Actiehouder" is an owner, not an action.
    private static let headers: [(role: Role, names: [String], parts: [String])] = [
        (.number, ["#", "nr", "no", "id", "nummer", "volgnummer", "actieid", "actie id", "actienr", "actie nr"], []),
        (.owner, ["wie", "who", "door", "genomen door"], ["houder", "eigenaar", "verantwoordelijk", "owner"]),
        (.due, ["wanneer", "when", "due"], ["deadline", "vervaldatum", "streefdatum", "einddatum", "due date"]),
        (.done, [], ["gereed", "uitgevoerd", "afgerond", "afgehandeld", "klaar", "done", "completed"]),
        (.status, [], ["status"]),
        (.remark, ["notes"], ["opmerking", "remark", "comment", "notitie", "toelichting", "extra info"]),
        (.date, ["datum", "date"], []),
        (.text, ["item"], ["actie", "action", "omschrijving", "beschrijving", "description", "taak", "task", "besluit", "decision"]),
    ]

    /// A header as it is compared: lower case, without the "?" or ":" a list puts behind it.
    private static func normal(_ header: String) -> String {
        header.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " ?:.\n\t"))
    }

    /// The columns a header row names.
    private static func named(in grid: Grid, headerRow: Int) -> [String: Int] {
        var found: [String: Int] = [:]
        for (column, header) in (grid[headerRow] ?? [:]).sorted(by: { $0.key < $1.key }) {
            let name = normal(header)
            guard let role = headers.first(where: { $0.names.contains(name) || $0.parts.contains { name.contains($0) } })?.role,
                  found[role.rawValue] == nil else { continue }
            found[role.rawValue] = column
        }
        return found
    }

    /// Which column holds what, read from a header row.
    static func columns(in grid: Grid, headerRow: Int) -> [String: Int] {
        var found = named(in: grid, headerRow: headerRow)
        if found[Role.text.rawValue] == nil, !found.isEmpty {
            // A list can call its actions anything: then it is the column with the most text that has no role yet.
            var weight: [Int: Int] = [:]
            for (row, cells) in grid where row > headerRow {
                for (column, text) in cells where !found.values.contains(column) { weight[column, default: 0] += text.count }
            }
            found[Role.text.rawValue] = weight.max { ($0.value, -$0.key) < ($1.value, -$1.key) }?.key
        }
        return found
    }

    /// The tab and header row that look most like an action list, with its columns. Nil when no row does.
    static func proposal(for tabs: [Tab], path: String) -> MeetingWorkbookLink? {
        var best: (link: MeetingWorkbookLink, score: Int)?
        for tab in tabs {
            for row in tab.grid.keys.sorted().prefix(while: { $0 <= 30 }) {
                let names = named(in: tab.grid, headerRow: row)
                // A title above the list is one cell, and one named column can be a word in a row of the list:
                // a header has an action column or two others.
                guard (tab.grid[row]?.count ?? 0) >= 2, names[Role.text.rawValue] != nil || names.count >= 2,
                      names.count > (best?.score ?? 0) else { continue }
                let link = MeetingWorkbookLink(path: path, sheet: tab.name, headerRow: row, columns: columns(in: tab.grid, headerRow: row))
                best = (link, names.count)
            }
        }
        return best?.link
    }

    /// The link with the header's own text for each column, as it is stored.
    static func named(_ link: MeetingWorkbookLink, in grid: Grid) -> MeetingWorkbookLink {
        var link = link
        link.names = link.columns.mapValues { grid[link.headerRow]?[$0] ?? "" }
        return link
    }

    /// The header row now: where it was, or the row with the same names when rows were added above it.
    private static func headerRow(of link: MeetingWorkbookLink, in grid: Grid) -> Int? {
        func matches(_ row: Int) -> Bool {
            link.names.allSatisfy { role, name in (link.columns[role].flatMap { grid[row]?[$0] } ?? "") == name }
        }
        if link.names.isEmpty || matches(link.headerRow) { return link.headerRow }
        return grid.keys.sorted().first(where: matches)
    }

    // MARK: Status

    /// What a cell of a "done" column says: a tick, "ja" or a date means done; other words are read as a status.
    static func ticked(_ cell: String) -> MeetingItem.Status {
        let word = cell.lowercased()
        if ["x", "v", "ja", "j", "yes", "y", "ok", "✓", "✔", "☑"].contains(word) || ExcelTemplate.serialDay(word) != nil { return .done }
        return MeetingActionsSpreadsheet.status(word) ?? .open
    }

    /// The app's own words for a status the file has no word for yet, in the language the file's other words are in.
    private static let english = ["Open", "In progress", "Done", "Dropped"], dutch = ["Open", "Bezig", "Gereed", "Vervallen"]
    private static let englishOnly: Set = ["in progress", "done", "dropped", "closed", "completed", "new", "to do", "todo", "doing", "cancelled", "canceled"]

    // MARK: Sync

    /// Brings a list and its Excel file in line. What changed in the file is taken into the list. With `write`,
    /// what changed in the list goes into the file: only those cells, and new items below the last row. A cell
    /// that changed on both sides is left alone and reported.
    static func sync(_ items: [MeetingItem], with data: Data, link: MeetingWorkbookLink, write: Bool, date: Date = Date())
        throws -> (items: [MeetingItem], link: MeetingWorkbookLink, data: Data?, report: Report, cells: [TemplateCell])
    {
        var package = try OfficePackage(data)
        guard let tab = try ExcelTemplate.worksheets(in: package).first(where: { $0.name == link.sheet }) else {
            throw DocumentProblem(String(localized: "The tab “\(link.sheet)” is no longer in the Excel file. Link the file again."))
        }
        let grid = try ExcelTemplate.grid(of: tab.path, in: package)
        guard let header = headerRow(of: link, in: grid), let textColumn = link.column(.text) else {
            throw DocumentProblem(String(localized: "The header row of the action list was not found. Link the file again."))
        }
        var link = link
        link.headerRow = header

        func cell(_ row: Int, _ role: Role) -> String { link.column(role).flatMap { grid[row]?[$0] } ?? "" }
        let rows = grid.keys.filter { $0 > header && !cell($0, .text).isEmpty }.sorted()
        let state: Role? = link.column(.status) != nil ? .status : link.column(.done) != nil ? .done : nil
        let fields = ([.text, .owner, .due, .remark] + (state.map { [$0] } ?? [])).filter { link.column($0) != nil }
        let decisions = ["besluit", "besluiten", "decision", "decisions"].contains(normal(grid[header]?[textColumn] ?? ""))
        let parts = Calendar.current.dateComponents([.day, .month, .year], from: date)
        let day = "\(parts.day ?? 1)-\(parts.month ?? 1)-\(parts.year ?? 2000)"

        let states = state.map { role in rows.map { cell($0, role) } } ?? []
        func status(_ text: String) -> MeetingItem.Status {
            state == .done ? ticked(text) : MeetingActionsSpreadsheet.status(text) ?? .open
        }
        /// A status as this file writes it: its own most used word for it, an empty cell included.
        func word(_ target: MeetingItem.Status) -> String {
            if state == .done, target == .open || target == .inProgress { return "" }
            let used = Dictionary(grouping: states.filter { status($0) == target }, by: { $0 }).mapValues(\.count)
            if let most = used.max(by: { ($0.value, $1.key) < ($1.value, $0.key) })?.key {
                // A "done" column with dates gets the day of the meeting.
                return state == .done && target == .done && ExcelTemplate.serialDay(most) != nil ? day : most
            }
            if state == .done, target == .done { return "x" }
            let words = states.contains { englishOnly.contains($0.lowercased()) } ? english : dutch
            return words[MeetingItem.Status.allCases.firstIndex(of: target) ?? 0]
        }
        /// What a cell holds for a field of the item.
        func text(of item: MeetingItem, _ role: Role) -> String {
            switch role {
            case .text: plain(item.text)
            case .owner: plain(item.owner ?? "")
            case .due: plain(item.due ?? "")
            case .remark: plain(item.remark ?? "")
            default: word(item.status)
            }
        }
        /// Whether two cell texts say the same for a field: a status by its meaning, a deadline by its day.
        func same(_ role: Role, _ a: String, _ b: String) -> Bool {
            switch role {
            case .status, .done: status(a) == status(b)
            case .due where ExcelTemplate.serialDay(a) != nil: ExcelTemplate.serialDay(a) == ExcelTemplate.serialDay(b)
            default: plain(a) == plain(b)
            }
        }
        /// The cell's new text when the item no longer says what the file last held there; nil when it still does.
        func wanted(_ item: MeetingItem, _ role: Role, seen: String) -> String? {
            let own = text(of: item, role)
            switch role {
            case .status, .done: return status(seen) == item.status ? nil : own
            case .due where ExcelTemplate.serialDay(own) != nil && ExcelTemplate.serialDay(own) == ExcelTemplate.serialDay(seen): return nil
            default: return own == plain(seen) ? nil : own
            }
        }
        func take(_ text: String, _ role: Role, into item: inout MeetingItem) {
            switch role {
            case .text: item.text = text
            case .owner: item.owner = text.isEmpty ? nil : text
            case .due: item.due = text.isEmpty ? nil : text
            case .remark: item.remark = text.isEmpty ? nil : text
            default: item.status = status(text)
            }
        }

        // Each item finds its row: where it was, or the one free row with its text after the list was sorted
        // or a row was added above it.
        var rowOf: [String: Int] = [:], claimed = Set<Int>()
        func known(_ item: MeetingItem) -> String { item.place?.seen[Role.text.rawValue] ?? "" }
        for item in items {
            guard let row = item.place?.row, !known(item).isEmpty, cell(row, .text) == known(item), claimed.insert(row).inserted else { continue }
            rowOf[item.id] = row
        }
        for item in items where item.place != nil && rowOf[item.id] == nil {
            let free = rows.filter { cell($0, .text) == known(item) && !claimed.contains($0) }
            if free.count == 1, claimed.insert(free[0]).inserted { rowOf[item.id] = free[0] }
        }

        // An item the list made that the file already holds takes that row: a colleague typed it there as well, or an
        // update was cut short after its text. Its other cells are compared like any change.
        var items = items, taken = Set<Int>()
        for index in items.indices where items[index].place == nil && items[index].kind == (decisions ? .decision : .action) {
            let own = plain(items[index].text)
            let free = rows.filter { plain(cell($0, .text)) == own && !claimed.contains($0) }
            guard !own.isEmpty, free.count == 1, claimed.insert(free[0]).inserted else { continue }
            items[index].place = .init(row: free[0], seen: [Role.text.rawValue: cell(free[0], .text)])
            rowOf[items[index].id] = free[0]
            taken.insert(free[0])
        }
        var number = link.column(.number).flatMap { column in rows.isEmpty ? 0 : rows.compactMap { Int(grid[$0]?[column] ?? "") }.max() }

        var placed: [MeetingItem] = [], waiting: [MeetingItem] = [], cells: [TemplateCell] = [], report = Report()
        for var item in items {
            guard var place = item.place else {
                waiting.append(item)
                continue
            }
            guard let row = rowOf[item.id] else {
                // The row left the file or was rewritten there. The file decides, unless the list holds a change for it.
                if fields.contains(where: { wanted(item, $0, seen: place.seen[$0.rawValue] ?? "") != nil }) {
                    report.skipped.append(String(localized: "“\(String(item.text.prefix(60)))” is no longer in the file."))
                    waiting.append(item)
                }
                continue
            }
            place.row = row
            var writes: [(role: Role, text: String)] = [], both = false
            for role in fields {
                let seen = place.seen[role.rawValue] ?? "", now = cell(row, role)
                if let want = wanted(item, role, seen: seen) {
                    if same(role, now, want) { place.seen[role.rawValue] = now } else if now == seen { writes.append((role, want)) } else { both = true }
                } else if now != seen {
                    take(now, role, into: &item)
                    place.seen[role.rawValue] = now
                }
            }
            // A row taken over without its number or date gets them, as a new row does.
            var rest: [TemplateCell] = []
            if write, !both, taken.contains(row) {
                func missing(_ role: Role) -> Int? { link.column(role).flatMap { grid[row]?[$0] == nil ? $0 : nil } }
                if let column = missing(.number), let last = number {
                    number = last + 1
                    rest.append(TemplateCell(row: row, column: column, value: "\(last + 1)"))
                }
                if let column = missing(.date) { rest.append(TemplateCell(row: row, column: column, value: day)) }
            }
            if both {
                report.skipped.append(String(localized: "Row \(row) was changed in the file as well: nothing was written there."))
            } else if !writes.isEmpty || !rest.isEmpty {
                report.changed += 1
                cells += rest
                for (role, text) in writes where write {
                    cells.append(TemplateCell(row: row, column: link.column(role) ?? 1, value: text))
                    place.seen[role.rawValue] = text
                }
            }
            item.place = place
            placed.append(item)
        }

        // Rows the list does not know yet: a colleague added them, or the file was just linked.
        for row in rows where !claimed.contains(row) {
            var item = MeetingItem(kind: decisions ? .decision : .action, text: "")
            var seen: [String: String] = [:]
            for role in fields {
                seen[role.rawValue] = cell(row, role)
                take(cell(row, role), role, into: &item)
            }
            if decisions, state == nil { item.status = .done }
            item.place = .init(row: row, seen: seen)
            placed.append(item)
        }
        placed.sort { ($0.place?.row ?? 0) < ($1.place?.row ?? 0) }

        // New items go below the last row of the list when those rows are free, else below everything on the tab.
        let fitting = waiting.filter { $0.place == nil && $0.kind == (decisions ? .decision : .action) }
        report.kept = waiting.filter { $0.place == nil }.count - fitting.count
        report.added = fitting.count
        var next = (rows.last ?? header) + 1
        if (next..<next + fitting.count).contains(where: { grid[$0] != nil }) { next = (grid.keys.max() ?? header) + 1 }
        let first = next
        if write {
            for index in waiting.indices where fitting.contains(where: { $0.id == waiting[index].id }) {
                var seen: [String: String] = [:]
                func put(_ role: Role, _ text: String) {
                    guard let column = link.column(role), !text.isEmpty else { return }
                    cells.append(TemplateCell(row: next, column: column, value: text))
                }
                for role in fields {
                    seen[role.rawValue] = text(of: waiting[index], role)
                    put(role, seen[role.rawValue] ?? "")
                }
                if let last = number {
                    number = last + 1
                    put(.number, "\(last + 1)")
                }
                put(.date, day)
                waiting[index].place = .init(row: next, seen: seen)
                next += 1
            }
        }

        guard write, !cells.isEmpty else { return (placed + waiting, link, nil, report, []) }
        let document = try package.xml(tab.path)
        if let model = rows.last, next > first { addRows(first..<next, like: model, to: document) }
        try ExcelWriter.write(cells, into: document, styles: ExcelStyles(package))
        package.set(tab.path, document)
        if next > first { try stretchTables(of: tab.path, in: &package, from: first - 1, to: next - 1) }
        try ExcelWriter.recalculate(&package)
        return (placed + waiting, link, try package.data(), report, cells)
    }

    // MARK: A file on SharePoint

    enum Stroke: Equatable { case key(String), text(String) }

    /// A cell's text without tabs and other control characters. Typed into Excel for the web they are keys: a tab
    /// would carry the rest of the text into another cell.
    static func plain(_ text: String) -> String {
        String(text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars.map { scalar -> Character in
            switch scalar.properties.generalCategory {
            case .lineSeparator, .paragraphSeparator: "\n"
            case .control: scalar == "\n" || scalar == "\r" ? "\n" : " "
            default: Character(scalar)
            }
        }).trimmed
    }

    /// The keys that put one value in one cell of Excel for the web: jump to the cell, type, confirm.
    static func strokes(for cell: TemplateCell) -> [Stroke] {
        let jump: [Stroke] = [.key("ctrl+g"), .text(cell.address), .key("return")]
        var text = plain(cell.value ?? "")
        if text.isEmpty { return jump + [.key("forwarddelete")] }
        // Typed text that starts like a formula would be run as one: an apostrophe in front keeps it text.
        if let first = text.first(where: { !$0.isWhitespace }), "=+-@".contains(first) { text = "'" + text }
        let lines = text.components(separatedBy: "\n").enumerated().flatMap { index, line in
            (index > 0 ? [Stroke.key("alt+return")] : []) + [.text(line)]
        }
        // The forward delete drops an ending Excel proposed from another row of the column.
        return jump + lines + [.key("forwarddelete"), .key("return")]
    }

    /// The address that hands over the file itself, where the given one opens it in Excel for the web.
    static func downloadAddress(_ address: URL) -> URL {
        guard var parts = URLComponents(url: address, resolvingAgainstBaseURL: false) else { return address }
        parts.queryItems = (parts.queryItems ?? []).filter { !["web", "download"].contains($0.name.lowercased()) }
            + [URLQueryItem(name: "download", value: "1")]
        return parts.url ?? address
    }

    // MARK: Rows and tables

    /// Gives each new row the look of the list's last row: its height and the style of every cell, without the content.
    /// shortcut: a formula or a merged cell of that row is not copied, copy them when a list has a calculated column.
    private static func addRows(_ numbers: Range<Int>, like model: Int, to document: XMLDocument) {
        guard let root = document.rootElement(), let data = root.elements.first(where: { $0.localName == "sheetData" }),
              let source = data.elements.first(where: { $0.integer("r") == model }) else { return }
        for number in numbers where !data.elements.contains(where: { $0.integer("r") == number }) {
            guard let row = source.copy() as? XMLElement else { continue }
            row.set("r", "\(number)")
            // The copied row says which columns it fills; the new row fills its own.
            row.removeAttribute(forName: "spans")
            for cell in row.elements {
                guard let place = cell.attribute(forName: "r")?.stringValue.flatMap({ ExcelTemplate.position($0) }) else { continue }
                cell.set("r", ExcelTemplate.address(row: number, column: place.column))
                cell.setChildren([])
                cell.removeAttribute(forName: "t")
            }
            data.insertChild(row, at: data.elements.firstIndex { ($0.integer("r") ?? 0) > number } ?? data.childCount)
        }
        // Other programs read no further than the tab says it reaches.
        if let dimension = root.elements.first(where: { $0.localName == "dimension" }),
           let range = dimension.attribute(forName: "ref")?.stringValue.flatMap({ ExcelTemplate.range($0) }),
           range.rows.upperBound < numbers.upperBound - 1 {
            dimension.set("ref", ExcelTemplate.address(row: range.rows.lowerBound, column: range.columns.lowerBound) + ":"
                + ExcelTemplate.address(row: numbers.upperBound - 1, column: range.columns.upperBound))
        }
    }

    /// An Excel table that ended on the list's last row grows along with the new rows.
    /// shortcut: a table with a totals row and a filter on the tab itself stay as they are; new rows land below them.
    private static func stretchTables(of sheet: String, in package: inout OfficePackage, from old: Int, to new: Int) throws {
        for table in PowerPointXML.relationships(of: sheet, in: package) where table.type == "table" && package.has(table.target) {
            let document = try package.xml(table.target)
            guard let root = document.rootElement(), (root.integer("totalsRowCount") ?? 0) == 0 else { continue }
            var grew = false
            for element in [root] + root.elements.filter({ $0.localName == "autoFilter" }) {
                guard let range = element.attribute(forName: "ref")?.stringValue.flatMap({ ExcelTemplate.range($0) }),
                      range.rows.upperBound == old else { continue }
                element.set("ref", ExcelTemplate.address(row: range.rows.lowerBound, column: range.columns.lowerBound) + ":"
                    + ExcelTemplate.address(row: new, column: range.columns.upperBound))
                grew = true
            }
            if grew { package.set(table.target, document) }
        }
    }

    // MARK: The file

    /// Excel keeps a small "~$" file beside a workbook while it has it open.
    static func isOpenInExcel(_ url: URL) -> Bool {
        let beside = (try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
        return beside.contains { $0.hasPrefix("~$") && url.lastPathComponent.hasSuffix($0.dropFirst(2)) }
    }

    /// Keeps the file as it was before a change, and the last five of those copies.
    static func backUp(_ data: Data, named name: String, in directory: URL, at date: Date = Date()) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let stamp = formatter.string(from: date)
        try data.write(to: directory.appendingPathComponent("\(stamp) \(name)"), options: .atomic)
        let copies = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(name) }.sorted()
        for old in copies.dropLast(5) { try? FileManager.default.removeItem(at: directory.appendingPathComponent(old)) }
    }
}
