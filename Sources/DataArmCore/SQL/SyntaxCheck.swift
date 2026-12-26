import Foundation

/// One red (or yellow) mark in the editor.
public struct SyntaxIssue: Sendable, Hashable {
    public enum Severity: Int, Sendable, Hashable { case error, warning }

    /// UTF-16 range in the full script text.
    public var range: NSRange
    public var message: String
    public var severity: Severity
    /// MySQL error number when the server found it.
    public var code: Int?

    public init(range: NSRange, message: String, severity: Severity = .error, code: Int? = nil) {
        self.range = range
        self.message = message
        self.severity = severity
        self.code = code
    }
}

/// Finds mistakes that need no database: open strings, open comments, brackets that do not match, and a
/// statement that stops in the middle. One rule above all: no false marks. When unsure, say nothing.
public enum LocalSyntaxCheck {
    public static func check(_ text: String) -> [SyntaxIssue] {
        check(utf16: Array(text.utf16))
    }

    public static func check(utf16 units: [UInt16]) -> [SyntaxIssue] {
        units.withUnsafeBufferPointer { buf -> [SyntaxIssue] in
            var lexer = SQLLexer(buf)
            var issues: [SyntaxIssue] = []
            var run = StatementRun()

            func endStatement() {
                run.finish(buf, into: &issues)
                run = StatementRun()
            }

            while true {
                lexer.skipSpace()
                if lexer.pos >= lexer.n { break }
                if lexer.atDelimiter() {
                    lexer.pos += lexer.delimiter.count
                    endStatement()
                    continue
                }
                guard let tok = lexer.next() else { break }
                if tok.kind == .comment {
                    if isUnterminatedBlockComment(tok, buf) {
                        issues.append(SyntaxIssue(range: NSRange(location: tok.range.location, length: 2),
                                                  message: "This comment is never closed. Add */ to close it."))
                    }
                    continue
                }
                if run.isEmpty, let delim = delimiterCommand(tok, lexer) {
                    lexer.setDelimiter(delim.value)
                    lexer.pos = delim.lineEnd
                    continue
                }
                run.add(tok, buf, &issues)
            }
            endStatement()
            issues.sort { $0.range.location < $1.range.location }
            return issues
        }
    }

    // MARK: One statement

    private struct StatementRun {
        var openBrackets: [NSRange] = []
        var last: SQLToken?
        var beforeLast: SQLToken?
        var count = 0
        /// A string or name that never closes eats the rest of the statement. Anything after it is noise.
        var swallowed = false

        var isEmpty: Bool { count == 0 }

        mutating func add(_ tok: SQLToken, _ u: UnsafeBufferPointer<UInt16>, _ issues: inout [SyntaxIssue]) {
            count += 1
            beforeLast = last
            last = tok
            if swallowed { return }
            switch tok.kind {
            case .string, .quotedIdentifier:
                if let q = unterminatedQuote(tok, u) {
                    swallowed = true
                    let what = q == 0x60 ? "name in backticks" : "string"
                    // Mark from the opening quote to the end of its line, not the whole rest of the script.
                    let start = tok.range.location + (u[tok.range.location] == q ? 0 : 1)
                    var end = start
                    let limit = tok.range.location + tok.range.length
                    while end < limit && u[end] != 0x0A { end += 1 }
                    issues.append(SyntaxIssue(range: NSRange(location: start, length: max(end - start, 1)),
                                              message: "This \(what) is never closed. Add the closing \(q == 0x60 ? "`" : q == 0x22 ? "\"" : "'")."))
                }
            case .punctuation where tok.range.length == 1:
                let c = u[tok.range.location]
                if c == 0x28 {
                    openBrackets.append(tok.range)
                } else if c == 0x29 {
                    if openBrackets.isEmpty {
                        issues.append(SyntaxIssue(range: tok.range, message: "This ) has no matching ("))
                    } else {
                        openBrackets.removeLast()
                    }
                }
            default: break
            }
        }

        func finish(_ u: UnsafeBufferPointer<UInt16>, into issues: inout [SyntaxIssue]) {
            guard count > 0, !swallowed else { return }
            for r in openBrackets {
                issues.append(SyntaxIssue(range: r, message: "This ( is never closed"))
            }
            // A missing bracket already explains why the end looks wrong.
            // `t.from` is a legal name, so a word right after a dot is never judged.
            let afterDot = beforeLast.map { $0.range.length == 1 && u[$0.range.location] == 0x2E } ?? false
            if openBrackets.isEmpty, !afterDot, let last, let why = danglingReason(last, u) {
                issues.append(SyntaxIssue(range: last.range, message: why))
            }
        }
    }

    // MARK: Rules

    /// Words that can never be the last word of a statement.
    private static let neverLast: Set<String> = [
        "AND", "OR", "XOR", "NOT", "WHERE", "FROM", "JOIN", "BY", "HAVING", "SELECT", "DISTINCT",
        "UNION", "LIMIT", "INTO", "BETWEEN", "LIKE", "REGEXP", "INNER", "OUTER", "LEFT", "RIGHT", "CROSS", "NATURAL",
    ]
    /// Signs that need something after them. `*` is left out because `SELECT *` is complete.
    private static let danglingOperators: Set<String> = ["=", "<", ">", "<=", ">=", "<>", "!=", "||", "&&", ":=", "+", "/", "<=>"]

    private static func danglingReason(_ tok: SQLToken, _ u: UnsafeBufferPointer<UInt16>) -> String? {
        let text = String(decoding: u[tok.range.location..<(tok.range.location + tok.range.length)], as: UTF16.self)
        switch tok.kind {
        case .keyword, .identifier:
            let up = text.uppercased()
            // A backtick name or number never reaches here; a plain word could be a column called `limit`
            // only if quoted, because these are reserved words.
            if neverLast.contains(up) { return "The statement stops after \(up). Something is missing." }
        case .punctuation:
            if text == "," { return "The statement stops after a comma. Something is missing." }
        case .operator:
            if danglingOperators.contains(text) { return "The statement stops after \(text). Something is missing." }
        default: break
        }
        return nil
    }

    /// The quote character if the string or backtick name has no closing quote.
    /// Returns nil (no mark) when a backslash before the quote makes the answer depend on `NO_BACKSLASH_ESCAPES`.
    private static func unterminatedQuote(_ tok: SQLToken, _ u: UnsafeBufferPointer<UInt16>) -> UInt16? {
        let s = tok.range.location
        let e = s + tok.range.length
        var i = s
        // Skip an x / b / n prefix.
        while i < e, u[i] != 0x27, u[i] != 0x22, u[i] != 0x60 {
            if u[i] == 0x40 { return nil } // @'name' variables: leave alone
            i += 1
        }
        guard i < e else { return nil }
        let q = u[i]
        let backslash = q != 0x60
        var p = i + 1
        var sawEscapedQuote = false
        while p < e {
            let c = u[p]
            if backslash && c == 0x5C {
                if p + 1 < e && u[p + 1] == q { sawEscapedQuote = true }
                p += 2
                continue
            }
            if c == q {
                if p + 1 < e && u[p + 1] == q { p += 2; continue }
                return nil // closed
            }
            p += 1
        }
        return sawEscapedQuote || (e > i + 1 && u[e - 1] == 0x5C) ? nil : q
    }

    private static func isUnterminatedBlockComment(_ tok: SQLToken, _ u: UnsafeBufferPointer<UInt16>) -> Bool {
        let s = tok.range.location
        guard tok.range.length >= 2, u[s] == 0x2F, u[s + 1] == 0x2A else { return false }
        let e = s + tok.range.length
        return !(tok.range.length >= 4 && u[e - 2] == 0x2A && u[e - 1] == 0x2F)
    }

    /// `DELIMITER xx` at the start of a statement. Same reading as `StatementSplitter`.
    private static func delimiterCommand(_ tok: SQLToken, _ lexer: SQLLexer) -> (value: [UInt16], lineEnd: Int)? {
        guard tok.range.length == 9, tok.kind == .keyword || tok.kind == .identifier else { return nil }
        var i = tok.range.location
        for w in "DELIMITER".utf16 {
            if lexer.u[i] & 0xDF != w { return nil }
            i += 1
        }
        let after = tok.range.location + tok.range.length
        guard after < lexer.n, lexer.u[after] == 0x20 || lexer.u[after] == 0x09 else { return nil }
        var e = lexer.pos
        while e < lexer.n && lexer.u[e] != 0x0A && lexer.u[e] != 0x0D { e += 1 }
        var a = lexer.pos
        while a < e && lexer.u[a] <= 0x20 { a += 1 }
        var b = a
        while b < e && lexer.u[b] > 0x20 { b += 1 }
        return (b > a ? Array(lexer.u[a..<b]) : lexer.delimiter, e)
    }
}
