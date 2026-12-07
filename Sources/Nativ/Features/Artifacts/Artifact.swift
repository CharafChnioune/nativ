import Foundation
import NativServerKit
import UniformTypeIdentifiers

enum ArtifactKind: String, CaseIterable, Codable, Identifiable {
    case image
    case video
    case audio
    case document

    var id: String { rawValue }

    var label: String {
        switch self {
        case .image:
            String(localized: "Image")
        case .audio:
            String(localized: "Audio")
        case .video:
            String(localized: "Video")
        case .document:
            String(localized: "Document")
        }
    }

    var pluralLabel: String {
        switch self {
        case .image:
            String(localized: "Images")
        case .audio:
            String(localized: "Audio")
        case .video:
            String(localized: "Videos")
        case .document:
            String(localized: "Documents")
        }
    }

    var systemImage: String {
        switch self {
        case .image:
            "photo"
        case .audio:
            "waveform"
        case .video:
            "film"
        case .document:
            "doc.text"
        }
    }

    static func resolve(mimeType: String, filename: String) -> ArtifactKind {
        let type = UTType(mimeType: mimeType)
            ?? UTType(filenameExtension: (filename as NSString).pathExtension)

        guard let type else {
            return .document
        }

        if type.conforms(to: .image) {
            return .image
        }
        if type.conforms(to: .movie) || type.conforms(to: .video) {
            return .video
        }
        if type.conforms(to: .audio) { return .audio }
        return .document
    }
}

enum ArtifactSource: String, CaseIterable, Codable, Identifiable, Sendable {
    case uploaded
    case generated
    case unknown

    var id: String { rawValue }

    var label: String {
        switch self {
        case .uploaded:
            String(localized: "Uploaded")
        case .generated:
            String(localized: "Generated")
        case .unknown:
            String(localized: "Unknown")
        }
    }

    var systemImage: String {
        switch self {
        case .uploaded:
            "square.and.arrow.up"
        case .generated:
            "sparkles"
        case .unknown:
            "questionmark.circle"
        }
    }
}

struct ArtifactGeneration: Codable, Equatable, Sendable {
    var prompt: String?
    var modelID: String?
    var seed: Int?
    var width: Int?
    var height: Int?
}

struct ArtifactUsage: Codable, Equatable, Hashable, Sendable {
    enum Workspace: String, Codable, Sendable {
        case chat
        case imageGeneration
        case musicGeneration
        case videoGeneration
    }

    let workspace: Workspace
    let sessionID: UUID
    let messageID: UUID?
    let attachmentID: UUID
    var isGenerationOutput: Bool = false
}

struct Artifact: Identifiable, Codable, Equatable {
    let id: UUID
    let kind: ArtifactKind
    var source: ArtifactSource
    let sessionID: UUID
    let messageID: UUID
    let filename: String
    let mimeType: String
    let relativePath: String
    var byteSize: Int
    var createdAt: Date
    let prompt: String?
    let sessionTitle: String
    var workFileURL: URL? = nil
    var workFileRoot: URL? = nil
    var workFileWorktree: ChatGitWorktree? = nil
    var asset: MediaAssetReference? = nil
    var generation: ArtifactGeneration? = nil
    var usages: [ArtifactUsage]? = nil

    var serviceReference: GenerationServiceReference? = nil
    var mediaText: String? = nil

    var locations: [ArtifactUsage] {
        usages ?? [ArtifactUsage(
            workspace: source == .generated ? .imageGeneration : .chat,
            sessionID: sessionID, messageID: messageID, attachmentID: id
        )]
    }

    var validatedWorkFileURL: URL? {
        guard let workFileURL, let workFileRoot else { return nil }
        return ChatWorkFileStore(root: workFileRoot, worktree: workFileWorktree).validatedURL(workFileURL)
    }

    var workspace: ArtifactUsage.Workspace {
        locations.first?.workspace ?? .chat
    }

    var fileExtension: String {
        (filename as NSString).pathExtension.uppercased()
    }

    var typeLabel: String {
        if let type = UTType(mimeType: mimeType), let description = type.localizedDescription {
            return description
        }
        return fileExtension.isEmpty ? kind.label : fileExtension
    }

    var searchText: String {
        [filename, prompt ?? "", mediaText ?? "", generation?.modelID ?? "", typeLabel].joined(separator: " ").lowercased()
    }
}
