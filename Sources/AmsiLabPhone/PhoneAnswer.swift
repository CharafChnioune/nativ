import Foundation

/// SwiftUI Text renders inline styles. Foundation also identifies the blocks a finished answer needs.
enum PhoneAnswer: Equatable {
    case text(AttributedString)
    case heading(Int, AttributedString)
    case code(String, String)
    case table([[AttributedString]])

    static func blocks(_ source: String) -> [Self] {
        func fallback() -> [Self] {
            let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            return [.text((try? AttributedString(markdown: source, options: options)) ?? AttributedString(source))]
        }
        guard source.contains("~~~") || source.contains("```")
            || source.contains("|") || source.contains("# ") else { return fallback() }
        guard source.utf8.count < 150_000, let rich = try? AttributedString(markdown: source) else { return fallback() }
        var result: [Self] = []
        var tableID: Int?
        var rows: [[AttributedString]] = []
        func flush() {
            if !rows.isEmpty { result.append(.table(rows)) }
            rows = []
            tableID = nil
        }
        for (intent, range) in rich.runs[\.presentationIntent] {
            guard let parts = intent?.components, let block = parts.first else { return fallback() }
            let value = AttributedString(rich[range])
            if case let .tableCell(column) = block.kind, parts.count == 3,
               case let .table(columns) = parts[2].kind, columns.count <= 20 {
                if tableID != parts[2].identity {
                    flush()
                    tableID = parts[2].identity
                }
                let row: Int
                switch parts[1].kind {
                case .tableHeaderRow: row = 0
                case .tableRow(let index): row = index
                default: return fallback()
                }
                guard (0..<200).contains(row), columns.indices.contains(column) else { return fallback() }
                while rows.count <= row { rows.append(Array(repeating: AttributedString(), count: columns.count)) }
                rows[row][column] = value
                continue
            }
            flush()
            switch block.kind {
            case .codeBlock(let language):
                let code = String(value.characters)
                result.append(.code(language ?? "", code.hasSuffix("\n") ? String(code.dropLast()) : code))
            case .header(let level):
                result.append(.heading(level, value))
            case .paragraph:
                if parts.count > 2, case .listItem(let ordinal) = parts[1].kind {
                    let prefix = parts[2].kind == .orderedList ? "\(ordinal). " : "• "
                    result.append(.text(AttributedString(prefix) + value))
                } else {
                    result.append(.text(value))
                }
            default: return fallback()
            }
        }
        flush()
        return result.isEmpty ? fallback() : result
    }
}
