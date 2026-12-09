import Foundation

/// One passage before it is stored.
struct KnowledgeChunkDraft: Equatable, Sendable {
    var modality: KnowledgeModality = .text
    var location: KnowledgeLocation
    var speaker: String? = nil
    /// Context such as "Report.pdf › p. 12": embedded and word-searched with the passage, never shown as its text.
    var header: String = ""
    var text: String
    /// Leading characters repeated from the previous passage; dropped when neighbours are merged.
    var overlap = 0
    /// File name under the collection's `media` folder, for picture passages.
    var media: String? = nil
}

/// Cuts extracted text into passages. Sizes are in characters, so the rules hold for any language.
enum KnowledgeChunker {
    struct Section: Equatable, Sendable {
        var location: KnowledgeLocation
        var text: String
    }

    enum Style: Sendable {
        case prose
        /// Rows are never split and the first row travels with every passage.
        case table
        /// Breaks prefer blank lines; no overlap.
        case code
    }

    /// About 300 tokens of prose: the passage size retrieval models are trained on.
    static let target = 1_200
    static let maximum = 1_600
    static let minimum = 200
    static let overlapLimit = 200
    static let tableHeaderLimit = 300

    static func chunks(title: String, sections: [Section], style: Style = .prose) -> [KnowledgeChunkDraft] {
        blocks(from: sections).flatMap { block in
            let tableHeader = style == .table
                ? block.lines.first { $0.contains(where: { !$0.isWhitespace }) }.map { String($0.prefix(tableHeaderLimit)) }
                : nil
            return pack(block, style: style).map { piece in
                var draft = piece
                draft.header = header(title: title, location: piece.location, detail: piece.header.isEmpty ? nil : piece.header)
                if let tableHeader, !piece.text.hasPrefix(tableHeader) { draft.header += "\n" + tableHeader }
                return draft
            }
        }
    }

    /// Transcript turns packed into time windows, each line as "Speaker: text".
    static func chunks(title: String, records: [KnowledgeRecord], window: Double = 120) -> [KnowledgeChunkDraft] {
        var result: [KnowledgeChunkDraft] = []
        var lines: [String] = []
        var speakers: [String] = []
        var start: Double?
        var end: Double?
        var lastSpeaker: String?
        var length = 0

        func flush() {
            guard !lines.isEmpty else { return }
            let location: KnowledgeLocation = start.map { .time(start: $0, end: max(end ?? $0, $0)) } ?? .whole
            let names = speakers.isEmpty ? nil : speakers.joined(separator: ", ")
            result.append(KnowledgeChunkDraft(
                location: location, speaker: names,
                header: header(title: title, location: location, detail: names),
                text: lines.joined(separator: "\n")
            ))
            lines = []; speakers = []; start = nil; end = nil; lastSpeaker = nil; length = 0
        }

        // A turn longer than a passage, such as a transcript without speakers, is cut at its sentences first.
        let turns = records.flatMap { record in
            record.text.count <= maximum ? [record] : split(record.text).map { KnowledgeRecord(text: $0, speaker: record.speaker, start: record.start, end: record.end) }
        }
        for record in turns {
            let text = record.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let tooLong = length + text.count > maximum
            let tooLate = start.map { (record.end ?? record.start ?? $0) - $0 > window } ?? false
            if tooLong || tooLate || (length >= target) { flush() }
            if let speaker = record.speaker, !speaker.isEmpty {
                if !speakers.contains(speaker) { speakers.append(speaker) }
                if speaker == lastSpeaker, let last = lines.popLast() {
                    lines.append(last + " " + text)
                } else {
                    lines.append("\(speaker): \(text)")
                }
                lastSpeaker = speaker
            } else {
                lines.append(text)
                lastSpeaker = nil
            }
            length += text.count + 1
            if start == nil { start = record.start }
            end = record.end ?? record.start ?? end
        }
        flush()
        return result
    }

    static func header(title: String, location: KnowledgeLocation, detail: String? = nil) -> String {
        ([title] + (location == .whole ? [] : [location.label]) + [detail].compactMap { $0 }).joined(separator: " › ")
    }

    // MARK: - Blocks

    /// Text that may be packed together: a run of line-numbered sections, or one page, slide, cell or chapter.
    private struct Block {
        var location: KnowledgeLocation
        /// Line number of the first line, when the source is line-addressed.
        var firstLine: Int?
        var lines: [Substring]
    }

    private static func blocks(from sections: [Section]) -> [Block] {
        var result: [Block] = []
        for section in sections where section.text.contains(where: { !$0.isWhitespace }) {
            let lines = section.text.split(separator: "\n", omittingEmptySubsequences: false)
            if case .lines(let first, _) = section.location {
                // Line ranges are an arbitrary split by the extractor, not a boundary in the text.
                if let last = result.indices.last, let start = result[last].firstLine,
                   start + result[last].lines.count == first {
                    result[last].lines.append(contentsOf: lines)
                } else {
                    result.append(Block(location: section.location, firstLine: first, lines: lines))
                }
            } else {
                result.append(Block(location: section.location, firstLine: nil, lines: lines))
            }
        }
        return result
    }

    // MARK: - Packing

    private static func pack(_ block: Block, style: Style) -> [KnowledgeChunkDraft] {
        var result: [KnowledgeChunkDraft] = []
        var current: [Substring] = []
        var length = 0
        var firstIndex = 0
        var heading: String?
        var startHeading: String?
        var startsAtHeading = false

        func location(from first: Int, to last: Int) -> KnowledgeLocation {
            block.firstLine.map { .lines($0 + first, $0 + last) } ?? block.location
        }

        func flush(endingAt lastIndex: Int) {
            let text = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            current = []; length = 0
            guard !text.isEmpty else { return }
            var draft = KnowledgeChunkDraft(location: location(from: firstIndex, to: lastIndex), header: startHeading ?? "", text: text)
            // A heading is a break in the text itself, so nothing needs carrying over it.
            if style == .prose, !startsAtHeading, let previous = result.last, let tail = lastSentence(of: previous.text) {
                draft.text = tail + "\n" + text
                draft.overlap = tail.count + 1
            }
            result.append(draft)
        }

        for (index, line) in block.lines.enumerated() {
            let isBlank = !line.contains(where: { !$0.isWhitespace })
            if current.isEmpty, isBlank { continue }
            let title = style == .prose ? markdownHeading(line) : nil
            if title != nil, length >= target / 3 { flush(endingAt: index - 1) }
            if let title { heading = title }
            if line.count > maximum {
                flush(endingAt: index - 1)
                for piece in split(String(line)) {
                    result.append(KnowledgeChunkDraft(location: location(from: index, to: index), header: heading ?? "", text: piece))
                }
                continue
            }
            if length + line.count + 1 > maximum { flush(endingAt: index - 1) }
            if current.isEmpty { firstIndex = index; startHeading = heading; startsAtHeading = title != nil }
            current.append(line)
            length += line.count + 1

            let nextIsBlank = index + 1 >= block.lines.count || !block.lines[index + 1].contains(where: { !$0.isWhitespace })
            let goodBreak: Bool = switch style {
            case .prose: endsSentence(line) || nextIsBlank
            case .table: true
            case .code: isBlank || nextIsBlank
            }
            if goodBreak, length >= (style == .code ? target / 2 : target) { flush(endingAt: index) }
        }
        flush(endingAt: block.lines.count - 1)

        // A stub at the end reads better as part of the passage before it.
        if result.count > 1, let last = result.last, last.text.count - last.overlap < minimum {
            let previous = result[result.count - 2]
            let body = String(last.text.dropFirst(last.overlap))
            if previous.text.count + body.count + 1 <= maximum {
                result.removeLast()
                result[result.count - 1].text = previous.text + "\n" + body
                result[result.count - 1].location = merged(previous.location, last.location)
            }
        }
        return result
    }

    private static func merged(_ first: KnowledgeLocation, _ second: KnowledgeLocation) -> KnowledgeLocation {
        if case .lines(let start, _) = first, case .lines(_, let end) = second { return .lines(start, end) }
        return first
    }

    /// The title of a Markdown heading line ("## Results"), or `nil` for any other line.
    private static func markdownHeading(_ line: Substring) -> String? {
        let marks = line.prefix(while: { $0 == "#" })
        let rest = line.dropFirst(marks.count)
        guard (1...6).contains(marks.count), rest.first == " ", line.count <= 120 else { return nil }
        let title = rest.trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? nil : title
    }

    private static func endsSentence(_ line: Substring) -> Bool {
        guard let last = line.last(where: { !$0.isWhitespace }) else { return false }
        return ".!?…:;。！？".contains(last)
    }

    /// The closing sentence of a passage, when it is short enough to repeat.
    private static func lastSentence(of text: String) -> String? {
        var sentence: String?
        text.enumerateSubstrings(in: text.startIndex..., options: [.bySentences, .reverse]) { part, _, _, stop in
            sentence = part?.trimmingCharacters(in: .whitespacesAndNewlines)
            stop = true
        }
        guard let sentence, sentence.count >= 20, sentence.count <= overlapLimit, sentence.count < text.count else { return nil }
        return sentence
    }

    /// One over-long line cut at sentences, then at spaces, then anywhere. Read aloud uses it with smaller pieces.
    static func split(_ line: String, maximum: Int = KnowledgeChunker.maximum) -> [String] {
        var pieces: [String] = []
        var current = ""
        func add(_ part: String) {
            if current.count + part.count > maximum, !current.isEmpty {
                pieces.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            }
            current += part
        }
        line.enumerateSubstrings(in: line.startIndex..., options: [.bySentences]) { sentence, _, _, _ in
            guard let sentence else { return }
            guard sentence.count > maximum else { return add(sentence) }
            for word in sentence.split(separator: " ", omittingEmptySubsequences: false) {
                var rest = Substring(word + " ")
                while rest.count > maximum {
                    add(String(rest.prefix(maximum)))
                    rest = rest.dropFirst(maximum)
                }
                add(String(rest))
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { pieces.append(current.trimmingCharacters(in: .whitespaces)) }
        return pieces
    }
}
