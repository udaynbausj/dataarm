import Foundation

public struct SQLFormatOptions: Sendable, Equatable {
    /// Upper-case reserved words (`select` becomes `SELECT`). Names, strings, numbers and comments are never touched.
    public var uppercaseKeywords = true
    /// One level of indent.
    public var indent = "    "
    /// Lines that would pass this many columns are wrapped at a comma.
    public var maxWidth = 100

    public init(uppercaseKeywords: Bool = true, indent: String = "    ", maxWidth: Int = 100) {
        self.uppercaseKeywords = uppercaseKeywords
        self.indent = indent
        self.maxWidth = maxWidth
    }
}

/// Lays out MySQL text: one clause per line, indented lists, upper-case keywords.
///
/// Rules it keeps (the tests check each one):
/// - The tokens stay the same, in the same order. Only white space between them and the case of reserved words change.
/// - Formatting the result again gives the same text.
/// - Comments and string literals are copied byte for byte. A `--` comment always keeps its line to itself.
/// - `DELIMITER` blocks and stored routines (procedures, functions, triggers, events) are left exactly as written.
/// - Text with an unterminated string or comment is returned unchanged.
public enum SQLFormatter {
    public static func format(_ sql: String, options: SQLFormatOptions = SQLFormatOptions()) -> String {
        let units = Array(sql.utf16)
        let tokens = SQLTokenizer.tokenize(utf16: units)
        if tokens.isEmpty { return sql }
        if tokens.contains(where: { !isTerminated($0, units) }) { return sql }

        let crlf = sql.contains("\r\n")
        let eol = crlf ? "\r\n" : "\n"
        let endsWithNewline = units.last == 0x0A || units.last == 0x0D

        // Cut the text into pieces: ordinary text, and DELIMITER blocks that stay as they are.
        var pieces: [Piece] = []
        var cursor = 0
        for r in delimiterBlocks(tokens, units) {
            if r.location > cursor { pieces.append(.text(cursor, r.location)) }
            pieces.append(.verbatim(r.location, r.location + r.length))
            cursor = r.location + r.length
        }
        if cursor < units.count { pieces.append(.text(cursor, units.count)) }

        var chunks: [String] = []
        for p in pieces {
            switch p {
            case .verbatim(let a, let b):
                chunks.append(trimEnds(String(decoding: units[a..<b], as: UTF16.self)))
            case .text(let a, let b):
                let sub = Array(units[a..<b])
                chunks += formatText(sub, options: options, eol: eol)
            }
        }
        chunks.removeAll { $0.isEmpty }
        if chunks.isEmpty { return sql }
        var out = chunks.joined(separator: eol + eol)
        if endsWithNewline { out += eol }
        return out
    }

    /// The tokens of `sql` as text, for the "nothing changed" check: white space is gone, reserved words are in upper
    /// case (the only thing the formatter changes), and a line comment loses its line break.
    public static func tokenSignature(_ sql: String) -> [String] {
        let units = Array(sql.utf16)
        var out: [String] = []
        let toks = SQLTokenizer.tokenize(utf16: units)
        for (i, t) in toks.enumerated() {
            var s = String(decoding: units[t.range.location..<(t.range.location + t.range.length)], as: UTF16.self)
            if t.kind == .comment, s.hasPrefix("--") || s.hasPrefix("#") {
                while s.hasSuffix("\r") { s.removeLast() }
            }
            if t.kind == .keyword || t.kind == .function {
                let u = s.uppercased()
                let prev = i > 0 ? toks[i - 1] : nil
                let next = i + 1 < toks.count ? toks[i + 1] : nil
                if safeUpper.contains(u), !(prev.map { isDot(units, $0) } ?? false), !(next.map { isDot(units, $0) } ?? false) {
                    s = u
                }
            }
            out.append(s)
        }
        return out
    }

    // MARK: Pieces

    private enum Piece {
        case text(Int, Int)
        case verbatim(Int, Int)
    }

    private static func isDot(_ u: [UInt16], _ t: SQLToken) -> Bool { t.range.length == 1 && u[t.range.location] == 0x2E }

    /// Ranges (whole lines) that start at a `DELIMITER x` line and end after the `DELIMITER ;` line, or at the end.
    private static func delimiterBlocks(_ tokens: [SQLToken], _ u: [UInt16]) -> [NSRange] {
        func word(_ t: SQLToken) -> String { String(decoding: u[t.range.location..<(t.range.location + t.range.length)], as: UTF16.self) }
        func lineStart(_ off: Int) -> Int {
            var i = off
            while i > 0 && u[i - 1] != 0x0A { i -= 1 }
            return i
        }
        func lineEnd(_ off: Int) -> Int {
            var i = off
            while i < u.count && u[i] != 0x0A { i += 1 }
            return i
        }
        func onlySpaceBefore(_ off: Int) -> Bool {
            var i = off
            while i > 0 && u[i - 1] != 0x0A {
                if u[i - 1] > 0x20 { return false }
                i -= 1
            }
            return true
        }
        var out: [NSRange] = []
        var i = 0
        var openAt: Int?
        while i < tokens.count {
            let t = tokens[i]
            if (t.kind == .keyword || t.kind == .identifier), t.range.length == 9, word(t).uppercased() == "DELIMITER",
               onlySpaceBefore(t.range.location), i + 1 < tokens.count,
               tokens[i + 1].range.location < lineEnd(t.range.location) {
                let nextWord = word(tokens[i + 1])
                if openAt == nil {
                    // `DELIMITER ;` alone cannot open a block.
                    if nextWord != ";" { openAt = lineStart(t.range.location) }
                } else if nextWord == ";" {
                    out.append(NSRange(location: openAt!, length: lineEnd(t.range.location) - openAt!))
                    openAt = nil
                }
            }
            i += 1
        }
        if let a = openAt { out.append(NSRange(location: a, length: u.count - a)) }
        return out
    }

    private static func trimEnds(_ s: String) -> String {
        var t = Substring(s)
        while let f = t.first, f == "\n" || f == "\r" { t.removeFirst() }
        while let l = t.last, l == "\n" || l == "\r" || l == " " || l == "\t" { t.removeLast() }
        return String(t)
    }

    /// A string, quoted name or block comment that has its closing mark.
    private static func isTerminated(_ t: SQLToken, _ u: [UInt16]) -> Bool {
        let a = t.range.location, n = t.range.length
        switch t.kind {
        case .comment:
            if u[a] == 0x2F { return n >= 4 && u[a + n - 2] == 0x2A && u[a + n - 1] == 0x2F }
            return true
        case .string, .quotedIdentifier:
            var i = a
            while i < a + n && u[i] != 0x27 && u[i] != 0x22 && u[i] != 0x60 { i += 1 } // x'..' b'..' n'..'
            guard i < a + n else { return true }
            let q = u[i]
            i += 1
            while i < a + n {
                let c = u[i]
                if q != 0x60 && c == 0x5C { i += 2; continue }
                if c == q {
                    if i + 1 < a + n && u[i + 1] == q { i += 2; continue }
                    return i == a + n - 1
                }
                i += 1
            }
            return false
        default:
            return true
        }
    }

    // MARK: Statements

    struct Tok {
        var kind: SQLTokenKind
        var text: String
        /// Upper case, for words only.
        var word: String
        /// Some white space came before it in the source.
        var ws: Bool
        /// A line break came before it.
        var nl: Bool
        var isLineComment: Bool
        var start: Int
        var end: Int
    }

    static let safeUpper: Set<String> = [
        "SELECT", "FROM", "WHERE", "AND", "OR", "NOT", "IN", "IS", "NULL", "LIKE", "BETWEEN", "EXISTS", "AS", "ON", "USING",
        "JOIN", "INNER", "LEFT", "RIGHT", "OUTER", "CROSS", "NATURAL", "STRAIGHT_JOIN", "GROUP", "BY", "ORDER", "HAVING", "LIMIT",
        "OFFSET", "UNION", "ALL", "DISTINCT", "DISTINCTROW", "CASE", "WHEN", "THEN", "ELSE", "END", "ASC", "DESC", "INSERT",
        "IGNORE", "INTO", "VALUES", "UPDATE", "SET", "DELETE", "WITH", "RECURSIVE", "OVER", "PARTITION", "DUPLICATE", "KEY",
        "TRUE", "FALSE", "INTERVAL", "XOR", "DIV", "MOD", "REGEXP", "RLIKE", "ESCAPE", "FOR", "SHARE", "LOCK", "COLLATE",
        "SOME", "ANY", "EXPLAIN", "LOW_PRIORITY", "HIGH_PRIORITY", "SQL_CALC_FOUND_ROWS", "INTERSECT", "EXCEPT", "CREATE",
        "ALTER", "DROP", "TABLE", "USE", "REPLACE", "WINDOW",
    ]

    /// Always set off with spaces, so `a=1` reads `a = 1`.
    static let comparison: Set<String> = ["=", "<", ">", "<=", ">=", "<>", "!=", "<=>", ":="]
    static let joinStart: Set<String> = ["INNER", "LEFT", "RIGHT", "CROSS", "NATURAL", "JOIN", "STRAIGHT_JOIN"]
    static let joinWords: Set<String> = ["INNER", "LEFT", "RIGHT", "CROSS", "NATURAL", "OUTER"]
    /// A `(` after one of these gets a space, so `IN(1)` reads `IN (1)`. Function names are not in the list.
    static let spaceBeforeParen: Set<String> = [
        "IN", "AND", "OR", "NOT", "EXISTS", "ON", "USING", "AS", "WHERE", "HAVING", "SELECT", "FROM", "JOIN", "WHEN", "THEN",
        "ELSE", "SET", "ANY", "ALL", "SOME", "UNION", "BY", "XOR", "INTERSECT", "EXCEPT",
    ]
    private static let routineWords: Set<String> = ["PROCEDURE", "FUNCTION", "TRIGGER", "EVENT"]

    private static func makeTokens(_ u: [UInt16]) -> [Tok] {
        let raw = SQLTokenizer.tokenize(utf16: u)
        var out: [Tok] = []
        out.reserveCapacity(raw.count)
        var prevEnd = 0
        for t in raw {
            var ws = false, nl = false
            var i = prevEnd
            while i < t.range.location {
                ws = true
                if u[i] == 0x0A { nl = true }
                i += 1
            }
            var text = String(decoding: u[t.range.location..<(t.range.location + t.range.length)], as: UTF16.self)
            let line = t.kind == .comment && (u[t.range.location] == 0x23 || u[t.range.location] == 0x2D)
            if line { while text.hasSuffix("\r") { text.removeLast() } }
            var word = ""
            if t.kind == .keyword || t.kind == .function || t.kind == .identifier { word = text.uppercased() }
            out.append(Tok(kind: t.kind, text: text, word: word, ws: ws, nl: nl, isLineComment: line,
                           start: t.range.location, end: t.range.location + t.range.length))
            prevEnd = t.range.location + t.range.length
        }
        return out
    }

    private static func formatText(_ u: [UInt16], options: SQLFormatOptions, eol: String) -> [String] {
        let toks = makeTokens(u)
        if toks.isEmpty { return [] }
        // Split at top-level `;`. A comment on the same line as the `;` belongs to the statement before it.
        var statements: [[Tok]] = []
        var cur: [Tok] = []
        var i = 0
        while i < toks.count {
            let t = toks[i]
            cur.append(t)
            if t.kind == .punctuation, t.text == ";" {
                var j = i + 1
                while j < toks.count, toks[j].kind == .comment, !toks[j].nl {
                    cur.append(toks[j])
                    let wasLine = toks[j].isLineComment
                    j += 1
                    if wasLine { break }
                }
                statements.append(cur)
                cur = []
                i = j
                continue
            }
            i += 1
        }
        if !cur.isEmpty { statements.append(cur) }

        var out: [String] = []
        for s in statements {
            if let hasBody = routineStart(s) {
                guard let a = s.first?.start, let b = s.last?.end else { continue }
                // A body can hold `;`, so from here to the end of this piece is kept as written.
                let end = hasBody ? u.count : b
                out.append(trimEnds(String(decoding: u[a..<end], as: UTF16.self)))
                if hasBody { return out }
            } else {
                var printer = Printer(options: options, eol: eol)
                out.append(printer.run(s))
            }
        }
        return out
    }

    /// nil: not a stored routine. Otherwise whether it has a BEGIN body.
    private static func routineStart(_ s: [Tok]) -> Bool? {
        let words = s.filter { $0.kind != .comment }
        guard let first = words.first, first.word == "CREATE", first.kind == .keyword else { return nil }
        var sawRoutine = false
        for t in words.prefix(14) {
            if t.kind == .punctuation, t.text == "(" { break }
            if routineWords.contains(t.word), t.kind == .keyword || t.kind == .identifier { sawRoutine = true; break }
        }
        guard sawRoutine else { return nil }
        return words.contains { $0.word == "BEGIN" }
    }
}

// MARK: - Printer

private extension SQLFormatter {
    enum Clause { case none, select, from, join, on, whereC, having, groupBy, orderBy, limit, insert, values, set, odku, update, delete, with, other }

    struct Frame {
        enum Kind { case statement, subquery, group, caseExpr }
        var kind: Kind
        /// Indent level of this frame's clause lines.
        var base: Int
        /// Where `)` goes for a subquery.
        var closeIndent = 0
        /// Where a wrapped list continues.
        var wrapIndent = 0
        var clause: Clause = .none
        /// Words printed in this frame (comments do not count).
        var count = 0
        var itemsBroken = false
        var between = false
        var caseBroken = false
        var explain = false
        var sawMain = false
        var statementLevel: Bool { kind == .statement || kind == .subquery }
    }

    struct Printer {
        let options: SQLFormatOptions
        let eol: String
        var out = ""
        var col = 0
        var lineIndent = 0
        var atLineStart = true
        var pending: Int?
        var frames: [Frame] = [Frame(kind: .statement, base: 0)]
        var toks: [Tok] = []
        var i = 0

        init(options: SQLFormatOptions, eol: String) {
            self.options = options
            self.eol = eol
        }

        private var f: Frame {
            get { frames[frames.count - 1] }
            set { frames[frames.count - 1] = newValue }
        }

        // MARK: Output

        mutating func newline(_ indent: Int) {
            // Only the indent of an empty line is dropped; spaces inside a comment are the comment's.
            if atLineStart { while out.hasSuffix(" ") { out.removeLast() } }
            out += eol
            let pad = String(repeating: options.indent, count: indent)
            out += pad
            col = pad.count
            lineIndent = indent
            atLineStart = true
            pending = nil
        }

        mutating func put(_ text: String, space: Bool, noSpace: Bool = false) {
            if let p = pending {
                newline(p)
            } else if !atLineStart, space, !noSpace, !out.isEmpty {
                out += " "
                col += 1
            }
            out += text
            if let nl = text.lastIndex(where: { $0 == "\n" }) {
                col = text.distance(from: text.index(after: nl), to: text.endIndex)
            } else {
                col += text.count
            }
            atLineStart = false
        }

        func width(_ range: Range<Int>) -> Int {
            var w = 0
            for k in range {
                if toks[k].kind == .comment { w += toks[k].isLineComment ? 10_000 : toks[k].text.count + 1; continue }
                w += toks[k].text.count + 1
            }
            return w
        }

        // MARK: Lookahead

        static let selectStop: Set<String> = ["FROM", "INTO", "WHERE", "GROUP", "HAVING", "ORDER", "LIMIT", "UNION", "INTERSECT", "EXCEPT", "FOR", "WINDOW"]
        static let setStop: Set<String> = ["WHERE", "ORDER", "LIMIT"]

        /// The list that starts at `from`: how many top-level commas it has and where it ends.
        func list(from: Int, stop: Set<String>, stopAtDuplicateKey: Bool = false) -> (commas: Int, end: Int) {
            var depth = 0, commas = 0, k = from
            while k < toks.count {
                let t = toks[k]
                if t.kind == .punctuation {
                    if t.text == "(" { depth += 1 }
                    else if t.text == ")" { if depth == 0 { break }; depth -= 1 }
                    else if t.text == ";" && depth == 0 { break }
                    else if t.text == "," && depth == 0 { commas += 1 }
                } else if depth == 0, t.kind == .keyword, stop.contains(t.word) {
                    break
                } else if depth == 0, stopAtDuplicateKey, isWord(k, "ON"), isWord(k + 1, "DUPLICATE") {
                    break
                }
                k += 1
            }
            return (commas, k)
        }

        /// Width of the item that starts after the comma at `commaIndex`.
        func nextItemWidth(after commaIndex: Int) -> Int {
            var depth = 0, k = commaIndex + 1
            let start = k
            while k < toks.count {
                let t = toks[k]
                if t.kind == .punctuation {
                    if t.text == "(" { depth += 1 }
                    else if t.text == ")" { if depth == 0 { break }; depth -= 1 }
                    else if (t.text == "," || t.text == ";") && depth == 0 { break }
                }
                k += 1
            }
            return width(start..<k)
        }

        func isWord(_ k: Int, _ w: String) -> Bool {
            k >= 0 && k < toks.count && toks[k].word == w && (toks[k].kind == .keyword || toks[k].kind == .function)
        }

        func nextNonComment(after k: Int) -> Int? {
            var j = k + 1
            while j < toks.count { if toks[j].kind != .comment { return j }; j += 1 }
            return nil
        }

        func prevNonComment(before k: Int) -> Int? {
            var j = k - 1
            while j >= 0 { if toks[j].kind != .comment { return j }; j -= 1 }
            return nil
        }

        // MARK: Run

        mutating func run(_ statement: [Tok]) -> String {
            toks = statement
            i = 0
            while i < toks.count {
                token(toks[i])
                i += 1
            }
            if atLineStart { while out.hasSuffix(" ") { out.removeLast() } }
            return out
        }

        mutating func comment(_ t: Tok) {
            let own = t.nl || out.isEmpty
            if own {
                let n = pending ?? (out.isEmpty ? 0 : lineIndent)
                if !out.isEmpty { newline(n) }
                put(t.text, space: false)
                let followedByBreak = t.isLineComment || (i + 1 < toks.count && toks[i + 1].nl)
                if followedByBreak { pending = n }
            } else {
                // Same line as the word before it. A line comment ends the line, so what follows starts a new one.
                let keep = pending
                pending = nil
                put(t.text, space: true)
                if t.isLineComment { pending = keep ?? lineIndent } else { pending = keep }
            }
        }

        mutating func token(_ t: Tok) {
            if t.kind == .comment { comment(t); return }
            let prevIdx = prevNonComment(before: i)
            let prev = prevIdx.map { toks[$0] }
            let nextIdx = nextNonComment(after: i)
            let next = nextIdx.map { toks[$0] }
            let isWordToken = t.kind == .keyword || (t.kind == .function && t.word == "VALUES")
            let w = isWordToken ? t.word : ""

            var text = t.text
            if options.uppercaseKeywords, isWordToken, safeUpper.contains(w),
               !(prev?.text == "."), !(next?.text == ".") {
                text = w
            }

            // Punctuation first.
            if t.kind == .punctuation {
                switch t.text {
                case "(":
                    open(t, prev: prev, next: next)
                    return
                case ")":
                    close()
                    return
                case ",":
                    comma(t)
                    return
                case ";":
                    put(";", space: false, noSpace: true)
                    f.count += 1
                    return
                default: break
                }
            }

            var space = t.ws
            if prev?.text == "(" , out.last == "(" { space = false }
            if let p = prev, p.kind == .punctuation, p.text == "," { space = true }
            if t.kind == .operator, SQLFormatter.comparison.contains(t.text) { space = true }
            if let p = prev, p.kind == .operator, SQLFormatter.comparison.contains(p.text) { space = true }
            var broke = false

            if f.statementLevel, !w.isEmpty {
                broke = clauseWord(w, t: t, prev: prev, next: next, nextIdx: nextIdx)
            } else if !w.isEmpty {
                nonStatementWord(w)
            }
            if broke { space = false }
            // BETWEEN … AND … : the AND belongs to it.
            if w == "BETWEEN" { f.between = true }
            put(text, space: space)
            f.count += 1
            afterWord(w)
        }

        /// Words that start something at statement level. Returns true if it asked for a line break.
        mutating func clauseWord(_ w: String, t: Tok, prev: Tok?, next: Tok?, nextIdx: Int?) -> Bool {
            let base = f.base
            let afterExplain = f.explain && !f.sawMain
            let atStart = f.count == 0 || afterExplain
            let fresh = atStart || (f.clause == .with && prev?.text == ")")
            func startLine() { pending = base }
            func start(_ c: Clause) { f.clause = c; f.sawMain = true }
            switch w {
            case "SELECT":
                if !atStart { startLine() }
                start(.select)
                listBreak(from: i + 1, stop: Self.selectStop)
                return pending != nil
            case "INSERT", "REPLACE":
                if t.kind == .function { return false }
                if !fresh { return false }
                if !atStart { startLine() }
                start(.insert)
            case "UPDATE":
                if prev?.word == "KEY" || prev?.word == "FOR" { return false }
                if !fresh { return false }
                if !atStart { startLine() }
                start(.update)
            case "DELETE":
                if !fresh { return false }
                if !atStart { startLine() }
                start(.delete)
            case "WITH":
                if f.count == 0 { start(.with) } else { return false }
            case "FROM":
                if prev?.word == "DELETE" { return false }
                startLine()
                f.clause = .from
                return true
            case "WHERE":
                startLine()
                f.clause = .whereC
                return true
            case "HAVING":
                startLine()
                f.clause = .having
                return true
            case "GROUP" where isWord(i + 1, "BY"):
                startLine()
                f.clause = .groupBy
                return true
            case "ORDER" where isWord(i + 1, "BY"):
                startLine()
                f.clause = .orderBy
                return true
            case "LIMIT":
                startLine()
                f.clause = .limit
                return true
            case "UNION", "INTERSECT", "EXCEPT":
                startLine()
                f.clause = .other
                f.explain = false
                return true
            case "VALUES":
                if f.clause == .odku { return false }
                startLine()
                f.clause = .values
                let l = list(from: i + 1, stop: [], stopAtDuplicateKey: true)
                f.itemsBroken = l.commas >= 1
                return true
            case "SET":
                if f.count == 0 { f.clause = .other; return false }
                if f.clause == .update || f.clause == .insert || f.clause == .join || f.clause == .from || f.clause == .on {
                    startLine()
                    f.clause = .set
                    listBreak(from: i + 1, stop: Self.setStop)
                    return true
                }
                return false
            case "ON":
                if isWord(i + 1, "DUPLICATE") {
                    startLine()
                    f.clause = .odku
                    return true
                }
                if f.clause == .join {
                    pending = base + 1
                    f.clause = .on
                    return true
                }
                return false
            case "AND", "OR":
                if f.clause == .whereC || f.clause == .having || f.clause == .on {
                    if w == "AND", f.between { f.between = false; return false }
                    pending = base + 1
                    return true
                }
                return false
            case "BY":
                // Items after `UPDATE` in ON DUPLICATE KEY UPDATE are handled when UPDATE is seen.
                return false
            default:
                if SQLFormatter.joinStart.contains(w), t.kind == .keyword {
                    if prev.map({ SQLFormatter.joinWords.contains($0.word) }) == true { return false }
                    startLine()
                    f.clause = .join
                    return true
                }
                return false
            }
            return false
        }

        /// After SELECT or SET: put each item on its own line when there are several or the line would be long.
        mutating func listBreak(from: Int, stop: Set<String>) {
            let l = list(from: from, stop: stop)
            let w = width(from..<l.end)
            let broken = l.commas >= 1 || w + 7 > options.maxWidth - f.base * options.indent.count
            f.itemsBroken = broken
        }

        mutating func nonStatementWord(_ w: String) {
            switch w {
            case "CASE":
                break
            case "WHEN", "ELSE":
                if f.kind == .caseExpr, f.caseBroken { pending = f.base + 1 }
            case "END":
                if f.kind == .caseExpr {
                    if f.caseBroken { pending = f.base }
                }
            case "BETWEEN":
                break
            case "AND":
                if f.between { f.between = false }
            default: break
            }
        }

        /// After a word is printed: what follows it.
        mutating func afterWord(_ w: String) {
            switch w {
            case "SELECT", "SET":
                if f.statementLevel, f.itemsBroken, f.clause == .select || f.clause == .set { firstItemBreak() }
            case "VALUES":
                if f.statementLevel, f.itemsBroken, f.clause == .values { pending = f.base + 1 }
            case "UPDATE":
                if f.statementLevel, f.clause == .odku {
                    // ON DUPLICATE KEY UPDATE: its assignments, one per line when there are several.
                    let l = list(from: i + 1, stop: [])
                    f.itemsBroken = l.commas >= 1 || width((i + 1)..<l.end) + 20 > options.maxWidth
                    if f.itemsBroken { pending = f.base + 1 }
                }
            case "DISTINCT", "ALL", "DISTINCTROW", "SQL_CALC_FOUND_ROWS", "HIGH_PRIORITY", "IGNORE", "LOW_PRIORITY", "STRAIGHT_JOIN":
                break
            case "CASE":
                var depth = 0, k = i
                while k < toks.count {
                    if isWord(k, "CASE") { depth += 1 }
                    if isWord(k, "END") { depth -= 1; if depth == 0 { break } }
                    k += 1
                }
                let wdt = width(i..<min(k + 1, toks.count))
                var fr = Frame(kind: .caseExpr, base: lineIndent)
                fr.caseBroken = wdt > 60
                fr.wrapIndent = lineIndent + 1
                frames.append(fr)
            default: break
            }
            if w == "END", f.kind == .caseExpr { frames.removeLast() }
        }

        /// The first select item starts on a new line, unless more modifiers (DISTINCT …) follow.
        mutating func firstItemBreak() {
            if let n = nextNonComment(after: i), toks[n].kind == .keyword,
               ["DISTINCT", "ALL", "DISTINCTROW", "SQL_CALC_FOUND_ROWS", "HIGH_PRIORITY", "STRAIGHT_JOIN"].contains(toks[n].word) { return }
            pending = f.base + 1
        }

        mutating func open(_ t: Tok, prev: Tok?, next: Tok?) {
            let forced = prev.map { ($0.kind == .keyword) && SQLFormatter.spaceBeforeParen.contains($0.word) } ?? false
            let valuesForced = prev?.word == "VALUES" && f.clause == .values
            let space = t.ws || forced || valuesForced
            put("(", space: space)
            f.count += 1
            let isSub = next.map { $0.kind == .keyword && ($0.word == "SELECT" || $0.word == "WITH") } ?? false
            if isSub {
                var fr = Frame(kind: .subquery, base: lineIndent + 1)
                fr.closeIndent = lineIndent
                fr.wrapIndent = lineIndent + 1
                frames.append(fr)
                pending = lineIndent + 1
            } else {
                var fr = Frame(kind: .group, base: lineIndent)
                fr.wrapIndent = lineIndent + 1
                frames.append(fr)
            }
        }

        mutating func close() {
            guard frames.count > 1 else { put(")", space: false, noSpace: true); return }
            let fr = frames.removeLast()
            if fr.kind == .subquery { pending = fr.closeIndent }
            put(")", space: false, noSpace: true)
        }

        mutating func comma(_ t: Tok) {
            put(",", space: false, noSpace: true)
            f.count += 1
            let breakAt: Int?
            switch f.kind {
            case .statement, .subquery:
                switch f.clause {
                case .select, .set, .odku: breakAt = f.itemsBroken ? f.base + 1 : nil
                case .values: breakAt = f.itemsBroken ? f.base + 1 : nil
                case .with: breakAt = f.base
                default: breakAt = wrapIfLong(f.base + 1)
                }
            case .group:
                breakAt = wrapIfLong(f.wrapIndent)
            case .caseExpr:
                breakAt = nil
            }
            if let b = breakAt { pending = b }
        }

        /// Break after this comma only if the next item would run past the width.
        func wrapIfLong(_ indent: Int) -> Int? {
            guard col > indent * options.indent.count + 1 else { return nil }
            let w = nextItemWidth(after: i)
            return col + w + 1 > options.maxWidth ? indent : nil
        }
    }
}
