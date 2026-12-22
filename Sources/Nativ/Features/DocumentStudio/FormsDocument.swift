import Foundation

/// A questionnaire as a plain Word file that Microsoft Forms takes with "Quick import": a title, the parts
/// as headings, numbered questions and lettered choices. Forms reads the text, so the numbers are typed out.
enum FormsDocument {
    static func data(_ draft: DocumentDraft) throws -> Data {
        var body = paragraph(draft.title, style: "Title")
        var number = 0
        for section in draft.sections where !section.blocks.isEmpty {
            body += paragraph(section.title, style: "Heading1")
            for block in section.blocks {
                if block.type == .question {
                    number += 1
                    body += paragraph("\(number). \(plain(block.text ?? ""))")
                    for (index, choice) in (block.items ?? []).enumerated() {
                        // A to J: a question takes at most ten choices.
                        body += paragraph("\(Character(UnicodeScalar(UInt8(65 + index)))). \(plain(choice))")
                    }
                } else if let text = block.text {
                    body += paragraph(plain(text))
                }
            }
        }
        guard number > 0 else { throw DocumentProblem(String(localized: "The questionnaire has no questions yet.")) }

        var package = OfficePackage()
        let header = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"#
        let relations = "http://schemas.openxmlformats.org/package/2006/relationships"
        let office = PowerPointXML.relationships
        let kind = "application/vnd.openxmlformats-officedocument.wordprocessingml"
        func add(_ path: String, _ xml: String) { package.set(path, Data((header + xml).utf8)) }
        func style(_ id: String, _ name: String, _ size: Int) -> String {
            "<w:style w:type=\"paragraph\" w:styleId=\"\(id)\"><w:name w:val=\"\(name)\"/><w:qFormat/>"
                + "<w:pPr><w:spacing w:before=\"240\" w:after=\"120\"/></w:pPr><w:rPr><w:b/><w:sz w:val=\"\(size)\"/></w:rPr></w:style>"
        }
        add("[Content_Types].xml",
            "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">"
                + "<Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
                + "<Default Extension=\"xml\" ContentType=\"application/xml\"/>"
                + "<Override PartName=\"/word/document.xml\" ContentType=\"\(kind).document.main+xml\"/>"
                + "<Override PartName=\"/word/styles.xml\" ContentType=\"\(kind).styles+xml\"/></Types>")
        add("_rels/.rels",
            "<Relationships xmlns=\"\(relations)\"><Relationship Id=\"rId1\" Type=\"\(office)/officeDocument\" Target=\"word/document.xml\"/></Relationships>")
        add("word/_rels/document.xml.rels",
            "<Relationships xmlns=\"\(relations)\"><Relationship Id=\"rId1\" Type=\"\(office)/styles\" Target=\"styles.xml\"/></Relationships>")
        add("word/styles.xml",
            "<w:styles xmlns:w=\"\(WordXML.word)\"><w:style w:type=\"paragraph\" w:default=\"1\" w:styleId=\"Normal\">"
                + "<w:name w:val=\"Normal\"/><w:rPr><w:sz w:val=\"22\"/></w:rPr></w:style>"
                + style("Title", "Title", 40) + style("Heading1", "heading 1", 28) + "</w:styles>")
        add("word/document.xml", "<w:document xmlns:w=\"\(WordXML.word)\"><w:body>\(body)<w:sectPr/></w:body></w:document>")
        return try package.data()
    }

    private static func paragraph(_ text: String, style: String? = nil) -> String {
        let properties = style.map { "<w:pPr><w:pStyle w:val=\"\($0)\"/></w:pPr>" } ?? ""
        return "<w:p>\(properties)<w:r><w:t xml:space=\"preserve\">\(WordXML.escape(text))</w:t></w:r></w:p>"
    }

    /// Forms shows the marks of bold and italic as they are typed.
    private static func plain(_ text: String) -> String {
        text.replacingOccurrences(of: #"\*\*?([^*\n]+)\*\*?"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: "\n", with: " ")
    }
}
