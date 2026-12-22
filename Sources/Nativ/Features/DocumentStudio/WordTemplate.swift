import Foundation
import ZIPFoundation

/// Every part of an Office file in memory: read once, changed in place, zipped again.
struct OfficePackage {
    private(set) var order: [String] = []
    private(set) var parts: [String: Data] = [:]

    /// An empty package, for a file that is written from nothing.
    init() {}

    init(_ data: Data) throws {
        let archive = try OfficeArchive.open(data)
        for entry in archive where entry.type == .file {
            // A part gives at most the size the archive declares for it: OfficeArchive.open has bounded the sum of
            // those sizes, and an archive that declares less than it unpacks to is refused here.
            let limit = min(entry.uncompressedSize, 64 * 1_024 * 1_024)
            set(entry.path, try OfficeArchive.data(for: entry, in: archive, limit: limit))
        }
    }

    func has(_ path: String) -> Bool { parts[path] != nil }

    func paths(matching pattern: String) -> [String] {
        order.filter { $0.range(of: pattern, options: .regularExpression) != nil }
    }

    func xml(_ path: String) throws -> XMLDocument {
        guard let data = parts[path],
            let document = try? XMLDocument(data: data, options: [.nodePreserveWhitespace, .nodePreserveCDATA, .nodeLoadExternalEntitiesNever])
        else { throw DocumentTextExtractionError.invalidDocument }
        return document
    }

    mutating func set(_ path: String, _ document: XMLDocument) {
        set(path, document.xmlData(options: [.nodeCompactEmptyElement]))
    }

    mutating func set(_ path: String, _ data: Data) {
        if parts[path] == nil { order.append(path) }
        parts[path] = data
    }

    mutating func remove(_ path: String) {
        parts[path] = nil
        order.removeAll { $0 == path }
    }

    func data() throws -> Data {
        let archive = try Archive(data: Data(), accessMode: .create)
        for path in order {
            guard let part = parts[path] else { continue }
            try archive.addEntry(
                with: path, type: .file, uncompressedSize: Int64(part.count), compressionMethod: .deflate
            ) { position, size in
                part.subdata(in: part.startIndex + Int(position)..<part.startIndex + Int(position) + size)
            }
        }
        guard let data = archive.data else { throw DocumentTextExtractionError.invalidDocument }
        return data
    }
}

enum WordXML {
    static let word = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
    static let drawing = "http://schemas.openxmlformats.org/drawingml/2006/main"
    /// A short name between square brackets, such as [Naam project]: a field to fill in.
    static let token = try! NSRegularExpression(pattern: #"\[([^\[\]\n]{1,40})\]"#)

    /// Elements made from WordprocessingML text that uses the usual `w:` prefix.
    static func elements(_ xml: String) throws -> [XMLElement] {
        let wrapped = "<root xmlns:w=\"\(word)\">\(xml)</root>"
        let document = try XMLDocument(xmlString: wrapped, options: [.nodePreserveWhitespace])
        let made = document.rootElement()?.elements ?? []
        made.forEach { $0.detach() }
        return made
    }

    static func escape(_ text: String) -> String {
        String(text.unicodeScalars.filter { $0 == "\t" || $0 == "\n" || $0.value >= 0x20 })
            .replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}

extension XMLElement {
    var elements: [XMLElement] { (children ?? []).compactMap { $0 as? XMLElement } }

    func isWord(_ name: String) -> Bool { localName == name && uri == WordXML.word }

    func first(_ name: String) -> XMLElement? { elements.first { $0.isWord(name) } }

    /// The `w:val` (or another `w:` attribute) of this element.
    func word(_ attribute: String = "val") -> String? {
        self.attribute(forLocalName: attribute, uri: WordXML.word)?.stringValue
    }

    func descendants(_ name: String, uri: String = WordXML.word) -> [XMLElement] {
        elements.flatMap { child in
            (child.localName == name && child.uri == uri ? [child] : []) + child.descendants(name, uri: uri)
        }
    }

    /// The text of a paragraph, table cell or any other Word element.
    var wordText: String { descendants("t").map { $0.stringValue ?? "" }.joined() }
}

/// Where a Word template takes content. The reader and the writer scan the same way, so their ids agree.
struct WordTemplateScan {
    struct Section {
        let id: String
        let title: String
        let level: Int
        let heading: XMLElement
        /// The template's explanation between square brackets: replaced by what the agents write.
        let guidance: [XMLElement]
        /// Where content goes in a section without guidance.
        let anchor: XMLElement
    }

    struct Table {
        let id: String
        let sectionID: String?
        let element: XMLElement
        var rows: [[XMLElement]] { element.elements.filter { $0.isWord("tr") }.map { $0.elements.filter { $0.isWord("tc") } } }
    }

    let body: XMLElement
    private(set) var sections: [Section] = []
    private(set) var tables: [Table] = []
    /// Heading level by style id.
    let headingLevels: [String: Int]

    init(document: XMLDocument, styles: XMLDocument?) throws {
        guard let root = document.rootElement(), let body = root.first("body") else {
            throw DocumentTextExtractionError.invalidDocument
        }
        self.body = body
        headingLevels = Self.headingLevels(in: styles)

        let blocks = Self.blocks(of: body)
        var open: (index: Int, title: String, level: Int)?
        var number = 0
        func close(at end: Int, into sections: inout [Section]) {
            guard let open else { return }
            number += 1
            let content = Array(blocks[(open.index + 1)..<end])
            var guidance: [XMLElement] = []
            if let start = content.firstIndex(where: { $0.isWord("p") && $0.wordText.trimmed.hasPrefix("[") }) {
                var stop = start
                var next: Int? = start
                // Several explanations in a row, each between its own brackets, are one explanation.
                while let opening = next {
                    stop = content[opening...].firstIndex { $0.isWord("p") && $0.wordText.trimmed.hasSuffix("]") } ?? opening
                    next = content[(stop + 1)...].firstIndex { !($0.isWord("p") && $0.wordText.trimmed.isEmpty) }
                        .flatMap { content[$0].isWord("p") && content[$0].wordText.trimmed.hasPrefix("[") ? $0 : nil }
                }
                guidance = Array(content[start...stop])
            }
            // A label such as "Beschrijving project:" stays above what is written under it.
            let label = content.prefix { $0.isWord("p") && ($0.wordText.trimmed.isEmpty || $0.wordText.trimmed.hasSuffix(":")) }
                .last { !$0.wordText.trimmed.isEmpty }
            sections.append(Section(
                id: "s\(number)", title: open.title, level: open.level, heading: blocks[open.index],
                guidance: guidance, anchor: label ?? blocks[open.index]))
        }

        var found: [Section] = []
        for (index, block) in blocks.enumerated() {
            if block.isWord("tbl") {
                let section = open == nil ? nil : "s\(number + 1)"
                tables.append(Table(id: "t\(tables.count + 1)", sectionID: section, element: block))
                continue
            }
            guard block.isWord("p"), let level = headingLevel(of: block), level <= 3 else { continue }
            let title = block.wordText.trimmed
            guard !title.isEmpty, !Self.introducesContents(blocks, after: index) else { continue }
            close(at: index, into: &found)
            open = (index, title, level)
        }
        close(at: blocks.count, into: &found)
        sections = found
    }

    func headingLevel(of paragraph: XMLElement) -> Int? {
        let properties = paragraph.first("pPr")
        if let outline = properties?.first("outlineLvl")?.word().flatMap(Int.init), outline < 9 { return outline + 1 }
        return properties?.first("pStyle")?.word().flatMap { headingLevels[$0] }
    }

    /// The style id of the heading style at this level, if the template has one.
    func headingStyle(level: Int) -> String? {
        headingLevels.filter { $0.value == level }.keys.sorted().first
    }

    /// Body elements in order. A content control around body text is looked through; the table of contents is not.
    static func blocks(of parent: XMLElement) -> [XMLElement] {
        parent.elements.flatMap { child -> [XMLElement] in
            guard child.isWord("sdt"), !isContents(child), let content = child.first("sdtContent") else { return [child] }
            return blocks(of: content)
        }
    }

    static func isContents(_ element: XMLElement) -> Bool {
        element.isWord("sdt")
            && (element.descendants("docPartGallery").contains { ($0.word() ?? "").contains("Table of Contents") }
                || element.descendants("instrText").contains { ($0.stringValue ?? "").contains("TOC") })
    }

    /// True for the heading above a table of contents ("Inhoud"): it is not a section to write.
    private static func introducesContents(_ blocks: [XMLElement], after index: Int) -> Bool {
        let next = blocks[(index + 1)...].first { !$0.isWord("bookmarkStart") && !$0.isWord("bookmarkEnd")
            && !($0.isWord("p") && $0.wordText.trimmed.isEmpty && $0.descendants("instrText").isEmpty) }
        guard let next else { return false }
        return isContents(next) || next.descendants("instrText").contains { ($0.stringValue ?? "").contains("TOC") }
    }

    private static func headingLevels(in styles: XMLDocument?) -> [String: Int] {
        var own: [String: Int] = [:]
        var parents: [String: String] = [:]
        for style in styles?.rootElement()?.elements.filter({ $0.isWord("style") }) ?? [] {
            guard let id = style.word("styleId") else { continue }
            if let parent = style.first("basedOn")?.word() { parents[id] = parent }
            let name = (style.first("name")?.word() ?? "").lowercased()
            if let match = name.range(of: #"^(heading|kop) ?[1-9]$"#, options: .regularExpression),
                let digit = name[match].last?.wholeNumberValue {
                own[id] = digit
            } else if let outline = style.first("pPr")?.first("outlineLvl")?.word().flatMap(Int.init), outline < 9 {
                own[id] = outline + 1
            }
        }
        var levels = own
        for id in parents.keys where levels[id] == nil {
            var current = id
            for _ in 0..<10 {
                guard let parent = parents[current] else { break }
                if let level = own[parent] { levels[id] = level; break }
                current = parent
            }
        }
        return levels
    }
}

/// Reads what a Word template asks for.
enum WordTemplate {
    static let guidanceLimit = 2_000

    static func outline(of data: Data) throws -> TemplateOutline {
        let package = try OfficePackage(data)
        let document = try package.xml("word/document.xml")
        let styles = try? package.xml("word/styles.xml")
        let scan = try WordTemplateScan(document: document, styles: styles)

        var outline = TemplateOutline()
        outline.sections = scan.sections.prefix(DocumentDraft.sectionLimit).map { section in
            var guidance = section.guidance.map { $0.wordText.trimmed }.filter { !$0.isEmpty }.joined(separator: "\n")
            if guidance.hasPrefix("[") { guidance.removeFirst() }
            if guidance.hasSuffix("]") { guidance.removeLast() }
            return .init(id: section.id, title: section.title, level: section.level,
                         guidance: String(guidance.trimmed.prefix(guidanceLimit)))
        }
        outline.tables = scan.tables.prefix(20).compactMap { table in
            let cells = table.rows.map { $0.map { $0.wordText.trimmed } }
            guard !cells.isEmpty, cells.count <= DocumentBlock.rowLimit,
                cells.allSatisfy({ (1...DocumentBlock.columnLimit).contains($0.count) })
            else { return nil }
            return .init(id: table.id, sectionID: table.sectionID, cells: cells)
        }

        let guidance = Set(scan.sections.flatMap(\.guidance).map(ObjectIdentifier.init))
        var texts = (document.rootElement()?.descendants("p") ?? [])
            .filter { !guidance.contains(ObjectIdentifier($0)) }.map(\.wordText)
        for path in package.paths(matching: #"^word/(header|footer)\d*\.xml$"#) {
            texts += (try? package.xml(path))?.rootElement()?.descendants("p").map(\.wordText) ?? []
        }
        for text in texts {
            for match in WordXML.token.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range(at: 1), in: text) else { continue }
                let name = String(text[range]).trimmed
                if !name.isEmpty, !outline.fields.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                    outline.fields.append(name)
                }
            }
        }
        outline.fields = Array(outline.fields.prefix(40))
        outline.colors = colors(scan: scan, styles: styles, theme: try? package.xml("word/theme/theme1.xml"))
        return outline
    }

    /// The colour of the first heading, then the theme's accent colours.
    private static func colors(scan: WordTemplateScan, styles: XMLDocument?, theme: XMLDocument?) -> [String] {
        var colors: [String] = []
        func add(_ value: String?) {
            guard let value = value?.uppercased(), value.range(of: "^[0-9A-F]{6}$", options: .regularExpression) != nil,
                !colors.contains(value) else { return }
            colors.append(value)
        }
        if let heading = scan.sections.first?.heading {
            add(heading.descendants("color").first?.word())
            if let id = heading.first("pPr")?.first("pStyle")?.word() {
                let style = styles?.rootElement()?.elements.first { $0.isWord("style") && $0.word("styleId") == id }
                add(style?.first("rPr")?.first("color")?.word())
            }
        }
        for index in 1...6 {
            let accent = theme?.rootElement()?.descendants("accent\(index)", uri: WordXML.drawing).first
            add(accent?.descendants("srgbClr", uri: WordXML.drawing).first?.attribute(forName: "val")?.stringValue)
        }
        return colors
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
