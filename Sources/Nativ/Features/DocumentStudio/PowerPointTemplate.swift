import Foundation

enum PowerPointXML {
    static let main = "http://schemas.openxmlformats.org/presentationml/2006/main"
    static let relationships = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

    /// Elements made from slide markup that uses the usual `p:`, `a:` and `r:` prefixes.
    static func elements(_ xml: String) throws -> [XMLElement] {
        let wrapped = "<root xmlns:p=\"\(main)\" xmlns:a=\"\(WordXML.drawing)\" xmlns:r=\"\(relationships)\">\(xml)</root>"
        let document = try XMLDocument(xmlString: wrapped, options: [.nodePreserveWhitespace])
        let made = document.rootElement()?.elements ?? []
        made.forEach { $0.detach() }
        return made
    }

    /// What a part points to, by relationship id. Targets are package paths without a leading slash.
    static func relationships(of part: String, in package: OfficePackage) -> [(id: String, type: String, target: String)] {
        let folder = (part as NSString).deletingLastPathComponent
        let path = folder + "/_rels/" + (part as NSString).lastPathComponent + ".rels"
        guard let root = try? package.xml(path).rootElement() else { return [] }
        return root.elements.compactMap { entry in
            guard let id = entry.attribute(forName: "Id")?.stringValue, let target = entry.attribute(forName: "Target")?.stringValue,
                entry.attribute(forName: "TargetMode")?.stringValue != "External"
            else { return nil }
            let type = (entry.attribute(forName: "Type")?.stringValue ?? "").components(separatedBy: "/").last ?? ""
            let whole = target.hasPrefix("/") ? target : "/" + folder + "/" + target
            return (id, type, String(URL(fileURLWithPath: whole).standardized.path.dropFirst()))
        }
    }
}

extension XMLElement {
    func isSlide(_ name: String) -> Bool { localName == name && uri == PowerPointXML.main }

    /// The `p:ph` of a shape that is a placeholder.
    var placeholder: XMLElement? { descendants("ph", uri: PowerPointXML.main).first }

    /// The text of a shape, one line for each paragraph.
    var slideLines: [String] {
        descendants("p", uri: WordXML.drawing).map { paragraph in
            paragraph.descendants("t", uri: WordXML.drawing).map { $0.stringValue ?? "" }.joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
    }
}

/// Where a presentation takes content: every slide with a title and a text box is a section. The reader and the
/// writer scan the same way, so their ids agree.
struct PowerPointTemplateScan {
    struct Slide {
        let path: String
        /// The slide's id in the relationships of the presentation.
        let relationshipID: String
        /// Its place in the presentation, from 1.
        let number: Int
        let document: XMLDocument
        let title: XMLElement?
        let body: XMLElement?
    }

    let presentation: XMLDocument
    let slides: [Slide]
    /// The slides the agents write on. Section `s1` is the first of them.
    var sections: [Slide] { slides.filter { $0.title != nil && $0.body != nil } }

    init(_ package: OfficePackage) throws {
        presentation = try package.xml("ppt/presentation.xml")
        let targets = Dictionary(
            PowerPointXML.relationships(of: "ppt/presentation.xml", in: package).map { ($0.id, $0.target) },
            uniquingKeysWith: { first, _ in first })
        let ids = presentation.rootElement()?.elements.first { $0.isSlide("sldIdLst") }?.elements ?? []
        var slides: [Slide] = []
        for entry in ids {
            guard let id = entry.attribute(forLocalName: "id", uri: PowerPointXML.relationships)?.stringValue,
                let path = targets[id], package.has(path)
            else { continue }
            let document = try package.xml(path)
            let (title, body) = Self.placeholders(in: document)
            slides.append(Slide(path: path, relationshipID: id, number: slides.count + 1, document: document, title: title, body: body))
        }
        self.slides = slides
    }

    /// The shapes of a slide, and of them the title and the text box that takes the content.
    static func shapes(in slide: XMLDocument) -> (tree: XMLElement?, shapes: [XMLElement]) {
        let tree = slide.rootElement()?.elements.first { $0.isSlide("cSld") }?.elements.first { $0.isSlide("spTree") }
        return (tree, tree?.elements.filter { $0.isSlide("sp") } ?? [])
    }

    static func placeholders(in slide: XMLDocument) -> (title: XMLElement?, body: XMLElement?) {
        let shapes = shapes(in: slide).shapes
        func first(_ types: Set<String>) -> XMLElement? {
            shapes.first { shape in
                guard let placeholder = shape.placeholder else { return false }
                // A placeholder without a type takes any content.
                return types.contains(placeholder.attribute(forName: "type")?.stringValue ?? "obj")
            }
        }
        return (first(["title", "ctrTitle"]), first(["body", "subTitle", "obj"]))
    }

    /// A title that is still to fill in: empty, or only X's, dots and dashes.
    static func isOpen(_ title: String) -> Bool {
        title.range(of: #"^[\sXx.…_\-\[\]]*$"#, options: .regularExpression) != nil
    }

    /// A placeholder and the ones it takes its place and text style from: in the slide's layout, then in the master.
    static func inherited(_ shape: XMLElement, slide path: String, in package: OfficePackage) -> [XMLElement] {
        var chain = [shape]
        guard let placeholder = shape.placeholder else { return chain }
        let type = placeholder.attribute(forName: "type")?.stringValue ?? "obj"
        let index = placeholder.attribute(forName: "idx")?.stringValue
        let isTitle = type == "title" || type == "ctrTitle"
        var part = path
        for (kind, byIndex) in [("slideLayout", true), ("slideMaster", false)] {
            guard let next = PowerPointXML.relationships(of: part, in: package).first(where: { $0.type == kind })?.target,
                let document = try? package.xml(next)
            else { break }
            part = next
            let found = shapes(in: document).shapes.first { candidate in
                guard let other = candidate.placeholder else { return false }
                let otherType = other.attribute(forName: "type")?.stringValue ?? "obj"
                if byIndex, let index, !isTitle { return other.attribute(forName: "idx")?.stringValue == index }
                return isTitle ? (otherType == "title" || otherType == "ctrTitle") : otherType == "body"
            }
            if let found { chain.append(found) }
        }
        // The master's text style for every text box comes last.
        if let master = try? package.xml(part), let styles = master.rootElement()?.elements.first(where: { $0.isSlide("txStyles") }),
            let style = styles.elements.first(where: { $0.isSlide(isTitle ? "titleStyle" : "bodyStyle") }) {
            chain.append(style)
        }
        return chain
    }
}

enum PowerPointTemplate {
    /// What the presentation asks for: a section for each slide with a title and a text box.
    static func outline(of data: Data) throws -> TemplateOutline {
        let package = try OfficePackage(data)
        guard package.has("ppt/presentation.xml") else { throw DocumentTextExtractionError.invalidDocument }
        let scan = try PowerPointTemplateScan(package)
        guard !scan.sections.isEmpty else {
            throw DocumentProblem(String(localized: "This presentation has no slide with a title and a text box."))
        }
        var outline = TemplateOutline()
        outline.sections = scan.sections.enumerated().map { index, slide in
            let title = slide.title?.slideLines.joined(separator: " ") ?? ""
            return .init(
                id: "s\(index + 1)",
                title: PowerPointTemplateScan.isOpen(title) ? String(localized: "Slide \(slide.number)") : String(title.prefix(200)),
                level: 1,
                // The text the template has on the slide tells what belongs there.
                guidance: String((slide.body?.slideLines ?? []).joined(separator: "\n").prefix(1_500)))
        }
        outline.colors = colors(of: scan.sections[0], in: package)
        return outline
    }

    /// The accent colours of the theme the first slide uses.
    private static func colors(of slide: PowerPointTemplateScan.Slide, in package: OfficePackage) -> [String] {
        var part = slide.path
        for kind in ["slideLayout", "slideMaster", "theme"] {
            guard let next = PowerPointXML.relationships(of: part, in: package).first(where: { $0.type == kind })?.target else { return [] }
            part = next
        }
        guard let theme = try? package.xml(part).rootElement() else { return [] }
        var colors: [String] = []
        for index in 1...6 {
            let value = theme.descendants("accent\(index)", uri: WordXML.drawing).first?
                .descendants("srgbClr", uri: WordXML.drawing).first?.attribute(forName: "val")?.stringValue?.uppercased()
            if let value, value.range(of: "^[0-9A-F]{6}$", options: .regularExpression) != nil, !colors.contains(value) {
                colors.append(value)
            }
        }
        return colors
    }
}
