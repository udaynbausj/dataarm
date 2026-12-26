import Foundation

public enum SQLTokenKind: UInt8, Sendable {
    case keyword
    /// A built-in function name followed by `(`.
    case function
    case identifier
    /// `` `name` ``
    case quotedIdentifier
    /// `'text'` or `"text"`
    case string
    case number
    case comment
    case `operator`
    case punctuation
    /// `@x` or `@@x`
    case variable
    /// `?` or `:name`
    case placeholder
}

public struct SQLToken: Hashable, Sendable {
    public var kind: SQLTokenKind
    /// UTF-16 offsets, so it can be used directly with `NSTextView` and `NSRange`.
    public var range: NSRange

    public init(kind: SQLTokenKind, range: NSRange) {
        self.kind = kind
        self.range = range
    }
}

/// Turns MySQL text into tokens. White space is skipped (it has no token).
/// Never crashes: an unterminated string or comment simply runs to the end of the text.
public enum SQLTokenizer {
    public static func tokenize(_ text: String) -> [SQLToken] {
        tokenize(utf16: Array(text.utf16))
    }

    public static func tokenize(utf16 units: [UInt16]) -> [SQLToken] {
        units.withUnsafeBufferPointer { buf in
            var lexer = SQLLexer(buf)
            var out: [SQLToken] = []
            out.reserveCapacity(units.count / 4)
            while let t = lexer.next() { out.append(t) }
            return out
        }
    }

    public static func isKeyword(_ word: String) -> Bool {
        SQLWords.keywords.contains(word.uppercased())
    }

    public static func isFunction(_ word: String) -> Bool {
        SQLWords.functions.contains(word.uppercased())
    }

    public static var keywords: Set<String> { SQLWords.keywords }
    public static var functions: Set<String> { SQLWords.functions }
}

// MARK: - Lexer

/// Reads one token at a time from a UTF-16 buffer. Internal: the splitter drives it directly
/// so it can stop at a custom `DELIMITER`.
struct SQLLexer {
    let u: UnsafeBufferPointer<UInt16>
    let n: Int
    var pos = 0
    private(set) var delimiter: [UInt16] = [0x3B]
    private var customDelimiter = false

    init(_ buffer: UnsafeBufferPointer<UInt16>) {
        u = buffer
        n = buffer.count
    }

    mutating func setDelimiter(_ d: [UInt16]) {
        delimiter = d
        customDelimiter = d != [0x3B]
    }

    @inline(__always) static func isSpace(_ c: UInt16) -> Bool { c <= 0x20 }

    @inline(__always) static func isWordChar(_ c: UInt16) -> Bool {
        (c >= 0x61 && c <= 0x7A) || (c >= 0x41 && c <= 0x5A) || (c >= 0x30 && c <= 0x39)
            || c == 0x5F || c == 0x24 || c >= 0x80
    }

    @inline(__always) static func isDigit(_ c: UInt16) -> Bool { c >= 0x30 && c <= 0x39 }
    @inline(__always) static func isAlpha(_ c: UInt16) -> Bool {
        (c >= 0x61 && c <= 0x7A) || (c >= 0x41 && c <= 0x5A) || c == 0x5F || c >= 0x80
    }
    @inline(__always) static func isHex(_ c: UInt16) -> Bool {
        isDigit(c) || (c >= 0x61 && c <= 0x66) || (c >= 0x41 && c <= 0x46)
    }

    mutating func skipSpace() {
        while pos < n && u[pos] <= 0x20 { pos += 1 }
    }

    func matchesDelimiter(at i: Int) -> Bool {
        let d = delimiter
        if i + d.count > n { return false }
        for k in 0..<d.count where u[i + k] != d[k] { return false }
        return true
    }

    func atDelimiter() -> Bool { matchesDelimiter(at: pos) }

    mutating func next() -> SQLToken? {
        skipSpace()
        guard pos < n else { return nil }
        let start = pos
        let c = u[pos]
        let kind: SQLTokenKind

        switch c {
        case 0x27, 0x22: // ' "
            scanQuoted(c)
            kind = .string
        case 0x60: // `
            scanQuoted(c)
            kind = .quotedIdentifier
        case 0x23: // #
            scanLine()
            kind = .comment
        case 0x2D where pos + 1 < n && u[pos + 1] == 0x2D && (pos + 2 >= n || u[pos + 2] <= 0x20):
            scanLine()
            kind = .comment
        case 0x2F where pos + 1 < n && u[pos + 1] == 0x2A:
            pos += 2
            while pos < n {
                if u[pos] == 0x2A && pos + 1 < n && u[pos + 1] == 0x2F { pos += 2; break }
                pos += 1
            }
            kind = .comment
        case 0x40: // @
            pos += 1
            if pos < n && u[pos] == 0x40 { pos += 1 }
            if pos < n && (u[pos] == 0x27 || u[pos] == 0x22 || u[pos] == 0x60) {
                scanQuoted(u[pos])
            } else {
                while pos < n && (SQLLexer.isWordChar(u[pos]) || u[pos] == 0x2E) {
                    if customDelimiter && matchesDelimiter(at: pos) { break }
                    pos += 1
                }
            }
            kind = .variable
        case 0x3F: // ?
            pos += 1
            kind = .placeholder
        case 0x3A where pos + 1 < n && SQLLexer.isAlpha(u[pos + 1]): // :name
            pos += 1
            scanWord()
            kind = .placeholder
        case 0x30...0x39:
            kind = scanNumber()
        case 0x2E where pos + 1 < n && SQLLexer.isDigit(u[pos + 1]):
            kind = scanNumber()
        case _ where SQLLexer.isAlpha(c) || c == 0x24:
            kind = scanWordToken()
        case 0x28, 0x29, 0x2C, 0x3B, 0x2E, 0x5B, 0x5D, 0x7B, 0x7D:
            pos += 1
            kind = .punctuation
        case 0x3A where !(pos + 1 < n && u[pos + 1] == 0x3D): // `:` but not `:=`
            pos += 1
            kind = .punctuation
        default:
            scanOperator()
            kind = .operator
        }
        return SQLToken(kind: kind, range: NSRange(location: start, length: pos - start))
    }

    private mutating func scanLine() {
        while pos < n && u[pos] != 0x0A { pos += 1 }
    }

    /// `pos` is on the opening quote. Handles backslash escapes and doubled quotes.
    private mutating func scanQuoted(_ q: UInt16) {
        pos += 1
        let backslash = q != 0x60
        while pos < n {
            let c = u[pos]
            if backslash && c == 0x5C {
                pos += 2
                continue
            }
            if c == q {
                if pos + 1 < n && u[pos + 1] == q {
                    pos += 2
                    continue
                }
                pos += 1
                return
            }
            pos += 1
        }
        pos = n
    }

    private mutating func scanWord() {
        while pos < n && SQLLexer.isWordChar(u[pos]) {
            if customDelimiter && matchesDelimiter(at: pos) { break }
            pos += 1
        }
    }

    private mutating func scanWordToken() -> SQLTokenKind {
        let start = pos
        var ascii = true
        while pos < n && SQLLexer.isWordChar(u[pos]) {
            if customDelimiter && matchesDelimiter(at: pos) { break }
            if u[pos] >= 0x80 { ascii = false }
            pos += 1
        }
        let len = pos - start
        // x'..' b'..' n'..' literals
        if len == 1 && pos < n && u[pos] == 0x27 {
            let ch = u[start] | 0x20
            if ch == 0x78 || ch == 0x62 || ch == 0x6E {
                scanQuoted(0x27)
                return .string
            }
        }
        guard ascii && len <= SQLWords.maxWordLength,
              let flags = SQLWords.table[SQLWords.hash(u, start, pos)] else { return .identifier }
        let callLike = pos < n && u[pos] == 0x28
        if flags & SQLWords.functionFlag != 0 && callLike { return .function }
        if flags & SQLWords.keywordFlag != 0 { return .keyword }
        return .identifier
    }

    private mutating func scanNumber() -> SQLTokenKind {
        let start = pos
        if u[pos] == 0x30 && pos + 1 < n {
            let x = u[pos + 1] | 0x20
            if x == 0x78 && pos + 2 < n && SQLLexer.isHex(u[pos + 2]) {
                pos += 2
                while pos < n && SQLLexer.isHex(u[pos]) { pos += 1 }
                return finishNumber(start)
            }
            if x == 0x62 && pos + 2 < n && (u[pos + 2] == 0x30 || u[pos + 2] == 0x31) {
                pos += 2
                while pos < n && (u[pos] == 0x30 || u[pos] == 0x31) { pos += 1 }
                return finishNumber(start)
            }
        }
        while pos < n && SQLLexer.isDigit(u[pos]) { pos += 1 }
        if pos < n && u[pos] == 0x2E && !(customDelimiter && matchesDelimiter(at: pos)) {
            // `1.` or `1.5`; but `t1.col` never gets here because `t1` is a word.
            pos += 1
            while pos < n && SQLLexer.isDigit(u[pos]) { pos += 1 }
        }
        if pos < n && (u[pos] | 0x20) == 0x65 {
            var p = pos + 1
            if p < n && (u[p] == 0x2B || u[p] == 0x2D) { p += 1 }
            if p < n && SQLLexer.isDigit(u[p]) {
                while p < n && SQLLexer.isDigit(u[p]) { p += 1 }
                pos = p
            }
        }
        return finishNumber(start)
    }

    /// A number glued to letters (`1abc`) is an identifier, e.g. a table called `2024_sales`.
    private mutating func finishNumber(_ start: Int) -> SQLTokenKind {
        if pos < n && SQLLexer.isAlpha(u[pos]) && !(customDelimiter && matchesDelimiter(at: pos)) {
            scanWord()
            return .identifier
        }
        return .number
    }

    private mutating func scanOperator() {
        let c = u[pos]
        pos += 1
        guard pos < n else { return }
        let d = u[pos]
        var two = false
        switch (c, d) {
        case (0x3C, 0x3D), (0x3E, 0x3D), (0x3C, 0x3E), (0x21, 0x3D), (0x3C, 0x3C), (0x3E, 0x3E),
             (0x26, 0x26), (0x7C, 0x7C), (0x3A, 0x3D), (0x2D, 0x3E):
            two = true
        default: break
        }
        guard two else { return }
        if customDelimiter && matchesDelimiter(at: pos) { return }
        pos += 1
        // <=>  and  ->>
        if pos < n {
            let e = u[pos]
            if (c == 0x3C && d == 0x3D && e == 0x3E) || (c == 0x2D && d == 0x3E && e == 0x3E) {
                if !(customDelimiter && matchesDelimiter(at: pos)) { pos += 1 }
            }
        }
    }
}
