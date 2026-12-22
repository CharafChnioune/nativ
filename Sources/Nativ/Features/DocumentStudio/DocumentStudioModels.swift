import Foundation

/// A reason a block, field or section was refused. The text goes back to the model as a tool result.
struct DocumentProblem: LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// One block of a section. The same shape is the argument of the agents' `write_section` tool.
struct DocumentBlock: Codable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case paragraph, heading, bullets, numbered, table, chart, diagram
        /// A question of a questionnaire: with choices in `items`, or open without.
        case question
    }

    enum Chart: String, Codable, CaseIterable, Sendable {
        case bar, stackedBar = "stacked_bar", line, area, pie, donut, scatter, radar
    }

    struct Series: Codable, Equatable, Sendable {
        var name: String
        var values: [Double]
    }

    static let textLimit = 8_000
    static let itemLimit = 60
    static let columnLimit = 12
    static let rowLimit = 80
    static let categoryLimit = 40
    static let seriesLimit = 8
    static let diagramLimit = 6_000
    /// The first word of a Mermaid diagram this app renders.
    static let diagramKinds: Set<String> = [
        "flowchart", "graph", "gantt", "timeline", "mindmap", "sequenceDiagram", "stateDiagram-v2",
        "stateDiagram", "classDiagram", "erDiagram", "journey", "quadrantChart", "pie", "gitGraph",
    ]

    var type: Kind
    var text: String?
    var items: [String]?
    var columns: [String]?
    var rows: [[String]]?
    var chart: Chart?
    var title: String?
    var categories: [String]?
    var series: [Series]?
    var unit: String?
    var mermaid: String?
    var caption: String?

    var isVisual: Bool { type == .chart || type == .diagram }

    /// The block with only the parts its kind uses, or the reason it cannot go into a document.
    func validated() throws -> DocumentBlock {
        var block = DocumentBlock(type: type)
        block.caption = Self.clean(caption, limit: 300)
        switch type {
        case .paragraph, .heading:
            guard let text = Self.clean(text, limit: Self.textLimit) else {
                throw DocumentProblem("A \(type.rawValue) needs a non-empty \"text\".")
            }
            block.text = text
            block.caption = nil
        case .question:
            guard let text = Self.clean(text, limit: 1_000) else {
                throw DocumentProblem("A question needs a non-empty \"text\".")
            }
            let choices = (items ?? []).compactMap { Self.clean($0, limit: 300) }
            guard choices.count != 1, choices.count <= 10 else {
                throw DocumentProblem("A choice question needs 2 to 10 \"items\"; leave \"items\" out for an open question.")
            }
            block.text = text
            block.items = choices.isEmpty ? nil : choices
            block.caption = nil
        case .bullets, .numbered:
            let items = (items ?? []).compactMap { Self.clean($0, limit: Self.textLimit) }
            guard !items.isEmpty, items.count <= Self.itemLimit else {
                throw DocumentProblem("A list needs 1 to \(Self.itemLimit) non-empty \"items\".")
            }
            block.items = items
            block.caption = nil
        case .table:
            let columns = (columns ?? []).map { Self.clean($0, limit: 200) ?? "" }
            guard (1...Self.columnLimit).contains(columns.count) else {
                throw DocumentProblem("A table needs 1 to \(Self.columnLimit) \"columns\".")
            }
            let rows = (rows ?? []).map { $0.map { Self.clean($0, limit: 2_000) ?? "" } }
            guard (1...Self.rowLimit).contains(rows.count), rows.allSatisfy({ $0.count == columns.count }) else {
                throw DocumentProblem(
                    "A table needs 1 to \(Self.rowLimit) \"rows\", each with exactly \(columns.count) cells (one per column).")
            }
            block.columns = columns
            block.rows = rows
        case .chart:
            guard let chart else {
                throw DocumentProblem(
                    "A chart needs \"chart\": one of \(Chart.allCases.map(\.rawValue).joined(separator: ", ")).")
            }
            let categories = (categories ?? []).map { Self.clean($0, limit: 80) ?? "" }
            let series = (series ?? []).map { Series(name: Self.clean($0.name, limit: 80) ?? "", values: $0.values) }
            guard (1...Self.categoryLimit).contains(categories.count) else {
                throw DocumentProblem("A chart needs 1 to \(Self.categoryLimit) \"categories\".")
            }
            guard (1...Self.seriesLimit).contains(series.count),
                series.allSatisfy({ $0.values.count == categories.count && $0.values.allSatisfy(\.isFinite) })
            else {
                throw DocumentProblem(
                    "A chart needs 1 to \(Self.seriesLimit) \"series\", each with exactly \(categories.count) numbers (one per category).")
            }
            if chart == .pie || chart == .donut, series.count != 1 {
                throw DocumentProblem("A \(chart.rawValue) chart takes exactly one series.")
            }
            block.chart = chart
            block.title = Self.clean(title, limit: 120)
            block.categories = categories
            block.series = series
            block.unit = Self.clean(unit, limit: 12)
        case .diagram:
            guard let source = Self.clean(mermaid, limit: Self.diagramLimit) else {
                throw DocumentProblem("A diagram needs Mermaid source in \"mermaid\" (at most \(Self.diagramLimit) characters).")
            }
            let first = source.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
            guard Self.diagramKinds.contains(first) else {
                throw DocumentProblem(
                    "The Mermaid source must start with one of: \(Self.diagramKinds.sorted().joined(separator: ", ")).")
            }
            block.mermaid = source
        }
        return block
    }

    static func clean(_ text: String?, limit: Int) -> String? {
        guard let text else { return nil }
        let kept = String(text.unicodeScalars.filter { $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return kept.isEmpty ? nil : String(kept.prefix(limit))
    }
}

/// What a template asks for: the names to fill in, its headings with their guidance, and its form tables.
struct TemplateOutline: Codable, Equatable, Sendable {
    struct Section: Codable, Equatable, Sendable, Identifiable {
        let id: String
        var title: String
        var level: Int
        /// The template's own explanation of what belongs here.
        var guidance: String
    }

    struct Table: Codable, Equatable, Sendable, Identifiable {
        let id: String
        var sectionID: String?
        /// Every cell as text. An empty cell is one to fill in.
        var cells: [[String]]
    }

    var fields: [String] = []
    var sections: [Section] = []
    var tables: [Table] = []
    /// The tabs of a workbook; its cells are filled in by their address.
    var sheets: [TemplateSheet]? = nil
    /// House colours as six hex digits, the main colour first.
    var colors: [String] = []
}

/// An empty template the user uploaded, kept for reuse.
struct DocumentTemplate: Codable, Equatable, Identifiable, Sendable {
    enum Format: String, Codable, Sendable {
        case word, powerPoint, excel
        /// A workbook with macros: they stay in the file.
        case excelMacro
        /// A questionnaire for Microsoft Forms, made without a template.
        case questionnaire

        /// The extension of a filled-in document.
        var fileExtension: String {
            switch self {
            case .word, .questionnaire: "docx"
            case .powerPoint: "pptx"
            case .excel: "xlsx"
            case .excelMacro: "xlsm"
            }
        }

        var isExcel: Bool { self == .excel || self == .excelMacro }

        init?(templateExtension: String) {
            switch templateExtension.lowercased() {
            case "docx", "dotx": self = .word
            case "pptx", "potx": self = .powerPoint
            case "xlsx", "xltx": self = .excel
            case "xlsm": self = .excelMacro
            default: return nil
            }
        }
    }

    let id: UUID
    var name: String
    /// The stored copy inside the library's folder.
    let fileName: String
    let format: Format
    let addedAt: Date
    var outline: TemplateOutline
}

/// A document being drafted: the template's structure plus what the agents wrote so far.
struct DocumentDraft: Codable, Equatable, Identifiable, Sendable {
    struct Section: Codable, Equatable, Sendable, Identifiable {
        let id: String
        var title: String
        var level: Int
        var guidance: String
        var blocks: [DocumentBlock] = []
        /// A slide the presentation goes without.
        var leftOut: Bool? = nil
    }

    struct Question: Codable, Equatable, Sendable, Identifiable {
        let id: UUID
        var sectionID: String?
        var text: String
    }

    struct Message: Codable, Equatable, Sendable, Identifiable {
        /// `others` is what the other side of a meeting said.
        enum Role: String, Codable, Sendable { case user, assistant, activity, others }
        let id: UUID
        let role: Role
        var text: String
        let date: Date
        /// Spoken and written out by the app, not typed.
        var heard: Bool? = nil
    }

    static let sectionLimit = 80

    let id: UUID
    var title: String
    let templateName: String
    let format: DocumentTemplate.Format
    /// False for a template without headings of its own: the agents then add the sections.
    let hasFixedSections: Bool
    var fieldNames: [String]
    var fields: [String: String] = [:]
    var sections: [Section]
    var tables: [TemplateOutline.Table]
    var sheets: [TemplateSheet]? = nil
    /// For each form table, the cells that hold text of the template itself: the labels of the form.
    let labelCells: [String: [[Bool]]]
    var colors: [String]
    var questions: [Question] = []
    var messages: [Message] = []
    let createdAt: Date
    var updatedAt: Date

    init(template: DocumentTemplate, title: String, id: UUID = UUID(), now: Date = Date()) {
        self.id = id
        self.title = title
        templateName = template.name
        format = template.format
        hasFixedSections = !template.outline.sections.isEmpty
        fieldNames = template.outline.fields
        sections = template.outline.sections.map {
            Section(id: $0.id, title: $0.title, level: $0.level, guidance: $0.guidance)
        }
        tables = template.outline.tables
        sheets = template.outline.sheets
        labelCells = Dictionary(tables.map { ($0.id, $0.cells.map { $0.map { !$0.isEmpty } }) }, uniquingKeysWith: { first, _ in first })
        colors = template.outline.colors
        createdAt = now
        updatedAt = now
    }

    // MARK: What the agents' tools do

    mutating func write(sectionID: String, blocks: [DocumentBlock]) throws {
        guard let index = sections.firstIndex(where: { $0.id == sectionID }) else {
            throw DocumentProblem("There is no section \"\(sectionID)\". Call document_outline for the section ids.")
        }
        guard blocks.count <= 60 else { throw DocumentProblem("A section takes at most 60 blocks.") }
        guard blocks.allSatisfy({ format == .questionnaire ? $0.type == .question || $0.type == .paragraph : $0.type != .question }) else {
            throw DocumentProblem(
                format == .questionnaire
                    ? "A questionnaire takes only question blocks and an explaining paragraph."
                    : "A question block belongs only in a questionnaire.")
        }
        sections[index].blocks = try blocks.map { try $0.validated() }
        sections[index].leftOut = nil
        questions.removeAll { $0.sectionID == sectionID }
    }

    /// Leaves a slide out of the presentation. Writing the section again brings it back.
    mutating func leaveOut(sectionID: String) throws {
        guard format == .powerPoint else { throw DocumentProblem("Only a slide of a presentation can be left out.") }
        guard let index = sections.firstIndex(where: { $0.id == sectionID }) else {
            throw DocumentProblem("There is no section \"\(sectionID)\". Call document_outline for the section ids.")
        }
        sections[index].blocks = []
        sections[index].leftOut = true
        questions.removeAll { $0.sectionID == sectionID }
    }

    mutating func setFields(_ values: [String: String]) throws {
        for (name, value) in values {
            guard let known = fieldNames.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw DocumentProblem(
                    "There is no field \"\(name)\". The fields are: \(fieldNames.joined(separator: ", ")).")
            }
            fields[known] = DocumentBlock.clean(value.replacingOccurrences(of: "\n", with: " "), limit: 300)
        }
    }

    /// Fills cells of a form table. `rows` has the table's own shape; a nil keeps the cell as it is.
    mutating func fillTable(id: String, rows: [[String?]]) throws {
        guard let index = tables.firstIndex(where: { $0.id == id }) else {
            throw DocumentProblem("There is no table \"\(id)\". Call document_outline for the table ids.")
        }
        var cells = tables[index].cells
        guard rows.count <= cells.count, zip(rows, cells).allSatisfy({ $0.count <= $1.count }) else {
            throw DocumentProblem(
                "Table \"\(id)\" has \(cells.count) rows of \(cells.first?.count ?? 0) cells; give at most that many.")
        }
        for (r, row) in rows.enumerated() {
            for (c, value) in row.enumerated() {
                guard let value else { continue }
                let text = DocumentBlock.clean(value, limit: 2_000) ?? ""
                // A model that sends the values one cell too far to the left would wipe the labels of the form.
                if labelCells[id]?[r][c] == true, text != cells[r][c] {
                    throw DocumentProblem(
                        "Row \(r + 1), cell \(c + 1) of table \"\(id)\" holds the form's own text \"\(cells[r][c].prefix(40))\" and stays as it is. "
                            + "Put each value in a cell marked _ and give an empty text for every other cell.")
                }
                cells[r][c] = text
            }
        }
        tables[index].cells = cells
    }

    /// A presentation always takes another slide; a Word template only when it has no headings of its own.
    var canAddSections: Bool { !hasFixedSections || format == .powerPoint }

    /// Adds a section, where the template allows that. Returns the new section's id.
    @discardableResult
    mutating func addSection(title: String, after sectionID: String? = nil) throws -> String {
        guard canAddSections else {
            throw DocumentProblem("This template has its own headings. Write inside the existing sections; use a \"heading\" block for a subheading.")
        }
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 200 else { throw DocumentProblem("A section needs a title of at most 200 characters.") }
        guard sections.count < Self.sectionLimit else { throw DocumentProblem("A document takes at most \(Self.sectionLimit) sections.") }
        let number = (sections.compactMap { Int($0.id.dropFirst()) }.max() ?? 0) + 1
        let section = Section(id: "s\(number)", title: title, level: 1, guidance: "")
        if let sectionID, let index = sections.firstIndex(where: { $0.id == sectionID }) {
            sections.insert(section, at: index + 1)
        } else {
            sections.append(section)
        }
        return section.id
    }

    mutating func ask(_ text: String, sectionID: String?) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw DocumentProblem("An open question needs text.") }
        if let sectionID, !sections.contains(where: { $0.id == sectionID }) {
            throw DocumentProblem("There is no section \"\(sectionID)\".")
        }
        guard !questions.contains(where: { $0.text == text }), questions.count < 100 else { return }
        questions.append(Question(id: UUID(), sectionID: sectionID, text: String(text.prefix(500))))
    }

    /// Every chart and diagram, with the key its picture is stored and inserted under.
    var visuals: [(key: String, block: DocumentBlock)] {
        sections.flatMap { section in
            section.blocks.enumerated().compactMap { index, block in
                block.isVisual ? (Self.visualKey(section: section.id, index: index), block) : nil
            }
        }
    }

    static func visualKey(section: String, index: Int) -> String { "\(section)/\(index)" }
}

extension DocumentDraft {
    /// The diagrams of these Mermaid kinds in the parts that go into the document, with a name for each.
    func diagrams(_ kinds: Set<String>) -> [(name: String, block: DocumentBlock)] {
        sections.filter { $0.leftOut != true }.flatMap { section in
            section.blocks
                .filter { $0.type == .diagram && kinds.contains(String($0.mermaid?.trimmed.prefix { !$0.isWhitespace } ?? "")) }
                .map { (name: $0.caption ?? $0.title ?? section.title, block: $0) }
        }
    }
}
