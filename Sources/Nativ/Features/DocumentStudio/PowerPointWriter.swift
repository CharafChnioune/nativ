import Foundation

/// Writes a draft into its PowerPoint template: the text of a section on the section's slide, and each table,
/// chart and diagram on a slide of its own behind it. Slides the agents did not write stay as the template has them.
enum PowerPointWriter {
    static func presentation(
        from template: Data, draft: DocumentDraft, pictures: [String: WordDocumentWriter.Picture] = [:]
    ) throws -> Data {
        var writer = try Writer(template: template, draft: draft, pictures: pictures)
        try writer.write()
        return try writer.package.data()
    }

    /// A place on a slide, in EMU (914,400 to the inch).
    struct Frame { var x, y, width, height: Int }

    /// What one slide shows under its title.
    private enum Content {
        case text([String])
        case table(columns: [String], rows: [[String]], caption: String?)
        case picture(WordDocumentWriter.Picture, caption: String?)

        var caption: String? {
            switch self {
            case .text: nil
            case .table(_, _, let caption), .picture(_, let caption): caption
            }
        }
    }

    private struct Writer {
        var package: OfficePackage
        let scan: PowerPointTemplateScan
        let draft: DocumentDraft
        let pictures: [String: WordDocumentWriter.Picture]
        /// The template's slides before anything was written on them: new slides are copies of these.
        private var originals: [String: XMLDocument] = [:]
        private var contentTypes: XMLDocument
        private var presentationRelationships: XMLDocument
        /// The new slides that follow a template slide, by that slide's relationship id.
        private var following: [String: [(id: Int, relationship: String)]] = [:]
        /// The template slides the presentation goes without.
        private var leftOut: [PowerPointTemplateScan.Slide] = []
        private var slideNumber: Int
        private var slideID: Int
        private var counter = 0
        /// The table style the template uses for a new table, or PowerPoint's own "Medium Style 2, Accent 1".
        private let tableStyle: String

        init(template: Data, draft: DocumentDraft, pictures: [String: WordDocumentWriter.Picture]) throws {
            package = try OfficePackage(template)
            scan = try PowerPointTemplateScan(package)
            self.draft = draft
            self.pictures = pictures
            contentTypes = try package.xml("[Content_Types].xml")
            presentationRelationships = try package.xml("ppt/_rels/presentation.xml.rels")
            slideNumber = package.paths(matching: #"^ppt/slides/slide\d+\.xml$"#)
                .compactMap { Int($0.dropFirst("ppt/slides/slide".count).dropLast(".xml".count)) }.max() ?? 0
            let ids = scan.presentation.rootElement()?.descendants("sldId", uri: PowerPointXML.main)
                .compactMap { Int($0.attribute(forName: "id")?.stringValue ?? "") } ?? []
            // PowerPoint takes slide ids from 256.
            slideID = max(255, ids.max() ?? 0)
            let own = (try? package.xml("ppt/tableStyles.xml"))?.rootElement()?.attribute(forName: "def")?.stringValue ?? ""
            tableStyle = own.range(of: #"^\{[0-9A-Fa-f-]{36}\}$"#, options: .regularExpression) != nil
                ? own : "{5C22544A-7EE6-4342-B048-85BB5DBC0A1D}"
            for slide in scan.slides { originals[slide.path] = slide.document.copy() as? XMLDocument }
        }

        mutating func write() throws {
            let sections = scan.sections
            guard let last = sections.last else { throw DocumentTextExtractionError.invalidDocument }
            // A slide for more content is a copy of a slide with a normal text box, not of the title slide.
            func isTitleSlide(_ slide: PowerPointTemplateScan.Slide) -> Bool {
                slide.body?.placeholder?.attribute(forName: "type")?.stringValue == "subTitle"
            }
            let plain = sections.last { !isTitleSlide($0) } ?? last
            var anchor = last
            for section in draft.sections {
                // Section s3 is the third slide the template has for content; a higher number was added.
                let number = section.id.hasPrefix("s") ? Int(section.id.dropFirst()) ?? 0 : 0
                let own = number >= 1 && number <= sections.count ? sections[number - 1] : nil
                if let own { anchor = own }
                if section.leftOut == true {
                    if let own { leftOut.append(own) }
                    continue
                }
                guard own == nil || !section.blocks.isEmpty else { continue }
                var blocks = section.blocks
                // A heading at the start of a slide is the slide's title.
                var title = own == nil ? section.title : nil
                if blocks.first?.type == .heading, let text = blocks.first?.text {
                    title = text
                    blocks.removeFirst()
                }
                let source = own.flatMap { isTitleSlide($0) ? nil : $0 } ?? plain
                let templateTitle = own?.title?.slideLines.joined(separator: " ") ?? ""
                // A title the template leaves open and nobody set: the document's title on the title slide, none
                // elsewhere. Not the "XXXX" of the template.
                if title == nil, let own, PowerPointTemplateScan.isOpen(templateTitle) { title = isTitleSlide(own) ? draft.title : "" }
                let shown = title ?? templateTitle
                var pages = try pages(of: blocks, section: section, first: own ?? source)
                if pages.isEmpty { pages = [.text([])] }
                // A caption is the title of its slide when it fits the one line a title has; a longer one stays
                // the description of the picture, and the slide goes by the title of its section.
                let titleStyle = source.title.map { PowerPointTemplateScan.inherited($0, slide: source.path, in: package) } ?? []
                let titleLength = max(20, Int(Double(Self.frame(of: titleStyle, in: scan.presentation).width) / 12_700
                    / (Double(Self.fontSize(of: titleStyle)) / 100 * 0.5)))
                for (index, page) in pages.enumerated() {
                    if index == 0, let own {
                        try fill(own.document, path: own.path, title: title, content: page)
                        package.set(own.path, own.document)
                    } else {
                        // A table or a picture with a caption gets that caption as the title of its slide.
                        let caption = page.caption.flatMap { $0.count <= titleLength ? $0 : nil }
                            .map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
                        following[anchor.relationshipID, default: []].append(
                            try addSlide(from: source, title: caption ?? shown, content: page))
                    }
                }
            }
            try finish()
        }

        // MARK: What goes on which slide

        /// The slides of a section, in the order of its blocks. Text that does not fit a text box goes on.
        private mutating func pages(
            of blocks: [DocumentBlock], section: DocumentDraft.Section, first slide: PowerPointTemplateScan.Slide
        ) throws -> [Content] {
            let style = slide.body.map { PowerPointTemplateScan.inherited($0, slide: slide.path, in: package) } ?? []
            let frame = Self.frame(of: style, in: scan.presentation)
            let size = Double(Self.fontSize(of: style)) / 100
            // shortcut: fit is an estimate (half the font size for a letter, 1.2 for a line), since PowerPoint does
            // not shrink text when it opens a file; measure with the template's font when slides overflow.
            let perLine = max(20, Int(Double(frame.width) / 12_700 / (size * 0.5)))
            let capacity = max(3, Double(frame.height) / 12_700 / (size * 1.2))
            let language = slide.body?.descendants("rPr", uri: WordXML.drawing).first?.attribute(forName: "lang")?.stringValue
            // A template whose text box has no bullet of its own gets a plain one for a list.
            let marks: Set<String> = ["buNone", "buChar", "buAutoNum", "buBlip"]
            let mark = style.lazy.compactMap { level in
                level.descendants("lvl1pPr", uri: WordXML.drawing).first?.elements.first { marks.contains($0.localName ?? "") }
            }.first
            let inheritsBullet = mark.map { $0.localName != "buNone" } ?? false

            var made: [Content] = []
            var text: [String] = []
            var used = 0.0
            func paragraph(_ runs: String, properties: String, length: Int) {
                let lines = (Double(max(1, length)) / Double(perLine)).rounded(.up) + 0.35
                if !text.isEmpty, used + lines > capacity {
                    made.append(.text(text))
                    text = []
                    used = 0
                }
                text.append("<a:p>\(properties)\(runs)</a:p>")
                used += lines
            }
            let plain = "<a:pPr marL=\"0\" indent=\"0\"><a:buNone/></a:pPr>"
            let bullet = inheritsBullet ? "" : "<a:pPr marL=\"285750\" indent=\"-285750\"><a:buFont typeface=\"Arial\"/><a:buChar char=\"•\"/></a:pPr>"
            let number = "<a:pPr marL=\"342900\" indent=\"-342900\"><a:buFont typeface=\"+mj-lt\"/><a:buAutoNum type=\"arabicPeriod\"/></a:pPr>"
            for (offset, block) in blocks.enumerated() {
                // The place of the block in the section, which names its picture.
                let index = offset + section.blocks.count - blocks.count
                switch block.type {
                case .paragraph, .question:
                    paragraph(Self.runs(block.text ?? "", language: language), properties: plain, length: (block.text ?? "").count)
                case .heading:
                    paragraph(Self.run(block.text ?? "", language: language, bold: true), properties: plain, length: (block.text ?? "").count)
                case .bullets:
                    for item in block.items ?? [] { paragraph(Self.runs(item, language: language), properties: bullet, length: item.count) }
                case .numbered:
                    for item in block.items ?? [] { paragraph(Self.runs(item, language: language), properties: number, length: item.count) }
                case .table, .chart, .diagram:
                    if !text.isEmpty {
                        made.append(.text(text))
                        text = []
                        used = 0
                    }
                    if block.type == .table {
                        // A row of a table on a slide is 0.41 inch high at least.
                        let rows = max(2, frame.height / 370_840) - 1
                        let all = block.rows ?? []
                        for start in stride(from: 0, to: max(1, all.count), by: rows) {
                            made.append(.table(
                                columns: block.columns ?? [], rows: Array(all[start..<min(all.count, start + rows)]), caption: block.caption))
                        }
                    } else if let picture = pictures[DocumentDraft.visualKey(section: section.id, index: index)] {
                        made.append(.picture(picture, caption: block.caption ?? block.title))
                    }
                }
            }
            if !text.isEmpty { made.append(.text(text)) }
            return made
        }

        // MARK: A slide

        /// Puts the content on a slide of the template itself.
        private mutating func fill(_ slide: XMLDocument, path: String, title: String?, content: Content) throws {
            let (shownTitle, body) = PowerPointTemplateScan.placeholders(in: slide)
            // The markup this writer adds uses these prefixes.
            for (prefix, uri) in ["a": WordXML.drawing, "r": PowerPointXML.relationships, "p": PowerPointXML.main]
            where slide.rootElement()?.namespace(forPrefix: prefix) == nil {
                slide.rootElement()?.addNamespace(XMLNode.namespace(withName: prefix, stringValue: uri) as! XMLNode)
            }
            if let title, let shownTitle { try Self.setParagraphs(["<a:p>\(Self.run(title, language: nil))</a:p>"], in: shownTitle, keepStyle: true) }
            guard let body else { return }
            if case .text(let paragraphs) = content {
                try Self.setParagraphs(paragraphs, in: body, keepStyle: false)
                return
            }
            // A table or a picture takes the place of the text box.
            let style = PowerPointTemplateScan.inherited(body, slide: path, in: package)
            let frame = Self.frame(of: style, in: scan.presentation)
            let tree = PowerPointTemplateScan.shapes(in: slide).tree
            let id = Int(slide.rootElement()?.descendants("cNvPr", uri: PowerPointXML.main)
                .compactMap { Int32($0.attribute(forName: "id")?.stringValue ?? "") }.max() ?? 1) + 1
            let index = body.index
            body.detach()
            switch content {
            case .text:
                break
            case .table(let columns, let rows, _):
                tree?.insertChildren(
                    try PowerPointXML.elements(Self.table(columns: columns, rows: rows, frame: frame, id: id, style: tableStyle)), at: index)
            case .picture(let picture, let caption):
                let relationship = try addPicture(picture, toSlide: path)
                tree?.insertChildren(
                    try PowerPointXML.elements(Self.picture(picture, description: caption ?? "", relationship: relationship, frame: frame, id: id)),
                    at: index)
            }
        }

        /// Adds a slide: a copy of a template slide with only its title and its text box. Returns its place in the
        /// presentation's list.
        private mutating func addSlide(
            from source: PowerPointTemplateScan.Slide, title: String, content: Content
        ) throws -> (id: Int, relationship: String) {
            guard let slide = originals[source.path]?.copy() as? XMLDocument, let root = slide.rootElement() else {
                throw DocumentTextExtractionError.invalidDocument
            }
            let (shownTitle, body) = PowerPointTemplateScan.placeholders(in: slide)
            let (tree, _) = PowerPointTemplateScan.shapes(in: slide)
            // The date, the footer and the slide number stay; every other shape of the template slide goes.
            let footers: Set<String> = ["dt", "ftr", "sldNum"]
            for child in tree?.elements ?? [] where !child.isSlide("nvGrpSpPr") && !child.isSlide("grpSpPr") && child !== shownTitle && child !== body {
                if child.isSlide("sp"), footers.contains(child.placeholder?.attribute(forName: "type")?.stringValue ?? "") { continue }
                child.detach()
            }
            // Animations and tags point at shapes and parts the copy does not have.
            for name in ["timing", "custDataLst"] { root.descendants(name, uri: PowerPointXML.main).forEach { $0.detach() } }
            for name in ["hlinkClick", "hlinkMouseOver"] { root.descendants(name, uri: WordXML.drawing).forEach { $0.detach() } }

            // A slide id stays under 2147483648; a template at that end is not one PowerPoint made.
            guard slideID < Int(Int32.max), slideNumber < Int(Int32.max) else { throw DocumentTextExtractionError.invalidDocument }
            slideNumber += 1
            slideID += 1
            let path = "ppt/slides/slide\(slideNumber).xml"
            // The copy keeps the layout and the pictures of its background.
            let kept = PowerPointXML.relationships(of: source.path, in: package).filter { $0.type == "slideLayout" || $0.type == "image" }
            let folder = "ppt/slides/"
            let entries = kept.map { entry -> String in
                let target = entry.target.hasPrefix("ppt/") ? "../" + entry.target.dropFirst("ppt/".count) : "/" + entry.target
                return "<Relationship Id=\"\(WordXML.escape(entry.id))\" Type=\"\(PowerPointXML.relationships)/\(entry.type)\" Target=\"\(WordXML.escape(target))\"/>"
            }.joined()
            package.set(
                folder + "_rels/slide\(slideNumber).xml.rels",
                Data("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">\(entries)</Relationships>".utf8))
            try fill(slide, path: path, title: title, content: content)
            package.set(path, slide)

            let override = XMLElement(name: "Override")
            override.setAttributesWith([
                "PartName": "/" + path, "ContentType": "application/vnd.openxmlformats-officedocument.presentationml.slide+xml",
            ])
            contentTypes.rootElement()?.addChild(override)
            let relationship = try addRelationship(to: presentationRelationships, type: "slide", target: "slides/slide\(slideNumber).xml")
            return (slideID, relationship)
        }

        /// Adds a relationship with an id the part does not use yet. Returns that id.
        private mutating func addRelationship(to relationships: XMLDocument, type: String, target: String) throws -> String {
            guard let root = relationships.rootElement() else { throw DocumentTextExtractionError.invalidDocument }
            let used = Set(root.elements.compactMap { $0.attribute(forName: "Id")?.stringValue })
            var id: String
            repeat {
                counter += 1
                id = "rIdAmsi\(counter)"
            } while used.contains(id)
            let entry = XMLElement(name: "Relationship")
            entry.setAttributesWith(["Id": id, "Type": "\(PowerPointXML.relationships)/\(type)", "Target": target])
            root.addChild(entry)
            return id
        }

        private mutating func addPicture(_ picture: WordDocumentWriter.Picture, toSlide path: String) throws -> String {
            var number = 1
            while package.has("ppt/media/amsi\(number).png") { number += 1 }
            package.set("ppt/media/amsi\(number).png", picture.png)
            let hasPNG = contentTypes.rootElement()?.elements.contains {
                $0.localName == "Default" && $0.attribute(forName: "Extension")?.stringValue?.lowercased() == "png"
            } ?? false
            if !hasPNG {
                let entry = XMLElement(name: "Default")
                entry.setAttributesWith(["Extension": "png", "ContentType": "image/png"])
                contentTypes.rootElement()?.insertChild(entry, at: 0)
            }
            let relationshipsPath = "ppt/slides/_rels/" + (path as NSString).lastPathComponent + ".rels"
            let relationships = try package.xml(relationshipsPath)
            let id = try addRelationship(to: relationships, type: "image", target: "../media/amsi\(number).png")
            package.set(relationshipsPath, relationships)
            return id
        }

        /// Takes slides out of the presentation: out of its list, its sections and the file.
        private mutating func remove(_ slides: [PowerPointTemplateScan.Slide]) throws {
            let others = package.paths(matching: #"^ppt/slides/slide\d+\.xml$"#)
            for slide in slides {
                // A slide another slide links to stays in the file, hidden: a link to nothing makes PowerPoint
                // ask to repair the presentation.
                let linked = others.contains { other in
                    other != slide.path && PowerPointXML.relationships(of: other, in: package).contains { $0.target == slide.path }
                }
                if linked {
                    slide.document.rootElement()?.addAttribute(XMLNode.attribute(withName: "show", stringValue: "0") as! XMLNode)
                    package.set(slide.path, slide.document)
                    continue
                }
                let root = scan.presentation.rootElement()
                let entry = root?.descendants("sldId", uri: PowerPointXML.main).first {
                    $0.attribute(forLocalName: "id", uri: PowerPointXML.relationships)?.stringValue == slide.relationshipID
                }
                let number = entry?.attribute(forName: "id")?.stringValue
                entry?.detach()
                root?.descendants("sldId", uri: "http://schemas.microsoft.com/office/powerpoint/2010/main")
                    .filter { $0.attribute(forName: "id")?.stringValue == number }.forEach { $0.detach() }
                // A custom show lists its slides by the same relationship.
                root?.descendants("sld", uri: PowerPointXML.main)
                    .filter { $0.attribute(forLocalName: "id", uri: PowerPointXML.relationships)?.stringValue == slide.relationshipID }
                    .forEach { $0.detach() }
                presentationRelationships.rootElement()?.elements
                    .filter { $0.attribute(forName: "Id")?.stringValue == slide.relationshipID }.forEach { $0.detach() }
                // The slide's notes go with it.
                let notes = PowerPointXML.relationships(of: slide.path, in: package).filter { $0.type == "notesSlide" }.map(\.target)
                for path in [slide.path] + notes {
                    package.remove(path)
                    package.remove((path as NSString).deletingLastPathComponent + "/_rels/" + (path as NSString).lastPathComponent + ".rels")
                    contentTypes.rootElement()?.elements
                        .filter { $0.attribute(forName: "PartName")?.stringValue == "/" + path }.forEach { $0.detach() }
                }
            }
        }

        private mutating func finish() throws {
            // The new slides join the presentation's list behind the slide they belong to.
            if let list = scan.presentation.rootElement()?.elements.first(where: { $0.isSlide("sldIdLst") }) {
                // PowerPoint's sections list every slide by its id: a new slide joins the section of its slide.
                let inSections = scan.presentation.rootElement()?
                    .descendants("sldId", uri: "http://schemas.microsoft.com/office/powerpoint/2010/main") ?? []
                for entry in list.elements.reversed() {
                    guard let id = entry.attribute(forLocalName: "id", uri: PowerPointXML.relationships)?.stringValue,
                        let added = following[id]
                    else { continue }
                    let made = try PowerPointXML.elements(added.map { "<p:sldId id=\"\($0.id)\" r:id=\"\($0.relationship)\"/>" }.joined())
                    list.insertChildren(made, at: entry.index + 1)
                    let number = entry.attribute(forName: "id")?.stringValue
                    for listed in inSections where listed.attribute(forName: "id")?.stringValue == number {
                        for (offset, slide) in added.enumerated() {
                            guard let copy = listed.copy() as? XMLElement, let group = listed.parent as? XMLElement else { continue }
                            copy.attribute(forName: "id")?.stringValue = String(slide.id)
                            group.insertChild(copy, at: listed.index + 1 + offset)
                        }
                    }
                }
            }
            try remove(leftOut)
            package.set("ppt/presentation.xml", scan.presentation)
            package.set("ppt/_rels/presentation.xml.rels", presentationRelationships)
            // A template (.potx) becomes a presentation (.pptx).
            for entry in contentTypes.rootElement()?.elements ?? [] where entry.localName == "Override" {
                guard let type = entry.attribute(forName: "ContentType"), let value = type.stringValue,
                    value.contains("presentationml.template.main") else { continue }
                type.stringValue = value.replacingOccurrences(of: "presentationml.template.main", with: "presentationml.presentation.main")
            }
            package.set("[Content_Types].xml", contentTypes)
        }

        // MARK: Markup

        /// Replaces the paragraphs of a text box. With `keepStyle` the new text takes the look of the first old piece.
        static func setParagraphs(_ paragraphs: [String], in shape: XMLElement, keepStyle: Bool) throws {
            var body = shape.elements.first { $0.isSlide("txBody") }
            if body == nil {
                body = try PowerPointXML.elements("<p:txBody><a:bodyPr/><a:lstStyle/></p:txBody>").first
                if let body { shape.addChild(body) }
            }
            guard let body else { return }
            let old = body.elements.filter { $0.localName == "p" && $0.uri == WordXML.drawing }
            let look = keepStyle ? old.first?.descendants("rPr", uri: WordXML.drawing).first?.copy() as? XMLElement : nil
            let paragraphLook = keepStyle ? old.first?.elements.first { $0.localName == "pPr" }?.copy() as? XMLElement : nil
            old.forEach { $0.detach() }
            // A size the template shrank its own text to does not hold for the new text.
            if let fit = body.descendants("normAutofit", uri: WordXML.drawing).first {
                for name in ["fontScale", "lnSpcReduction"] { fit.removeAttribute(forName: name) }
            }
            let made = try PowerPointXML.elements(paragraphs.isEmpty ? "<a:p/>" : paragraphs.joined())
            for paragraph in made {
                if let paragraphLook { paragraph.insertChild(paragraphLook.copy() as! XMLNode, at: 0) }
                if let look {
                    for run in paragraph.elements where run.localName == "r" {
                        run.elements.filter { $0.localName == "rPr" }.forEach { $0.detach() }
                        run.insertChild(look.copy() as! XMLNode, at: 0)
                    }
                }
                body.addChild(paragraph)
            }
        }

        /// Runs for text with **bold** and *italic*.
        static func runs(_ text: String, language: String?, size: Int? = nil) -> String {
            let pattern = try! NSRegularExpression(pattern: #"\*\*([^*\n]+)\*\*|\*([^*\n]+)\*"#)
            var made = ""
            var position = text.startIndex
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let whole = Range(match.range, in: text) else { continue }
                made += run(String(text[position..<whole.lowerBound]), language: language, size: size)
                if let bold = Range(match.range(at: 1), in: text) {
                    made += run(String(text[bold]), language: language, bold: true, size: size)
                } else if let italic = Range(match.range(at: 2), in: text) {
                    made += run(String(text[italic]), language: language, italic: true, size: size)
                }
                position = whole.upperBound
            }
            return made + run(String(text[position...]), language: language, size: size)
        }

        static func run(_ text: String, language: String?, bold: Bool = false, italic: Bool = false, size: Int? = nil) -> String {
            guard !text.isEmpty else { return "" }
            let properties = (language.map { " lang=\"\(WordXML.escape($0))\"" } ?? "") + (size.map { " sz=\"\($0)\"" } ?? "")
                + (bold ? " b=\"1\"" : "") + (italic ? " i=\"1\"" : "")
            return text.components(separatedBy: "\n")
                .map { "<a:r><a:rPr\(properties)/><a:t>\(WordXML.escape($0))</a:t></a:r>" }.joined(separator: "<a:br/>")
        }

        /// A table in the presentation's own table style, which takes the colours of the theme.
        static func table(columns: [String], rows: [[String]], frame: Frame, id: Int, style: String) -> String {
            let count = max(1, columns.count)
            let width = frame.width / count
            // Smaller letters for a table with many columns.
            let size = count > 6 ? 1_200 : count > 4 ? 1_400 : 1_600
            func row(_ cells: [String], header: Bool) -> String {
                let made = (0..<count).map { index -> String in
                    let text = index < cells.count ? cells[index] : ""
                    let runs = header ? run(text, language: nil, bold: true, size: size) : runs(text, language: nil, size: size)
                    return "<a:tc><a:txBody><a:bodyPr/><a:lstStyle/><a:p>\(runs)</a:p></a:txBody><a:tcPr/></a:tc>"
                }.joined()
                return "<a:tr h=\"370840\">\(made)</a:tr>"
            }
            return """
                <p:graphicFrame><p:nvGraphicFramePr><p:cNvPr id="\(id)" name="Table \(id)"/>\
                <p:cNvGraphicFramePr><a:graphicFrameLocks noGrp="1"/></p:cNvGraphicFramePr><p:nvPr/></p:nvGraphicFramePr>\
                <p:xfrm><a:off x="\(frame.x)" y="\(frame.y)"/><a:ext cx="\(width * count)" cy="\(370_840 * (rows.count + 1))"/></p:xfrm>\
                <a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/table"><a:tbl>\
                <a:tblPr firstRow="1" bandRow="1"><a:tableStyleId>\(style)</a:tableStyleId></a:tblPr>\
                <a:tblGrid>\((0..<count).map { _ in "<a:gridCol w=\"\(width)\"/>" }.joined())</a:tblGrid>\
                \(row(columns, header: true))\(rows.map { row($0, header: false) }.joined())</a:tbl></a:graphicData></a:graphic></p:graphicFrame>
                """
        }

        /// A picture as large as the frame takes, in the middle of it.
        static func picture(
            _ picture: WordDocumentWriter.Picture, description: String, relationship: String, frame: Frame, id: Int
        ) -> String {
            let scale = min(Double(frame.width) / Double(max(1, picture.width)), Double(frame.height) / Double(max(1, picture.height)))
            let width = Int(Double(picture.width) * scale)
            let height = Int(Double(picture.height) * scale)
            return """
                <p:pic><p:nvPicPr><p:cNvPr id="\(id)" name="Picture \(id)" descr="\(WordXML.escape(description))"/>\
                <p:cNvPicPr><a:picLocks noChangeAspect="1"/></p:cNvPicPr><p:nvPr/></p:nvPicPr>\
                <p:blipFill><a:blip r:embed="\(relationship)"/><a:stretch><a:fillRect/></a:stretch></p:blipFill>\
                <p:spPr><a:xfrm><a:off x="\(frame.x + (frame.width - width) / 2)" y="\(frame.y + (frame.height - height) / 2)"/>\
                <a:ext cx="\(width)" cy="\(height)"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr></p:pic>
                """
        }

        /// Where a placeholder sits: its own place, or the one its layout or master gives it.
        static func frame(of style: [XMLElement], in presentation: XMLDocument) -> Frame {
            for level in style {
                guard let place = level.descendants("xfrm", uri: WordXML.drawing).first,
                    let offset = place.elements.first(where: { $0.localName == "off" }),
                    let size = place.elements.first(where: { $0.localName == "ext" }),
                    let x = Int(offset.attribute(forName: "x")?.stringValue ?? ""), let y = Int(offset.attribute(forName: "y")?.stringValue ?? ""),
                    let width = Int(size.attribute(forName: "cx")?.stringValue ?? ""), let height = Int(size.attribute(forName: "cy")?.stringValue ?? ""),
                    width > 0, height > 0, width <= 60_000_000, height <= 60_000_000, abs(x) <= 60_000_000, abs(y) <= 60_000_000
                else { continue }
                return Frame(x: x, y: y, width: width, height: height)
            }
            // No place anywhere: the middle of the slide, under the room for a title.
            let size = presentation.rootElement()?.elements.first { $0.isSlide("sldSz") }
            let width = min(60_000_000, max(914_400, Int(size?.attribute(forName: "cx")?.stringValue ?? "") ?? 9_144_000))
            let height = min(60_000_000, max(914_400, Int(size?.attribute(forName: "cy")?.stringValue ?? "") ?? 6_858_000))
            return Frame(x: width / 12, y: height / 4, width: width * 10 / 12, height: height * 5 / 8)
        }

        /// The size of the first level of text, in hundredths of a point.
        static func fontSize(of style: [XMLElement]) -> Int {
            for level in style {
                if let size = level.descendants("lvl1pPr", uri: WordXML.drawing).first?
                    .descendants("defRPr", uri: WordXML.drawing).first?.attribute(forName: "sz")?.stringValue,
                    let value = Int(size), value >= 600, value <= 9_600 {
                    return value
                }
            }
            return 2_400
        }
    }
}
