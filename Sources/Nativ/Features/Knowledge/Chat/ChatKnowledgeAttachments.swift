import Foundation
import UniformTypeIdentifiers

/// Sound and video in a chat. They never go to the model as they are: their speech and pictures are searched.
enum ChatAttachmentMediaKind: Equatable, Sendable {
    case audio
    case video

    init?(_ type: UTType?) {
        guard let type else { return nil }
        if type.conforms(to: .audio) {
            self = .audio
        } else if type.conforms(to: .movie) || type.conforms(to: .video) {
            self = .video
        } else {
            return nil
        }
    }
}

enum ChatKnowledgeAttachments {
    /// A chat keeps its own copy of every attachment. Larger recordings belong in a library, where the
    /// file stays where it is.
    static let maximumMediaBytes = 2 << 30

    /// The attachment for a sound or video file, made without holding the file in memory; `nil` for any other file.
    /// A recording over the limit comes back without content, which `validation(for:)` then explains.
    static func mediaAttachment(at url: URL, mediaStore: MediaAssetStore = .shared) throws -> ChatImageAttachment? {
        let type = UTType(filenameExtension: url.pathExtension)
        let mimeType = type?.preferredMIMEType ?? "application/octet-stream"
        let empty = ChatImageAttachment(filename: url.lastPathComponent, mimeType: mimeType, base64Data: "")
        guard case .media = empty.chatAttachmentKind else { return nil }
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size <= maximumMediaBytes else { return empty }
        let id = UUID()
        let asset = try mediaStore.store(
            try Data(contentsOf: url, options: .mappedIfSafe), id: id, mimeType: mimeType, filename: url.lastPathComponent)
        return ChatImageAttachment(id: id, filename: url.lastPathComponent, mimeType: mimeType, asset: asset, origin: .uploaded)
    }

    static func validation(for attachment: ChatImageAttachment) -> ChatAttachmentValidation {
        guard attachment.assetFileURL != nil else {
            return .blocked(message: String(localized: "“\(attachment.filename)” is larger than 2 GB. Add it to a library on the Knowledge page instead: there the file stays where it is."))
        }
        return .ready
    }

    /// A PDF without a text layer is a scan. It used to be refused; now its pages are read as pictures.
    static func isSearchable(_ error: DocumentTextExtractionError, format: ChatDocumentFormat) -> Bool {
        error == .noExtractableText && format == .pdf
    }
}
