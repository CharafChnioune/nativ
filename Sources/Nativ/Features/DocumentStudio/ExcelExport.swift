import Foundation

/// The numbers of a document as a workbook: every table, chart and planning on a tab of its own, as an Excel
/// table that Power BI reads.
enum ExcelExport {
    struct Dataset: Equatable {
        var name: String
        var columns: [String]
        var rows: [[String]]
    }

    private enum Column: Int {
        case text = 0, date, percent, percentage, euro, number
    }

    static func datasets(of draft: DocumentDraft) -> [Dataset] {
        var found: [Dataset] = []
        for section in draft.sections where section.leftOut != true {
            for block in section.blocks {
                switch block.type {
                case .table:
                    guard let columns = block.columns, let rows = block.rows else { continue }
                    found.append(Dataset(name: block.caption ?? section.title, columns: columns, rows: rows))
                case .chart:
                    guard let categories = block.categories, let series = block.series else { continue }
                    let unit = block.unit.map { " (\($0))" } ?? ""
                    found.append(Dataset(
                        name: block.title ?? section.title,
                        columns: [String(localized: "Category")]
                            + series.map { ($0.name.isEmpty ? String(localized: "Value") : $0.name) + unit },
                        rows: categories.enumerated().map { index, category in
                            [category] + series.map { $0.values.indices.contains(index) ? ExcelTemplate.format($0.values[index]) : "" }
                        }))
                case .diagram:
                    guard block.mermaid?.trimmed.hasPrefix("gantt") == true,
                        let tasks = try? ProjectPlan.tasks(fromGantt: block.mermaid ?? "")
                    else { continue }
                    found.append(Dataset(
                        name: block.caption ?? String(localized: "Planning"),
                        columns: [
                            String(localized: "Phase"), String(localized: "Task"), String(localized: "Start date"),
                            String(localized: "End date"), String(localized: "Days"), String(localized: "Milestone"),
                        ],
                        rows: tasks.map { task in
                            let span = ProjectPlan.span(of: task)
                            return [task.section, task.name, ProjectPlan.day(task.start), ProjectPlan.day(span.last),
                                    String(span.days), task.milestone ? String(localized: "Yes") : String(localized: "No")]
                        }))
                default:
                    continue
                }
            }
        }
        return found
    }

    static func workbook(_ datasets: [Dataset]) throws -> Data {
        var package = OfficePackage()
        let header = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"#
        let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        let office = PowerPointXML.relationships
        let relations = "http://schemas.openxmlformats.org/package/2006/relationships"
        let kind = "application/vnd.openxmlformats-officedocument.spreadsheetml"
        func add(_ path: String, _ xml: String) { package.set(path, Data((header + xml).utf8)) }

        var sheetNames: Set<String> = [], tableNames: Set<String> = []
        var tabs = "", links = "", types = ""
        for (index, dataset) in datasets.enumerated() {
            let number = index + 1
            let columns = headings(dataset.columns)
            let rows = dataset.rows.map { row in columns.indices.map { row.indices.contains($0) ? row[$0] : "" } }
            let kinds = columns.indices.map { column in self.kind(of: rows.map { $0[column] }) }
            let reference = "A1:" + ExcelTemplate.address(row: max(rows.count, 1) + 1, column: columns.count)

            let widths = columns.indices.map { column in
                min(max(([columns[column]] + rows.map { $0[column] }).map(\.count).max() ?? 8, 8) + 4, 60)
            }.enumerated().map { "<col min=\"\($0.offset + 1)\" max=\"\($0.offset + 1)\" width=\"\($0.element)\" customWidth=\"1\"/>" }
            func text(_ value: String, _ address: String) -> String {
                "<c r=\"\(address)\" t=\"inlineStr\"><is><t xml:space=\"preserve\">\(WordXML.escape(value))</t></is></c>"
            }
            var data = "<row r=\"1\">" + columns.enumerated().map { text($1, ExcelTemplate.address(row: 1, column: $0 + 1)) }.joined() + "</row>"
            for (r, row) in rows.enumerated() {
                data += "<row r=\"\(r + 2)\">" + row.enumerated().map { c, value in
                    let address = ExcelTemplate.address(row: r + 2, column: c + 1)
                    guard !value.isEmpty, kinds[c] != .text, let typed = Self.number(value, kinds[c]) else { return text(value, address) }
                    return "<c r=\"\(address)\" s=\"\(kinds[c].rawValue)\"><v>\(typed)</v></c>"
                }.joined() + "</row>"
            }
            add("xl/worksheets/sheet\(number).xml",
                "<worksheet xmlns=\"\(main)\" xmlns:r=\"\(office)\"><cols>\(widths.joined())</cols><sheetData>\(data)</sheetData>"
                    + "<tableParts count=\"1\"><tablePart r:id=\"rId1\"/></tableParts></worksheet>")
            add("xl/worksheets/_rels/sheet\(number).xml.rels",
                "<Relationships xmlns=\"\(relations)\"><Relationship Id=\"rId1\" Type=\"\(office)/table\" Target=\"../tables/table\(number).xml\"/></Relationships>")

            let table = unique(tableName(dataset.name), in: &tableNames, limit: 200, separator: "_")
            add("xl/tables/table\(number).xml",
                "<table xmlns=\"\(main)\" id=\"\(number)\" name=\"\(table)\" displayName=\"\(table)\" ref=\"\(reference)\" totalsRowShown=\"0\">"
                    + "<autoFilter ref=\"\(reference)\"/><tableColumns count=\"\(columns.count)\">"
                    + columns.enumerated().map { "<tableColumn id=\"\($0.offset + 1)\" name=\"\(WordXML.escape($0.element))\"/>" }.joined()
                    + "</tableColumns><tableStyleInfo name=\"TableStyleMedium2\" showRowStripes=\"1\"/></table>")

            let tab = unique(sheetName(dataset.name), in: &sheetNames, limit: 31, separator: " ")
            tabs += "<sheet name=\"\(WordXML.escape(tab))\" sheetId=\"\(number)\" r:id=\"rId\(number)\"/>"
            links += "<Relationship Id=\"rId\(number)\" Type=\"\(office)/worksheet\" Target=\"worksheets/sheet\(number).xml\"/>"
            types += "<Override PartName=\"/xl/worksheets/sheet\(number).xml\" ContentType=\"\(kind).worksheet+xml\"/>"
                + "<Override PartName=\"/xl/tables/table\(number).xml\" ContentType=\"\(kind).table+xml\"/>"
        }
        add("[Content_Types].xml",
            "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">"
                + "<Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
                + "<Default Extension=\"xml\" ContentType=\"application/xml\"/>"
                + "<Override PartName=\"/xl/workbook.xml\" ContentType=\"\(kind).sheet.main+xml\"/>"
                + "<Override PartName=\"/xl/styles.xml\" ContentType=\"\(kind).styles+xml\"/>" + types + "</Types>")
        add("_rels/.rels",
            "<Relationships xmlns=\"\(relations)\"><Relationship Id=\"rId1\" Type=\"\(office)/officeDocument\" Target=\"xl/workbook.xml\"/></Relationships>")
        add("xl/workbook.xml", "<workbook xmlns=\"\(main)\" xmlns:r=\"\(office)\"><sheets>\(tabs)</sheets></workbook>")
        add("xl/_rels/workbook.xml.rels",
            "<Relationships xmlns=\"\(relations)\">\(links)<Relationship Id=\"rId\(datasets.count + 1)\" Type=\"\(office)/styles\" Target=\"styles.xml\"/></Relationships>")
        // The styles by the number of the column's kind: text, date, whole percent, percent, euro, number.
        let formats = [0, 14, 9, 10, 164, 0].map {
            "<xf numFmtId=\"\($0)\" fontId=\"0\" fillId=\"0\" borderId=\"0\" xfId=\"0\" applyNumberFormat=\"1\"/>"
        }
        add("xl/styles.xml",
            "<styleSheet xmlns=\"\(main)\"><numFmts count=\"1\"><numFmt numFmtId=\"164\" formatCode=\"&quot;€&quot; #,##0.00\"/></numFmts>"
                + "<fonts count=\"1\"><font><sz val=\"11\"/><name val=\"Calibri\"/></font></fonts>"
                + "<fills count=\"2\"><fill><patternFill patternType=\"none\"/></fill><fill><patternFill patternType=\"gray125\"/></fill></fills>"
                + "<borders count=\"1\"><border><left/><right/><top/><bottom/><diagonal/></border></borders>"
                + "<cellStyleXfs count=\"1\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\"/></cellStyleXfs>"
                + "<cellXfs count=\"\(formats.count)\">\(formats.joined())</cellXfs></styleSheet>")
        return try package.data()
    }

    /// What every filled cell of a column is: only then is the column that in Excel, so that Power BI types it.
    private static func kind(of values: [String]) -> Column {
        let filled = values.map(\.trimmed).filter { !$0.isEmpty }
        guard !filled.isEmpty else { return .text }
        if filled.allSatisfy({ ExcelTemplate.number($0) != nil }) { return .number }
        if filled.allSatisfy({ ExcelTemplate.serialDay($0) != nil }) { return .date }
        if filled.allSatisfy({ number($0, .percent) != nil }) {
            return filled.allSatisfy({ !$0.contains(",") && !$0.contains(".") }) ? .percent : .percentage
        }
        if filled.allSatisfy({ number($0, .euro) != nil }) { return .euro }
        return .text
    }

    private static func number(_ value: String, _ kind: Column) -> String? {
        let value = value.trimmed
        switch kind {
        case .text: return nil
        case .number: return ExcelTemplate.number(value).map(ExcelTemplate.format)
        case .date: return ExcelTemplate.serialDay(value).map(String.init)
        case .percent, .percentage:
            guard value.hasSuffix("%") else { return nil }
            return ExcelTemplate.number(String(value.dropLast())).map { String($0 / 100) }
        case .euro:
            guard value.hasPrefix("€") else { return nil }
            return ExcelTemplate.number(String(value.dropFirst())).map(ExcelTemplate.format)
        }
    }

    /// The headings of an Excel table: each filled and different from the others.
    private static func headings(_ columns: [String]) -> [String] {
        var taken: Set<String> = []
        return columns.enumerated().map { index, column in
            let name = column.replacingOccurrences(of: "\n", with: " ").trimmed
            return unique(
                name.isEmpty ? "\(String(localized: "Column")) \(index + 1)" : name, in: &taken, limit: 250, separator: " ")
        }
    }

    private static func sheetName(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: #"[\[\]:*?/\\'\n]"#, with: " ", options: .regularExpression).trimmed
        return cleaned.isEmpty ? String(localized: "Data") : cleaned
    }

    /// A table's name as Excel allows it: letters, digits and underscores, and never the name of a cell.
    private static func tableName(_ name: String) -> String {
        var cleaned = name.replacingOccurrences(of: #"[^\p{L}\p{N}_]+"#, with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if cleaned.isEmpty || cleaned.first?.isLetter != true || ExcelTemplate.position(cleaned) != nil
            || cleaned.range(of: #"^[rRcC]\d*$"#, options: .regularExpression) != nil {
            cleaned = cleaned.isEmpty ? "Data" : "Data_" + cleaned
        }
        return cleaned
    }

    private static func unique(_ name: String, in taken: inout Set<String>, limit: Int, separator: String) -> String {
        var candidate = String(name.prefix(limit)).trimmed
        var number = 2
        while !taken.insert(candidate.lowercased()).inserted {
            let suffix = separator + String(number)
            candidate = String(name.prefix(limit - suffix.count)).trimmed + suffix
            number += 1
        }
        return candidate
    }
}
