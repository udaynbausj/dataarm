import Foundation

/// One statement cut out of a script.
public struct SQLStatement: Hashable, Sendable {
    /// The statement without its closing delimiter and without leading or trailing comments.
    public var text: String
    /// UTF-16 range of `text` in the script.
    public var range: NSRange
    /// Offset just after the closing delimiter, or the end of `range` when there is none.
    public var endOffset: Int

    public init(text: String, range: NSRange, endOffset: Int) {
        self.text = text
        self.range = range
        self.endOffset = endOffset
    }
}

/// Splits a script into statements. A `;` inside a string, comment or backtick name does not end a
/// statement. The `DELIMITER` client command changes the end marker, as in the `mysql` shell.
public enum StatementSplitter {
    public static func split(_ script: String) -> [SQLStatement] {
        scan(script).statements
    }

    /// The statement the cursor is in. Just after a `;` still means the statement before it.
    /// In blank space between two statements it means the next one, or the previous one if none follows.
    public static func statement(at offset: Int, in script: String) -> SQLStatement? {
        statement(at: offset, among: split(script))
    }

    /// Same as above for a script that is already split (cheap to call on every cursor move).
    public static func statement(at offset: Int, among statements: [SQLStatement]) -> SQLStatement? {
        for s in statements where offset >= s.range.location && offset <= s.endOffset {
            return s
        }
        if let next = statements.first(where: { $0.range.location > offset }) { return next }
        return statements.last
    }

    /// `usedDelimiterCommand` is true if the script contains a `DELIMITER` line. The server does not
    /// understand that command, so callers that guard writes treat such scripts with care.
    static func scan(_ script: String) -> (statements: [SQLStatement], usedDelimiterCommand: Bool) {
        let units = Array(script.utf16)
        return units.withUnsafeBufferPointer { buf in
            var lexer = SQLLexer(buf)
            var out: [SQLStatement] = []
            var usedCommand = false
            var start = -1
            var end = 0

            func emit(termEnd: Int) {
                let r = NSRange(location: start, length: end - start)
                let text = String(decoding: buf[start..<end], as: UTF16.self)
                out.append(SQLStatement(text: text, range: r, endOffset: termEnd))
            }

            while true {
                lexer.skipSpace()
                if lexer.pos >= lexer.n { break }
                if lexer.atDelimiter() {
                    let termEnd = lexer.pos + lexer.delimiter.count
                    if start >= 0 { emit(termEnd: termEnd) }
                    lexer.pos = termEnd
                    start = -1
                    continue
                }
                guard let tok = lexer.next() else { break }
                if tok.kind == .comment { continue }
                if start < 0 {
                    if isDelimiterCommand(tok, lexer) {
                        usedCommand = true
                        var e = lexer.pos
                        while e < lexer.n && buf[e] != 0x0A && buf[e] != 0x0D { e += 1 }
                        var a = lexer.pos
                        while a < e && buf[a] <= 0x20 { a += 1 }
                        var b = a
                        while b < e && buf[b] > 0x20 { b += 1 }
                        if b > a { lexer.setDelimiter(Array(buf[a..<b])) }
                        lexer.pos = e
                        continue
                    }
                    start = tok.range.location
                }
                end = tok.range.location + tok.range.length
            }
            if start >= 0 { emit(termEnd: end) }
            return (out, usedCommand)
        }
    }

    private static func isDelimiterCommand(_ tok: SQLToken, _ lexer: SQLLexer) -> Bool {
        guard tok.range.length == 9, tok.kind == .keyword || tok.kind == .identifier else { return false }
        let word = "DELIMITER".utf16
        var i = tok.range.location
        for w in word {
            if lexer.u[i] & 0xDF != w { return false }
            i += 1
        }
        let after = tok.range.location + tok.range.length
        return after < lexer.n && (lexer.u[after] == 0x20 || lexer.u[after] == 0x09)
    }
}
