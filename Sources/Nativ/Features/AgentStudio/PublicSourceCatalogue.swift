import Foundation
import PDFKit

/// Only these publishers can be contacted. Questions, project names and paths never enter a request.
struct PublicSource: Sendable {
    enum Format: Sendable {
        case law(String), regulation, page, publication, pdf
    }

    let code: String
    let title: String
    let format: Format
    let endpoint: String
    let marker: String

    init(_ code: String, _ title: String, _ format: Format, _ endpoint: String, _ marker: String) {
        self.code = code
        self.title = title
        self.format = format
        self.endpoint = endpoint
        self.marker = marker
    }

    static func law(_ code: String, _ title: String, _ id: String) -> Self {
        Self(code, title, .law(id), "https://repository.officiele-overheidspublicaties.nl/bwb/\(id)/manifest.xml", title)
    }

    static let catalogue: [Self] = [
        .law("aw", "Aanbestedingswet 2012", "BWBR0032203"),
        .law("besluit", "Aanbestedingsbesluit", "BWBR0032919"),
        Self("gids", "Gids Proportionaliteit", .publication,
             "https://www.pianoo.nl/nl/regelgeving/document/12664/gids-proportionaliteit", "Gids Proportionaliteit"),
        Self("arw", "Aanbestedingsreglement Werken 2016", .publication,
             "https://www.pianoo.nl/nl/regelgeving/document/12663/aanbestedingsreglement-werken-2016-arw-2016", "ARW 2016"),
        Self("eu", "PIANOo · Europese drempelbedragen", .page,
             "https://www.pianoo.nl/nl/regelgeving/drempelbedragen-europees-aanbesteden", "Klassieke overheid"),
        Self("amsterdam", "Amsterdam · Opdrachtgeven en inkopen met invloed", .publication,
             "https://openresearch.amsterdam/nl/page/111758/opdrachtgeven-en-inkopen-met-invloed", "inkopen met invloed"),
        Self("mandaat", "Algemeen mandaatbesluit Amsterdam", .regulation,
             "https://lokaleregelgeving.overheid.nl/CVDR699830", "mandaatbesluit Amsterdam"),
        Self("bibob", "Beleidsregel Wet Bibob gemeente Amsterdam", .regulation,
             "https://lokaleregelgeving.overheid.nl/CVDR722605", "Bibob"),
        Self("social", "Amsterdam · Leidraad sociaal opdrachtgeverschap (achtergrond, 2023)", .pdf,
             "https://openresearch.amsterdam/image/2023/3/20/leidraad_sociaal_opdrachtgeverschap.pdf", "Sociaal opdrachtgeverschap"),
        .law("bbl", "Besluit bouwwerken leefomgeving", "BWBR0041297"),
        .law("ow", "Omgevingswet", "BWBR0037885"),
        Self("vergunning", "IPLO · Omgevingsvergunning technische bouwactiviteit", .page,
             "https://iplo.nl/regelgeving/regels-voor-activiteiten/technische-bouwactiviteit/plichten/vergunning-bouwactiviteit/",
             "technische bouwactiviteit"),
        Self("asbest", "IPLO · Asbestinventarisatieplicht", .page,
             "https://iplo.nl/regelgeving/regels-voor-activiteiten/sloopactiviteit/asbestinventarisatieplicht/",
             "asbestinventarisatie"),
        Self("participatie", "Amsterdam · Adviesrecht en verplichte participatie bij buitenplanse activiteiten", .regulation,
             "https://lokaleregelgeving.overheid.nl/CVDR684242", "participatie")
    ]

    struct Edition: Sendable {
        let start: String
        let sha512: String
        let url: URL
    }

    /// The BWB publishes both legal effect and visibility intervals, including future versions and corrections.
    func edition(_ data: Data, on day: String) throws -> Edition {
        guard case let .law(id) = format, let root = URL(string: endpoint)?.deletingLastPathComponent() else {
            throw invalid
        }
        let xml = try XMLDocument(data: data, options: .nodeLoadExternalEntitiesNever)
        let candidates: [Edition] = try xml.nodes(forXPath: "/work/expression").compactMap { node in
            func field(_ path: String) -> String { (try? node.nodes(forXPath: path).first?.stringValue) ?? "" }
            let start = field("metadata/datum_inwerkingtreding")
            let label = field("@label")
            let hash = field("manifestation[@label='xml']/metadata/hashcode")
            guard label.range(of: #"^\d{4}-\d\d-\d\d_\d+$"#, options: .regularExpression) != nil,
                  label.hasPrefix(start + "_"), start <= day, day <= field("metadata/einddatum"),
                  field("metadata/zichtdatum_start") <= day, day <= field("metadata/zichtdatum_eind"),
                  hash.count == 128, hash.allSatisfy(\.isHexDigit),
                  field("manifestation[@label='xml']/item[@_deleted='false']/@label") == "\(id)_\(label).xml"
            else { return nil }
            return Edition(start: start, sha512: hash.lowercased(), url: root.appending(path: "\(label)/xml/\(id)_\(label).xml"))
        }
        guard candidates.count == 1, let result = candidates.first else { throw invalid }
        return result
    }

    /// Discover a replaced PDF via its publication page rather than pinning a superseded attachment.
    func attachment(_ data: Data) throws -> URL {
        let html = String(decoding: data, as: UTF8.self)
        let reference: String?
        if code == "amsterdam" {
            reference = html.firstMatch(of: #/viewer\?file=([^"]+\.pdf)"/#).flatMap { String($0.1).removingPercentEncoding }
        } else {
            reference = html.matches(of: #/href="([^"]+\.pdf)"/#).map { String($0.1) }.first { link in
                let name = URL(string: link)?.lastPathComponent.lowercased() ?? ""
                return code == "arw" ? name.contains("arw") : name.contains("gids") && name.contains("proportionaliteit")
            }
        }
        guard let reference, let base = URL(string: endpoint), let url = URL(string: reference, relativeTo: base)?.absoluteURL,
              url.host == base.host, url.scheme == "https", url.port == nil, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, url.pathExtension == "pdf",
              url.path.hasPrefix(code == "amsterdam" ? "/image/" : "/sites/default/files/") else { throw invalid }
        return url
    }

    struct Passage: Sendable, Equatable {
        let location: String
        let anchor: String
        let text: String
    }

    var invalid: StudioProblem { StudioProblem("Onverwachte publicatie voor \(title). Controleer de uitgever.") }

    func passages(_ data: Data, date: String) throws -> [Passage] {
        switch format {
        case let .law(id):
            let doc = try XMLDocument(data: data, options: .nodeLoadExternalEntitiesNever)
            guard let root = doc.rootElement(), root.attribute(forName: "bwb-id")?.stringValue == id,
                  root.attribute(forName: "inwerkingtreding")?.stringValue == date,
                  try doc.nodes(forXPath: "//citeertitel").first?.stringValue?.hasPrefix(marker) == true else { throw invalid }
            for extra in try doc.nodes(forXPath: "//artikel//meta-data | //artikel//*[@status='vervallen' or @status='nogniet']") {
                extra.detach()
            }
            return try doc.nodes(forXPath: "//artikel[@status='goed']").compactMap { node in
                guard let article = node as? XMLElement, let label = article.attribute(forName: "label")?.stringValue,
                      let path = article.attribute(forName: "bwb-ng-variabel-deel")?.stringValue else { return nil }
                let anchor = path.split(separator: "/").joined(separator: "_")
                return Passage(location: label, anchor: anchor, text: Self.text(article))
            }
        case .publication, .pdf:
            guard let pdf = PDFDocument(data: data), !pdf.isLocked, (1...1400).contains(pdf.pageCount),
                  let first = pdf.page(at: 0)?.string?.sourceCleaned, first.localizedCaseInsensitiveContains(marker),
                  !first.localizedCaseInsensitiveContains("CONCEPT") else { throw invalid }
            return (0..<pdf.pageCount).compactMap { index in
                guard let page = pdf.page(at: index)?.string?.sourceCleaned, !page.isEmpty else { return nil }
                return Passage(location: "pdf p. \(index + 1)", anchor: "page=\(index + 1)", text: page)
            }
        case .regulation, .page:
            let html = String(decoding: data, as: UTF8.self)
            let tag = codeIsLocal ? "body" : (code == "eu" ? "article" : "main")
            guard let from = html.range(of: "<\(tag)", options: .caseInsensitive),
                  let open = html.range(of: ">", range: from.upperBound..<html.endIndex),
                  let to = html.range(of: "</\(tag)>", options: .caseInsensitive, range: open.upperBound..<html.endIndex)
            else { throw invalid }
            // Tidy drops section anchors and silently discards accented characters without a charset declaration.
            let body = "<html><head><meta charset=\"utf-8\"></head><body>"
                + html[open.upperBound..<to.lowerBound].replacingOccurrences(of: "<section ", with: "<div ")
                    .replacingOccurrences(of: "</section>", with: "</div>") + "</body></html>"
            // Tidy otherwise decodes even explicit UTF-8 metadata as Windows-1252 on macOS.
            let escaped = body.unicodeScalars.reduce(into: "") { result, scalar in
                if scalar.isASCII { result.unicodeScalars.append(scalar) }
                else { result += "&#\(scalar.value);" }
            }
            let doc = try XMLDocument(data: Data(escaped.utf8), options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever])
            guard let root = try doc.nodes(forXPath: codeIsLocal ? "//*[@class='regeling']" : "//body").first else {
                throw invalid
            }
            for extra in try root.nodes(forXPath: ".//script|.//style|.//nav|.//button|.//svg|.//aside|.//*[@class='visuallyhidden']") {
                extra.detach()
            }
            guard Self.text(root).localizedCaseInsensitiveContains(marker) else { throw invalid }
            var passages = [Passage]()
            var heading = title, anchor = "", lines = [String]()
            func append() {
                if !lines.isEmpty { passages.append(Passage(location: heading, anchor: anchor, text: lines.joined(separator: " "))) }
                lines = []
            }
            for node in try root.nodes(forXPath: ".//h1|.//h2|.//h3|.//h4|.//h5|.//h6|.//p[not(ancestor::table or ancestor::li)]|.//table|.//li[not(ancestor::li or ancestor::table)]") {
                let text = Self.text(node)
                if text.isEmpty { continue }
                if code == "mandaat" && text.hasPrefix("Paragraaf ") && text.count < 150 {
                    append()
                    heading = heading.components(separatedBy: " · Paragraaf ").first! + " · " + text
                } else if node.name?.hasPrefix("h") == true {
                    append()
                    heading = text
                    var parent: XMLNode? = node
                    anchor = ""
                    while let item = parent, item !== root {
                        if let id = (item as? XMLElement)?.attribute(forName: "id")?.stringValue {
                            anchor = id
                            break
                        }
                        parent = item.parent
                    }
                } else {
                    lines.append(text)
                }
            }
            append()
            return passages
        }
    }

    var codeIsLocal: Bool { if case .regulation = format { return true }; return false }

    /// Preserve boundaries between cells and paragraphs. XMLNode.stringValue also includes editorial comments.
    private static func text(_ node: XMLNode) -> String {
        var result = ""
        func visit(_ current: XMLNode) {
            if current.kind == .text { result += current.stringValue ?? ""; return }
            guard current.kind == .element else { return }
            let block = ["al", "p", "lid", "lidnr", "label", "kop", "nr", "li", "tr", "td", "th", "br", "entry"].contains(current.name ?? "")
            if block { result += " " }
            for child in current.children ?? [] { visit(child) }
            if block { result += " " }
        }
        visit(node)
        return result.sourceCleaned
    }
}

extension String {
    fileprivate var sourceCleaned: String {
        replacingOccurrences(of: "\u{ad}", with: "").split { $0.isWhitespace || $0 == "\u{7}" }.joined(separator: " ")
    }
}
