import CryptoKit
import Foundation
import NativServerKit
import PDFKit

/// Copy only the verified contents of an existing project file. A path in
/// terminal output, a message or a generated report is never sufficient.
enum StudioFileDelivery {
    static let name = "studio_deliver"
    static let definition = MLXChatToolDefinition(function: .init(
        name: name,
        description: "Deliver a file inside the approved project. Supply SHA-256 from the build or export. For PDFs supply the expected text too. Never upload an executable or a secret.",
        parameters: .object([
            "type": .string("object"), "additionalProperties": .bool(false),
            "properties": .object([
                "path": .object(["type": .string("string")]),
                "sha256": .object(["type": .string("string")]),
                "pdf_text": .object(["type": .string("string")])
            ]),
            "required": .array([.string("path"), .string("sha256")])
        ])))

    struct Snapshot {
        let data: Data
        let name: String
        let fingerprint: String
        let pages: Int?
    }

    static func check(_ args: String, root: String?) async throws -> Snapshot {
        guard let fields = try? JSONDecoder().decode([String: String].self, from: Data(args.utf8)),
              Set(fields.keys).isSubset(of: ["path", "sha256", "pdf_text"]),
              let path = fields["path"], let expected = fields["sha256"], expected.count == 64 else {
            throw StudioProblem("Lever een bestand met de SHA-256 uit de bouw- of exportstap.")
        }
        let policy = try FileReadAccessPolicy(rootPath: root)
        let file = try policy.resolve(path: path).url
        let ext = file.pathExtension.lowercased()
        guard StudioFile.validName(file.lastPathComponent),
              ["md", "txt", "json", "csv", "swift", "pdf", "jpg", "jpeg", "png", "mp4", "wav", "m4a"].contains(ext)
        else { throw StudioProblem("Kies een ondersteund projectbestand.") }
        let read = try await SafeLocalFileReader().read(url: SafeLocalFileReader.systemAliasURL(file))
        let digest = SHA256.hash(data: read.data).map { String(format: "%02x", $0) }.joined()
        guard !read.data.isEmpty, digest == expected.lowercased(),
              try policy.resolve(path: path).url == file else {
            throw StudioProblem("Het bestand ontbreekt of de berekende SHA-256 wijkt af.")
        }
        var pages: Int?
        if ext == "pdf" {
            guard let text = fields["pdf_text"], !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let pdf = PDFDocument(data: read.data), pdf.pageCount > 0, !pdf.isLocked,
                  pdf.string?.contains(text) == true else {
                throw StudioProblem("De PDF bevat de gevraagde tekst niet.")
            }
            pages = pdf.pageCount
        } else if fields["pdf_text"] != nil {
            throw StudioProblem("Controleer de tekst van een PDF-bestand.")
        }
        return Snapshot(data: read.data, name: file.lastPathComponent, fingerprint: digest, pages: pages)
    }
}

extension StudioStore {
    func deliverProjectFile(_ args: String, root: String?, runID: UUID, nodeID: UUID,
                            markDispatch: () throws -> Void) async throws -> StudioToolReceipt {
        let checked = try await StudioFileDelivery.check(args, root: root)
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = SafeLocalFileReader.systemAliasURL(directory).appendingPathComponent(checked.name)
        try checked.data.write(to: file, options: .withoutOverwriting)
        try markDispatch()
        let entry = try await publishFile(file, runID: runID, nodeID: nodeID, final: true)
        guard entry.digest == checked.fingerprint else { throw StudioProblem("Controle van de levering mislukt.") }
        let proof = checked.pages.map { " · \($0) pagina’s · tekst gecontroleerd" } ?? ""
        return StudioToolReceipt(entry.name + " · SHA-256 " + checked.fingerprint + proof)
    }
}
