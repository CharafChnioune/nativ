import Foundation

/// Flowcharts and organisation charts as a Visio drawing: real shapes and connectors, one page per diagram.
enum VisioWriter {
    /// A diagram as it was drawn, in screen points from the top left.
    struct Drawing: Decodable, Equatable {
        struct Node: Decodable, Equatable {
            var id: String
            /// The centre.
            var x: Double
            var y: Double
            var width: Double
            var height: Double
            /// "rectangle", "rounded", "diamond" or "ellipse".
            var shape: String
            var text: String
            var fill: String?
            var stroke: String?
        }

        struct Edge: Decodable, Equatable {
            var from: String
            var to: String
            var label: String
            var arrow: Bool
        }

        var width: Double
        var height: Double
        /// The frames around groups of nodes, drawn behind them.
        var groups: [Node]
        var nodes: [Node]
        var edges: [Edge]
    }

    private static let main = "http://schemas.microsoft.com/office/visio/2012/main"
    private static let margin = 0.5

    static func data(_ pages: [(name: String, drawing: Drawing)]) throws -> Data {
        var package = OfficePackage()
        let header = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"#
        let relations = "http://schemas.openxmlformats.org/package/2006/relationships"
        let office = PowerPointXML.relationships
        let visio = "http://schemas.microsoft.com/visio/2010/relationships"
        func add(_ path: String, _ xml: String) { package.set(path, Data((header + xml).utf8)) }
        func links(_ targets: [(String, String)]) -> String {
            "<Relationships xmlns=\"\(relations)\">"
                + targets.enumerated().map { "<Relationship Id=\"rId\($0.offset + 1)\" Type=\"\(visio)/\($0.element.0)\" Target=\"\($0.element.1)\"/>" }.joined()
                + "</Relationships>"
        }

        var entries = "", overrides = "", taken: Set<String> = []
        for (index, page) in pages.enumerated() {
            let number = index + 1
            var name = String(page.name.replacingOccurrences(of: "\n", with: " ").trimmed.prefix(28))
            if name.isEmpty || taken.contains(name.lowercased()) { name = "\(name) \(number)".trimmed }
            taken.insert(name.lowercased())
            let width = page.drawing.width / 96 + 2 * margin, height = page.drawing.height / 96 + 2 * margin
            entries += "<Page ID=\"\(index)\" NameU=\"\(WordXML.escape(name))\" Name=\"\(WordXML.escape(name))\"><PageSheet>"
                + cell("PageWidth", width) + cell("PageHeight", height) + cell("PageScale", 1) + cell("DrawingScale", 1)
                + "</PageSheet><Rel r:id=\"rId\(number)\"/></Page>"
            add("visio/pages/page\(number).xml", contents(page.drawing, height: height))
            overrides += "<Override PartName=\"/visio/pages/page\(number).xml\" ContentType=\"application/vnd.ms-visio.page+xml\"/>"
        }
        add("[Content_Types].xml",
            "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">"
                + "<Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
                + "<Default Extension=\"xml\" ContentType=\"application/xml\"/>"
                + "<Override PartName=\"/visio/document.xml\" ContentType=\"application/vnd.ms-visio.drawing.main+xml\"/>"
                + "<Override PartName=\"/visio/pages/pages.xml\" ContentType=\"application/vnd.ms-visio.pages+xml\"/>"
                + overrides + "</Types>")
        add("_rels/.rels", links([("document", "visio/document.xml")]))
        add("visio/document.xml",
            "<VisioDocument xmlns=\"\(main)\" xmlns:r=\"\(office)\"><DocumentSettings/><StyleSheets>"
                + "<StyleSheet ID=\"0\" NameU=\"No Style\" Name=\"No Style\">" + cell("EnableLineProps", 1) + cell("EnableFillProps", 1)
                + cell("EnableTextProps", 1) + "</StyleSheet></StyleSheets></VisioDocument>")
        add("visio/_rels/document.xml.rels", links([("pages", "pages/pages.xml")]))
        add("visio/pages/pages.xml", "<Pages xmlns=\"\(main)\" xmlns:r=\"\(office)\">\(entries)</Pages>")
        add("visio/pages/_rels/pages.xml.rels", links(pages.indices.map { ("page", "page\($0 + 1).xml") }))
        return try package.data()
    }

    private static func cell(_ name: String, _ value: Double, formula: String? = nil) -> String {
        // Whole numbers without ".0": a switch such as FillPattern is read as an integer.
        let number = ExcelTemplate.format(value.isFinite ? (value * 10_000).rounded() / 10_000 : 0)
        return "<Cell N=\"\(name)\" V=\"\(number)\"\(formula.map { " F=\"\($0)\"" } ?? "")/>"
    }

    private static func color(_ name: String, _ value: String?) -> String {
        guard let value, value.range(of: "^#[0-9A-Fa-f]{6}$", options: .regularExpression) != nil else { return "" }
        return "<Cell N=\"\(name)\" V=\"\(value)\"/>"
    }

    /// Where the line from the middle of one box to the middle of another leaves the first.
    private static func outline(of node: Drawing.Node, towards other: Drawing.Node) -> (x: Double, y: Double) {
        let dx = other.x - node.x, dy = other.y - node.y
        let across = abs(dx) / max(node.width / 2, 1), down = abs(dy) / max(node.height / 2, 1)
        let reach =
            switch node.shape {
            case "ellipse": (across * across + down * down).squareRoot()
            case "diamond": across + down
            default: max(across, down)
            }
        // Never past halfway: two boxes that overlap keep their line between them.
        let share = reach > 0 ? min(1 / reach, 0.5) : 0
        return (node.x + dx * share, node.y + dy * share)
    }

    private static func contents(_ drawing: Drawing, height: Double) -> String {
        // Visio counts in inches from the bottom left.
        func x(_ value: Double) -> Double { value / 96 + margin }
        func y(_ value: Double) -> Double { height - margin - value / 96 }

        var shapes = "", connects = ""
        var ids: [String: Int] = [:]
        var places: [String: Drawing.Node] = [:]
        var next = 1
        for (node, isGroup) in drawing.groups.map({ ($0, true) }) + drawing.nodes.map({ ($0, false) }) {
            let w = node.width / 96, h = node.height / 96
            if !isGroup {
                ids[node.id] = next
                places[node.id] = node
            }
            var geometry = ""
            if node.shape == "ellipse" {
                geometry = "<Row T=\"Ellipse\" IX=\"1\">" + cell("X", w / 2, formula: "Width*0.5") + cell("Y", h / 2, formula: "Height*0.5")
                    + cell("A", w, formula: "Width") + cell("B", h / 2, formula: "Height*0.5")
                    + cell("C", w / 2, formula: "Width*0.5") + cell("D", h, formula: "Height") + "</Row>"
            } else {
                let corners: [(Double, Double)] =
                    node.shape == "diamond"
                    ? [(0.5, 0), (1, 0.5), (0.5, 1), (0, 0.5), (0.5, 0)] : [(0, 0), (1, 0), (1, 1), (0, 1), (0, 0)]
                geometry = corners.enumerated().map { index, corner in
                    "<Row T=\"\(index == 0 ? "RelMoveTo" : "RelLineTo")\" IX=\"\(index + 1)\">" + cell("X", corner.0) + cell("Y", corner.1) + "</Row>"
                }.joined()
            }
            shapes += "<Shape ID=\"\(next)\" Type=\"Shape\" LineStyle=\"0\" FillStyle=\"0\" TextStyle=\"0\">"
                + cell("PinX", x(node.x)) + cell("PinY", y(node.y)) + cell("Width", w) + cell("Height", h)
                + cell("LocPinX", w / 2, formula: "Width*0.5") + cell("LocPinY", h / 2, formula: "Height*0.5")
                + color("FillForegnd", node.fill) + cell("FillPattern", isGroup && node.fill == nil ? 0 : 1)
                + color("LineColor", node.stroke) + cell("LinePattern", 1) + cell("LineWeight", 0.01)
                + (node.shape == "rounded" ? cell("Rounding", 0.08) : "")
                // A frame's title stands at its top.
                + (isGroup ? cell("VerticalAlign", 0) : "")
                + "<Section N=\"Geometry\" IX=\"0\">\(geometry)</Section>"
                + "<Text>\(WordXML.escape(node.text))</Text></Shape>"
            next += 1
        }
        for edge in drawing.edges {
            guard let from = ids[edge.from], let to = ids[edge.to], let a = places[edge.from], let b = places[edge.to] else { continue }
            // Visio glues to the shape again when it opens the file; other readers draw what is stored, so the
            // ends are stored on the outlines and not in the middle of the text.
            let start = outline(of: a, towards: b), end = outline(of: b, towards: a)
            let x1 = x(start.x), y1 = y(start.y), x2 = x(end.x), y2 = y(end.y)
            let length = max(((x2 - x1) * (x2 - x1) + (y2 - y1) * (y2 - y1)).squareRoot(), 0.01)
            let glue = "_WALKGLUE(BegTrigger,EndTrigger,WalkPreference)", back = "_WALKGLUE(EndTrigger,BegTrigger,WalkPreference)"
            shapes += "<Shape ID=\"\(next)\" Type=\"Shape\" LineStyle=\"0\" FillStyle=\"0\" TextStyle=\"0\">"
                + cell("PinX", (x1 + x2) / 2, formula: "(BeginX+EndX)/2") + cell("PinY", (y1 + y2) / 2, formula: "(BeginY+EndY)/2")
                + cell("Width", length, formula: "SQRT((EndX-BeginX)^2+(EndY-BeginY)^2)") + cell("Height", 0)
                + cell("LocPinX", length / 2, formula: "Width*0.5") + cell("LocPinY", 0)
                + cell("Angle", atan2(y2 - y1, x2 - x1), formula: "ATAN2(EndY-BeginY,EndX-BeginX)")
                + cell("BeginX", x1, formula: glue) + cell("BeginY", y1, formula: glue)
                + cell("EndX", x2, formula: back) + cell("EndY", y2, formula: back)
                + cell("BegTrigger", 2, formula: "_XFTRIGGER(Sheet.\(from)!EventXFMod)")
                + cell("EndTrigger", 2, formula: "_XFTRIGGER(Sheet.\(to)!EventXFMod)")
                // The label stays level however the line runs.
                + cell("TxtPinX", length / 2, formula: "Width*0.5") + cell("TxtPinY", 0)
                + cell("TxtWidth", 1.2) + cell("TxtHeight", 0.3)
                + cell("TxtLocPinX", 0.6, formula: "TxtWidth*0.5") + cell("TxtLocPinY", 0.15, formula: "TxtHeight*0.5")
                + cell("TxtAngle", -atan2(y2 - y1, x2 - x1), formula: "-Angle")
                + cell("ObjType", 2) + cell("LinePattern", 1) + cell("LineWeight", 0.01) + cell("EndArrow", edge.arrow ? 4 : 0)
                + "<Section N=\"Geometry\" IX=\"0\">" + cell("NoFill", 1)
                + "<Row T=\"MoveTo\" IX=\"1\">" + cell("X", 0) + cell("Y", 0) + "</Row>"
                + "<Row T=\"LineTo\" IX=\"2\">" + cell("X", length, formula: "Width") + cell("Y", 0) + "</Row></Section>"
                + "<Text>\(WordXML.escape(edge.label))</Text></Shape>"
            connects += "<Connect FromSheet=\"\(next)\" FromCell=\"BeginX\" FromPart=\"9\" ToSheet=\"\(from)\" ToCell=\"PinX\" ToPart=\"3\"/>"
                + "<Connect FromSheet=\"\(next)\" FromCell=\"EndX\" FromPart=\"12\" ToSheet=\"\(to)\" ToCell=\"PinX\" ToPart=\"3\"/>"
            next += 1
        }
        return "<PageContents xmlns=\"\(main)\"><Shapes>\(shapes)</Shapes><Connects>\(connects)</Connects></PageContents>"
    }
}
