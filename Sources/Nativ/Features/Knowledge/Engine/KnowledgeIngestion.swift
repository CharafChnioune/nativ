import CryptoKit
import Foundation
import PDFKit
import UniformTypeIdentifiers

/// Turns one file into passages. It reads the file where it is and never changes it.
struct KnowledgeIngestion: Sendable {
    /// Speech in a WAV file as timed text, by a multilingual speech model. Without it, audio cannot be
    /// read and a video is indexed by its pictures only.
    var transcribe: (@Sendable (Data) async throws -> [KnowledgeRecord])? = nil

    static let maximumDocumentBytes: Int64 = 200 << 20
    static let maximumMediaBytes: Int64 = 4 << 30
    /// A page or picture with fewer letters than this is kept as a picture; with more, its text is indexed as text.
    static let sparseText = 200
    static let maximumPicturePages = 300

    struct Output: Sendable {
        var drafts: [KnowledgeChunkDraft] = []
        var characters = 0
        /// Why the result is partial, such as "no_speech_model". Empty when it is complete.
        var note = ""
    }

    /// Short, stable reasons a file could not be read. The interface turns them into sentences.
    enum Failure: String, Error {
        case missing, unsupported, empty, password, unreadable
        case tooLarge = "too_large"
        case noSpeechModel = "no_speech_model"
    }

    func read(_ source: KnowledgeSource, mediaDirectory: URL) async throws -> Output {
        guard let url = source.fileURL, let size = Self.attributes(ofFileAt: url)?.size else { throw Failure.missing }
        let isMedia = source.kind == .audio || source.kind == .video
        guard size <= (isMedia ? Self.maximumMediaBytes : Self.maximumDocumentBytes) else { throw Failure.tooLarge }
        do {
            switch source.kind {
            case .image: return try await readImage(url, title: source.title, mediaDirectory: mediaDirectory)
            case .audio: return try await readAudio(url, title: source.title)
            case .video: return try await readVideo(url, title: source.title, mediaDirectory: mediaDirectory)
            case .document, .web, .records: return try await readDocument(url, title: source.title, mediaDirectory: mediaDirectory)
            }
        } catch let error as Failure {
            throw error
        } catch let error as KnowledgeServerError {
            throw error  // The caller waits for the server; the file itself is fine.
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.unreadable
        }
    }

    // MARK: - What a file is

    static func kind(ofFileAt url: URL) -> KnowledgeSourceKind {
        let fileExtension = url.pathExtension.lowercased()
        // ".ts" is TypeScript far more often than a video stream, and ".svg" is text that happens to draw.
        guard ChatDocumentFormat.forFileExtension(fileExtension) == nil, !["ts", "svg"].contains(fileExtension),
              let type = UTType(filenameExtension: fileExtension) else { return .document }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .audio) { return .audio }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
        return .document
    }

    /// Size and modification time: enough to notice that a file changed without reading it.
    static func stamp(ofFileAt url: URL) -> String? {
        attributes(ofFileAt: url).map { "\($0.size)-\(Int64($0.modified.timeIntervalSince1970 * 1_000))" }
    }

    /// Asked from the file system every time: a `URL` remembers the size and date it saw first.
    private static func attributes(ofFileAt url: URL) -> (size: Int64, modified: Date)? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber else { return nil }
        return (size.int64Value, attributes[.modificationDate] as? Date ?? .distantPast)
    }

    static func stamp(of text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether a file of unknown type holds text. The text reader itself accepts nearly any bytes as some
    /// encoding, which is fine for a file a person picked and wrong for every file in a folder.
    static func looksLikeText(_ data: Data) -> Bool {
        let head = data.prefix(8_192)
        guard !head.isEmpty else { return false }
        // UTF-16 and UTF-32 are taken on their byte-order mark; without one their zero bytes mean "binary".
        if head.starts(with: [0xFF, 0xFE]) || head.starts(with: [0xFE, 0xFF]) { return true }
        return !head.contains { $0 < 0x09 || (0x0E...0x1F).contains($0) && $0 != 0x1B }
    }

    // MARK: - Documents

    private func readDocument(_ url: URL, title: String, mediaDirectory: URL) async throws -> Output {
        let fileExtension = url.pathExtension.lowercased()
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { throw Failure.unreadable }
        // Anything without a known format is read as text, if text is what it holds.
        let known = ChatDocumentFormat.forFileExtension(fileExtension)
        guard known != nil || Self.looksLikeText(data) else { throw Failure.unsupported }
        let format = known ?? .plainText
        var sections: [KnowledgeChunker.Section] = []
        do {
            let content = try await DocumentTextExtractionRouter().extract(
                data: data, filename: url.lastPathComponent, mimeType: "", format: format)
            sections = content.sections.map { KnowledgeChunker.Section(location: Self.location($0.location), text: $0.text) }
        } catch DocumentTextExtractionError.passwordProtected {
            throw Failure.password
        } catch DocumentTextExtractionError.noExtractableText where format == .pdf {
            // Every page is a picture; they are read below.
        } catch DocumentTextExtractionError.noExtractableText, DocumentTextExtractionError.emptyData {
            throw Failure.empty
        } catch is DocumentTextExtractionError {
            throw Failure.unsupported
        }
        var pictures: [KnowledgeChunkDraft] = []
        if format == .pdf {
            (sections, pictures) = try await readSparsePages(of: url, sections: sections, title: title, mediaDirectory: mediaDirectory)
        }
        let drafts = KnowledgeChunker.chunks(title: title, sections: sections, style: Self.style(for: format, fileExtension: fileExtension))
        guard !drafts.isEmpty || !pictures.isEmpty else { throw Failure.empty }
        return Output(drafts: drafts + pictures, characters: sections.reduce(0) { $0 + $1.text.count })
    }

    /// The pages of a PDF that carry little or no text are scans, figures or photos: their text is
    /// recognised and the page itself is kept as a picture.
    private func readSparsePages(
        of url: URL, sections: [KnowledgeChunker.Section], title: String, mediaDirectory: URL
    ) async throws -> ([KnowledgeChunker.Section], [KnowledgeChunkDraft]) {
        guard let document = PDFDocument(url: url), document.pageCount > 0 else { return (sections, []) }
        var texts: [Int: String] = [:]
        for section in sections {
            if case .page(let number) = section.location { texts[number] = section.text }
        }
        var pictures: [KnowledgeChunkDraft] = []
        for number in 1...document.pageCount where pictures.count < Self.maximumPicturePages {
            let layer = texts[number] ?? ""
            guard Self.letters(in: layer) < Self.sparseText else { continue }
            try Task.checkCancellation()
            guard let page = document.page(at: number - 1), let image = KnowledgeMedia.render(page, side: KnowledgeMedia.pageSide) else { continue }
            let recognised = await KnowledgeMedia.recognizeText(in: image)
            let text = recognised.count > layer.count ? recognised : layer
            // An empty page is not worth a picture.
            guard !text.isEmpty || KnowledgeMedia.averageHash(of: image) != 0 else { continue }
            let (asText, withPicture) = Self.split(text)
            texts[number] = asText
            pictures.append(try Self.picture(image, location: .page(number), title: title, text: withPicture, in: mediaDirectory))
        }
        return (texts.keys.sorted().map { KnowledgeChunker.Section(location: .page($0), text: texts[$0] ?? "") }, pictures)
    }

    // MARK: - Pictures, sound and video

    private func readImage(_ url: URL, title: String, mediaDirectory: URL) async throws -> Output {
        guard let detailed = KnowledgeMedia.image(at: url, side: KnowledgeMedia.pageSide) else { throw Failure.unsupported }
        let (asText, withPicture) = Self.split(await KnowledgeMedia.recognizeText(in: detailed))
        // A photo needs less detail than a picture of text.
        let stored = asText == nil ? KnowledgeMedia.image(at: url, side: KnowledgeMedia.pictureSide) ?? detailed : detailed
        var drafts = asText.map { KnowledgeChunker.chunks(title: title, sections: [.init(location: .whole, text: $0)]) } ?? []
        drafts.append(try Self.picture(stored, location: .whole, title: title, text: withPicture, in: mediaDirectory))
        return Output(drafts: drafts, characters: (asText ?? withPicture).count)
    }

    private func readAudio(_ url: URL, title: String) async throws -> Output {
        guard let transcribe else { throw Failure.noSpeechModel }
        let records = try await records(of: url, with: transcribe)
        let drafts = KnowledgeChunker.chunks(title: title, records: records)
        guard !drafts.isEmpty else { throw Failure.empty }
        return Output(drafts: drafts, characters: records.reduce(0) { $0 + $1.text.count })
    }

    private func readVideo(_ url: URL, title: String, mediaDirectory: URL) async throws -> Output {
        var output = Output()
        // Speech first: it is the part that can make the caller wait for the server, and until then nothing is on disk.
        if let transcribe {
            let records = try await records(of: url, with: transcribe)
            output.drafts = KnowledgeChunker.chunks(title: title, records: records)
            output.characters = records.reduce(0) { $0 + $1.text.count }
        } else if await KnowledgeMedia.hasSound(url) {
            output.note = Failure.noSpeechModel.rawValue
        }
        for frame in try await KnowledgeMedia.frames(ofVideoAt: url) {
            try Task.checkCancellation()
            let text = await KnowledgeMedia.recognizeText(in: frame.image)
            output.drafts.append(try Self.picture(
                frame.image, location: .time(start: frame.time, end: frame.time), title: title, text: text, in: mediaDirectory))
            output.characters += text.count
        }
        guard !output.drafts.isEmpty else { throw Failure.empty }
        return output
    }

    private func records(of url: URL, with transcribe: @Sendable (Data) async throws -> [KnowledgeRecord]) async throws -> [KnowledgeRecord] {
        var records: [KnowledgeRecord] = []
        _ = try await KnowledgeMedia.forEachAudioWindow(ofFileAt: url) { start, wav in
            for var record in try await transcribe(wav) {
                // A piece without times still belongs to its window.
                record.end = record.end.map { $0 + start } ?? (record.start == nil ? start + KnowledgeMedia.audioWindow : nil)
                record.start = (record.start ?? 0) + start
                records.append(record)
            }
        }
        return records
    }

    // MARK: - Helpers

    private static func picture(
        _ image: CGImage, location: KnowledgeLocation, title: String, text: String, in mediaDirectory: URL
    ) throws -> KnowledgeChunkDraft {
        let name = UUID().uuidString + ".jpg"
        try KnowledgeMedia.writeJPEG(image, to: mediaDirectory.appendingPathComponent(name))
        return KnowledgeChunkDraft(
            modality: .image, location: location, header: KnowledgeChunker.header(title: title, location: location), text: text, media: name)
    }

    /// Text recognised in a picture goes one of two ways: enough of it is indexed as text of its own,
    /// a few words stay with the picture. Never both, or every word would be found twice.
    private static func split(_ text: String) -> (asText: String?, withPicture: String) {
        letters(in: text) >= sparseText ? (text, "") : (nil, text)
    }

    private static func letters(in text: String) -> Int {
        text.reduce(0) { $1.isWhitespace ? $0 : $0 + 1 }
    }

    private static func location(_ location: ExtractedDocumentLocation) -> KnowledgeLocation {
        switch location {
        case .page(let number): .page(number)
        case .slide(let number): .slide(number)
        case .lines(let first, let last): .lines(first, last)
        case .named(let name): .named(name)
        }
    }

    private static func style(for format: ChatDocumentFormat, fileExtension: String) -> KnowledgeChunker.Style {
        switch format {
        case .csv, .spreadsheet: return .table
        case .notebook: return .code
        case .openDocument: return fileExtension == "ods" ? .table : .prose
        case .plainText:
            if fileExtension == "tsv" { return .table }
            // In these a line that starts with "#" is a comment, not a heading.
            if ["toml", "ini", "cfg", "conf", "env", "properties", "gradle", "tf", "sql"].contains(fileExtension) { return .code }
            guard let type = UTType(filenameExtension: fileExtension) else { return .prose }
            let structured: [UTType] = [.sourceCode, .script, .json, .xml, .yaml, .propertyList]
            return structured.contains { type.conforms(to: $0) } ? .code : .prose
        case .pdf, .richText, .wordProcessing, .presentation, .ebook: return .prose
        }
    }
}
