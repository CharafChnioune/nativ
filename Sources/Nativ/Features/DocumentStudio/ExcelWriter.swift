import Foundation

/// Writes a filled-in workbook from its Excel template: the cells the agents filled get their value, and
/// everything else (styles, merges, formulas, colour rules, macros) stays as the template has it.
enum ExcelWriter {
    private static let spreadsheet = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"

    enum Typed: Equatable {
        case number(String)
        case text(String)
    }

    static func workbook(
        from template: Data, draft: DocumentDraft, pictures: [String: WordDocumentWriter.Picture] = [:]
    ) throws -> Data {
        var package = try OfficePackage(template)
        let styles = ExcelStyles(package)
        for sheet in draft.sheets ?? [] {
            let filled = sheet.cells.filter { $0.value != nil && !$0.locked }
            guard !filled.isEmpty, package.has(sheet.path) else { continue }
            let document = try package.xml(sheet.path)
            try write(filled, into: document, styles: styles)
            package.set(sheet.path, document)
        }
        try addPictures(to: &package, draft: draft, pictures: pictures)
        try recalculate(&package)
        // A filled-in template is a workbook, not a template.
        if let types = package.parts["[Content_Types].xml"] {
            let text = String(decoding: types, as: UTF8.self)
                .replacingOccurrences(of: "spreadsheetml.template.main+xml", with: "spreadsheetml.sheet.main+xml")
                .replacingOccurrences(of: "ms-excel.template.macroEnabled.main+xml", with: "ms-excel.sheet.macroEnabled.main+xml")
            package.set("[Content_Types].xml", Data(text.utf8))
        }
        return try package.data()
    }

    /// What goes in a cell of this kind: a number where Excel would make one of what a person types.
    static func typed(_ value: String, as kind: ExcelStyles.Kind) -> Typed {
        let trimmed = value.trimmed
        switch kind {
        case .text:
            break
        case .date:
            if let day = ExcelTemplate.serialDay(trimmed) { return .number(String(day)) }
        case .percent:
            let number = trimmed.hasSuffix("%") ? String(trimmed.dropLast()).trimmed : trimmed
            if let value = ExcelTemplate.number(number) { return .number(String(value / 100)) }
        case .general:
            if let number = ExcelTemplate.number(trimmed) { return .number(ExcelTemplate.format(number)) }
        case .number:
            // The cell shows the currency sign itself.
            let number = trimmed.replacingOccurrences(of: #"^[€$£]\s*"#, with: "", options: .regularExpression)
            if let number = ExcelTemplate.number(number) { return .number(ExcelTemplate.format(number)) }
        }
        return .text(value)
    }

    private static func write(_ cells: [TemplateCell], into document: XMLDocument, styles: ExcelStyles) throws {
        guard let root = document.rootElement(), let data = root.elements.first(where: { $0.localName == "sheetData" }) else {
            throw DocumentTextExtractionError.invalidDocument
        }
        let prefix = XMLNode.prefix(forName: root.name ?? "").map { $0.isEmpty ? "" : $0 + ":" } ?? ""
        func element(_ name: String, _ text: String? = nil, _ attributes: [(String, String)] = []) -> XMLElement {
            let made = text.map { XMLElement(name: prefix + name, stringValue: $0) } ?? XMLElement(name: prefix + name)
            for (key, value) in attributes { made.set(key, value) }
            return made
        }
        var rows: [Int: XMLElement] = [:]
        for row in data.elements where row.localName == "row" {
            if let number = row.integer("r") { rows[number] = row }
        }
        for cell in cells.sorted(by: { ($0.row, $0.column) < ($1.row, $1.column) }) {
            let row: XMLElement
            if let existing = rows[cell.row] {
                row = existing
            } else {
                row = element("row", nil, [("r", "\(cell.row)")])
                let after = data.elements.firstIndex { ($0.integer("r") ?? 0) > cell.row } ?? data.childCount
                data.insertChild(row, at: after)
                rows[cell.row] = row
            }
            let address = cell.address
            let target: XMLElement
            if let existing = row.elements.first(where: { $0.attribute(forName: "r")?.stringValue == address }) {
                target = existing
            } else {
                target = element("c", nil, [("r", address)])
                let after = row.elements.firstIndex {
                    ($0.attribute(forName: "r")?.stringValue.flatMap { ExcelTemplate.position($0) }?.column ?? 0) > cell.column
                } ?? row.childCount
                row.insertChild(target, at: after)
            }
            let style = target.integer("s") ?? 0
            target.setChildren([])
            target.removeAttribute(forName: "t")
            switch typed(cell.value ?? "", as: styles.kind(of: style)) {
            case .number(let number):
                target.addChild(element("v", number))
            case .text(let text):
                // Text is stored as text: what starts with "=" is never run as a formula.
                target.set("t", "inlineStr")
                let inline = element("is")
                inline.addChild(element("t", text, [("xml:space", "preserve")]))
                target.addChild(inline)
            }
        }
    }

    /// Excel works the formulas out again when it opens the file, with what was filled in.
    private static func recalculate(_ package: inout OfficePackage) throws {
        let workbook = try package.xml("xl/workbook.xml")
        guard let root = workbook.rootElement() else { throw DocumentTextExtractionError.invalidDocument }
        let calculation: XMLElement
        if let existing = root.elements.first(where: { $0.localName == "calcPr" }) {
            calculation = existing
        } else {
            let prefix = XMLNode.prefix(forName: root.name ?? "").map { $0.isEmpty ? "" : $0 + ":" } ?? ""
            calculation = XMLElement(name: prefix + "calcPr")
            let before = ["sheets", "functionGroups", "externalReferences", "definedNames"]
            let after = root.elements.last { before.contains($0.localName ?? "") }.map { $0.index + 1 } ?? root.childCount
            root.insertChild(calculation, at: after)
        }
        calculation.set("fullCalcOnLoad", "1")
        package.set("xl/workbook.xml", workbook)
    }

    /// The charts and diagrams of the draft, as pictures on a tab of their own behind the form.
    private static func addPictures(
        to package: inout OfficePackage, draft: DocumentDraft, pictures: [String: WordDocumentWriter.Picture]
    ) throws {
        let shown = draft.visuals.compactMap { visual in pictures[visual.key].map { (visual.block, $0) } }
        guard !shown.isEmpty else { return }
        func free(_ prefix: String, _ suffix: String) -> String {
            var number = 1
            while package.has("\(prefix)\(number)\(suffix)") { number += 1 }
            return "\(prefix)\(number)\(suffix)"
        }
        let sheetPath = free("xl/worksheets/sheet", ".xml"), drawingPath = free("xl/drawings/drawing", ".xml")
        let drawingName = (drawingPath as NSString).lastPathComponent

        var anchors = "", images = ""
        var top = 0
        for (number, (block, picture)) in shown.enumerated() {
            let media = free("xl/media/amsi", ".png")
            package.set(media, picture.png)
            // 9525 EMU for a pixel of the screen; a wide picture is shown smaller.
            let width = min(picture.width, 900), height = picture.height * width / max(picture.width, 1)
            let name = WordXML.escape(block.caption ?? block.title ?? "")
            anchors += """
                <xdr:absoluteAnchor><xdr:pos x="0" y="\(top)"/><xdr:ext cx="\(width * 9525)" cy="\(height * 9525)"/>\
                <xdr:pic><xdr:nvPicPr><xdr:cNvPr id="\(number + 2)" name="Visual \(number + 1)" descr="\(name)"/><xdr:cNvPicPr/></xdr:nvPicPr>\
                <xdr:blipFill><a:blip r:embed="rId\(number + 1)"/><a:stretch><a:fillRect/></a:stretch></xdr:blipFill>\
                <xdr:spPr><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></xdr:spPr></xdr:pic><xdr:clientData/></xdr:absoluteAnchor>
                """
            images += """
                <Relationship Id="rId\(number + 1)" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" \
                Target="../media/\((media as NSString).lastPathComponent)"/>
                """
            top += (height + 24) * 9525
        }
        let header = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"#
        let relations = "http://schemas.openxmlformats.org/package/2006/relationships"
        let office = PowerPointXML.relationships
        package.set(drawingPath, Data((header
            + "<xdr:wsDr xmlns:xdr=\"http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing\" xmlns:a=\"\(WordXML.drawing)\" xmlns:r=\"\(office)\">"
            + anchors + "</xdr:wsDr>").utf8))
        package.set("xl/drawings/_rels/\(drawingName).rels",
                    Data((header + "<Relationships xmlns=\"\(relations)\">" + images + "</Relationships>").utf8))
        package.set(sheetPath, Data((header
            + "<worksheet xmlns=\"\(spreadsheet)\" xmlns:r=\"\(office)\"><sheetViews><sheetView showGridLines=\"0\" workbookViewId=\"0\"/></sheetViews>"
            + "<sheetData/><drawing r:id=\"rId1\"/></worksheet>").utf8))
        package.set("xl/worksheets/_rels/\((sheetPath as NSString).lastPathComponent).rels", Data((header
            + "<Relationships xmlns=\"\(relations)\"><Relationship Id=\"rId1\" Type=\"\(office)/drawing\" Target=\"../drawings/\(drawingName)\"/></Relationships>").utf8))

        // The new tab is named in the workbook, and its parts in the list of content types.
        let taken = Set(PowerPointXML.relationships(of: "xl/workbook.xml", in: package).map(\.id))
        var next = 1
        while taken.contains("rId\(next)") { next += 1 }
        let linkPath = "xl/_rels/workbook.xml.rels"
        let links = String(decoding: package.parts[linkPath] ?? Data(), as: UTF8.self).replacingOccurrences(
            of: "</Relationships>",
            with: "<Relationship Id=\"rId\(next)\" Type=\"\(office)/worksheet\" Target=\"/\(sheetPath)\"/></Relationships>")
        package.set(linkPath, Data(links.utf8))

        let workbook = try package.xml("xl/workbook.xml")
        guard let root = workbook.rootElement(), let sheets = root.elements.first(where: { $0.localName == "sheets" }) else {
            throw DocumentTextExtractionError.invalidDocument
        }
        let names = Set(sheets.elements.compactMap { $0.attribute(forName: "name")?.stringValue?.lowercased() })
        var name = String(localized: "Charts")
        var copy = 2
        while names.contains(name.lowercased()) {
            name = "\(String(localized: "Charts")) \(copy)"
            copy += 1
        }
        let prefix = XMLNode.prefix(forName: root.name ?? "").map { $0.isEmpty ? "" : $0 + ":" } ?? ""
        let sheet = XMLElement(name: prefix + "sheet")
        sheet.set("name", name)
        sheet.set("sheetId", "\((sheets.elements.compactMap { $0.integer("sheetId") }.max() ?? 0) + 1)")
        if root.namespace(forPrefix: "r") == nil {
            root.addNamespace(XMLNode.namespace(withName: "r", stringValue: office) as! XMLNode)
        }
        sheet.set("r:id", "rId\(next)")
        sheets.addChild(sheet)
        package.set("xl/workbook.xml", workbook)

        var types = String(decoding: package.parts["[Content_Types].xml"] ?? Data(), as: UTF8.self)
        var added = """
            <Override PartName="/\(sheetPath)" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>\
            <Override PartName="/\(drawingPath)" ContentType="application/vnd.openxmlformats-officedocument.drawing+xml"/>
            """
        if !types.localizedCaseInsensitiveContains("Extension=\"png\"") {
            added = "<Default Extension=\"png\" ContentType=\"image/png\"/>" + added
        }
        types = types.replacingOccurrences(of: "</Types>", with: added + "</Types>")
        package.set("[Content_Types].xml", Data(types.utf8))
    }
}

extension XMLElement {
    /// Sets an attribute, also one that was there.
    func set(_ name: String, _ value: String) {
        removeAttribute(forName: name)
        addAttribute(XMLNode.attribute(withName: name, stringValue: value) as! XMLNode)
    }
}
