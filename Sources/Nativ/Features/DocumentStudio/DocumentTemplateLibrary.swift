import Foundation
import Observation

/// The uploaded templates and the documents made from them, kept in the app's own folder.
///
/// A document keeps a copy of its template, so removing a template leaves the documents made from it whole.
@MainActor
@Observable
final class DocumentTemplateLibrary {
    private struct Payload: Codable {
        static let currentVersion = 1
        var version = currentVersion
        var templates: [DocumentTemplate]

        init(templates: [DocumentTemplate]) { self.templates = templates }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decode(Int.self, forKey: .version)
            guard version == Self.currentVersion else {
                throw DecodingError.dataCorruptedError(
                    forKey: .version, in: container, debugDescription: "Unsupported template library version.")
            }
            templates = try container.decode([DocumentTemplate].self, forKey: .templates)
        }
    }

    private(set) var templates: [DocumentTemplate] = []
    private(set) var documents: [DocumentDraft] = []
    private(set) var lastErrorMessage: String?

    private let root: URL
    private let fileManager: FileManager
    /// False after the list of templates could not be read: writing then would lose what is on disk.
    private var permitsWrites = true

    private var indexURL: URL { root.appendingPathComponent("Templates.json") }
    private var templatesURL: URL { root.appendingPathComponent("Templates", isDirectory: true) }
    private var documentsURL: URL { root.appendingPathComponent("Documents", isDirectory: true) }

    init(root: URL? = nil, fileManager: FileManager = .default) {
        self.root = root ?? Self.defaultRoot(fileManager: fileManager)
        self.fileManager = fileManager
        reload()
    }

    func reload() {
        lastErrorMessage = nil
        permitsWrites = true
        templates = []
        if fileManager.fileExists(atPath: indexURL.path) {
            do {
                templates = try JSONDecoder().decode(Payload.self, from: Data(contentsOf: indexURL)).templates
            } catch {
                permitsWrites = false
                lastErrorMessage = String(localized: "The saved templates could not be read: \(error.localizedDescription)")
            }
        }
        let folders = (try? fileManager.contentsOfDirectory(at: documentsURL, includingPropertiesForKeys: nil)) ?? []
        documents = folders.compactMap { folder in
            (try? Data(contentsOf: folder.appendingPathComponent("draft.json")))
                .flatMap { try? JSONDecoder().decode(DocumentDraft.self, from: $0) }
        }.sorted { $0.updatedAt > $1.updatedAt }
    }

    // MARK: Templates

    /// Copies an empty template into the library and reads what it asks for.
    @discardableResult
    func addTemplate(from url: URL, name: String? = nil) throws -> DocumentTemplate {
        guard let format = DocumentTemplate.Format(templateExtension: url.pathExtension) else {
            if ["xls", "xlt"].contains(url.pathExtension.lowercased()) {
                throw DocumentProblem(String(localized: "This is an old Excel file. Open it in Excel and save it as .xlsx or .xltx first."))
            }
            throw DocumentProblem(
                String(localized: "Choose a Word, PowerPoint or Excel template (.docx, .dotx, .pptx, .potx, .xlsx, .xltx or .xlsm)."))
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // Asked before the file is read: nothing larger than an Office file can be is taken into memory.
        guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= 50 * 1_024 * 1_024 else {
            throw DocumentTextExtractionError.archiveTooLarge
        }
        let data = try Data(contentsOf: url)
        let outline =
            switch format {
            case .word: try WordTemplate.outline(of: data)
            case .powerPoint: try PowerPointTemplate.outline(of: data)
            case .excel, .excelMacro: try ExcelTemplate.outline(of: data)
            // Built in: no file is ever added as one.
            case .questionnaire: TemplateOutline()
            }
        let id = UUID()
        let template = DocumentTemplate(
            id: id,
            name: Self.displayName(name ?? url.deletingPathExtension().lastPathComponent),
            fileName: "\(id.uuidString).\(url.pathExtension.lowercased())",
            format: format, addedAt: Date(), outline: outline)
        try requireWritable()
        try fileManager.createDirectory(at: templatesURL, withIntermediateDirectories: true)
        try data.write(to: templatesURL.appendingPathComponent(template.fileName), options: .atomic)
        do {
            try persist(templates + [template])
        } catch {
            try? fileManager.removeItem(at: templatesURL.appendingPathComponent(template.fileName))
            throw error
        }
        return template
    }

    func deleteTemplate(id: UUID) throws {
        guard let template = templates.first(where: { $0.id == id }) else { return }
        try persist(templates.filter { $0.id != id })
        try? fileManager.removeItem(at: templatesURL.appendingPathComponent(template.fileName))
    }

    // MARK: Documents

    @discardableResult
    func createDocument(templateID: UUID, title: String) throws -> DocumentDraft {
        let isQuestionnaire = templateID == DocumentTemplate.questionnaire.id
        guard let template = isQuestionnaire ? DocumentTemplate.questionnaire : templates.first(where: { $0.id == templateID }) else {
            throw DocumentProblem(String(localized: "This template is no longer in the library."))
        }
        let draft = DocumentDraft(template: template, title: Self.displayName(title))
        let folder = documentsURL.appendingPathComponent(draft.id.uuidString, isDirectory: true)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        if !isQuestionnaire {
            try fileManager.copyItem(
                at: templatesURL.appendingPathComponent(template.fileName), to: Self.templateCopy(in: folder, format: template.format))
        }
        try save(draft)
        return draft
    }

    func save(_ draft: DocumentDraft) throws {
        let folder = documentsURL.appendingPathComponent(draft.id.uuidString, isDirectory: true)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(draft).write(to: folder.appendingPathComponent("draft.json"), options: .atomic)
        documents.removeAll { $0.id == draft.id }
        documents.insert(draft, at: 0)
    }

    func deleteDocument(id: UUID) throws {
        try fileManager.removeItem(at: documentsURL.appendingPathComponent(id.uuidString, isDirectory: true))
        documents.removeAll { $0.id == id }
    }

    /// The document's own copy of its template.
    func templateData(for draft: DocumentDraft) throws -> Data {
        let folder = documentsURL.appendingPathComponent(draft.id.uuidString, isDirectory: true)
        return try Data(contentsOf: Self.templateCopy(in: folder, format: draft.format))
    }

    // MARK: Storage

    private static func templateCopy(in folder: URL, format: DocumentTemplate.Format) -> URL {
        folder.appendingPathComponent("template.\(format.fileExtension)")
    }

    private static func displayName(_ name: String) -> String {
        let cleaned = name.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? String(localized: "Untitled") : String(cleaned.prefix(120))
    }

    private func requireWritable() throws {
        guard permitsWrites else {
            throw DocumentProblem(String(localized: "The saved templates could not be read, so nothing is changed."))
        }
    }

    private func persist(_ templates: [DocumentTemplate]) throws {
        try requireWritable()
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(Payload(templates: templates)).write(to: indexURL, options: .atomic)
        self.templates = templates
    }

    private static func defaultRoot(fileManager: FileManager) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent(NativBuildIdentity.applicationSupportDirectoryName, isDirectory: true)
            .appendingPathComponent("DocumentStudio", isDirectory: true)
    }
}

extension DocumentTemplate {
    /// Built into the app: a questionnaire has no file of its own, the agents make its parts.
    static let questionnaire = DocumentTemplate(
        id: UUID(uuidString: "6E0B7A52-2F4C-4C4B-9D7A-0F0A5C3B9E11")!,
        name: String(localized: "Questionnaire for Forms"), fileName: "", format: .questionnaire,
        addedAt: Date(timeIntervalSince1970: 0), outline: TemplateOutline())
}
