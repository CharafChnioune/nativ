import Foundation

/// Fills a Word template with a draft. Everything the template has outside its guidance stays as it is:
/// title block, table of contents, signature block, headers, footers and styles.
enum WordDocumentWriter {
    /// A rendered chart or diagram. The size is the one it is shown at, in 1/96 inch; the PNG holds more pixels.
    struct Picture: Sendable {
        let png: Data
        let width: Int
        let height: Int
    }

    static func document(from template: Data, draft: DocumentDraft, pictures: [String: Picture] = [:]) throws -> Data {
        var package = try OfficePackage(template)
        let document = try package.xml("word/document.xml")
        let styles = try? package.xml("word/styles.xml")
        guard let root = document.rootElement() else { throw DocumentTextExtractionError.invalidDocument }
        // Written content uses the usual prefix; a template that names it differently gets it declared as well.
        if root.resolvePrefix(forNamespaceURI: WordXML.word) != "w" {
            root.addNamespace(XMLNode.namespace(withName: "w", stringValue: WordXML.word) as! XMLNode)
        }
        let scan = try WordTemplateScan(document: document, styles: styles)
        var writer = Writer(package: package, document: document, styles: styles, scan: scan, draft: draft, pictures: pictures)
        try writer.write()
        package = writer.package
        package.set("word/document.xml", document)
        return try package.data()
    }

    private struct Writer {
        var package: OfficePackage
        let document: XMLDocument
        let styles: XMLDocument?
        let scan: WordTemplateScan
        let draft: DocumentDraft
        let pictures: [String: Picture]

        private var numbering: XMLDocument?
        private var bulletProperties: XMLElement?
        private var bulletNumber: Int?
        private var numberedAbstract: Int?
        private var pictureCount = 0
        private var relationships: XMLDocument?
        /// Text width of the page in twentieths of a point.
        private var textWidth = 9_000
        private var mainColor: String { draft.colors.first ?? "404040" }

        init(package: OfficePackage, document: XMLDocument, styles: XMLDocument?, scan: WordTemplateScan,
             draft: DocumentDraft, pictures: [String: Picture]) {
            self.package = package
            self.document = document
            self.styles = styles
            self.scan = scan
            self.draft = draft
            self.pictures = pictures
        }

        mutating func write() throws {
            if let page = scan.body.elements.last(where: { $0.isWord("sectPr") }),
                let width = page.first("pgSz")?.word("w").flatMap(Int.init) {
                let margins = page.first("pgMar")
                // Kept within what a page can be: a template is a file from outside.
                let size = { (value: Int?) in min(max(value ?? 1_440, 0), 40_000) }
                textWidth = max(2_000, size(width) - size(margins?.word("left").flatMap(Int.init))
                    - size(margins?.word("right").flatMap(Int.init)))
            }
            findBullets()
            let guidance = Set(scan.sections.flatMap(\.guidance).map(ObjectIdentifier.init))
            let common = scan.sections.lazy.compactMap { $0.guidance.first?.first("pPr") }.first

            // Fields, everywhere but in guidance that may still be shown.
            for paragraph in document.rootElement()?.descendants("p") ?? [] where !guidance.contains(ObjectIdentifier(paragraph)) {
                Self.replaceTokens(in: paragraph, values: draft.fields)
            }
            for path in package.paths(matching: #"^word/(header|footer)\d*\.xml$"#) {
                guard let part = try? package.xml(path) else { continue }
                var changed = false
                for paragraph in part.rootElement()?.descendants("p") ?? [] {
                    changed = Self.replaceTokens(in: paragraph, values: draft.fields) || changed
                }
                if changed { package.set(path, part) }
            }

            // Form tables.
            for table in scan.tables {
                guard let filled = draft.tables.first(where: { $0.id == table.id })?.cells else { continue }
                for (cells, texts) in zip(table.rows, filled) {
                    for (cell, text) in zip(cells, texts) where cell.wordText.trimmed != text {
                        try Self.setText(text, in: cell)
                    }
                }
            }

            // Sections of the template: what was written replaces the guidance. An empty section keeps it.
            for section in scan.sections {
                guard let written = draft.sections.first(where: { $0.id == section.id }), !written.blocks.isEmpty else { continue }
                let body = section.guidance.first?.first("pPr") ?? common
                let made = try elements(for: written, body: body)
                let reference = section.guidance.last ?? section.anchor
                guard let parent = reference.parent as? XMLElement else { continue }
                // Guidance in the last paragraph of a Word section: that paragraph carries the page settings, so it
                // stays, emptied, and the text goes before it.
                let endsSection = { (paragraph: XMLElement) in paragraph.first("pPr")?.first("sectPr") != nil }
                let last = section.guidance.last.map(endsSection) == true
                parent.insertChildren(made, at: reference.index + (last ? 0 : 1))
                for paragraph in section.guidance {
                    if endsSection(paragraph) {
                        paragraph.elements.filter { !$0.isWord("pPr") }.forEach { $0.detach() }
                    } else {
                        paragraph.detach()
                    }
                }
            }

            // A template without headings: the sections go at the end, before the page settings.
            if !draft.hasFixedSections {
                var made: [XMLElement] = []
                for section in draft.sections {
                    made += try heading(section.title, level: section.level)
                    made += try elements(for: section, body: common)
                }
                let end = scan.body.elements.last(where: { $0.isWord("sectPr") })?.index ?? scan.body.childCount
                scan.body.insertChildren(made, at: end)
            }

            if let numbering { package.set("word/numbering.xml", numbering) }
            if let relationships { package.set("word/_rels/document.xml.rels", relationships) }
            try finishPackage()
        }

        // MARK: Blocks

        private mutating func elements(for section: DocumentDraft.Section, body: XMLElement?) throws -> [XMLElement] {
            let style = body?.first("pStyle")?.word()
            var made: [XMLElement] = []
            for (index, block) in section.blocks.enumerated() {
                switch block.type {
                case .paragraph, .question:
                    made.append(try paragraph(Self.runs(block.text ?? ""), properties: Self.bodyProperties(body)))
                case .heading:
                    made += try heading(block.text ?? "", level: section.level + 1)
                case .bullets:
                    let properties = try bulletListProperties(body: body)
                    made += try (block.items ?? []).map { try paragraph(Self.runs($0), properties: properties) }
                case .numbered:
                    let properties = try numberedListProperties(body: body)
                    made += try (block.items ?? []).map { try paragraph(Self.runs($0), properties: properties) }
                case .table:
                    made += try table(block, style: style)
                    made += try caption(block.caption, style: style) ?? WordXML.elements("<w:p/>")
                case .chart, .diagram:
                    let key = DocumentDraft.visualKey(section: section.id, index: index)
                    if let picture = pictures[key] {
                        made += try self.picture(picture, description: block.caption ?? block.title ?? "")
                    }
                    made += try caption(block.caption, style: style) ?? []
                }
            }
            return made
        }

        private func paragraph(_ runs: String, properties: String) throws -> XMLElement {
            try WordXML.elements("<w:p>\(properties)\(runs)</w:p>")[0]
        }

        /// The paragraph properties of the template's body text, without any list numbering. "Keep with next" goes
        /// too: on every paragraph it would move whole pages of text along with one picture.
        private static func bodyProperties(_ body: XMLElement?, adding extra: String = "") -> String {
            guard let copy = body?.copy() as? XMLElement else { return extra.isEmpty ? "" : "<w:pPr>\(extra)</w:pPr>" }
            copy.elements.filter { ["numPr", "rPr", "keepNext", "sectPr", "pPrChange"].contains($0.localName ?? "") }
                .forEach { $0.detach() }
            guard !extra.isEmpty else { return copy.xmlString }
            // numPr comes right after the style and the keep settings in a paragraph's properties.
            let before = copy.elements.filter { ["pStyle", "keepNext", "keepLines", "pageBreakBefore", "framePr", "widowControl"].contains($0.localName ?? "") }
            let insertAt = (before.last?.index ?? -1) + 1
            if let made = try? WordXML.elements(extra) { copy.insertChildren(made, at: insertAt) }
            return copy.xmlString
        }

        private func heading(_ text: String, level: Int) throws -> [XMLElement] {
            if let style = scan.headingStyle(level: min(level, 9)) {
                return try WordXML.elements(
                    "<w:p><w:pPr><w:pStyle w:val=\"\(WordXML.escape(style))\"/></w:pPr>\(Self.run(text))</w:p>")
            }
            return try WordXML.elements("<w:p><w:pPr><w:keepNext/></w:pPr>\(Self.run(text, bold: true))</w:p>")
        }

        private func caption(_ text: String?, style: String?) throws -> [XMLElement]? {
            guard let text, !text.isEmpty else { return nil }
            let named = styles?.rootElement()?.elements.first {
                $0.isWord("style") && ["caption", "bijschrift"].contains(($0.first("name")?.word() ?? "").lowercased())
            }?.word("styleId")
            if let named {
                return try WordXML.elements(
                    "<w:p><w:pPr><w:pStyle w:val=\"\(WordXML.escape(named))\"/><w:jc w:val=\"center\"/></w:pPr>\(Self.run(text))</w:p>")
            }
            return try WordXML.elements(
                "<w:p><w:pPr><w:jc w:val=\"center\"/></w:pPr>\(Self.run(text, italic: true, size: 18))</w:p>")
        }

        // MARK: Text

        /// Runs for text with **bold** and *italic*.
        static func runs(_ text: String) -> String {
            let pattern = try! NSRegularExpression(pattern: #"\*\*([^*\n]+)\*\*|\*([^*\n]+)\*"#)
            var made = ""
            var position = text.startIndex
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let whole = Range(match.range, in: text) else { continue }
                made += run(String(text[position..<whole.lowerBound]))
                if let bold = Range(match.range(at: 1), in: text) {
                    made += run(String(text[bold]), bold: true)
                } else if let italic = Range(match.range(at: 2), in: text) {
                    made += run(String(text[italic]), italic: true)
                }
                position = whole.upperBound
            }
            return made + run(String(text[position...]))
        }

        static func run(_ text: String, bold: Bool = false, italic: Bool = false, size: Int? = nil, color: String? = nil) -> String {
            guard !text.isEmpty else { return "" }
            var properties = (bold ? "<w:b/>" : "") + (italic ? "<w:i/>" : "")
            if let color { properties += "<w:color w:val=\"\(color)\"/>" }
            if let size { properties += "<w:sz w:val=\"\(size)\"/>" }
            let lines = text.components(separatedBy: "\n")
                .map { "<w:t xml:space=\"preserve\">\(WordXML.escape($0))</w:t>" }.joined(separator: "<w:br/>")
            return "<w:r>\(properties.isEmpty ? "" : "<w:rPr>\(properties)</w:rPr>")\(lines)</w:r>"
        }

        /// Replaces [Name] by its value, also when Word has split the name over several pieces of text.
        @discardableResult
        static func replaceTokens(in paragraph: XMLElement, values: [String: String]) -> Bool {
            guard !values.isEmpty else { return false }
            var changed = false
            let pieces = paragraph.descendants("t")
            let text = pieces.map { $0.stringValue ?? "" }.joined() as NSString
            // Found once and filled in from the last to the first: a value that itself holds a name between
            // brackets is not filled in again, and the places before it keep their position.
            for match in WordXML.token.matches(in: text as String, range: NSRange(location: 0, length: text.length)).reversed() {
                let name = text.substring(with: match.range(at: 1)).trimmed
                guard let value = values.first(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame })?.value,
                    !value.isEmpty
                else { continue }
                var start = 0
                for piece in pieces {
                    let own = (piece.stringValue ?? "") as NSString
                    let range = NSRange(location: start, length: own.length)
                    start += own.length
                    guard NSIntersectionRange(range, match.range).length > 0 else { continue }
                    let before = own.substring(to: max(0, match.range.location - range.location))
                    let end = NSMaxRange(match.range) - range.location
                    let after = end < own.length ? own.substring(from: max(0, end)) : ""
                    let holdsStart = NSLocationInRange(match.range.location, range)
                    piece.stringValue = before + (holdsStart ? value : "") + after
                    piece.addAttribute(XMLNode.attribute(withName: "xml:space", stringValue: "preserve") as! XMLNode)
                }
                changed = true
            }
            return changed
        }

        /// Sets the text of a table cell, in the cell's own first paragraph.
        static func setText(_ text: String, in cell: XMLElement) throws {
            let paragraphs = cell.elements.filter { $0.isWord("p") }
            guard let first = paragraphs.first else { return }
            paragraphs.dropFirst().forEach { $0.detach() }
            let look = first.descendants("rPr").first?.xmlString ?? ""
            first.elements.filter { !$0.isWord("pPr") }.forEach { $0.detach() }
            guard !text.isEmpty else { return }
            let lines = text.components(separatedBy: "\n")
                .map { "<w:t xml:space=\"preserve\">\(WordXML.escape($0))</w:t>" }.joined(separator: "<w:br/>")
            first.addChild(try WordXML.elements("<w:r>\(look)\(lines)</w:r>")[0])
        }

        // MARK: Lists

        /// A bulleted paragraph of the template itself gives written bullets the house look.
        private mutating func findBullets() {
            guard let numbering = try? package.xml("word/numbering.xml"), let root = numbering.rootElement() else { return }
            self.numbering = numbering
            func format(ofNumber id: String) -> String? {
                let abstract = root.elements.first { $0.isWord("num") && $0.word("numId") == id }?.first("abstractNumId")?.word()
                return root.elements.first { $0.isWord("abstractNum") && $0.word("abstractNumId") == abstract }?
                    .elements.first { $0.isWord("lvl") && $0.word("ilvl") == "0" }?.first("numFmt")?.word()
            }
            for paragraph in WordTemplateScan.blocks(of: scan.body) where paragraph.isWord("p") {
                guard let properties = paragraph.first("pPr"), let list = properties.first("numPr"),
                    (list.first("ilvl")?.word() ?? "0") == "0", let id = list.first("numId")?.word(),
                    format(ofNumber: id) == "bullet", let copy = properties.copy() as? XMLElement
                else { continue }
                copy.elements.filter { $0.isWord("rPr") }.forEach { $0.detach() }
                bulletProperties = copy
                return
            }
        }

        private mutating func bulletListProperties(body: XMLElement?) throws -> String {
            if let bulletProperties { return bulletProperties.xmlString }
            if bulletNumber == nil {
                let abstract = try addAbstract(format: "bullet", text: "•")
                bulletNumber = try addNumber(abstract: abstract, restart: false)
            }
            return Self.bodyProperties(body, adding: "<w:numPr><w:ilvl w:val=\"0\"/><w:numId w:val=\"\(bulletNumber!)\"/></w:numPr>")
        }

        /// Every numbered list starts at 1 again, so each gets a number of its own.
        private mutating func numberedListProperties(body: XMLElement?) throws -> String {
            if numberedAbstract == nil { numberedAbstract = try addAbstract(format: "decimal", text: "%1.") }
            let number = try addNumber(abstract: numberedAbstract!, restart: true)
            return Self.bodyProperties(body, adding: "<w:numPr><w:ilvl w:val=\"0\"/><w:numId w:val=\"\(number)\"/></w:numPr>")
        }

        private mutating func numberingRoot() throws -> XMLElement {
            if numbering == nil {
                numbering = try XMLDocument(
                    xmlString: "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><w:numbering xmlns:w=\"\(WordXML.word)\"/>")
                try addRelationship(type: "numbering", target: "numbering.xml", id: "rIdAmsiNumbering")
                try addContentType(override: "/word/numbering.xml",
                                   type: "application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml")
            }
            guard let root = numbering?.rootElement() else { throw DocumentTextExtractionError.invalidDocument }
            return root
        }

        private mutating func addAbstract(format: String, text: String) throws -> Int {
            let root = try numberingRoot()
            let id = (root.elements.filter { $0.isWord("abstractNum") }.compactMap { $0.word("abstractNumId").flatMap(Int.init) }.max() ?? -1) + 1
            let made = try WordXML.elements("""
                <w:abstractNum w:abstractNumId="\(id)"><w:multiLevelType w:val="hybridMultilevel"/>\
                <w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="\(format)"/><w:lvlText w:val="\(text)"/>\
                <w:lvlJc w:val="left"/><w:pPr><w:ind w:left="720" w:hanging="360"/></w:pPr></w:lvl></w:abstractNum>
                """)
            // The definitions come before the numbers that use them.
            let at = root.elements.first { !$0.isWord("abstractNum") && !$0.isWord("numPicBullet") }?.index ?? root.childCount
            root.insertChildren(made, at: at)
            return id
        }

        private mutating func addNumber(abstract: Int, restart: Bool) throws -> Int {
            let root = try numberingRoot()
            let id = (root.elements.filter { $0.isWord("num") }.compactMap { $0.word("numId").flatMap(Int.init) }.max() ?? 0) + 1
            let override = restart ? "<w:lvlOverride w:ilvl=\"0\"><w:startOverride w:val=\"1\"/></w:lvlOverride>" : ""
            let made = try WordXML.elements("<w:num w:numId=\"\(id)\"><w:abstractNumId w:val=\"\(abstract)\"/>\(override)</w:num>")
            let last = root.elements.last { $0.isWord("num") } ?? root.elements.last { $0.isWord("abstractNum") }
            root.insertChildren(made, at: (last?.index ?? -1) + 1)
            return id
        }

        // MARK: Tables and pictures

        private func table(_ block: DocumentBlock, style: String?) throws -> [XMLElement] {
            let columns = block.columns ?? []
            let width = textWidth / max(1, columns.count)
            let styled = style.map { "<w:pStyle w:val=\"\(WordXML.escape($0))\"/>" } ?? ""
            // Cell text has no list number, extra spacing or indent of the body style.
            let properties = "<w:pPr>\(styled)<w:numPr><w:ilvl w:val=\"0\"/><w:numId w:val=\"0\"/></w:numPr>"
                + "<w:spacing w:before=\"40\" w:after=\"40\"/><w:ind w:left=\"0\" w:right=\"0\" w:firstLine=\"0\"/></w:pPr>"
            let text = Self.isDark(mainColor) ? "FFFFFF" : "000000"
            func row(_ cells: [String], header: Bool) -> String {
                let made = cells.map { cell in
                    let shade = header ? "<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"\(mainColor)\"/>" : ""
                    let runs = header ? Self.run(cell, bold: true, color: text) : Self.runs(cell)
                    return "<w:tc><w:tcPr><w:tcW w:w=\"\(width)\" w:type=\"dxa\"/>\(shade)</w:tcPr><w:p>\(properties)\(runs)</w:p></w:tc>"
                }.joined()
                return "<w:tr>\(header ? "<w:trPr><w:cantSplit/><w:tblHeader/></w:trPr>" : "<w:trPr><w:cantSplit/></w:trPr>")\(made)</w:tr>"
            }
            let border = ["top", "left", "bottom", "right", "insideH", "insideV"]
                .map { "<w:\($0) w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"BFBFBF\"/>" }.joined()
            return try WordXML.elements("""
                <w:tbl><w:tblPr><w:tblW w:w="5000" w:type="pct"/><w:tblBorders>\(border)</w:tblBorders>\
                <w:tblCellMar><w:top w:w="40" w:type="dxa"/><w:left w:w="100" w:type="dxa"/>\
                <w:bottom w:w="40" w:type="dxa"/><w:right w:w="100" w:type="dxa"/></w:tblCellMar>\
                <w:tblLook w:val="04A0" w:firstRow="1" w:lastRow="0" w:firstColumn="0" w:lastColumn="0" w:noHBand="0" w:noVBand="1"/>\
                </w:tblPr><w:tblGrid>\(columns.map { _ in "<w:gridCol w:w=\"\(width)\"/>" }.joined())</w:tblGrid>\
                \(row(columns, header: true))\((block.rows ?? []).map { row($0, header: false) }.joined())</w:tbl>
                """)
        }

        static func isDark(_ hex: String) -> Bool {
            guard let value = Int(hex, radix: 16) else { return true }
            let (r, g, b) = (Double(value >> 16 & 0xFF), Double(value >> 8 & 0xFF), Double(value & 0xFF))
            return 0.299 * r + 0.587 * g + 0.114 * b < 150
        }

        private mutating func picture(_ picture: Picture, description: String) throws -> [XMLElement] {
            guard picture.width > 0, picture.height > 0 else { return [] }
            // A template that is an earlier result of this app already holds pictures with these names.
            repeat { pictureCount += 1 } while package.has("word/media/amsi\(pictureCount).png")
            let name = "amsi\(pictureCount).png"
            let id = "rIdAmsiPicture\(pictureCount)"
            package.set("word/media/\(name)", picture.png)
            try addRelationship(type: "image", target: "media/\(name)", id: id)
            try addContentType(defaultExtension: "png", type: "image/png")
            // English Metric Units: 635 per twentieth of a point, 9525 per 1/96 inch.
            var width = min(textWidth * 635, picture.width * 9_525)
            var height = Int(Double(width) * Double(picture.height) / Double(picture.width))
            let tallest = 7_200_000
            if height > tallest { (width, height) = (Int(Double(width) * Double(tallest) / Double(height)), tallest) }
            let a = WordXML.drawing
            let pic = "http://schemas.openxmlformats.org/drawingml/2006/picture"
            return try WordXML.elements("""
                <w:p><w:pPr><w:keepNext/><w:jc w:val="center"/></w:pPr><w:r><w:drawing>\
                <wp:inline xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing" distT="0" distB="0" distL="0" distR="0">\
                <wp:extent cx="\(width)" cy="\(height)"/><wp:docPr id="\(9_000 + pictureCount)" name="Figuur \(pictureCount)" descr="\(WordXML.escape(description))"/>\
                <wp:cNvGraphicFramePr><a:graphicFrameLocks xmlns:a="\(a)" noChangeAspect="1"/></wp:cNvGraphicFramePr>\
                <a:graphic xmlns:a="\(a)"><a:graphicData uri="\(pic)"><pic:pic xmlns:pic="\(pic)">\
                <pic:nvPicPr><pic:cNvPr id="\(pictureCount)" name="\(name)"/><pic:cNvPicPr/></pic:nvPicPr>\
                <pic:blipFill><a:blip xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" r:embed="\(id)"/>\
                <a:stretch><a:fillRect/></a:stretch></pic:blipFill>\
                <pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="\(width)" cy="\(height)"/></a:xfrm>\
                <a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic>\
                </wp:inline></w:drawing></w:r></w:p>
                """)
        }

        // MARK: Package

        private mutating func addRelationship(type: String, target: String, id: String) throws {
            if relationships == nil { relationships = try package.xml("word/_rels/document.xml.rels") }
            guard let root = relationships?.rootElement() else { throw DocumentTextExtractionError.invalidDocument }
            let relationship = XMLElement(name: "Relationship")
            relationship.setAttributesWith([
                "Id": id, "Type": "http://schemas.openxmlformats.org/officeDocument/2006/relationships/\(type)", "Target": target,
            ])
            root.addChild(relationship)
        }

        private var contentTypes: XMLDocument?
        private mutating func contentTypesRoot() throws -> XMLElement {
            if contentTypes == nil { contentTypes = try package.xml("[Content_Types].xml") }
            guard let root = contentTypes?.rootElement() else { throw DocumentTextExtractionError.invalidDocument }
            return root
        }

        private mutating func addContentType(defaultExtension: String, type: String) throws {
            let root = try contentTypesRoot()
            guard !root.elements.contains(where: {
                $0.localName == "Default" && $0.attribute(forName: "Extension")?.stringValue?.lowercased() == defaultExtension
            }) else { return }
            let entry = XMLElement(name: "Default")
            entry.setAttributesWith(["Extension": defaultExtension, "ContentType": type])
            root.insertChild(entry, at: 0)
        }

        private mutating func addContentType(override part: String, type: String) throws {
            let entry = XMLElement(name: "Override")
            entry.setAttributesWith(["PartName": part, "ContentType": type])
            try contentTypesRoot().addChild(entry)
        }

        private mutating func finishPackage() throws {
            // A template (.dotx) becomes a document (.docx).
            let root = try contentTypesRoot()
            for entry in root.elements where entry.localName == "Override" {
                guard let type = entry.attribute(forName: "ContentType"), let value = type.stringValue,
                    value.contains("wordprocessingml.template.main") else { continue }
                type.stringValue = value.replacingOccurrences(of: "wordprocessingml.template.main", with: "wordprocessingml.document.main")
            }
            if let contentTypes { package.set("[Content_Types].xml", contentTypes) }

            // Word renews the table of contents (page numbers, new subheadings) when it opens the file. It asks
            // first, so a document without a table of contents is left alone.
            let hasContents = document.rootElement()?.descendants("instrText").contains { ($0.stringValue ?? "").contains("TOC") } ?? false
            guard hasContents, package.has("word/settings.xml"), let settings = try? package.xml("word/settings.xml"),
                let root = settings.rootElement(), root.first("updateFields") == nil else { return }
            let later = ["hdrShapeDefaults", "footnotePr", "endnotePr", "compat", "docVars", "rsids", "mathPr", "attachedSchema",
                         "themeFontLang", "clrSchemeMapping", "doNotIncludeSubdocsInStats", "doNotAutoCompressPictures",
                         "forceUpgrade", "captions", "readModeInkLockDown", "smartTagType", "schemaLibrary", "shapeDefaults",
                         "doNotEmbedSmartTags", "decimalSymbol", "listSeparator"]
            let at = root.elements.first { later.contains($0.localName ?? "") }?.index ?? root.childCount
            root.insertChildren(try WordXML.elements("<w:updateFields w:val=\"true\"/>"), at: at)
            package.set("word/settings.xml", settings)
        }
    }
}
