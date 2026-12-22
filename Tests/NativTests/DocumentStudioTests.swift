import Foundation
import NativServerKit
import NativTranslationKit
import Testing
import ZIPFoundation

/// Word templates made for these tests, with the structure of the three kinds the feature has to fill:
/// a report with guidance between square brackets, a form with tables, and a house style without headings.
enum TestWordTemplate {
    static let report = """
        <w:p><w:pPr><w:pStyle w:val="Hoofdtekst"/></w:pPr><w:r><w:t>[Naam</w:t></w:r><w:r><w:t xml:space="preserve"> pro</w:t></w:r><w:r><w:t>ject]</w:t></w:r></w:p>
        <w:p><w:r><w:t>Projectplan</w:t></w:r></w:p>
        <w:p><w:pPr><w:pStyle w:val="Kop1"/></w:pPr><w:r><w:t>Inhoud</w:t></w:r></w:p>
        <w:sdt><w:sdtPr><w:docPartObj><w:docPartGallery w:val="Table of Contents"/></w:docPartObj></w:sdtPr><w:sdtContent>\
        <w:p><w:r><w:fldChar w:fldCharType="begin"/></w:r><w:r><w:instrText xml:space="preserve"> TOC \\o "1-3" </w:instrText></w:r>\
        <w:r><w:fldChar w:fldCharType="separate"/></w:r><w:r><w:t>Aanleiding 2</w:t></w:r><w:r><w:fldChar w:fldCharType="end"/></w:r></w:p>\
        </w:sdtContent></w:sdt>
        <w:p><w:pPr><w:pStyle w:val="Kop1"/></w:pPr><w:r><w:t>Aanleiding</w:t></w:r></w:p>
        <w:p><w:pPr><w:pStyle w:val="Hoofdtekst"/></w:pPr><w:r><w:t>[Beschrijf de </w:t></w:r><w:r><w:t>aanleiding.</w:t></w:r></w:p>
        <w:p><w:pPr><w:pStyle w:val="Hoofdtekst"/></w:pPr><w:r><w:t>Noem ook de opdrachtgever.]</w:t></w:r></w:p>
        <w:p><w:pPr><w:pStyle w:val="Kop1"/></w:pPr><w:r><w:t>Planning</w:t></w:r></w:p>
        <w:p><w:r><w:t>[Geef de planning.]</w:t></w:r></w:p>
        <w:p><w:r><w:t>Handtekening opdrachtgever voor akkoord</w:t></w:r></w:p>
        """

    static let form = """
        <w:p><w:r><w:t>Overdrachtsformulier</w:t></w:r></w:p>
        <w:tbl><w:tr><w:tc><w:p><w:r><w:t>Datum</w:t></w:r></w:p></w:tc><w:tc><w:p/></w:tc></w:tr>\
        <w:tr><w:tc><w:p><w:r><w:t>Locatie</w:t></w:r></w:p></w:tc><w:tc><w:p/></w:tc></w:tr></w:tbl>
        <w:p><w:pPr><w:pStyle w:val="Kop1"/></w:pPr><w:r><w:t>Werkzaamheden</w:t></w:r></w:p>
        <w:p><w:r><w:t>Beschrijving project:</w:t></w:r></w:p>
        <w:tbl><w:tr><w:tc><w:p><w:r><w:t>Etage</w:t></w:r></w:p></w:tc><w:tc><w:p><w:r><w:t>Kamer</w:t></w:r></w:p></w:tc></w:tr>\
        <w:tr><w:tc><w:p/></w:tc><w:tc><w:p/></w:tc></w:tr></w:tbl>
        """

    static let styles = """
        <w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">\
        <w:style w:type="paragraph" w:styleId="Kop1"><w:name w:val="heading 1"/><w:rPr><w:color w:val="EC0000"/></w:rPr></w:style>\
        <w:style w:type="paragraph" w:styleId="Kop2"><w:name w:val="heading 2"/></w:style>\
        <w:style w:type="paragraph" w:styleId="Hoofdtekst"><w:name w:val="Body Text"/></w:style></w:styles>
        """

    /// A Word file around this body. `template` gives it the content type of a .dotx.
    static func data(body: String, template: Bool = false, header: String? = nil) throws -> Data {
        let namespace = "xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\""
        let main = template ? "template" : "document"
        var files: [(String, String)] = [
            ("[Content_Types].xml", """
                <?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
                <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
                <Default Extension="xml" ContentType="application/xml"/>\
                <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.\(main).main+xml"/></Types>
                """),
            ("word/_rels/document.xml.rels", """
                <?xml version="1.0" encoding="UTF-8" standalone="yes"?>\
                <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"></Relationships>
                """),
            ("word/document.xml", """
                <?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:document \(namespace)><w:body>\(body)\
                <w:sectPr><w:pgSz w:w="11906" w:h="16838"/><w:pgMar w:top="1417" w:right="1417" w:bottom="1417" w:left="1417"/></w:sectPr>\
                </w:body></w:document>
                """),
            ("word/styles.xml", "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>" + styles),
            ("word/settings.xml", "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><w:settings \(namespace)><w:compat/></w:settings>"),
        ]
        if let header {
            files.append(("word/header1.xml", "<?xml version=\"1.0\" encoding=\"UTF-8\"?><w:hdr \(namespace)>\(header)</w:hdr>"))
        }
        let archive = try Archive(data: Data(), accessMode: .create)
        for (path, text) in files {
            let data = Data(text.utf8)
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }
        return try #require(archive.data)
    }

    static func draft(from data: Data, title: String = "Proef") throws -> DocumentDraft {
        let outline = try WordTemplate.outline(of: data)
        return DocumentDraft(
            template: DocumentTemplate(id: UUID(), name: "Sjabloon", fileName: "x.docx", format: .word, addedAt: Date(), outline: outline),
            title: title)
    }

    static func part(_ path: String, of data: Data) throws -> String {
        let archive = try OfficeArchive.open(data)
        let entry = try #require(archive[path])
        return String(decoding: try OfficeArchive.data(for: entry, in: archive, limit: 8_000_000), as: UTF8.self)
    }

    /// The text of the document, one paragraph per line.
    static func text(of data: Data) throws -> String {
        try OfficePackage(data).xml("word/document.xml").rootElement()?.descendants("p").map(\.wordText).joined(separator: "\n") ?? ""
    }
}

@Suite("Documents: Word templates")
struct WordTemplateTests {
    @Test("A report gives its fields, its sections with guidance, and its house colour")
    func outlineOfAReport() throws {
        let data = try TestWordTemplate.data(
            body: TestWordTemplate.report, header: "<w:p><w:r><w:t>Plan [Naam project]</w:t></w:r></w:p>")
        let outline = try WordTemplate.outline(of: data)

        #expect(outline.fields == ["Naam project"])
        // The heading above the table of contents is not a section to write.
        #expect(outline.sections.map(\.title) == ["Aanleiding", "Planning"])
        #expect(outline.sections.map(\.id) == ["s1", "s2"])
        #expect(outline.sections[0].guidance == "Beschrijf de aanleiding.\nNoem ook de opdrachtgever.")
        #expect(outline.sections[1].guidance == "Geef de planning.")
        #expect(outline.colors.first == "EC0000")
    }

    @Test("Writing replaces only the guidance and the fields")
    func writeAReport() throws {
        let template = try TestWordTemplate.data(
            body: TestWordTemplate.report, header: "<w:p><w:r><w:t>Plan [Naam project]</w:t></w:r></w:p>")
        var draft = try TestWordTemplate.draft(from: template)
        try draft.setFields(["naam project": "Zonnedak <A> & B"])
        try draft.write(sectionID: "s1", blocks: [
            DocumentBlock(type: .paragraph, text: "Het dak is **toe** aan vervanging."),
            DocumentBlock(type: .heading, text: "Opdrachtgever"),
            DocumentBlock(type: .bullets, items: ["Eerste", "Tweede"]),
            DocumentBlock(type: .numbered, items: ["Stap een"]),
            DocumentBlock(type: .table, columns: ["Fase", "Kosten"], rows: [["Bouw", "€ 10"]], caption: "Tabel 1"),
        ])

        let written = try WordDocumentWriter.document(from: template, draft: draft)
        let text = try TestWordTemplate.text(of: written)
        let xml = try TestWordTemplate.part("word/document.xml", of: written)

        #expect(text.contains("Zonnedak <A> & B\nProjectplan"))
        #expect(try OfficePackage(written).xml("word/header1.xml").rootElement()?.wordText == "Plan Zonnedak <A> & B")
        #expect(text.contains("Het dak is toe aan vervanging.\nOpdrachtgever\nEerste\nTweede\nStap een"))
        #expect(!text.contains("Beschrijf de aanleiding"))
        #expect(!text.contains("Noem ook de opdrachtgever"))
        // A section nobody wrote keeps its guidance; the table of contents and the signature stay.
        #expect(text.contains("[Geef de planning.]"))
        #expect(text.contains("Handtekening opdrachtgever voor akkoord"))
        #expect(xml.contains("Table of Contents"))
        #expect(xml.contains("<w:b/>") || xml.contains("<w:b></w:b>"))
        // The subheading takes the template's style one level down.
        #expect(xml.contains("w:val=\"Kop2\""))
        // Word renews the table of contents when it opens the file.
        #expect(try TestWordTemplate.part("word/settings.xml", of: written).contains("updateFields"))
        // The lists get numbering of their own, as a part the package declares.
        #expect(try TestWordTemplate.part("word/numbering.xml", of: written).contains("w:numFmt w:val=\"bullet\""))
        #expect(try TestWordTemplate.part("[Content_Types].xml", of: written).contains("/word/numbering.xml"))
        #expect(try TestWordTemplate.part("word/_rels/document.xml.rels", of: written).contains("numbering.xml"))

        // What was written reads back as the same structure.
        let back = try WordTemplate.outline(of: written)
        #expect(back.sections.map(\.title) == ["Aanleiding", "Opdrachtgever", "Planning"])
        #expect(back.fields.isEmpty)
    }

    @Test("A value that holds its own name between brackets is written once")
    func fieldThatNamesItself() throws {
        let template = try TestWordTemplate.data(body: TestWordTemplate.report)
        var draft = try TestWordTemplate.draft(from: template)
        try draft.setFields(["Naam project": "[Naam project] \u{1}B"])
        let text = try TestWordTemplate.text(of: try WordDocumentWriter.document(from: template, draft: draft))
        #expect(text.contains("[Naam project] B\nProjectplan"))
    }

    @Test("Guidance in the last paragraph of a Word section leaves the page settings in place")
    func guidanceThatEndsASection() throws {
        let template = try TestWordTemplate.data(body: """
            <w:p><w:pPr><w:pStyle w:val="Kop1"/></w:pPr><w:r><w:t>Aanleiding</w:t></w:r></w:p>
            <w:p><w:pPr><w:sectPr><w:pgSz w:w="16838" w:h="11906" w:orient="landscape"/></w:sectPr></w:pPr>\
            <w:r><w:t>[Beschrijf de aanleiding.]</w:t></w:r></w:p>
            <w:p><w:pPr><w:pStyle w:val="Kop1"/></w:pPr><w:r><w:t>Planning</w:t></w:r></w:p>
            <w:p><w:r><w:t>[Geef de planning.]</w:t></w:r></w:p>
            """)
        var draft = try TestWordTemplate.draft(from: template)
        try draft.write(sectionID: "s1", blocks: [DocumentBlock(type: .paragraph, text: "Het dak lekt.")])
        let xml = try TestWordTemplate.part("word/document.xml", of: try WordDocumentWriter.document(from: template, draft: draft))
        #expect(xml.components(separatedBy: "landscape").count == 2)
        #expect(!xml.contains("Beschrijf de aanleiding"))
        // The text stands before the break, in the part of the document it belongs to.
        let text = try #require(xml.range(of: "Het dak lekt."))
        let pageBreak = try #require(xml.range(of: "landscape"))
        #expect(text.lowerBound < pageBreak.lowerBound)
    }

    @Test("A picture becomes a part of the file, at most as wide as the text")
    func writeAPicture() throws {
        let template = try TestWordTemplate.data(body: TestWordTemplate.report)
        var draft = try TestWordTemplate.draft(from: template)
        try draft.write(sectionID: "s2", blocks: [
            DocumentBlock(type: .chart, chart: .bar, categories: ["A"], series: [.init(name: "Kosten", values: [1])], caption: "Figuur 1")
        ])
        let key = try #require(draft.visuals.first?.key)
        #expect(key == "s2/0")

        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let written = try WordDocumentWriter.document(
            from: template, draft: draft, pictures: [key: .init(png: png, width: 2_000, height: 1_000)])
        let archive = try OfficeArchive.open(written)
        let entry = try #require(archive["word/media/amsi1.png"])
        #expect(try OfficeArchive.data(for: entry, in: archive, limit: 100) == png)
        #expect(try TestWordTemplate.part("[Content_Types].xml", of: written).contains("Extension=\"png\""))
        #expect(try TestWordTemplate.part("word/_rels/document.xml.rels", of: written).contains("media/amsi1.png"))
        // 11906 - 2 × 1417 twentieths of a point of text width, in English Metric Units.
        let xml = try TestWordTemplate.part("word/document.xml", of: written)
        #expect(xml.contains("cx=\"\((11_906 - 2 * 1_417) * 635)\""))
        #expect(try TestWordTemplate.text(of: written).contains("Figuur 1"))
    }

    @Test("A form made from a .dotx becomes a document with its cells filled")
    func writeAForm() throws {
        let template = try TestWordTemplate.data(body: TestWordTemplate.form, template: true)
        var draft = try TestWordTemplate.draft(from: template)

        #expect(draft.tables.map(\.id) == ["t1", "t2"])
        #expect(draft.tables[0].sectionID == nil)
        #expect(draft.tables[1].sectionID == "s1")
        #expect(draft.tables[0].cells == [["Datum", ""], ["Locatie", ""]])

        try draft.fillTable(id: "t1", rows: [[nil, "21 december"], [nil, "Stadhuis"]])
        try draft.write(sectionID: "s1", blocks: [DocumentBlock(type: .paragraph, text: "Schilderwerk.")])
        let written = try WordDocumentWriter.document(from: template, draft: draft)

        let types = try TestWordTemplate.part("[Content_Types].xml", of: written)
        #expect(types.contains("wordprocessingml.document.main+xml"))
        #expect(!types.contains("template.main"))
        let text = try TestWordTemplate.text(of: written)
        #expect(text.contains("Datum\n21 december\nLocatie\nStadhuis"))
        // The label of the section stays above what is written under it.
        #expect(text.contains("Beschrijving project:\nSchilderwerk."))
        // No table of contents, so Word is not asked to renew fields.
        #expect(!(try TestWordTemplate.part("word/settings.xml", of: written)).contains("updateFields"))
        #expect(throws: DocumentProblem.self) { try draft.fillTable(id: "t1", rows: [["a", "b", "c"]]) }
        // A value in the place of a label is refused; the label repeated and a value corrected are not.
        #expect(throws: DocumentProblem.self) { try draft.fillTable(id: "t1", rows: [["22 december", nil]]) }
        try draft.fillTable(id: "t1", rows: [["Datum", "22 december"]])
        #expect(draft.tables.first?.cells.first == ["Datum", "22 december"])
    }

    @Test("A house style without headings takes sections of its own")
    func writeABlankTemplate() throws {
        let template = try TestWordTemplate.data(body: "<w:p/>")
        var draft = try TestWordTemplate.draft(from: template)
        #expect(!draft.hasFixedSections)

        let first = try draft.addSection(title: "Aanleiding")
        let second = try draft.addSection(title: "Besluit")
        let between = try draft.addSection(title: "Afweging", after: first)
        #expect(draft.sections.map(\.id) == [first, between, second])
        try draft.write(sectionID: between, blocks: [DocumentBlock(type: .paragraph, text: "Twee opties.")])

        let written = try WordDocumentWriter.document(from: template, draft: draft)
        #expect(try TestWordTemplate.text(of: written).contains("Aanleiding\nAfweging\nTwee opties.\nBesluit"))
        // The page settings stay the last element of the body.
        #expect(try TestWordTemplate.part("word/document.xml", of: written).contains("</w:sectPr></w:body>"))

        var fixed = try TestWordTemplate.draft(from: try TestWordTemplate.data(body: TestWordTemplate.report))
        #expect(throws: DocumentProblem.self) { try fixed.addSection(title: "Extra") }
    }

    @Test("A part that unpacks to more than the archive declares is refused")
    func archiveThatDeclaresTooLittle() throws {
        var data = try TestWordTemplate.data(body: TestWordTemplate.report)
        // In the central directory the declared size of a part stands 24 bytes into its entry, the name 46.
        let name = Data("word/document.xml".utf8)
        var search = data.startIndex..<data.endIndex
        var patched = false
        while let entry = data.range(of: Data([0x50, 0x4B, 0x01, 0x02]), in: search) {
            let start = entry.lowerBound + 46
            if start + name.count <= data.endIndex, data[start..<start + name.count] == name {
                data.replaceSubrange(entry.lowerBound + 24..<entry.lowerBound + 28, with: [10, 0, 0, 0])
                patched = true
            }
            search = entry.upperBound..<data.endIndex
        }
        #expect(patched)
        #expect(throws: (any Error).self) { try WordTemplate.outline(of: data) }
    }

    @Test("A file that is no Word document is refused")
    func refuseOtherFiles() {
        #expect(throws: (any Error).self) { try WordTemplate.outline(of: Data("geen zip".utf8)) }
    }
}

@Suite("Documents: blocks")
struct DocumentBlockTests {
    @Test("A block keeps only what its kind uses")
    func valid() throws {
        let table = try DocumentBlock(type: .table, text: "weg", columns: ["A", "B"], rows: [["1", "2"]]).validated()
        #expect(table.text == nil)
        #expect(table.rows == [["1", "2"]])
        let chart = try DocumentBlock(
            type: .chart, chart: .donut, categories: ["A", "B"], series: [.init(name: "S", values: [1, 2])]).validated()
        #expect(chart.chart == .donut)
        #expect(try DocumentBlock(type: .diagram, mermaid: "flowchart TD\n A --> B").validated().mermaid?.hasPrefix("flowchart") == true)
    }

    @Test("A block the document cannot hold is refused with the reason")
    func invalid() {
        let refused: [DocumentBlock] = [
            DocumentBlock(type: .paragraph, text: "  "),
            DocumentBlock(type: .bullets, items: []),
            DocumentBlock(type: .table, columns: ["A", "B"], rows: [["1"]]),
            DocumentBlock(type: .table, columns: ["A"], rows: Array(repeating: ["1"], count: DocumentBlock.rowLimit + 1)),
            DocumentBlock(type: .chart, categories: ["A"], series: [.init(name: "S", values: [1])]),
            DocumentBlock(type: .chart, chart: .bar, categories: ["A", "B"], series: [.init(name: "S", values: [1])]),
            DocumentBlock(type: .chart, chart: .bar, categories: ["A"], series: [.init(name: "S", values: [.nan])]),
            DocumentBlock(type: .chart, chart: .pie, categories: ["A"], series: [.init(name: "S", values: [1]), .init(name: "T", values: [2])]),
            DocumentBlock(type: .diagram, mermaid: "<script>alert(1)</script>"),
        ]
        for block in refused {
            #expect(throws: DocumentProblem.self) { try block.validated() }
        }
    }
}

@Suite("Documents: library")
@MainActor
struct DocumentTemplateLibraryTests {
    @Test("A template is remembered, and a document outlives its template")
    func remember() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DocumentStudioTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Projectplan sjabloon.dotx")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try TestWordTemplate.data(body: TestWordTemplate.report, template: true).write(to: source)

        let library = DocumentTemplateLibrary(root: root.appendingPathComponent("store"))
        let template = try library.addTemplate(from: source)
        #expect(template.name == "Projectplan sjabloon")
        #expect(template.outline.sections.count == 2)
        #expect(throws: DocumentProblem.self) { try library.addTemplate(from: root.appendingPathComponent("x.pdf")) }

        var draft = try library.createDocument(templateID: template.id, title: "PID Zonnedak")
        try draft.write(sectionID: "s1", blocks: [DocumentBlock(type: .paragraph, text: "Tekst.")])
        try library.save(draft)

        try library.deleteTemplate(id: template.id)
        #expect(library.templates.isEmpty)
        // The document has its own copy of the template.
        let written = try WordDocumentWriter.document(from: try library.templateData(for: draft), draft: draft)
        #expect(try TestWordTemplate.text(of: written).contains("Tekst."))

        let reopened = DocumentTemplateLibrary(root: root.appendingPathComponent("store"))
        #expect(reopened.templates.isEmpty)
        #expect(reopened.documents.map(\.title) == ["PID Zonnedak"])
        #expect(reopened.documents.first?.sections.first?.blocks.count == 1)

        try reopened.deleteDocument(id: draft.id)
        #expect(DocumentTemplateLibrary(root: root.appendingPathComponent("store")).documents.isEmpty)
    }

    @Test("A list of templates that cannot be read is left as it is")
    func unreadableIndex() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DocumentStudioTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("{\"version\": 99, \"templates\": []}".utf8).write(to: root.appendingPathComponent("Templates.json"))
        let source = root.appendingPathComponent("a.docx")
        try TestWordTemplate.data(body: TestWordTemplate.report).write(to: source)

        let library = DocumentTemplateLibrary(root: root)
        #expect(library.lastErrorMessage != nil)
        #expect(throws: DocumentProblem.self) { try library.addTemplate(from: source) }
        #expect(String(decoding: try Data(contentsOf: root.appendingPathComponent("Templates.json")), as: UTF8.self).contains("99"))
    }
}

@Suite("Documents: agents")
struct DocumentAgentTests {
    /// A model that answers with fixed replies, and keeps what it was sent.
    actor Script {
        private var replies: [DocumentAgent.Reply]
        private(set) var requests: [[MLXChatMessage]] = []
        private(set) var offered: [[String]] = []

        init(_ replies: [DocumentAgent.Reply]) { self.replies = replies }

        func next(_ messages: [MLXChatMessage], _ tools: [MLXChatToolDefinition]?) -> DocumentAgent.Reply {
            requests.append(messages)
            offered.append(tools?.map(\.function.name) ?? [])
            return replies.isEmpty ? .init(content: "Klaar.") : replies.removeFirst()
        }
    }

    static func call(_ name: String, _ arguments: String) -> MLXChatToolCall {
        MLXChatToolCall(id: nil, function: MLXChatFunctionCall(name: name, arguments: arguments))
    }

    static func toolResults(in messages: [MLXChatMessage]) -> [String] {
        messages.filter { $0.role == "tool" }.compactMap {
            if case .text(let text)? = $0.content { return text }
            return nil
        }
    }

    @Test("The Writer fills the document through the tools, and a refused block is told why")
    func writer() async throws {
        let draft = try TestWordTemplate.draft(from: try TestWordTemplate.data(body: TestWordTemplate.report))
        let script = Script([
            .init(content: "", toolCalls: [
                Self.call("set_fields", #"{"fields": {"Naam project": "Zonnedak"}}"#),
                Self.call("write_section", #"{"section_id": "s1", "blocks": [{"type": "table", "columns": ["A", "B"], "rows": [["1"]]}]}"#),
            ]),
            .init(content: "", toolCalls: [
                // Numbers as text and a cell as a number: both are what a model sends.
                Self.call("write_section", #"""
                    {"section_id": "s1", "blocks": [
                      {"type": "paragraph", "text": "Het dak lekt."},
                      {"type": "table", "columns": ["Post", "Bedrag"], "rows": [["Dak", 1200]]},
                      {"type": "chart", "chart": "bar", "categories": ["Dak", "Gevel"], "series": [{"name": "Kosten", "values": ["1.200,50", "€ 1.250"]}]},
                      {"type": "diagram", "mermaid": "flowchart TD\n A --> B"}]}
                    """#),
                Self.call("open_question", #"{"question": "Wie is de opdrachtgever?", "section_id": "s1"}"#),
                Self.call("add_section", #"{"title": "Extra"}"#),
            ]),
            .init(content: "  De aanleiding staat erin.  "),
        ])
        let outcome = try await DocumentAgent.run(
            role: .writer, draft: draft, input: "Het dak lekt.",
            model: { await script.next($0, $1) },
            check: { block, _ in block.type == .diagram && block.mermaid?.contains("kapot") == true ? "fout" : nil })

        #expect(outcome.reply == "De aanleiding staat erin.")
        #expect(outcome.changed == ["s1"])
        #expect(outcome.draft.fields == ["Naam project": "Zonnedak"])
        let blocks = try #require(outcome.draft.sections.first?.blocks)
        #expect(blocks.map(\.type) == [.paragraph, .table, .chart, .diagram])
        #expect(blocks[1].rows == [["Dak", "1200"]])
        #expect(blocks[2].series?.first?.values == [1200.5, 1250])
        #expect(outcome.draft.questions.map(\.text) == ["Wie is de opdrachtgever?"])

        let requests = await script.requests
        let results = Self.toolResults(in: try #require(requests.last))
        #expect(results.count == 5)
        #expect(results[0].hasPrefix("Fields set"))
        #expect(results[1].hasPrefix("Refused: Block 1"))
        // A template with headings of its own takes no new sections: the tool is not on offer.
        #expect(results[4].hasPrefix("Refused"))
        #expect(await script.offered.first?.contains("add_section") == false)
        // The first request holds the document as it was.
        if case .text(let first)? = requests.first?.last?.content {
            #expect(first.contains("s1 \"Aanleiding\": empty."))
            #expect(first.contains("Guidance: Beschrijf de aanleiding."))
        } else {
            Issue.record("The first request has no text.")
        }
    }

    @Test("A diagram that cannot be drawn leaves the section as it was")
    func brokenDiagram() async throws {
        let draft = try TestWordTemplate.draft(from: try TestWordTemplate.data(body: TestWordTemplate.report))
        let script = Script([
            .init(content: "", toolCalls: [
                Self.call("write_section", #"{"section_id": "s2", "blocks": [{"type": "diagram", "mermaid": "gantt\n kapot"}]}"#)
            ])
        ])
        let outcome = try await DocumentAgent.run(
            role: .writer, draft: draft, input: "Planning.",
            model: { await script.next($0, $1) }, check: { _, _ in "Parse error on line 2" })
        #expect(outcome.changed.isEmpty)
        #expect(outcome.draft.sections[1].blocks.isEmpty)
        let results = Self.toolResults(in: try #require(await script.requests.last))
        #expect(results.first?.contains("cannot be drawn: Parse error on line 2") == true)
    }

    @Test("The Designer adds a block and cannot rewrite text")
    func designer() async throws {
        var draft = try TestWordTemplate.draft(from: try TestWordTemplate.data(body: TestWordTemplate.report))
        try draft.write(sectionID: "s1", blocks: [DocumentBlock(type: .paragraph, text: "Kosten: dak 10, gevel 20.")])
        try draft.ask("Wie betaalt?", sectionID: "s1")
        let script = Script([
            .init(content: "", toolCalls: [
                Self.call("write_section", #"{"section_id": "s1", "blocks": []}"#),
                Self.call("insert_block", #"""
                    {"section_id": "s1", "block": {"type": "chart", "chart": "bar", "categories": ["Dak", "Gevel"],
                     "series": [{"name": "Kosten", "values": [10, 20]}]}}
                    """#),
            ])
        ])
        let outcome = try await DocumentAgent.run(
            role: .designer, draft: draft, input: "s1", model: { await script.next($0, $1) }, check: { _, _ in nil })

        #expect(outcome.draft.sections[0].blocks.map(\.type) == [.paragraph, .chart])
        #expect(outcome.draft.questions.count == 1)
        #expect(await script.offered.first == ["document_outline", "read_section", "insert_block"])
        #expect(Self.toolResults(in: try #require(await script.requests.last)).first?.hasPrefix("Refused") == true)
    }

    @Test("A reply that was all thinking is asked once more for the answer")
    func emptyAnswer() async throws {
        let draft = try TestWordTemplate.draft(from: try TestWordTemplate.data(body: TestWordTemplate.report))
        let script = Script([.init(content: " ")])
        let outcome = try await DocumentAgent.run(
            role: .editor, draft: draft, input: "Controleer.", model: { await script.next($0, $1) }, check: { _, _ in nil })
        #expect(outcome.reply == "Klaar.")
        #expect(await script.offered.map(\.isEmpty) == [false, true])
    }

    @Test("An agent that keeps calling tools is told to answer")
    func roundLimit() async throws {
        let draft = try TestWordTemplate.draft(from: try TestWordTemplate.data(body: TestWordTemplate.report))
        let loop = DocumentAgent.Reply(content: "", toolCalls: [Self.call("document_outline", "{}")])
        let script = Script(Array(repeating: loop, count: DocumentAgent.maximumRounds + 5))
        let outcome = try await DocumentAgent.run(
            role: .editor, draft: draft, input: "Controleer.", model: { await script.next($0, $1) }, check: { _, _ in nil })
        #expect(outcome.changed.isEmpty)
        let offered = await script.offered
        #expect(offered.count == DocumentAgent.maximumRounds + 1)
        #expect(offered.last?.isEmpty == true)
    }
}

@Suite("Documents: listening")
struct DocumentListeningTests {
    /// Calls a window speech when it holds sound at all.
    final class Loudness: TranslationVoiceActivityDetecting, @unchecked Sendable {
        func isSpeech(_ samples: [Int16]) throws -> Bool { samples.contains { $0 != 0 } }
        func reset() {}
    }

    final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [Data] = []
        func add(_ turn: Data) { lock.withLock { kept.append(turn) } }
        var turns: [Data] { lock.withLock { kept } }
    }

    static func audio(seconds: Double, sound: Bool, at start: Double) -> OwnedPCMFrame {
        OwnedPCMFrame(
            bytes: Data(repeating: sound ? 9 : 0, count: Int(seconds * 16_000) * 2), format: DocumentSpeechTurns.format,
            captureTimestampNanoseconds: UInt64(start * 1_000_000_000), sequence: 0, sourceID: "test",
            sessionID: .init(), turnID: .init(), generation: .init())
    }

    @Test("Speech becomes a turn at a pause, a click does not, and stopping hands on what was said")
    func turns() async throws {
        let collected = Collected()
        let turns = DocumentSpeechTurns(detector: Loudness()) { collected.add($0) }
        try await turns.consume(Self.audio(seconds: 2, sound: true, at: 0))
        try await turns.consume(Self.audio(seconds: 1, sound: false, at: 2))
        try await turns.consume(Self.audio(seconds: 0.1, sound: true, at: 3))
        try await turns.consume(Self.audio(seconds: 1, sound: false, at: 3.1))
        try await turns.consume(Self.audio(seconds: 1, sound: true, at: 4.1))

        #expect(collected.turns.count == 1)
        // The two seconds of speech with the pause that ended the turn, as 16-bit samples at 16 kHz.
        let seconds = Double(collected.turns.first?.count ?? 0) / 32_000
        #expect(seconds > 1.9 && seconds < 3)

        await turns.flush()
        #expect(collected.turns.count == 2)
    }
}

/// A small presentation, built the way PowerPoint builds one: slides that take their place from a layout and a master.
enum TestPresentation {
    static let names = """
        xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" \
        xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" \
        xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        """
    static let start = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"

    static func shape(_ id: Int, _ placeholder: String, _ lines: [String], place: String = "") -> String {
        let text = lines.map { "<a:p><a:r><a:rPr lang=\"nl-NL\"/><a:t>\($0)</a:t></a:r></a:p>" }.joined()
        return """
            <p:sp><p:nvSpPr><p:cNvPr id="\(id)" name="Shape \(id)"/><p:cNvSpPr/><p:nvPr><p:ph \(placeholder)/></p:nvPr></p:nvSpPr>\
            <p:spPr>\(place)</p:spPr><p:txBody><a:bodyPr><a:normAutofit fontScale="70000"/></a:bodyPr><a:lstStyle/>\(text)</p:txBody></p:sp>
            """
    }

    static func tree(_ kind: String, _ shapes: String, more: String = "") -> String {
        """
        \(start)<p:\(kind) \(names)><p:cSld><p:spTree><p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>\
        <p:grpSpPr/>\(shapes)</p:spTree></p:cSld>\(more)</p:\(kind)>
        """
    }

    static func relationships(_ entries: [(String, String, String)]) -> String {
        start + "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
            + entries.map { "<Relationship Id=\"\($0.0)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/\($0.1)\" Target=\"\($0.2)\"/>" }.joined()
            + "</Relationships>"
    }

    /// A title slide, two slides with a text box, and a slide with a title only. `slides` leaves out all but these.
    static func data(template: Bool = false, slides kept: [Int] = [1, 2, 3, 4], link: Bool = false) throws -> Data {
        let slides = [
            1: shape(2, "type=\"ctrTitle\"", ["XXXX"]) + shape(3, "type=\"subTitle\" idx=\"1\"", ["Naam project XXXX"]),
            2: shape(2, "type=\"title\"", ["Aanleiding"]) + shape(3, "idx=\"1\"", ["Waarom is dit project nodig?"]),
            3: shape(2, "type=\"title\"", ["Planning"]) + shape(3, "idx=\"1\"", ["Welke fasen zijn er?"]),
            4: shape(2, "type=\"title\"", ["Bijlage"]),
        ]
        let box = { (y: Int, height: Int) in "<a:xfrm><a:off x=\"457200\" y=\"\(y)\"/><a:ext cx=\"8229600\" cy=\"\(height)\"/></a:xfrm>" }
        let main = template ? "template" : "presentation"
        var files: [(String, String)] = [
            ("[Content_Types].xml", start + """
                <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
                <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
                <Default Extension="xml" ContentType="application/xml"/>\
                <Override PartName="/ppt/presentation.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.\(main).main+xml"/>\
                \(kept.map { "<Override PartName=\"/ppt/slides/slide\($0).xml\" ContentType=\"application/vnd.openxmlformats-officedocument.presentationml.slide+xml\"/>" }.joined())</Types>
                """),
            ("ppt/presentation.xml", start + """
                <p:presentation \(names)><p:sldMasterIdLst><p:sldMasterId id="2147483648" r:id="rId1"/></p:sldMasterIdLst>\
                <p:sldIdLst>\(kept.map { "<p:sldId id=\"\(255 + $0)\" r:id=\"rId\($0 + 1)\"/>" }.joined())</p:sldIdLst>\
                <p:sldSz cx="9144000" cy="6858000"/><p:extLst><p:ext uri="{521415D9-36F7-43E2-AB2F-B90AF26B5E84}">\
                <p14:sectionLst xmlns:p14="http://schemas.microsoft.com/office/powerpoint/2010/main">\
                <p14:section name="Alles" id="{11111111-2222-3333-4444-555555555555}"><p14:sldIdLst>\
                \(kept.map { "<p14:sldId id=\"\(255 + $0)\"/>" }.joined())</p14:sldIdLst></p14:section></p14:sectionLst>\
                </p:ext></p:extLst></p:presentation>
                """),
            ("ppt/_rels/presentation.xml.rels", relationships(
                [("rId1", "slideMaster", "slideMasters/slideMaster1.xml")] + kept.map { ("rId\($0 + 1)", "slide", "slides/slide\($0).xml") })),
            ("ppt/slideMasters/slideMaster1.xml", tree(
                "sldMaster", shape(2, "type=\"title\"", [], place: box(274_638, 1_143_000)) + shape(3, "type=\"body\" idx=\"1\"", [], place: box(1_600_200, 4_525_963)),
                more: "<p:txStyles><p:bodyStyle><a:lvl1pPr><a:buChar char=\"•\"/><a:defRPr sz=\"2000\"/></a:lvl1pPr></p:bodyStyle></p:txStyles>")),
            ("ppt/slideMasters/_rels/slideMaster1.xml.rels", relationships(
                [("rId1", "slideLayout", "../slideLayouts/slideLayout1.xml"), ("rId2", "theme", "../theme/theme1.xml")])),
            ("ppt/slideLayouts/slideLayout1.xml", tree("sldLayout", shape(2, "type=\"title\"", []) + shape(3, "idx=\"1\"", []))),
            ("ppt/slideLayouts/_rels/slideLayout1.xml.rels", relationships([("rId1", "slideMaster", "../slideMasters/slideMaster1.xml")])),
            ("ppt/theme/theme1.xml", start + """
                <a:theme xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><a:themeElements><a:clrScheme name="Huis">\
                <a:accent1><a:srgbClr val="1F4E79"/></a:accent1></a:clrScheme></a:themeElements></a:theme>
                """),
        ]
        for number in kept {
            files.append(("ppt/slides/slide\(number).xml", tree("sld", slides[number] ?? "", more: "<p:timing/>")))
            // With `link`, the second slide has a link to the third.
            files.append(("ppt/slides/_rels/slide\(number).xml.rels", relationships(
                [("rId1", "slideLayout", "../slideLayouts/slideLayout1.xml")] + (link && number == 2 ? [("rId2", "slide", "slide3.xml")] : []))))
        }
        let archive = try Archive(data: Data(), accessMode: .create)
        for (path, text) in files {
            let data = Data(text.utf8)
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }
        return try #require(archive.data)
    }

    static func draft(from data: Data) throws -> DocumentDraft {
        let outline = try PowerPointTemplate.outline(of: data)
        return DocumentDraft(
            template: DocumentTemplate(id: UUID(), name: "Presentatie", fileName: "x.pptx", format: .powerPoint, addedAt: Date(), outline: outline),
            title: "Proef")
    }

    /// The paths of the slides in the order the presentation shows them.
    static func order(of data: Data) throws -> [String] {
        try PowerPointTemplateScan(OfficePackage(data)).slides.map(\.path)
    }
}

@Suite("Documents: echo in a meeting")
struct DocumentEchoTests {
    @Test("A turn of the microphone inside the others' speech is their voice from the speakers")
    func echo() {
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        func span(_ from: Double, _ to: Double) -> ClosedRange<Date> { start.addingTimeInterval(from)...start.addingTimeInterval(to) }
        let others = [span(0, 10), span(12, 20)]
        // Heard a moment later than it was played, and all of it theirs.
        #expect(DocumentListening.isEcho(span(0.2, 10.1), others: others))
        // Two of their turns in one turn of the microphone.
        #expect(DocumentListening.isEcho(span(8, 14.2), others: [span(0, 10.9), span(11.1, 20)]))
        // The user answered right after them: their words are in the turn, so it is kept.
        #expect(!DocumentListening.isEcho(span(5, 14), others: [span(0, 10)]))
        // The user spoke while nobody else did.
        #expect(!DocumentListening.isEcho(span(10.5, 11.8), others: others))
        #expect(!DocumentListening.isEcho(span(3, 6), others: []))
    }
}

@Suite("Documents: a turn the server refuses")
struct DocumentTurnRetryTests {
    struct Refused: Error {}

    @Test("A refused turn is tried again, three times at most, and a turn without words is no failure")
    func retry() async throws {
        let calls = DocumentListeningTests.Collected()
        let second: DocumentListening.Transcribe = { audio in
            calls.add(audio)
            if calls.turns.count < 3 { throw Refused() }
            return " Hoe ziet de planning eruit? "
        }
        #expect(try await DocumentListening.text(of: Data(count: 32_000), transcribe: second, pause: .zero) == "Hoe ziet de planning eruit?")
        #expect(calls.turns.count == 3)

        let never = DocumentListeningTests.Collected()
        await #expect(throws: Refused.self) {
            try await DocumentListening.text(of: Data(count: 32_000), transcribe: { never.add($0); throw Refused() }, pause: .zero)
        }
        #expect(never.turns.count == 3)
        let silent: DocumentListening.Transcribe = { _ in throw NativAudioTranscriptionError.emptyTranscript }
        #expect(try await DocumentListening.text(of: Data(count: 32_000), transcribe: silent, pause: .zero).isEmpty)
    }
}

@Suite("Documents: PowerPoint templates")
struct PowerPointTemplateTests {
    @Test("Every slide with a title and a text box is a section, with the slide's own text as guidance")
    func outline() throws {
        let outline = try PowerPointTemplate.outline(of: TestPresentation.data())
        #expect(outline.sections.map(\.id) == ["s1", "s2", "s3"])
        // The title slide has a title still to fill in, so it goes by its number.
        #expect(outline.sections[0].title != "XXXX" && outline.sections[0].title.hasSuffix("1"))
        #expect(outline.sections[1].title == "Aanleiding")
        #expect(outline.sections[1].guidance == "Waarom is dit project nodig?")
        #expect(outline.colors == ["1F4E79"])
        #expect(outline.fields.isEmpty && outline.tables.isEmpty)
    }

    @Test("A presentation without a slide that takes text is refused")
    func noSections() throws {
        #expect(throws: DocumentProblem.self) { try PowerPointTemplate.outline(of: TestPresentation.data(slides: [4])) }
    }

    @Test("Text goes on the section's slide, and a table, a picture and a new section each get a slide behind it")
    func write() throws {
        let template = try TestPresentation.data(template: true)
        var draft = try TestPresentation.draft(from: template)
        try draft.write(sectionID: "s1", blocks: [
            DocumentBlock(type: .heading, text: "Project Zonnedak"), DocumentBlock(type: .paragraph, text: "Voorstel voor het MT"),
        ])
        try draft.write(sectionID: "s2", blocks: [
            DocumentBlock(type: .bullets, items: ["Het dak lekt", "De **energierekening** stijgt"]),
            DocumentBlock(type: .table, columns: ["Post", "Bedrag"], rows: [["Dak", "40.000"], ["Panelen", "25.000"]]),
            DocumentBlock(type: .chart, chart: .bar, categories: ["A"], series: [.init(name: "Kosten", values: [1])], caption: "Figuur 1"),
        ])
        let added = try draft.addSection(title: "Vervolg", after: "s2")
        try draft.write(sectionID: added, blocks: [DocumentBlock(type: .paragraph, text: "Besluit in maart")])
        let key = try #require(draft.visuals.first?.key)
        let png = Data([0x89, 0x50, 0x4E, 0x47])

        let written = try PowerPointWriter.presentation(
            from: template, draft: draft, pictures: [key: .init(png: png, width: 2_000, height: 1_000)])
        let part = { try TestWordTemplate.part($0, of: written) }

        let title = try part("ppt/slides/slide1.xml")
        #expect(title.contains("Project Zonnedak") && title.contains("Voorstel voor het MT") && !title.contains("XXXX"))
        let reason = try part("ppt/slides/slide2.xml")
        #expect(reason.contains("Het dak lekt") && reason.contains("b=\"1\"") && !reason.contains("Waarom is dit project nodig?"))
        // The size the template shrank its own text to is gone from the text box; the title, which nobody rewrote, keeps its own.
        #expect(reason.components(separatedBy: "fontScale").count - 1 == 1)
        // A slide nobody wrote stays as the template has it.
        #expect(try part("ppt/slides/slide3.xml").contains("Welke fasen zijn er?"))

        #expect(try TestPresentation.order(of: written) == [1, 2, 5, 6, 7, 3, 4].map { "ppt/slides/slide\($0).xml" })
        // PowerPoint's own section lists the new slides too, behind the slide they follow.
        let listed = try part("ppt/presentation.xml").matches(of: /p14:sldId id="(\d+)"/).map { String($0.1) }
        #expect(listed == ["256", "257", "260", "261", "262", "258", "259"])
        let table = try part("ppt/slides/slide5.xml")
        #expect(table.contains("<a:tbl>") && table.contains("Panelen") && table.contains("Aanleiding") && !table.contains("p:timing"))
        let picture = try part("ppt/slides/slide6.xml")
        #expect(picture.contains("r:embed=") && picture.contains("Figuur 1"))
        // 8229600 wide and 4525963 high takes a picture of two by one at full width.
        #expect(picture.contains("cx=\"8229600\" cy=\"4114800\""))
        let relationships = try part("ppt/slides/_rels/slide6.xml.rels")
        #expect(relationships.contains("media/amsi1.png") && relationships.contains("slideLayout1.xml"))
        #expect(try part("ppt/slides/slide7.xml").contains("Vervolg") && part("ppt/slides/slide7.xml").contains("Besluit in maart"))

        let archive = try OfficeArchive.open(written)
        let entry = try #require(archive["ppt/media/amsi1.png"])
        #expect(try OfficeArchive.data(for: entry, in: archive, limit: 100) == png)
        let types = try part("[Content_Types].xml")
        #expect(types.contains("Extension=\"png\"") && types.contains("/ppt/slides/slide7.xml"))
        // A template (.potx) becomes a presentation.
        #expect(types.contains("presentationml.presentation.main") && !types.contains("template.main"))
        // The result is a presentation this app reads again: four slides still take text.
        #expect(try PowerPointTemplate.outline(of: written).sections.count == 4)
    }

    @Test("A slide that is left out is gone from the presentation, and writing it again brings it back")
    func leaveOut() throws {
        let template = try TestPresentation.data()
        var draft = try TestPresentation.draft(from: template)
        let long = "Een bijschrift dat veel te lang is om als titel op een enkele regel van een dia te passen"
        try draft.write(sectionID: "s2", blocks: [
            DocumentBlock(type: .paragraph, text: "Het dak lekt"), DocumentBlock(type: .table, columns: ["Post"], rows: [["Dak"]], caption: long),
        ])
        try draft.write(sectionID: "s3", blocks: [DocumentBlock(type: .paragraph, text: "Vervalt")])
        try draft.leaveOut(sectionID: "s3")
        #expect(draft.sections[2].leftOut == true && draft.sections[2].blocks.isEmpty)

        let written = try PowerPointWriter.presentation(from: template, draft: draft)
        #expect(try TestPresentation.order(of: written) == [1, 2, 5, 4].map { "ppt/slides/slide\($0).xml" })
        let package = try OfficePackage(written)
        #expect(!package.has("ppt/slides/slide3.xml") && !package.has("ppt/slides/_rels/slide3.xml.rels"))
        let part = { try TestWordTemplate.part($0, of: written) }
        #expect(try !part("[Content_Types].xml").contains("slide3.xml") && !part("ppt/_rels/presentation.xml.rels").contains("slide3.xml"))
        #expect(try part("ppt/presentation.xml").matches(of: /p14:sldId id="(\d+)"/).map { String($0.1) } == ["256", "257", "260", "259"])
        // A caption too long for a title: the slide goes by the title of its section.
        let table = try part("ppt/slides/slide5.xml")
        #expect(table.contains("<a:tbl>") && table.contains("Aanleiding") && !table.contains(long))

        // Another slide links to it: it stays in the file, hidden, so the link still leads somewhere.
        let linked = try PowerPointWriter.presentation(from: TestPresentation.data(link: true), draft: draft)
        #expect(try TestWordTemplate.part("ppt/slides/slide3.xml", of: linked).contains("show=\"0\""))

        try draft.write(sectionID: "s3", blocks: [DocumentBlock(type: .paragraph, text: "Toch nodig")])
        #expect(draft.sections[2].leftOut == nil)
        var word = DocumentDraft(
            template: DocumentTemplate(id: UUID(), name: "W", fileName: "w.docx", format: .word, addedAt: Date(), outline: TemplateOutline()),
            title: "W")
        #expect(throws: DocumentProblem.self) { try word.leaveOut(sectionID: "s1") }
    }

    @Test("Text that does not fit a slide goes on to the next one, and none of it is lost")
    func overflow() throws {
        let template = try TestPresentation.data()
        var draft = try TestPresentation.draft(from: template)
        let lines = (1...30).map { "Punt \($0): " + String(repeating: "woord ", count: 30) }
        try draft.write(sectionID: "s3", blocks: lines.map { DocumentBlock(type: .paragraph, text: $0) })

        // The title slide's title is still open and the Writer set none: the document's own title stands there.
        try draft.write(sectionID: "s1", blocks: [DocumentBlock(type: .paragraph, text: "Voor het MT")])

        let written = try PowerPointWriter.presentation(from: template, draft: draft)
        let first = try TestWordTemplate.part("ppt/slides/slide1.xml", of: written)
        #expect(first.contains("Proef") && first.contains("Voor het MT") && !first.contains("XXXX"))
        let order = try TestPresentation.order(of: written)
        #expect(order.count > 6)
        #expect(order.prefix(3) == ["ppt/slides/slide1.xml", "ppt/slides/slide2.xml", "ppt/slides/slide3.xml"] && order.last == "ppt/slides/slide4.xml")
        let text = try order.map { try TestWordTemplate.part($0, of: written) }.joined()
        for number in 1...30 { #expect(text.contains("Punt \(number): ")) }
        // Every slide of the section carries its title.
        #expect(text.components(separatedBy: "Planning").count - 1 == order.count - 3)
    }
}

/// An Excel template made for these tests, shaped like a status report: labels in the first column, an example
/// status with its colour rules, a formula, a list under a header and a hidden tab.
enum TestWorkbook {
    static func data(template: Bool = false) throws -> Data {
        let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        let relations = "http://schemas.openxmlformats.org/package/2006/relationships"
        let kind = "application/vnd.openxmlformats-officedocument.spreadsheetml"
        func text(_ address: String, _ value: String, _ style: Int = 0) -> String {
            "<c r=\"\(address)\" s=\"\(style)\" t=\"inlineStr\"><is><t>\(value)</t></is></c>"
        }
        func empty(_ address: String, _ style: Int = 1) -> String { "<c r=\"\(address)\" s=\"\(style)\"/>" }
        let explanation = "Beschrijf hier in een paar zinnen hoe het project er deze periode voor staat en waarom."
        let sheet = "<worksheet xmlns=\"\(main)\"><sheetData>"
            + "<row r=\"2\">" + text("B2", "Naam project") + empty("C2") + empty("D2") + empty("E2") + empty("H2") + "</row>"
            + "<row r=\"3\">" + text("B3", "Startdatum:") + empty("C3", 2) + "</row>"
            + "<row r=\"4\">" + text("B4", "Voortgang:") + empty("C4", 3) + "</row>"
            + "<row r=\"5\">" + text("B5", "STATUS") + text("C5", "Onder controle", 1) + "</row>"
            + "<row r=\"6\">" + text("B6", "Som") + "<c r=\"C6\" s=\"1\"><f>1+1</f><v>2</v></c>" + "</row>"
            + "<row r=\"8\">" + text("B8", "Nr.:") + text("C8", "Omschrijving:") + "</row>"
            + (9...11).map { "<row r=\"\($0)\">" + empty("B\($0)") + empty("C\($0)") + "</row>" }.joined()
            + "<row r=\"13\">" + text("B13", explanation) + "</row>"
            + "</sheetData><mergeCells count=\"1\"><mergeCell ref=\"C2:E2\"/></mergeCells>"
            + "<conditionalFormatting sqref=\"C5\">"
            + "<cfRule type=\"containsText\" priority=\"1\" operator=\"containsText\" text=\"Onder druk\"/>"
            + "<cfRule type=\"cellIs\" priority=\"2\" operator=\"equal\"><formula>\"NVT\"</formula></cfRule>"
            + "</conditionalFormatting></worksheet>"
        let styles = "<styleSheet xmlns=\"\(main)\"><fills count=\"1\"><fill><patternFill patternType=\"none\"/></fill></fills>"
            + "<borders count=\"2\"><border/><border><left style=\"thin\"/></border></borders><cellXfs count=\"4\">"
            + "<xf numFmtId=\"0\" borderId=\"0\" fillId=\"0\"/><xf numFmtId=\"0\" borderId=\"1\" fillId=\"0\"/>"
            + "<xf numFmtId=\"14\" borderId=\"1\" fillId=\"0\"/><xf numFmtId=\"9\" borderId=\"1\" fillId=\"0\"/></cellXfs></styleSheet>"
        let workbook = "<workbook xmlns=\"\(main)\" xmlns:r=\"\(office)\"><sheets>"
            + "<sheet name=\"Rapportage\" sheetId=\"1\" r:id=\"rId1\"/><sheet name=\"Keuzes\" sheetId=\"2\" state=\"hidden\" r:id=\"rId2\"/>"
            + "</sheets><definedNames><definedName name=\"_xlnm.Print_Area\" localSheetId=\"0\">Rapportage!$B$2:$E$13</definedName></definedNames></workbook>"
        let main_ = template ? "\(kind).template.main+xml" : "\(kind).sheet.main+xml"
        let files: [(String, String)] = [
            ("[Content_Types].xml", "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">"
                + "<Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
                + "<Default Extension=\"xml\" ContentType=\"application/xml\"/>"
                + "<Override PartName=\"/xl/workbook.xml\" ContentType=\"\(main_)\"/></Types>"),
            ("_rels/.rels", "<Relationships xmlns=\"\(relations)\"><Relationship Id=\"rId1\" Type=\"\(office)/officeDocument\" Target=\"xl/workbook.xml\"/></Relationships>"),
            ("xl/workbook.xml", workbook),
            ("xl/_rels/workbook.xml.rels", "<Relationships xmlns=\"\(relations)\">"
                + "<Relationship Id=\"rId1\" Type=\"\(office)/worksheet\" Target=\"worksheets/sheet1.xml\"/>"
                + "<Relationship Id=\"rId2\" Type=\"\(office)/worksheet\" Target=\"worksheets/sheet2.xml\"/></Relationships>"),
            ("xl/styles.xml", styles),
            ("xl/worksheets/sheet1.xml", sheet),
            ("xl/worksheets/sheet2.xml", "<worksheet xmlns=\"\(main)\"><sheetData/></worksheet>"),
        ]
        var package = OfficePackage()
        for (path, content) in files {
            package.set(path, Data(("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>" + content).utf8))
        }
        return try package.data()
    }

    static func draft(from data: Data) throws -> DocumentDraft {
        let outline = try ExcelTemplate.outline(of: data)
        return DocumentDraft(
            template: DocumentTemplate(id: UUID(), name: "Rapport", fileName: "r.xlsx", format: .excel, addedAt: Date(), outline: outline),
            title: "Proef")
    }

    static func cell(_ address: String, of draft: DocumentDraft) throws -> TemplateCell {
        let sheet = try #require(draft.sheets?.first)
        return sheet.cells[try #require(sheet.index(of: address))]
    }
}

@Suite("Documents: Excel templates")
struct ExcelTemplateTests {
    @Test("The form is found: labels and formulas locked, empty and example cells open, status words read")
    func outline() throws {
        let draft = try TestWorkbook.draft(from: try TestWorkbook.data())
        // The hidden tab is not part of the form.
        #expect(draft.sections.map(\.title) == ["Rapportage"])
        #expect(draft.sheets?.count == 1)
        #expect(try TestWorkbook.cell("B2", of: draft).locked)
        #expect(try TestWorkbook.cell("B3", of: draft).locked)
        #expect(try TestWorkbook.cell("C6", of: draft).locked)
        #expect(try TestWorkbook.cell("C6", of: draft).formula)
        let merged = try TestWorkbook.cell("D2", of: draft)
        #expect(merged.address == "C2" && merged.span == 3 && !merged.locked && merged.text.isEmpty)
        let status = try TestWorkbook.cell("C5", of: draft)
        #expect(status.text == "Onder controle" && !status.locked && status.words == ["Onder druk", "NVT"])
        #expect(try !TestWorkbook.cell("B9", of: draft).locked)
        #expect(try !TestWorkbook.cell("C11", of: draft).locked)
        // A long text in the first column explains something and may be replaced.
        #expect(try !TestWorkbook.cell("B13", of: draft).locked)
        // Outside the print area.
        #expect(draft.sheets?.first?.index(of: "H2") == nil)
        let map = try #require(draft.sheets?.first?.map)
        #expect(map.contains("2: B2 \"Naam project\" | C2 _"))
        #expect(map.contains("C5 ~\"Onder controle\" [Onder druk/NVT]"))
        #expect(map.contains("C6 formula"))
        #expect(map.contains("9-11: empty, to fill in, in columns B C"))
    }

    @Test("A merged range or print area over the whole sheet is read without walking every cell of it")
    func wholeSheet() throws {
        var package = try OfficePackage(try TestWorkbook.data())
        for (path, old, new) in [
            ("xl/worksheets/sheet1.xml", "C2:E2", "C2:XFD1048576"), ("xl/workbook.xml", "$B$2:$E$13", "$A$1:$XFD$1048576"),
        ] {
            let text = String(decoding: try #require(package.parts[path]), as: UTF8.self)
            package.set(path, Data(text.replacingOccurrences(of: old, with: new).utf8))
        }
        let draft = try TestWorkbook.draft(from: try package.data())
        let merged = try TestWorkbook.cell("D9", of: draft)
        #expect(merged.address == "C2" && merged.span == 98)
        #expect(try TestWorkbook.cell("B9", of: draft).address == "B9")
    }

    @Test("Cells are filled by address; a label and a formula are refused")
    func setCells() throws {
        var draft = try TestWorkbook.draft(from: try TestWorkbook.data())
        let outcome = try draft.setCells(
            sheet: "rapportage", values: ["D2": "Zonnedak", "B2": "Iets anders", "C6": "3", "Z99": "x", "C5": "Onder druk"])
        #expect(outcome.filled == ["C5", "C2"])
        #expect(outcome.refused.count == 3)
        #expect(try TestWorkbook.cell("C2", of: draft).value == "Zonnedak")
        #expect(try TestWorkbook.cell("B2", of: draft).value == nil)
        // An empty value, or the template's own text, puts the template's content back.
        _ = try draft.setCells(sheet: "s1", values: ["C2": "", "C5": "Onder controle"])
        #expect(try TestWorkbook.cell("C2", of: draft).value == nil)
        #expect(try TestWorkbook.cell("C5", of: draft).value == nil)
        #expect(throws: DocumentProblem.self) { try draft.setCells(sheet: "s9", values: ["A1": "x"]) }
    }

    @Test("The workbook keeps its styles and formulas, types the values and takes a picture on its own tab")
    func write() throws {
        let template = try TestWorkbook.data(template: true)
        var draft = try TestWorkbook.draft(from: template)
        _ = try draft.setCells(sheet: "s1", values: ["C2": "=Zonnedak & <co>", "C3": "2027-03-14", "C4": "40%", "B9": "1", "C9": "007"])
        try draft.write(sectionID: "s1", blocks: [
            DocumentBlock(type: .chart, chart: .bar, title: "Kosten", categories: ["A"], series: [.init(name: "n", values: [1])])
        ])
        let key = DocumentDraft.visualKey(section: "s1", index: 0)
        let file = try ExcelWriter.workbook(
            from: template, draft: draft, pictures: [key: .init(png: Data([0x89, 0x50, 0x4E, 0x47]), width: 1200, height: 600)])

        let sheet = try TestWordTemplate.part("xl/worksheets/sheet1.xml", of: file)
        #expect(sheet.contains(#"<c r="C2" s="1" t="inlineStr"><is><t xml:space="preserve">=Zonnedak &amp; &lt;co&gt;</t></is></c>"#))
        #expect(sheet.contains(#"<c r="C3" s="2"><v>46460</v></c>"#))
        #expect(sheet.contains(#"<c r="C4" s="3"><v>0.4</v></c>"#))
        #expect(sheet.contains(#"<c r="B9" s="1"><v>1</v></c>"#))
        #expect(sheet.contains(">007</t>"))
        #expect(sheet.contains("<f>1+1</f>"))
        #expect(sheet.contains("Onder controle"))
        let workbook = try TestWordTemplate.part("xl/workbook.xml", of: file)
        #expect(workbook.contains("fullCalcOnLoad=\"1\""))
        #expect(workbook.contains("sheetId=\"3\""))
        let types = try TestWordTemplate.part("[Content_Types].xml", of: file)
        #expect(types.contains("sheet.main+xml") && !types.contains("template.main+xml"))
        #expect(types.contains("Extension=\"png\"") && types.contains("drawing+xml"))
        #expect(try TestWordTemplate.part("xl/drawings/drawing1.xml", of: file).contains("cx=\"8572500\""))
        #expect(try OfficePackage(file).has("xl/media/amsi1.png"))
        // Read again, the workbook is still a form.
        #expect(try ExcelTemplate.outline(of: file).sections.first?.title == "Rapportage")
    }

    @Test("Values that look like codes or carry words stay text")
    func typed() {
        #expect(ExcelWriter.typed("1.250", as: .general) == .number("1250"))
        #expect(ExcelWriter.typed("12,5", as: .general) == .number("12.5"))
        #expect(ExcelWriter.typed("€ 1.250", as: .general) == .text("€ 1.250"))
        #expect(ExcelWriter.typed("€ 1.250", as: .number) == .number("1250"))
        #expect(ExcelWriter.typed("007", as: .general) == .text("007"))
        #expect(ExcelWriter.typed("Fase 2", as: .general) == .text("Fase 2"))
        #expect(ExcelWriter.typed("31-2-2027", as: .date) == .text("31-2-2027"))
        #expect(ExcelWriter.typed("5", as: .text) == .text("5"))
    }
}

@Suite("Documents: numbers as a workbook")
struct ExcelExportTests {
    static let gantt = """
        gantt
          dateFormat YYYY-MM-DD
          excludes weekends
          section Voorbereiding
          Ontwerp :a1, 2027-01-04, 5d
          Akkoord :milestone, m1, after a1, 0d
          section Uitvoering
          Bouw :crit, after m1, 2w
          Oplevering :2027-03-01, 2027-03-03
        """

    @Test("A planning is read task by task, and a line that is not understood is refused")
    func planning() throws {
        let tasks = try ProjectPlan.tasks(fromGantt: Self.gantt)
        #expect(tasks.map(\.name) == ["Ontwerp", "Akkoord", "Bouw", "Oplevering"])
        #expect(tasks.map(\.section) == ["Voorbereiding", "Voorbereiding", "Uitvoering", "Uitvoering"])
        // Five working days from Monday 4 January end with Friday the 8th.
        #expect(ProjectPlan.day(ProjectPlan.span(of: tasks[0]).last) == "2027-01-08")
        #expect(tasks[1].milestone && ProjectPlan.day(tasks[1].start) == "2027-01-09")
        #expect(tasks[2].after == [1])
        #expect(ProjectPlan.span(of: tasks[3]).days == 2)
        #expect(throws: DocumentProblem.self) { try ProjectPlan.tasks(fromGantt: "gantt\n  Iets zonder datum") }
        #expect(throws: DocumentProblem.self) { try ProjectPlan.tasks(fromGantt: "gantt\n  X :after nergens, 3d") }
    }

    @Test("Every table, chart and planning becomes an Excel table with typed columns")
    func export() throws {
        var draft = try TestWordTemplate.draft(from: try TestWordTemplate.data(body: TestWordTemplate.report))
        try draft.write(sectionID: "s1", blocks: [
            DocumentBlock(type: .table, columns: ["Post", "Bedrag", "Deel", ""], rows: [["Panelen", "€ 48.500", "75%", "2027-01-04"]],
                          caption: "Kosten: project/2027"),
            DocumentBlock(type: .chart, chart: .bar, title: "Kosten: project/2027", categories: ["A", "B"],
                          series: [.init(name: "Begroot", values: [1.5, 2])], unit: "€"),
        ])
        try draft.write(sectionID: "s2", blocks: [DocumentBlock(type: .diagram, mermaid: Self.gantt)])
        let datasets = ExcelExport.datasets(of: draft)
        #expect(datasets.count == 3)
        #expect(datasets[1].rows == [["A", "1.5"], ["B", "2"]])
        #expect(datasets[2].rows.count == 4)

        let file = try ExcelExport.workbook(datasets)
        let workbook = try TestWordTemplate.part("xl/workbook.xml", of: file)
        // A sheet name takes no colon or slash, and no two tabs share one.
        #expect(workbook.contains("name=\"Kosten  project 2027\"") && workbook.contains("name=\"Kosten  project 2027 2\""))
        let table = try TestWordTemplate.part("xl/tables/table1.xml", of: file)
        #expect(table.contains("displayName=\"Kosten_project_2027\"") && table.contains("ref=\"A1:D2\""))
        let sheet = try TestWordTemplate.part("xl/worksheets/sheet1.xml", of: file)
        #expect(sheet.contains("<c r=\"B2\" s=\"4\"><v>48500</v></c>"))
        #expect(sheet.contains("<c r=\"C2\" s=\"2\"><v>0.75</v></c>"))
        #expect(sheet.contains("<c r=\"D2\" s=\"1\"><v>46391</v></c>"))
        #expect(try TestWordTemplate.part("xl/worksheets/sheet2.xml", of: file).contains("<c r=\"B2\" s=\"5\"><v>1.5</v></c>"))
    }
}

@Suite("Documents: agents on a workbook")
struct ExcelAgentTests {
    @Test("The Writer fills cells by address, is told what was refused, and the tab counts as changed")
    func fill() async throws {
        let draft = try TestWorkbook.draft(from: try TestWorkbook.data())
        let script = DocumentAgentTests.Script([
            .init(content: "", toolCalls: [
                DocumentAgentTests.call("set_cells", #"{"sheet":"s1","cells":{"C2":"Zonnedak","B2":"x","C4":40}}"#),
                DocumentAgentTests.call("write_section", #"{"section_id":"s1","blocks":[]}"#),
                DocumentAgentTests.call("read_section", #"{"section_id":"s1"}"#),
            ])
        ])
        let outcome = try await DocumentAgent.run(
            role: .writer, draft: draft, input: "NEW FROM THE USER\nHet project heet Zonnedak.",
            model: { await script.next($0, $1) }, check: { _, _ in nil })
        #expect(await script.offered.first == ["document_outline", "read_section", "set_cells", "open_question", "remove_visuals", "insert_block"])
        let first = await script.requests.first
        #expect(first?.contains { if case .text(let text)? = $0.content { text.contains("TAB s1 \"Rapportage\"") } else { false } } == true)
        let results = DocumentAgentTests.toolResults(in: await script.requests.last ?? [])
        #expect(results[0].hasPrefix("Filled 2 cells. Refused: B2 holds the form's own label"))
        #expect(results[1].contains("There is no tool \"write_section\""))
        #expect(results[2].contains("C2 = \"Zonnedak\"") && results[2].contains("C4 = \"40\""))
        #expect(outcome.changed == ["s1"])
    }

    @Test("The Writer adds and removes a visual when asked, which does not call the Designer")
    func visualOnRequest() async throws {
        var draft = try TestWorkbook.draft(from: try TestWorkbook.data())
        let chart = #"{"section_id":"s1","block":{"type":"chart","chart":"bar","title":"Kosten","categories":["A"],"series":[{"name":"n","values":[1]}]}}"#
        let adding = DocumentAgentTests.Script([.init(content: "", toolCalls: [DocumentAgentTests.call("insert_block", chart)])])
        let added = try await DocumentAgent.run(
            role: .writer, draft: draft, input: "x", model: { await adding.next($0, $1) }, check: { _, _ in nil })
        #expect(added.draft.sections.first?.blocks.count == 1)
        #expect(added.changed.isEmpty)
        draft = added.draft
        let removing = DocumentAgentTests.Script([.init(content: "", toolCalls: [DocumentAgentTests.call("remove_visuals", #"{"sheet":"s1"}"#)])])
        let removed = try await DocumentAgent.run(
            role: .writer, draft: draft, input: "x", model: { await removing.next($0, $1) }, check: { _, _ in nil })
        #expect(removed.draft.sections.first?.blocks.isEmpty == true)
        #expect(removed.changed.isEmpty)
    }

    @Test("The Designer adds only charts and diagrams to a workbook")
    func visualsOnly() async throws {
        let draft = try TestWorkbook.draft(from: try TestWorkbook.data())
        let script = DocumentAgentTests.Script([
            .init(content: "", toolCalls: [
                DocumentAgentTests.call("insert_block", #"{"section_id":"s1","block":{"type":"paragraph","text":"x"}}"#),
                DocumentAgentTests.call("insert_block", #"{"section_id":"s1","block":{"type":"chart","chart":"bar","categories":["A"],"series":[{"name":"n","values":[1]}]}}"#),
            ])
        ])
        let outcome = try await DocumentAgent.run(
            role: .designer, draft: draft, input: "x", model: { await script.next($0, $1) }, check: { _, _ in nil })
        #expect(outcome.draft.sections.first?.blocks.map(\.type) == [.chart])
        #expect(outcome.changed == ["s1"])
        #expect(await script.offered.first == ["document_outline", "read_section", "insert_block"])
    }
}

@Suite("Documents: a questionnaire for Forms")
struct FormsTests {
    @MainActor
    @Test("A questionnaire starts without a template and takes only questions and an explanation")
    func draft() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("forms-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = DocumentTemplateLibrary(root: root)
        var draft = try library.createDocument(templateID: DocumentTemplate.questionnaire.id, title: "Tevredenheid")
        #expect(draft.format == .questionnaire && draft.sections.isEmpty && draft.canAddSections)
        #expect(library.templates.isEmpty)
        let section = try draft.addSection(title: "Werkplek", after: nil)
        #expect(throws: DocumentProblem.self) {
            try draft.write(sectionID: section, blocks: [DocumentBlock(type: .bullets, items: ["a"])])
        }
        #expect(throws: DocumentProblem.self) { try DocumentBlock(type: .question, text: "Ja?", items: ["Ja"]).validated() }
        #expect(throws: DocumentProblem.self) { try FormsDocument.data(draft) }
        try draft.write(sectionID: section, blocks: [
            DocumentBlock(type: .paragraph, text: "Over je **werkplek**."),
            DocumentBlock(type: .question, text: "Hoe tevreden ben je?", items: ["Zeer", "Niet"]),
            DocumentBlock(type: .question, text: "Wat kan beter?"),
        ])
        let file = try FormsDocument.data(draft)
        #expect(try WordTemplate.outline(of: file).sections.map(\.title) == ["Werkplek"])
        let body = try TestWordTemplate.part("word/document.xml", of: file)
        #expect(body.contains(">Over je werkplek.<"))
        #expect(body.contains(">1. Hoe tevreden ben je?<") && body.contains(">A. Zeer<") && body.contains(">B. Niet<"))
        #expect(body.contains(">2. Wat kan beter?<"))
    }

    @Test("A question has no place in another document")
    func elsewhere() throws {
        var draft = try TestWordTemplate.draft(from: try TestWordTemplate.data(body: TestWordTemplate.report))
        #expect(throws: DocumentProblem.self) {
            try draft.write(sectionID: "s1", blocks: [DocumentBlock(type: .question, text: "Ja?")])
        }
    }

    @MainActor
    @Test("The agents of a questionnaire are offered questions, and no visuals from the Designer")
    func tools() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("forms-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let draft = try DocumentTemplateLibrary(root: root).createDocument(templateID: DocumentTemplate.questionnaire.id, title: "T")
        let writer = DocumentAgent.definitions(for: .writer, draft: draft)
        #expect(writer.map(\.function.name) == ["document_outline", "read_section", "write_section", "open_question", "add_section"])
        let schema = String(decoding: try JSONEncoder().encode(writer[2].function.parameters), as: UTF8.self)
        #expect(schema.contains(#""question","paragraph""#) && !schema.contains(#""chart","diagram""#))
        #expect(DocumentAgent.definitions(for: .designer, draft: draft).map(\.function.name) == ["document_outline", "read_section"])
        #expect(DocumentAgent.instructions(for: .writer, draft: draft).contains("Microsoft Forms"))
    }
}

@Suite("Documents: Visio and Project files")
struct DrawingExportTests {
    @Test("A planning becomes phases, tasks, a milestone and what follows what")
    func project() throws {
        var draft = try TestWordTemplate.draft(from: try TestWordTemplate.data(body: TestWordTemplate.report))
        try draft.write(sectionID: "s1", blocks: [DocumentBlock(type: .diagram, mermaid: ExcelExportTests.gantt, caption: "Planning & zo")])
        let plans = try ProjectPlanWriter.plans(of: draft)
        #expect(plans.count == 1 && plans[0].skipsWeekends)
        let file = ProjectPlanWriter.data(title: "Zonnedak", plans: plans)
        let xml = try XMLDocument(data: file)
        let tasks = xml.rootElement()!.elements.first { $0.localName == "Tasks" }!.elements
        func value(_ task: XMLElement, _ name: String) -> String { task.elements.first { $0.localName == name }?.stringValue ?? "" }
        #expect(tasks.map { value($0, "Name") } == ["Voorbereiding", "Ontwerp", "Akkoord", "Uitvoering", "Bouw", "Oplevering"])
        #expect(tasks.map { value($0, "OutlineLevel") } == ["1", "2", "2", "1", "2", "2"])
        #expect(value(tasks[1], "Duration") == "PT40H0M0S" && value(tasks[1], "Finish") == "2027-01-08T17:00:00")
        #expect(value(tasks[2], "Milestone") == "1")
        // The milestone comes after the design, the build after the milestone.
        #expect(tasks[2].elements.first { $0.localName == "PredecessorLink" }?.elements.first?.stringValue == "2")
        #expect(tasks[4].elements.first { $0.localName == "PredecessorLink" }?.elements.first?.stringValue == "3")
        try draft.write(sectionID: "s1", blocks: [DocumentBlock(type: .diagram, mermaid: "gantt\n  Iets zonder datum")])
        #expect(throws: DocumentProblem.self) { try ProjectPlanWriter.plans(of: draft) }
    }

    @Test("A flowchart becomes shapes with connectors that are glued to them")
    func visio() throws {
        let node = { (id: String, x: Double, shape: String) in
            VisioWriter.Drawing.Node(id: id, x: x, y: 48, width: 96, height: 48, shape: shape, text: "<\(id)>", fill: "#e6edf6", stroke: "#4f81bd")
        }
        let drawing = VisioWriter.Drawing(
            width: 288, height: 96, groups: [], nodes: [node("A", 48, "rectangle"), node("B", 240, "diamond")],
            edges: [.init(from: "A", to: "B", label: "Ja", arrow: true), .init(from: "A", to: "weg", label: "", arrow: true)])
        let file = try VisioWriter.data([("Proces", drawing), ("Proces", drawing)])
        let package = try OfficePackage(file)
        #expect(package.has("visio/pages/page1.xml") && package.has("visio/pages/page2.xml"))
        let page = try TestWordTemplate.part("visio/pages/page1.xml", of: file)
        _ = try package.xml("visio/pages/page1.xml")
        // 4 inches wide with its margins, 2 high; the first box sits in the middle of the left third.
        #expect(try TestWordTemplate.part("visio/pages/pages.xml", of: file).contains("<Cell N=\"PageWidth\" V=\"4\"/>"))
        #expect(page.contains("<Cell N=\"PinX\" V=\"1\"/>") && page.contains("<Cell N=\"FillPattern\" V=\"1\"/>") && page.contains("&lt;A&gt;"))
        #expect(page.components(separatedBy: "<Connect ").count == 3)
        // The line runs from the right edge of the first box to the left tip of the second, not between their middles.
        #expect(page.contains("<Cell N=\"BeginX\" V=\"1.5\"") && page.contains("<Cell N=\"EndX\" V=\"2.5\""))
        #expect(page.contains("_XFTRIGGER(Sheet.2!EventXFMod)"))
        #expect(try TestWordTemplate.part("visio/pages/pages.xml", of: file).contains("Name=\"Proces 2\""))
    }
}
