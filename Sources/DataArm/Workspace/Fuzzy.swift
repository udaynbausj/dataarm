import Foundation

/// A name prepared once so each keystroke only does byte comparisons.
struct FuzzyText {
    let text: String
    let lower: [UInt8]

    init(_ text: String) {
        self.text = text
        self.lower = Array(text.lowercased().utf8)
    }
}

struct FuzzyMatch {
    var score: Int
    /// Matched positions as UTF-8 byte offsets into the lowercased text.
    var positions: [Int]
}

enum Fuzzy {
    static func pattern(_ query: String) -> [UInt8] {
        Array(query.lowercased().utf8.filter { $0 != 0x20 })
    }

    /// Letters of `pattern` must appear in order. Higher score is better: a run of letters, a start of
    /// a word (`_`, `-`, `.`) and a start of the name all count extra, and short names beat long ones.
    static func match(_ pattern: [UInt8], in item: FuzzyText) -> FuzzyMatch? {
        if pattern.isEmpty { return FuzzyMatch(score: 0, positions: []) }
        let text = item.lower
        guard pattern.count <= text.count else { return nil }

        // Best case: the pattern is a plain substring. Prefer one that starts a word.
        if let start = substringStart(pattern, in: text) {
            var score = 1000 - start * 4 - text.count
            if start == 0 { score += 400 } else if isBoundary(text, start) { score += 200 }
            if text.count == pattern.count { score += 300 }
            return FuzzyMatch(score: score, positions: Array(start..<(start + pattern.count)))
        }

        var positions: [Int] = []
        positions.reserveCapacity(pattern.count)
        var ti = 0
        var score = 400 - text.count
        var previous = -2
        for p in pattern {
            while ti < text.count, text[ti] != p { ti += 1 }
            if ti == text.count { return nil }
            if ti == previous + 1 { score += 15 }
            if isBoundary(text, ti) { score += 12 }
            score -= (ti - max(previous, -1) - 1)
            positions.append(ti)
            previous = ti
            ti += 1
        }
        return FuzzyMatch(score: score, positions: positions)
    }

    private static func isBoundary(_ text: [UInt8], _ i: Int) -> Bool {
        if i == 0 { return true }
        let c = text[i - 1]
        return c == 0x5F || c == 0x2D || c == 0x2E || c == 0x20
    }

    /// First index where `pattern` occurs; a word-start hit wins over an earlier mid-word hit.
    private static func substringStart(_ pattern: [UInt8], in text: [UInt8]) -> Int? {
        let n = text.count, m = pattern.count
        guard m <= n else { return nil }
        var first: Int?
        var i = 0
        while i <= n - m {
            if text[i] == pattern[0] {
                var j = 1
                while j < m, text[i + j] == pattern[j] { j += 1 }
                if j == m {
                    if isBoundary(text, i) { return i }
                    if first == nil { first = i }
                }
            }
            i += 1
        }
        return first
    }

    /// Filters and sorts. Stable for equal scores (keeps the original order).
    static func filter<T>(_ query: String, _ items: [T], text: (T) -> FuzzyText,
                          limit: Int? = nil) -> [(item: T, match: FuzzyMatch)] {
        let p = pattern(query)
        var out: [(Int, T, FuzzyMatch)] = []
        for (i, item) in items.enumerated() {
            if let m = match(p, in: text(item)) { out.append((i, item, m)) }
        }
        out.sort { $0.2.score != $1.2.score ? $0.2.score > $1.2.score : $0.0 < $1.0 }
        let sliced = limit.map { Array(out.prefix($0)) } ?? out
        return sliced.map { ($0.1, $0.2) }
    }
}
