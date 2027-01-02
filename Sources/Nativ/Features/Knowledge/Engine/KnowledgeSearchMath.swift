import Accelerate
import Foundation

/// Vectors are stored cut to a Matryoshka size, at unit length, as little-endian float16.
/// The rounding error on a cosine is about 1e-4, far below the gaps that decide a ranking.
enum KnowledgeVectorCodec {
    /// `nil` for a vector that cannot be compared: empty, zero or not finite.
    static func prepared(_ vector: [Float], dimensions: Int?) -> [Float]? {
        let cut = dimensions.map { Array(vector.prefix($0)) } ?? vector
        let length = sqrt(cut.reduce(Float(0)) { $0 + $1 * $1 })
        guard !cut.isEmpty, length.isFinite, length > 0 else { return nil }
        return cut.map { $0 / length }
    }

    static func encode(_ vector: [Float], dimensions: Int? = nil) -> Data? {
        prepared(vector, dimensions: dimensions).map { unit in
            unit.map { Float16($0) }.withUnsafeBytes { Data($0) }
        }
    }

    static func decode(_ data: Data) -> [Float] {
        var halves = [Float16](repeating: 0, count: data.count / MemoryLayout<Float16>.size)
        guard !halves.isEmpty else { return [] }
        // SQLite does not promise aligned blob memory, so copy instead of rebinding.
        _ = halves.withUnsafeMutableBufferPointer { data.copyBytes(to: $0) }
        return halves.map { Float($0) }
    }
}

enum KnowledgeFTSQuery {
    /// The words of a text as the word index sees them: lower case and without accents.
    static func words(in text: String) -> [Substring] {
        // The explicit type keeps the words as text; without it they come back as arrays of characters.
        let words: [Substring] = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) })
        return words
    }

    /// The words a question is searched by: at least two characters, each once, at most 24.
    static func tokens(of query: String) -> [String] {
        var seen = Set<Substring>()
        return words(in: query).filter { $0.count >= 2 && seen.insert($0).inserted }.prefix(24).map(String.init)
    }

    /// The index expression for one word. It is quoted, so operators and punctuation stay inert.
    /// Longer words also match as a prefix, which catches plurals and many Dutch compounds.
    static func expression(for token: String) -> String {
        "\"\(token)\"" + (token.count >= 5 ? "*" : "")
    }

    /// An FTS5 expression matching any word of the query, or `nil` when it has no usable word.
    static func make(_ query: String) -> String? {
        let tokens = tokens(of: query)
        return tokens.isEmpty ? nil : tokens.map(expression).joined(separator: " OR ")
    }

    /// How much a word says about a passage: a lot when few of the `total` passages contain it.
    static func weight(matches: Int, of total: Int) -> Double {
        log(1 + (Double(max(0, total - matches)) + 0.5) / (Double(matches) + 0.5))
    }

    /// The share of a question that a passage contains, from 0 to 1, counted by `weights` (one per token).
    ///
    /// Vector search is the better judge of a question asked in sentences; a word match adds to it only
    /// when it is this kind of solid. Measured on Dutch and English questions, fusing word matches that
    /// cover at least half the question gains up to 2 points over vectors alone, where fusing all of them
    /// loses 2 to 12 (scripts/benchmarks/knowledge/m0-evidence.json).
    static func coverage(of tokens: [String], weights: [Double], in text: String) -> Double {
        let total = weights.reduce(0, +)
        guard total > 0, tokens.count == weights.count else { return 0 }
        let present = Set(words(in: text))
        var covered = 0.0
        for (token, weight) in zip(tokens, weights) {
            let word = Substring(token)
            if present.contains(word) || (token.count >= 5 && present.contains { $0.hasPrefix(word) }) { covered += weight }
        }
        return covered / total
    }
}

enum KnowledgeFusion {
    /// Reciprocal rank fusion. Ties prefer greater word coverage, then first appearance.
    static func rank<ID: Hashable>(
        _ lists: [[ID]], weights: [Double]? = nil, k: Double = 60, coverage: [ID: Double] = [:]
    ) -> [(id: ID, score: Double)] {
        var scores: [ID: Double] = [:]
        var firstSeen: [ID: Int] = [:]
        for (index, list) in lists.enumerated() {
            let weight = weights?[index] ?? 1
            for (rank, id) in list.enumerated() {
                scores[id, default: 0] += weight / (k + Double(rank) + 1)
                if firstSeen[id] == nil { firstSeen[id] = firstSeen.count }
            }
        }
        return scores
            .sorted { left, right in
                if left.value != right.value { return left.value > right.value }
                let a = coverage[left.key, default: 0], b = coverage[right.key, default: 0]
                if a != b { return a > b }
                return firstSeen[left.key]! < firstSeen[right.key]!
            }
            .map { (id: $0.key, score: $0.value) }
    }
}

/// Unit-length vectors of one collection, one model and one modality, searched by brute force.
// shortcut: exact search over every row; add an approximate index when a collection passes ~100,000 passages.
struct KnowledgeMatrix: Sendable {
    let dimensions: Int
    private(set) var ids: [Int64] = []
    /// The source each row belongs to, so a search can be limited to some sources.
    private(set) var sources: [Int64] = []
    private(set) var values: [Float] = []

    init(dimensions: Int) { self.dimensions = dimensions }

    var count: Int { ids.count }
    var byteCount: Int { values.count * MemoryLayout<Float>.size }

    mutating func append(id: Int64, source: Int64 = 0, vector: [Float]) {
        guard vector.count == dimensions else { return }
        ids.append(id)
        sources.append(source)
        values.append(contentsOf: vector)
    }

    /// The best rows for a unit-length query, best first. Cosine of unit vectors is their dot product.
    func top(_ limit: Int, for query: [Float], floor: Float = -.infinity, sources allowed: Set<Int64>? = nil) -> [(id: Int64, score: Float)] {
        guard !ids.isEmpty, query.count == dimensions, limit > 0 else { return [] }
        var scores = [Float](repeating: 0, count: ids.count)
        vDSP_mmul(values, 1, query, 1, &scores, 1, vDSP_Length(ids.count), 1, vDSP_Length(dimensions))
        // Knowledge needs only 20 pictures or 50 passages. Keep a bounded, stable shortlist
        // instead of sorting thousands of discarded matches. The dot products are unchanged.
        if limit <= 100, scores.count >= 1024 {
            var best = [Int]()
            best.reserveCapacity(limit)
            for row in scores.indices {
                let score = scores[row]
                guard score >= floor else { continue }
                if best.count == limit, score <= scores[best[limit - 1]] { continue }
                if let allowed, !allowed.contains(sources[row]) { continue }
                var low = 0, high = best.count
                while low < high {
                    let middle = (low + high) / 2
                    if scores[best[middle]] >= score {
                        low = middle + 1  // Keep the earlier row first on ties.
                    } else {
                        high = middle
                    }
                }
                if best.count == limit { best.removeLast() }
                best.insert(row, at: low)
            }
            return best.map { (id: ids[$0], score: scores[$0]) }
        }
        return scores.indices
            .filter { scores[$0] >= floor && (allowed?.contains(sources[$0]) ?? true) }
            .sorted { scores[$0] > scores[$1] }
            .prefix(limit)
            .map { (id: ids[$0], score: scores[$0]) }
    }
}

enum KnowledgeSelection {
    /// Best-first, but with at most `perSource` items of one source until every source had its turn.
    /// Without this one long document could fill the whole answer.
    static func diversify<T>(_ ranked: [T], limit: Int, perSource: Int = 3, source: (T) -> String) -> [T] {
        var counts: [String: Int] = [:]
        var chosen: [T] = []
        var overflow: [T] = []
        for item in ranked {
            let key = source(item)
            if counts[key, default: 0] < perSource {
                counts[key, default: 0] += 1
                chosen.append(item)
            } else {
                overflow.append(item)
            }
        }
        return Array((chosen + overflow).prefix(limit))
    }

    /// The run of items around `center` that `belongs` accepts, without gaps: the passages before and after
    /// a hit that sit in the same part of the file. `items` are in reading order.
    static func run<T>(around center: Int, in items: [T], where belongs: (T) -> Bool) -> ArraySlice<T> {
        guard items.indices.contains(center) else { return [] }
        var first = center, last = center
        while first > 0, belongs(items[first - 1]) { first -= 1 }
        while last < items.count - 1, belongs(items[last + 1]) { last += 1 }
        return items[first...last]
    }
}
