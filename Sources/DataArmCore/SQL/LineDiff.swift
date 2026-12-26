import Foundation

/// A line-by-line comparison of two texts, laid out for a side-by-side view.
public enum LineDiff {
    public enum Kind: Sendable { case same, removed, added, changed }

    public struct Row: Equatable, Sendable {
        public var kind: Kind
        /// Nil on the right side of a removed line, and so on.
        public var left: String?
        public var right: String?
        /// 1-based line numbers.
        public var leftLine: Int?
        public var rightLine: Int?
    }

    /// Above this many cells the middle part is shown as one changed block instead of being matched line by line.
    static let maxCells = 25_000_000

    public static func lines(_ s: String) -> [String] {
        if s.isEmpty { return [] }
        // "\r\n" is one character to Swift, so it is turned into "\n" before splitting.
        var parts = s.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // A closing line break is not an extra empty line.
        if parts.last == "" { parts.removeLast() }
        return parts
    }

    public static func rows(_ a: String, _ b: String) -> [Row] { rows(lines(a), lines(b)) }

    public static func rows(_ a: [String], _ b: [String]) -> [Row] {
        var start = 0
        while start < a.count, start < b.count, a[start] == b[start] { start += 1 }
        var endA = a.count, endB = b.count
        while endA > start, endB > start, a[endA - 1] == b[endB - 1] { endA -= 1; endB -= 1 }

        var out: [Row] = []
        for i in 0..<start { out.append(Row(kind: .same, left: a[i], right: b[i], leftLine: i + 1, rightLine: i + 1)) }

        let midA = Array(a[start..<endA]), midB = Array(b[start..<endB])
        // The pieces of the middle: runs of removed and added lines between matching lines.
        var ops: [(Kind, Int, Int)] = [] // kind, index in midA, index in midB
        if midA.count * midB.count > maxCells {
            for i in 0..<midA.count { ops.append((.removed, i, -1)) }
            for j in 0..<midB.count { ops.append((.added, -1, j)) }
        } else {
            let n = midA.count, m = midB.count
            // lcs[i][j]: length of the longest common run of midA[i...] and midB[j...]
            var lcs = [[Int32]](repeating: [Int32](repeating: 0, count: m + 1), count: n + 1)
            if n > 0 && m > 0 {
                for i in stride(from: n - 1, through: 0, by: -1) {
                    for j in stride(from: m - 1, through: 0, by: -1) {
                        lcs[i][j] = midA[i] == midB[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
                    }
                }
            }
            var i = 0, j = 0
            while i < n || j < m {
                if i < n, j < m, midA[i] == midB[j] { ops.append((.same, i, j)); i += 1; j += 1 }
                else if j >= m || (i < n && lcs[i + 1][j] >= lcs[i][j + 1]) { ops.append((.removed, i, -1)); i += 1 }
                else { ops.append((.added, -1, j)); j += 1 }
            }
        }
        // Next to each other, removed and added lines pair up as changed lines.
        var k = 0
        while k < ops.count {
            if ops[k].0 == .same {
                let (i, j) = (ops[k].1, ops[k].2)
                out.append(Row(kind: .same, left: midA[i], right: midB[j], leftLine: start + i + 1, rightLine: start + j + 1))
                k += 1
                continue
            }
            var removed: [Int] = [], added: [Int] = []
            while k < ops.count, ops[k].0 != .same {
                if ops[k].0 == .removed { removed.append(ops[k].1) } else { added.append(ops[k].2) }
                k += 1
            }
            for p in 0..<max(removed.count, added.count) {
                let l = p < removed.count ? removed[p] : nil, r = p < added.count ? added[p] : nil
                let kind: Kind = l != nil && r != nil ? .changed : l != nil ? .removed : .added
                out.append(Row(kind: kind, left: l.map { midA[$0] }, right: r.map { midB[$0] },
                               leftLine: l.map { start + $0 + 1 }, rightLine: r.map { start + $0 + 1 }))
            }
        }
        for t in 0..<(a.count - endA) {
            out.append(Row(kind: .same, left: a[endA + t], right: b[endB + t], leftLine: endA + t + 1, rightLine: endB + t + 1))
        }
        return out
    }
}
