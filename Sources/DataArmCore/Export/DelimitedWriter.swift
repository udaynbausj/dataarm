import Foundation

public struct DelimitedOptions: Sendable, Equatable {
    public var delimiter: String
    public var includeHeader: Bool
    /// Text written for NULL. Empty by default, so NULL and empty text look the same unless this is set.
    public var nullText: String
    public var lineEnding: LineEnding
    /// A UTF-8 byte order mark at the start. Excel needs it to read non-ASCII text.
    public var byteOrderMark: Bool
    /// Any text between rows. Replaces `lineEnding` when set.
    public var rowSeparator: String?
    /// One character, or empty for no quoting at all.
    public var quote: String
    public var quotePolicy: QuotePolicy
    public var quoteEscape: QuoteEscape
    public var trim: Bool
    /// A first column `#` with 1, 2, 3, …
    public var rowNumbers: Bool
    public var binary: BinaryFormat

    public init(delimiter: String = ",", includeHeader: Bool = true, nullText: String = "",
                lineEnding: LineEnding = .lf, byteOrderMark: Bool = false, rowSeparator: String? = nil,
                quote: String = "\"", quotePolicy: QuotePolicy = .asNeeded, quoteEscape: QuoteEscape = .duplicate,
                trim: Bool = false, rowNumbers: Bool = false, binary: BinaryFormat = .hex) {
        self.delimiter = delimiter
        self.includeHeader = includeHeader
        self.nullText = nullText
        self.lineEnding = lineEnding
        self.byteOrderMark = byteOrderMark
        self.rowSeparator = rowSeparator
        self.quote = quote
        self.quotePolicy = quotePolicy
        self.quoteEscape = quoteEscape
        self.trim = trim
        self.rowNumbers = rowNumbers
        self.binary = binary
    }

    public static let csv = DelimitedOptions()
    public static let tsv = DelimitedOptions(delimiter: "\t")
}

/// CSV, TSV, pipe-separated and custom. By default a field is quoted only when it has to be (RFC 4180):
/// when it holds the delimiter, a quote, or a line break. Quotes inside are doubled.
/// Binary values are `0x…` hex unless the options say otherwise.
public final class DelimitedWriter: ExportWriter {
    private let out: BufferedOutput
    private let options: DelimitedOptions
    private let delimiterBytes: [UInt8]
    private let newline: [UInt8]
    private let quoteBytes: [UInt8]
    private var rowNumber = 0
    /// Bytes that force quotes when the policy is "as needed".
    private let specials: Set<UInt8>

    public init(sink: ExportSink, options: DelimitedOptions = .csv) {
        out = BufferedOutput(sink: sink)
        self.options = options
        delimiterBytes = Array(options.delimiter.utf8)
        newline = Array((options.rowSeparator ?? options.lineEnding.text).utf8)
        quoteBytes = Array(options.quote.utf8)
        var s: Set<UInt8> = [0x0A, 0x0D]
        s.formUnion(quoteBytes)
        if delimiterBytes.count == 1 { s.formUnion(delimiterBytes) }
        specials = s
    }

    public func begin(columns: [ResultColumn]) throws {
        if options.byteOrderMark { try out.append(bytes: [0xEF, 0xBB, 0xBF]) }
        if options.includeHeader {
            var first = true
            if options.rowNumbers {
                try field(Array("#".utf8))
                first = false
            }
            for c in columns {
                if !first { try out.append(bytes: delimiterBytes) }
                first = false
                try field(Array(c.name.utf8))
            }
            try out.append(bytes: newline)
        }
    }

    public func write(rows: [Row]) throws {
        for row in rows {
            var first = true
            if options.rowNumbers {
                rowNumber += 1
                try field(Array(String(rowNumber).utf8))
                first = false
            }
            for cell in row {
                if !first { try out.append(bytes: delimiterBytes) }
                first = false
                switch cell {
                case .null: try out.append(bytes: Array(options.nullText.utf8))
                case .text(let s):
                    try field(Array((options.trim ? s.trimmingCharacters(in: .whitespacesAndNewlines) : s).utf8))
                case .bytes(let d):
                    switch options.binary {
                    case .hex: try field(d.isEmpty ? [] : Array(SQLQuote.hex(d).utf8))
                    case .base64: try field(Array(d.base64EncodedString().utf8))
                    case .skip: try field([])
                    }
                }
            }
            try out.append(bytes: newline)
        }
    }

    public func finish() throws { try out.finish() }

    private func field(_ bytes: [UInt8]) throws {
        let quoted: Bool
        switch options.quotePolicy {
        case .never: quoted = false
        case .always: quoted = !quoteBytes.isEmpty
        case .asNeeded: quoted = !quoteBytes.isEmpty && needsQuotes(bytes)
        }
        guard quoted else {
            try out.append(bytes: bytes)
            return
        }
        var q: [UInt8] = quoteBytes
        q.reserveCapacity(bytes.count + 4)
        let backslash = options.quoteEscape == .backslash
        var i = 0
        let n = bytes.count
        let qn = quoteBytes.count
        while i < n {
            let b = bytes[i]
            if b == quoteBytes[0], i + qn <= n, qn == 1 || Array(bytes[i..<(i + qn)]) == quoteBytes {
                q.append(contentsOf: backslash ? [0x5C] : quoteBytes)
                q.append(contentsOf: quoteBytes)
                i += qn
                continue
            }
            if backslash, b == 0x5C { q.append(0x5C) }
            q.append(b)
            i += 1
        }
        q.append(contentsOf: quoteBytes)
        try out.append(bytes: q)
    }

    private func needsQuotes(_ bytes: [UInt8]) -> Bool {
        for b in bytes where specials.contains(b) { return true }
        let d = delimiterBytes
        if d.count > 1 { return contains(bytes, d) }
        if newline.count > 1 || (newline.count == 1 && newline[0] != 0x0A && newline[0] != 0x0D) {
            return contains(bytes, newline)
        }
        return false
    }

    private func contains(_ bytes: [UInt8], _ needle: [UInt8]) -> Bool {
        guard let n0 = needle.first, bytes.count >= needle.count else { return false }
        var i = 0
        while i + needle.count <= bytes.count {
            if bytes[i] == n0 && Array(bytes[i..<(i + needle.count)]) == needle { return true }
            i += 1
        }
        return false
    }
}
