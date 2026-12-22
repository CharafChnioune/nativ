import Foundation

/// One cell of a tab of an Excel template: a label that stays, or a cell that can be filled in.
struct TemplateCell: Codable, Equatable, Sendable {
    let row: Int
    /// From 1: column A.
    let column: Int
    /// The columns a merged cell takes.
    var span = 1
    /// What the template holds here, as Excel shows it. Empty for a cell to fill in.
    var text = ""
    var formula = false
    /// True for a formula and for a label of the form: the agents cannot write there.
    var locked = false
    /// The words a rule of the template colours this cell for, such as a status.
    var words: [String] = []
    /// What was filled in. Nil keeps what the template holds.
    var value: String?

    var address: String { ExcelTemplate.address(row: row, column: column) }
}

/// A tab of an Excel template, with the cells of its form.
struct TemplateSheet: Codable, Equatable, Sendable, Identifiable {
    /// The id of the tab's section.
    let id: String
    var name: String
    /// The tab's part inside the file.
    let path: String
    var cells: [TemplateCell]
    /// Merged ranges, such as "C3:E3": an address inside one stands for its first cell.
    var merges: [String]

    func index(of address: String) -> Int? {
        guard var place = ExcelTemplate.position(address.uppercased().replacingOccurrences(of: "$", with: "")) else { return nil }
        for merge in merges {
            if let range = ExcelTemplate.range(merge), range.rows.contains(place.row), range.columns.contains(place.column) {
                place = (range.rows.lowerBound, range.columns.lowerBound)
                break
            }
        }
        return cells.firstIndex { $0.row == place.row && $0.column == place.column }
    }

    /// The tab as the agents see it: one line for each row, with the address of every cell.
    var map: String {
        func short(_ text: String) -> String {
            let line = text.replacingOccurrences(of: "\n", with: " ")
            return "\"" + (line.count > 120 ? line.prefix(120) + "…" : line) + "\""
        }
        func describe(_ cell: TemplateCell) -> String {
            let content =
                if let value = cell.value { "= " + short(value) }
                else if cell.formula { "formula" }
                else if cell.text.isEmpty { "_" }
                else if cell.locked { short(cell.text) }
                else { "~" + short(cell.text) }
            let words = cell.words.isEmpty || cell.locked ? "" : " [" + cell.words.joined(separator: "/") + "]"
            return "\(cell.address) \(content)\(words)"
        }
        var lines: [String] = []
        // Rows that are empty alike are told once: a list form has dozens of them.
        var run: (first: Int, last: Int, columns: String)?
        func close() {
            guard let open = run else { return }
            let rows = open.first == open.last ? "\(open.first)" : "\(open.first)-\(open.last)"
            lines.append("\(rows): empty, to fill in, in columns \(open.columns)")
            run = nil
        }
        for (row, cells) in Dictionary(grouping: cells, by: \.row).sorted(by: { $0.key < $1.key }) {
            let ordered = cells.sorted { $0.column < $1.column }
            if ordered.allSatisfy({ $0.value == nil && $0.text.isEmpty && !$0.formula && $0.words.isEmpty }) {
                let columns = ordered.map { String($0.address.prefix { $0.isLetter }) }.joined(separator: " ")
                if let open = run, open.columns == columns, open.last == row - 1 {
                    run = (open.first, row, columns)
                } else {
                    close()
                    run = (row, row, columns)
                }
                continue
            }
            close()
            lines.append("\(row): " + ordered.map(describe).joined(separator: " | "))
        }
        close()
        return String(lines.joined(separator: "\n").prefix(12_000))
    }
}

/// The number formats of a workbook, as far as filling in needs them.
struct ExcelStyles {
    enum Kind: Equatable { case general, number, percent, date, text }

    private struct Format {
        var number: Int
        var drawn: Bool
    }

    private var formats: [Format] = []
    private var codes: [Int: String] = [:]

    init(_ package: OfficePackage) {
        guard let root = try? package.xml("xl/styles.xml").rootElement() else { return }
        func list(_ name: String) -> [XMLElement] { root.elements.first { $0.localName == name }?.elements ?? [] }
        for entry in list("numFmts") {
            if let id = entry.integer("numFmtId") { codes[id] = entry.attribute(forName: "formatCode")?.stringValue ?? "" }
        }
        let borders = list("borders").map { border in border.elements.contains { $0.attribute(forName: "style") != nil } }
        let fills = list("fills").map { fill in
            let pattern = fill.elements.first?.attribute(forName: "patternType")?.stringValue
            return pattern != nil && pattern != "none" && pattern != "gray125"
        }
        formats = list("cellXfs").map { entry in
            let border = entry.integer("borderId") ?? 0, fill = entry.integer("fillId") ?? 0
            return Format(
                number: entry.integer("numFmtId") ?? 0,
                drawn: (borders.indices.contains(border) && borders[border]) || (fills.indices.contains(fill) && fills[fill]))
        }
    }

    func kind(of style: Int) -> Kind {
        guard formats.indices.contains(style) else { return .general }
        let id = formats[style].number
        switch id {
        case 0: return .general
        case 9, 10: return .percent
        case 14...22, 27...36, 45...47, 50...58: return .date
        case 49: return .text
        default: break
        }
        guard let code = codes[id] else { return .number }
        // Quoted text, colours and escaped characters are not part of the pattern itself.
        let pattern = code.replacingOccurrences(of: #""[^"]*"|\[[^\]]*\]|\\."#, with: "", options: .regularExpression).lowercased()
        if pattern.contains("%") { return .percent }
        if pattern.contains("y") || pattern.contains("d") || (pattern.contains("m") && !pattern.contains("0")) { return .date }
        if pattern.contains("0") || pattern.contains("#") { return .number }
        return pattern.contains("@") ? .text : .general
    }
}

/// Reads what an Excel template asks for: every visible tab with the cells of its form.
enum ExcelTemplate {
    static let sheetLimit = 10
    static let cellLimit = 1_500
    static let rowLimit = 300
    // shortcut: a form is read this wide and this far down, raise these when a real template is larger.
    static let columnLimit = 100
    static let reach = 2_000
    static let mergeLimit = 2_000
    /// Text in the first column that is longer than this explains something: it is no label.
    static let labelLimit = 60

    static func outline(of data: Data) throws -> TemplateOutline {
        let package = try OfficePackage(data)
        let workbook = try package.xml("xl/workbook.xml")
        let strings = sharedStrings(in: package)
        let styles = ExcelStyles(package)
        let areas = printAreas(of: workbook)

        var sheets: [TemplateSheet] = []
        for worksheet in try worksheets(in: package).prefix(sheetLimit) {
            guard let root = try package.xml(worksheet.path).rootElement() else { continue }
            let sheet = read(
                root, id: "s\(sheets.count + 1)", name: worksheet.name, path: worksheet.path,
                area: areas[worksheet.index], strings: strings, styles: styles)
            if sheet.cells.contains(where: { !$0.locked }) { sheets.append(sheet) }
        }
        guard !sheets.isEmpty else {
            throw DocumentProblem(String(localized: "This workbook has no cells to fill in."))
        }

        var outline = TemplateOutline()
        outline.sections = sheets.map { .init(id: $0.id, title: $0.name, level: 1, guidance: "") }
        outline.sheets = sheets
        if let theme = PowerPointXML.relationships(of: "xl/workbook.xml", in: package).first(where: { $0.type == "theme" }) {
            outline.colors = package.accentColors(of: theme.target)
        }
        return outline
    }

    // MARK: Addresses

    static func address(row: Int, column: Int) -> String { MeetingActionsSpreadsheet.columnName(column - 1) + String(row) }

    /// "C3" as row 3, column 3. Nil for anything else.
    static func position(_ address: some StringProtocol) -> (row: Int, column: Int)? {
        let letters = address.prefix { $0.isASCII && $0.isLetter }
        guard (1...3).contains(letters.count), let row = Int(address.dropFirst(letters.count)), (1...1_048_576).contains(row)
        else { return nil }
        return (row, letters.uppercased().unicodeScalars.reduce(0) { $0 * 26 + Int($1.value) - 64 })
    }

    /// "C3:E4" as its rows and columns; a single address is a range of one.
    static func range(_ text: some StringProtocol) -> (rows: ClosedRange<Int>, columns: ClosedRange<Int>)? {
        let corners = text.replacingOccurrences(of: "$", with: "").split(separator: ":")
        guard corners.count <= 2, let first = corners.first.flatMap({ position($0) }),
            let last = corners.last.flatMap({ position($0) })
        else { return nil }
        return (min(first.row, last.row)...max(first.row, last.row), min(first.column, last.column)...max(first.column, last.column))
    }

    // MARK: Values

    /// A number as a person writes it, in Dutch or plain: 1250, 1.250, 12,5 or -3.4. Nil for anything with words,
    /// and for a code with a zero in front, which must stay text.
    static func number(_ text: String) -> Double? {
        let text = text.trimmed
        guard text.range(of: #"^-?(\d+|\d{1,3}(\.\d{3})+)(,\d+)?$|^-?\d+\.\d+$"#, options: .regularExpression) != nil,
            text.range(of: #"^-?0\d"#, options: .regularExpression) == nil
        else { return nil }
        return DocumentAgent.number(text)
    }

    /// The day a text names (2027-03-14 or 14-3-2027) as Excel counts days.
    static func serialDay(_ text: String) -> Int? {
        let parts = text.trimmed.split(whereSeparator: { $0 == "-" || $0 == "/" }).map { Int($0) }
        guard parts.count == 3, let first = parts[0], let second = parts[1], let third = parts[2] else { return nil }
        let (year, day) = first > 31 ? (first, third) : (third, first)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let components = DateComponents(year: year, month: second, day: day)
        guard (1900...9999).contains(year), components.isValidDate(in: calendar), let date = calendar.date(from: components),
            let start = calendar.date(from: DateComponents(year: 1899, month: 12, day: 30))
        else { return nil }
        return calendar.dateComponents([.day], from: start, to: date).day
    }

    // MARK: Reading

    /// The worksheets a person sees, with their part and their place among all tabs.
    static func worksheets(in package: OfficePackage) throws -> [(name: String, path: String, index: Int)] {
        let workbook = try package.xml("xl/workbook.xml")
        let targets = Dictionary(
            PowerPointXML.relationships(of: "xl/workbook.xml", in: package).map { ($0.id, ($0.type, $0.target)) },
            uniquingKeysWith: { first, _ in first })
        let entries = workbook.rootElement()?.elements.first { $0.localName == "sheets" }?.elements ?? []
        return entries.enumerated().compactMap { index, entry in
            guard (entry.attribute(forName: "state")?.stringValue ?? "visible") == "visible",
                let id = entry.attribute(forLocalName: "id", uri: PowerPointXML.relationships)?.stringValue,
                let target = targets[id], target.0 == "worksheet", package.has(target.1),
                let name = entry.attribute(forName: "name")?.stringValue
            else { return nil }
            return (name, target.1, index)
        }
    }

    /// What every cell of a tab shows, by row and column: for a list, which has no form to find.
    static func grid(of path: String, in package: OfficePackage) throws -> [Int: [Int: String]] {
        let strings = sharedStrings(in: package), styles = ExcelStyles(package)
        let rows = try package.xml(path).rootElement()?.elements.first { $0.localName == "sheetData" }?.elements ?? []
        var grid: [Int: [Int: String]] = [:]
        for cell in rows.flatMap(\.elements) where cell.localName == "c" {
            guard let place = cell.attribute(forName: "r")?.stringValue.flatMap({ position($0) }) else { continue }
            let text = shown(cell, strings: strings, kind: styles.kind(of: cell.integer("s") ?? 0)).trimmed
            if !text.isEmpty { grid[place.row, default: [:]][place.column] = text }
        }
        return grid
    }

    private static func sharedStrings(in package: OfficePackage) -> [String] {
        let root = try? package.xml("xl/sharedStrings.xml").rootElement()
        return root?.elements.filter { $0.localName == "si" }.map(richText) ?? []
    }

    /// The text of a shared or inline string: its runs, without the phonetic spelling.
    private static func richText(_ item: XMLElement) -> String {
        item.elements.map { child in
            switch child.localName {
            case "t": child.stringValue ?? ""
            case "r": child.elements.filter { $0.localName == "t" }.map { $0.stringValue ?? "" }.joined()
            default: ""
            }
        }.joined()
    }

    /// The print area of each tab, by the tab's place: it marks where the form ends.
    private static func printAreas(of workbook: XMLDocument) -> [Int: [(rows: ClosedRange<Int>, columns: ClosedRange<Int>)]] {
        let names = workbook.rootElement()?.elements.first { $0.localName == "definedNames" }?.elements ?? []
        var areas: [Int: [(rows: ClosedRange<Int>, columns: ClosedRange<Int>)]] = [:]
        for name in names where name.attribute(forName: "name")?.stringValue == "_xlnm.Print_Area" {
            guard let sheet = name.integer("localSheetId") else { continue }
            areas[sheet] = (name.stringValue ?? "").split(separator: ",").compactMap { part in
                part.split(separator: "!").last.flatMap { range($0) }
            }
        }
        return areas
    }

    private static func read(
        _ root: XMLElement, id: String, name: String, path: String,
        area: [(rows: ClosedRange<Int>, columns: ClosedRange<Int>)]?, strings: [String], styles: ExcelStyles
    ) -> TemplateSheet {
        func child(_ name: String) -> [XMLElement] { root.elements.first { $0.localName == name }?.elements ?? [] }
        let merges = Array(child("mergeCells").compactMap { $0.attribute(forName: "ref")?.stringValue }.prefix(mergeLimit))
        let merged = merges.compactMap { range($0) }

        struct Found { var text: String; var formula: Bool; var style: Int }
        var found: [Int: [Int: Found]] = [:]
        for row in child("sheetData") {
            for cell in row.elements where cell.localName == "c" {
                guard let place = cell.attribute(forName: "r")?.stringValue.flatMap({ position($0) }) else { continue }
                let style = cell.integer("s") ?? 0
                found[place.row, default: [:]][place.column] = Found(
                    text: shown(cell, strings: strings, kind: styles.kind(of: style)).trimmed,
                    formula: cell.elements.contains { $0.localName == "f" }, style: style)
            }
        }

        // The print area says where the form is; without one it is what holds text, and some rows below it.
        var bounds: (rows: ClosedRange<Int>, columns: ClosedRange<Int>)
        if let area, let first = area.first {
            bounds = area.dropFirst().reduce(first) { sum, next in
                (min(sum.rows.lowerBound, next.rows.lowerBound)...max(sum.rows.upperBound, next.rows.upperBound),
                 min(sum.columns.lowerBound, next.columns.lowerBound)...max(sum.columns.upperBound, next.columns.upperBound))
            }
        } else {
            let filled = found.flatMap { row, cells in cells.filter { !$0.value.text.isEmpty || $0.value.formula }.map { (row, $0.key) } }
            guard let lastRow = filled.map(\.0).max(), let firstColumn = filled.map(\.1).min(), var lastColumn = filled.map(\.1).max()
            else { return TemplateSheet(id: id, name: name, path: path, cells: [], merges: []) }
            for merge in merged where merge.columns.lowerBound <= lastColumn { lastColumn = max(lastColumn, merge.columns.upperBound) }
            bounds = (1...(lastRow + 20), firstColumn...lastColumn)
        }

        // A print area can name the whole sheet.
        bounds.rows = bounds.rows.lowerBound...min(bounds.rows.upperBound, bounds.rows.lowerBound + reach - 1)
        bounds.columns = bounds.columns.lowerBound...min(bounds.columns.upperBound, bounds.columns.lowerBound + columnLimit - 1)

        // The merged ranges inside the form, by their first cell; every other cell of a range is covered. A range
        // is asked about, never listed cell by cell: one range can span the whole sheet.
        var heads: [Int: [Int: Int]] = [:]
        for merge in merged where bounds.rows.contains(merge.rows.lowerBound) && bounds.columns.contains(merge.columns.lowerBound) {
            heads[merge.rows.lowerBound, default: [:]][merge.columns.lowerBound] =
                merge.columns.clamped(to: bounds.columns).count
        }
        func covered(_ row: Int, _ column: Int) -> Bool {
            merged.contains {
                $0.rows.contains(row) && $0.columns.contains(column)
                    && (row != $0.rows.lowerBound || column != $0.columns.lowerBound)
            }
        }

        let firstTextColumn = found.filter { bounds.rows.contains($0.key) }.values
            .flatMap { $0.filter { bounds.columns.contains($0.key) && !$0.value.text.isEmpty }.map(\.key) }.min()
        var cells: [TemplateCell] = []
        let rows = Set(found.keys).union(heads.keys).filter(bounds.rows.contains).sorted().prefix(rowLimit)
        for row in rows {
            let columns = Set(found[row]?.keys.map { $0 } ?? []).union(heads[row]?.keys.map { $0 } ?? [])
            for column in columns.sorted() where bounds.columns.contains(column) && !covered(row, column) {
                let content = found[row]?[column]
                let text = content?.text ?? "", formula = content?.formula ?? false
                let span = heads[row]?[column]
                // An empty cell without any style is no part of the form.
                guard !text.isEmpty || formula || span != nil || (content?.style ?? 0) != 0 else { continue }
                let isLabel = !text.isEmpty
                    && (text.hasSuffix(":") || (column == firstTextColumn && text.count <= labelLimit && !text.contains(where: \.isNumber)))
                cells.append(TemplateCell(
                    row: row, column: column, span: span ?? 1, text: text, formula: formula, locked: formula || isLabel))
                if cells.count >= cellLimit { break }
            }
            if cells.count >= cellLimit { break }
        }

        for (area, words) in colouredWords(root) {
            for index in cells.indices where area.rows.contains(cells[index].row) && area.columns.contains(cells[index].column) {
                cells[index].words += words.filter { !cells[index].words.contains($0) }
            }
        }
        return TemplateSheet(id: id, name: name, path: path, cells: cells, merges: merges)
    }

    /// What a cell shows.
    private static func shown(_ cell: XMLElement, strings: [String], kind: ExcelStyles.Kind) -> String {
        let value = cell.elements.first { $0.localName == "v" }?.stringValue ?? ""
        switch cell.attribute(forName: "t")?.stringValue {
        case "s": return Int(value).flatMap { strings.indices.contains($0) ? strings[$0] : nil } ?? ""
        case "inlineStr": return cell.elements.first { $0.localName == "is" }.map(richText) ?? ""
        case "b": return value == "1" ? "TRUE" : value == "0" ? "FALSE" : ""
        case "str", "e": return value
        default:
            guard let number = Double(value), number.isFinite, abs(number) < 1e15 else { return value }
            if kind == .percent { return format(number * 100) + "%" }
            if kind == .date, (1...2_958_465).contains(number) {
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = .gmt
                let start = calendar.date(from: DateComponents(year: 1899, month: 12, day: 30))!
                let day = calendar.date(byAdding: .day, value: Int(number), to: start)!
                let parts = calendar.dateComponents([.day, .month, .year], from: day)
                return "\(parts.day!)-\(parts.month!)-\(parts.year!)"
            }
            return value
        }
    }

    /// A number without a needless ".0".
    static func format(_ number: Double) -> String {
        number == number.rounded() && abs(number) < 1e15 ? String(Int(number)) : String(number)
    }

    /// The words the template's rules colour, and its lists to choose from, with the cells they hold for.
    private static func colouredWords(_ root: XMLElement) -> [(area: (rows: ClosedRange<Int>, columns: ClosedRange<Int>), words: [String])] {
        var result: [(area: (rows: ClosedRange<Int>, columns: ClosedRange<Int>), words: [String])] = []
        func add(_ sqref: String?, _ words: [String]) {
            let words = words.compactMap { DocumentBlock.clean($0, limit: 60) }
            guard !words.isEmpty else { return }
            for part in (sqref ?? "").split(separator: " ") {
                if let area = range(part) { result.append((area, words)) }
            }
        }
        func quoted(_ formula: String?) -> String? {
            guard let formula, formula.count > 1, formula.hasPrefix("\""), formula.hasSuffix("\"") else { return nil }
            return String(formula.dropFirst().dropLast())
        }
        for block in root.elements where block.localName == "conditionalFormatting" {
            add(block.attribute(forName: "sqref")?.stringValue, block.elements.compactMap { rule in
                switch rule.attribute(forName: "type")?.stringValue {
                case "containsText", "beginsWith": rule.attribute(forName: "text")?.stringValue
                case "cellIs" where rule.attribute(forName: "operator")?.stringValue == "equal":
                    quoted(rule.elements.first { $0.localName == "formula" }?.stringValue)
                default: nil
                }
            })
        }
        for rule in root.elements.first(where: { $0.localName == "dataValidations" })?.elements ?? []
        where rule.attribute(forName: "type")?.stringValue == "list" {
            add(rule.attribute(forName: "sqref")?.stringValue,
                quoted(rule.elements.first { $0.localName == "formula1" }?.stringValue)?.components(separatedBy: ",") ?? [])
        }
        return result
    }
}

extension DocumentDraft {
    /// Fills cells of a tab by their address. A label or a formula is refused; an empty value puts back what the
    /// template held. Returns the addresses filled and, for each other one, why not.
    mutating func setCells(sheet: String, values: [String: String]) throws -> (filled: [String], refused: [String]) {
        guard var sheets,
            let index = sheets.firstIndex(where: { $0.id == sheet || $0.name.caseInsensitiveCompare(sheet) == .orderedSame })
        else {
            throw DocumentProblem(
                "There is no tab \"\(sheet)\". The tabs are: \((self.sheets ?? []).map { "\($0.id) \"\($0.name)\"" }.joined(separator: ", ")).")
        }
        var filled: [String] = [], refused: [String] = []
        for (address, value) in values.sorted(by: { $0.key < $1.key }) {
            guard let cell = sheets[index].index(of: address) else {
                refused.append("\(address) is not a cell of this form")
                continue
            }
            let existing = sheets[index].cells[cell]
            guard !existing.locked else {
                refused.append(existing.formula
                    ? "\(address) holds a formula" : "\(address) holds the form's own label \"\(existing.text.prefix(40))\"")
                continue
            }
            let text = DocumentBlock.clean(value, limit: 2_000)
            sheets[index].cells[cell].value = text == existing.text ? nil : text
            filled.append(existing.address)
        }
        self.sheets = sheets
        return (filled, refused)
    }
}

extension XMLElement {
    /// An attribute that holds a whole number.
    func integer(_ name: String) -> Int? { attribute(forName: name)?.stringValue.flatMap { Int($0) } }
}

extension OfficePackage {
    /// The accent colours of a theme part, as six hex digits.
    func accentColors(of theme: String) -> [String] {
        guard let root = try? xml(theme).rootElement() else { return [] }
        var colors: [String] = []
        for index in 1...6 {
            let value = root.descendants("accent\(index)", uri: WordXML.drawing).first?
                .descendants("srgbClr", uri: WordXML.drawing).first?.attribute(forName: "val")?.stringValue?.uppercased()
            if let value, value.range(of: "^[0-9A-F]{6}$", options: .regularExpression) != nil, !colors.contains(value) {
                colors.append(value)
            }
        }
        return colors
    }
}
