import CoreGraphics
import Foundation

// The screen fallback: when a meeting window cannot be read through accessibility,
// a picture of that window still shows a ring around whoever speaks and a name
// label on every tile. Everything here is pure; the pixels come from `MeetingWindowOCR`.

/// A small copy of the meeting window's pixels: RGBA, 8 bits per channel, rows from the top.
struct MeetingBitmap: Sendable {
    let width: Int
    let height: Int
    let pixels: [UInt8]

    init?(width: Int, height: Int, pixels: [UInt8]) {
        guard width > 0, height > 0, pixels.count == width * height * 4 else { return nil }
        self.width = width
        self.height = height
        self.pixels = pixels
    }
}

/// Finds the thin, strongly coloured rectangular outline meeting apps draw around the
/// speaking participant. No per-app colours: any saturated hue counts, and filled
/// shapes (buttons, slides, avatars) are rejected by their interior.
enum MeetingHighlightDetector {
    struct Options: Sendable {
        var minimumSaturation = 0.33
        var minimumBrightness = 0.45
        var hueBuckets = 12
        /// Each side of the outline, as a share of the window's width or height.
        var minimumSide = 0.12
        var minimumArea = 0.04
        var minimumEdgeCoverage = 0.7
        var maximumInteriorFill = 0.15
    }

    private struct Bar {
        var top: Int
        var bottom: Int
        var left: Int
        var right: Int
        var width: Int { right - left + 1 }
    }

    /// Outlines in unit coordinates with the origin at the top left, largest first.
    static func frames(in bitmap: MeetingBitmap, options: Options = .init()) -> [CGRect] {
        let width = bitmap.width, height = bitmap.height
        // Hue bucket per pixel, or -1 for greys, dark and pale pixels.
        var bucket = [Int8](repeating: -1, count: width * height)
        var counts = [Int](repeating: 0, count: options.hueBuckets)
        bitmap.pixels.withUnsafeBufferPointer { pixels in
            for index in 0..<(width * height) {
                let red = Double(pixels[index * 4]), green = Double(pixels[index * 4 + 1]), blue = Double(pixels[index * 4 + 2])
                let high = max(red, green, blue), low = min(red, green, blue)
                guard high > 0, high / 255 >= options.minimumBrightness, (high - low) / high >= options.minimumSaturation else { continue }
                var hue: Double
                if high == red {
                    hue = (green - blue) / (high - low)
                } else if high == green {
                    hue = 2 + (blue - red) / (high - low)
                } else {
                    hue = 4 + (red - green) / (high - low)
                }
                hue = (hue / 6).truncatingRemainder(dividingBy: 1)
                if hue < 0 { hue += 1 }
                let value = min(options.hueBuckets - 1, Int(hue * Double(options.hueBuckets)))
                bucket[index] = Int8(value)
                counts[value] += 1
            }
        }
        let minimumWidth = max(8, Int(Double(width) * options.minimumSide))
        let minimumHeight = max(8, Int(Double(height) * options.minimumSide))
        var found: [CGRect] = []
        for hue in 0..<options.hueBuckets where counts[hue] >= 2 * (minimumWidth + minimumHeight) {
            let wanted = Int8(hue)
            func isSet(_ x: Int, _ y: Int) -> Bool {
                x >= 0 && y >= 0 && x < width && y < height && bucket[y * width + x] == wanted
            }
            // Long horizontal runs, merged over neighbouring rows, are candidate top and bottom edges.
            var bars: [Bar] = []
            for y in 0..<height {
                var x = 0
                while x < width {
                    guard isSet(x, y) else {
                        x += 1
                        continue
                    }
                    var end = x, gap = 0
                    var cursor = x + 1
                    while cursor < width, gap <= 2 {
                        if isSet(cursor, y) {
                            end = cursor
                            gap = 0
                        } else {
                            gap += 1
                        }
                        cursor += 1
                    }
                    if end - x + 1 >= minimumWidth {
                        if let index = bars.indices.last(where: { bars[$0].bottom >= y - 1
                            && min(bars[$0].right, end) - max(bars[$0].left, x) >= (min(bars[$0].width, end - x + 1) * 8) / 10 }) {
                            bars[index].bottom = y
                            bars[index].left = min(bars[index].left, x)
                            bars[index].right = max(bars[index].right, end)
                        } else {
                            bars.append(Bar(top: y, bottom: y, left: x, right: end))
                        }
                    }
                    x = end + 1
                }
            }
            // A bar thicker than a line is a filled shape, not an edge.
            bars.removeAll { $0.bottom - $0.top + 1 > max(6, height / 40) }
            for (index, top) in bars.enumerated() {
                for bottom in bars[(index + 1)...] where bottom.top - top.bottom >= minimumHeight {
                    let left = max(top.left, bottom.left), right = min(top.right, bottom.right)
                    guard right - left + 1 >= (max(top.width, bottom.width) * 8) / 10 else { continue }
                    let rows = (top.bottom + 1)..<bottom.top
                    // Rounded corners shorten the top and bottom edges, so the sides lie a little further out.
                    let corner = max(3, width / 25)
                    func edgeCoverage(_ columns: ClosedRange<Int>) -> Double {
                        let hits = rows.filter { y in columns.contains { isSet($0, y) } }.count
                        return Double(hits) / Double(rows.count)
                    }
                    guard edgeCoverage((left - corner)...(left + 3)) >= options.minimumEdgeCoverage,
                          edgeCoverage((right - 3)...(right + corner)) >= options.minimumEdgeCoverage else { continue }
                    let insetX = max(4, (right - left) / 12), insetY = max(4, (bottom.top - top.bottom) / 12)
                    var inside = 0, filled = 0
                    for y in stride(from: top.bottom + insetY, to: bottom.top - insetY, by: 2) {
                        for x in stride(from: left + insetX, to: right - insetX, by: 2) {
                            inside += 1
                            if isSet(x, y) { filled += 1 }
                        }
                    }
                    guard inside > 0, Double(filled) / Double(inside) <= options.maximumInteriorFill else { continue }
                    let rect = CGRect(x: Double(left) / Double(width), y: Double(top.top) / Double(height),
                                      width: Double(right - left + 1) / Double(width),
                                      height: Double(bottom.bottom - top.top + 1) / Double(height))
                    guard rect.width * rect.height >= options.minimumArea else { continue }
                    found.append(rect)
                    break   // the nearest matching bottom edge closes this outline
                }
            }
        }
        // The same outline can be seen in two neighbouring hue buckets.
        var result: [CGRect] = []
        for rect in found.sorted(by: { $0.width * $0.height > $1.width * $1.height }) {
            let duplicate = result.contains { other in
                let overlap = other.intersection(rect)
                return !overlap.isNull && overlap.width * overlap.height >= 0.6 * rect.width * rect.height
            }
            if !duplicate { result.append(rect) }
        }
        return result
    }
}

/// One piece of recognised text and where it was, in unit coordinates from the top left.
struct MeetingOCRText: Equatable, Sendable {
    var text: String
    var box: CGRect
}

/// Keeps track of the name labels seen on participant tiles. A label only counts once
/// it has stayed in place for a while, which filters out chat, slides and toolbars.
struct MeetingOCRRoster: Sendable {
    struct Options: Sendable {
        var stablePasses = 3
        var stableSeconds = 10.0
        var maximumDrift = 0.06
        var forgetAfter = 30.0
    }

    private struct Label: Sendable {
        var name: String
        var box: CGRect
        var first: Double
        var last: Double
        var passes: Int
        var known: Bool
    }

    private var labels: [String: Label] = [:]
    private let options: Options

    init(options: Options = .init()) {
        self.options = options
    }

    private static let particles: Set<String> = ["van", "de", "der", "den", "ten", "ter", "te", "het", "'t", "op",
                                                 "la", "le", "el", "al", "bin", "von", "du", "da", "di", "dos", "y"]
    private static let interfaceWords: Set<String> = [
        "mute", "unmute", "share", "chat", "people", "participants", "leave", "camera", "mic", "microphone", "more",
        "raise", "react", "view", "record", "recording", "captions", "settings", "join", "meeting", "present", "stop",
        "start", "video", "audio", "you", "guest", "host", "me", "apps", "rooms", "notes", "whiteboard", "reactions",
        "raise hand", "stop video", "start video", "share screen", "end", "security", "gallery", "speaker", "live",
        "dempen", "dempen opheffen", "delen", "deelnemers", "personen", "verlaten", "meer", "weergave", "opnemen",
        "ondertiteling", "instellingen", "deelnemen", "vergadering", "presenteren", "stoppen", "starten", "jij",
        "gast", "organisator", "hand opsteken", "scherm delen", "beeindigen", "galerie", "spreker", "reageren",
        "notities", "microfoon", "gesprek", "nu deelnemen",
    ]

    /// Stricter than a display name from an accessibility tree: OCR also returns every word on a slide.
    static func looksLikeName(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (3...40).contains(trimmed.count), !trimmed.contains(where: \.isNumber),
              trimmed.contains(where: \.isLowercase),
              !interfaceWords.contains(MeetingStrings.folded(trimmed)) else { return false }
        let words = trimmed.split(separator: " ")
        guard (1...4).contains(words.count) else { return false }
        return words.allSatisfy { word in
            particles.contains(word.lowercased())
                || (word.first?.isUppercase == true && word.allSatisfy { $0.isLetter || $0 == "-" || $0 == "'" || $0 == "." })
        } && words.contains { $0.first?.isUppercase == true }
    }

    mutating func update(_ texts: [MeetingOCRText], at time: Double, knownNames: [String] = []) {
        labels = labels.filter { time - $0.value.last <= options.forgetAfter }
        for item in texts {
            guard let name = MeetingNameNormalizer.normalize(item.text), name.kind == .person else { continue }
            let known = MeetingNameNormalizer.resolve(name.name, among: knownNames)
            guard known != nil || Self.looksLikeName(name.name) else { continue }
            let shown = known ?? name.name
            let key = MeetingNameNormalizer.key(shown)
            if var label = labels[key], abs(label.box.midX - item.box.midX) <= options.maximumDrift,
               abs(label.box.midY - item.box.midY) <= options.maximumDrift {
                label.box = item.box
                label.last = time
                label.passes += 1
                labels[key] = label
            } else {
                // New, or the tiles were rearranged: it has to settle again.
                labels[key] = Label(name: shown, box: item.box, first: time, last: time, passes: 1, known: known != nil)
            }
        }
    }

    private func isStable(_ label: Label) -> Bool {
        label.known || (label.passes >= options.stablePasses && label.last - label.first >= options.stableSeconds)
    }

    /// Names that have settled, in reading order.
    var names: [String] {
        labels.values.filter(isStable).sorted { ($0.box.minY, $0.box.minX) < ($1.box.minY, $1.box.minX) }.map(\.name)
    }

    /// The one settled name inside an outline; nil when there are none or several.
    func speaker(in frame: CGRect) -> String? {
        let area = frame.insetBy(dx: -0.02, dy: -0.02)
        let inside = labels.values.filter { isStable($0) && area.contains(CGPoint(x: $0.box.midX, y: $0.box.midY)) }
        return inside.count == 1 ? inside[0].name : nil
    }
}

enum MeetingWindowGeometry {
    /// How much of a window other windows hide, by sampling a 16 by 16 grid.
    static func coveredFraction(of window: CGRect, by others: [CGRect]) -> Double {
        guard window.width > 0, window.height > 0 else { return 1 }
        var covered = 0
        for row in 0..<16 {
            for column in 0..<16 {
                let point = CGPoint(x: window.minX + (Double(column) + 0.5) / 16 * window.width,
                                    y: window.minY + (Double(row) + 0.5) / 16 * window.height)
                if others.contains(where: { $0.contains(point) }) { covered += 1 }
            }
        }
        return Double(covered) / 256
    }
}
