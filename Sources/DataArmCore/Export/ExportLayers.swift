import Foundation

/// Converts the UTF-8 the writers produce into the file's encoding. Writers hand it chunks that end
/// between values, but a chunk could still end inside a character, so it keeps an unfinished tail.
final class EncodingSink: ExportSink {
    private let inner: ExportSink
    private let encoding: ExportEncoding
    private var carry: [UInt8] = []
    private(set) var replacements = 0

    init(_ inner: ExportSink, encoding: ExportEncoding) throws {
        self.inner = inner
        self.encoding = encoding
        switch encoding {
        case .utf8BOM: try inner.write([0xEF, 0xBB, 0xBF])
        case .utf16LE: try inner.write([0xFF, 0xFE])
        case .utf8, .latin1: break
        }
    }

    func write(_ bytes: [UInt8]) throws {
        if encoding == .utf8 || encoding == .utf8BOM {
            try inner.write(bytes)
            return
        }
        var data = carry + bytes
        let keep = Self.incompleteTail(data)
        carry = Array(data.suffix(keep))
        data.removeLast(keep)
        try inner.write(convert(data))
    }

    func close() throws {
        if !carry.isEmpty {
            let rest = carry
            carry = []
            if encoding == .utf16LE || encoding == .latin1 { try inner.write(convert(rest)) }
        }
        try inner.close()
    }

    private func convert(_ utf8: [UInt8]) -> [UInt8] {
        let text = String(decoding: utf8, as: UTF8.self)
        switch encoding {
        case .utf16LE:
            var out: [UInt8] = []
            out.reserveCapacity(utf8.count * 2)
            for unit in text.utf16 {
                out.append(UInt8(unit & 0xFF))
                out.append(UInt8(unit >> 8))
            }
            return out
        case .latin1:
            var out: [UInt8] = []
            out.reserveCapacity(utf8.count)
            for scalar in text.unicodeScalars {
                if scalar.value <= 0xFF {
                    out.append(UInt8(scalar.value))
                } else {
                    out.append(0x3F)
                    replacements += 1
                }
            }
            return out
        default:
            return utf8
        }
    }

    /// How many bytes at the end belong to a character that is not complete yet.
    static func incompleteTail(_ bytes: [UInt8]) -> Int {
        var i = bytes.count - 1
        var back = 0
        while i >= 0, back < 3 {
            let b = bytes[i]
            if b & 0xC0 == 0x80 {
                i -= 1
                back += 1
                continue
            }
            let need = b >= 0xF0 ? 4 : b >= 0xE0 ? 3 : b >= 0xC0 ? 2 : 1
            return need > back + 1 ? back + 1 : 0
        }
        return 0
    }
}

/// Passes writes on and counts the bytes. With a limit, going over it is an error (the clipboard).
final class CountingSink: ExportSink, @unchecked Sendable {
    private let inner: ExportSink
    private let limit: UInt64?
    private let lock = NSLock()
    private var total: UInt64 = 0

    init(_ inner: ExportSink, limit: UInt64? = nil) {
        self.inner = inner
        self.limit = limit
    }

    var bytes: UInt64 { lock.withLock { total } }

    func write(_ bytes: [UInt8]) throws {
        let now = lock.withLock { () -> UInt64 in
            total += UInt64(bytes.count)
            return total
        }
        if let limit, now > limit {
            throw DataArmError.invalid("This is too big to copy (over \(limit / 1_000_000) MB). Export it to a file instead.")
        }
        try inner.write(bytes)
    }

    func close() throws { try inner.close() }
}

/// Swaps rows and columns: each column becomes a row that starts with the column's name.
/// Holds everything until `finish`, so it refuses more than `limit` rows.
final class TransposeWriter: ExportWriter {
    private let inner: ExportWriter
    private let limit: Int
    private var names: [String] = []
    private var cells: [[CellValue]] = []

    init(_ inner: ExportWriter, limit: Int = ExportOptions.transposeRowLimit) {
        self.inner = inner
        self.limit = limit
    }

    func begin(columns: [ResultColumn]) throws {
        names = columns.map(\.name)
        cells = Array(repeating: [], count: columns.count)
    }

    func write(rows: [Row]) throws {
        for row in rows {
            for i in 0..<min(row.count, cells.count) { cells[i].append(row[i]) }
        }
        if (cells.first?.count ?? 0) > limit {
            throw DataArmError.invalid("Swapping rows and columns works for up to \(limit) rows. Turn it off, or filter the data first.")
        }
    }

    func finish() throws {
        let count = cells.first?.count ?? 0
        var columns = [ResultColumn(name: "column", typeName: "TEXT", kind: .text)]
        columns += (0..<count).map { ResultColumn(name: "\($0 + 1)", typeName: "TEXT", kind: .text) }
        try inner.begin(columns: columns)
        let rows = names.enumerated().map { i, name -> Row in [.text(name)] + cells[i] }
        try inner.write(rows: rows)
        try inner.finish()
    }
}

/// Picks and orders the columns the user ticked.
struct ColumnProjection {
    let indexes: [Int]?
    let columns: [ResultColumn]

    init(names: [String]?, from all: [ResultColumn]) throws {
        guard let names else {
            indexes = nil
            columns = all
            return
        }
        guard !names.isEmpty else { throw DataArmError.invalid("Tick at least one column to export.") }
        var picked: [Int] = []
        for name in names {
            guard let i = all.firstIndex(where: { $0.name == name }) else {
                throw DataArmError.invalid("The column \(name) is not in the result any more.")
            }
            picked.append(i)
        }
        indexes = picked == Array(all.indices) ? nil : picked
        columns = picked.map { all[$0] }
    }

    func apply(_ rows: [Row]) -> [Row] {
        guard let indexes else { return rows }
        return rows.map { row in indexes.map { $0 < row.count ? row[$0] : .null } }
    }
}

/// Lists of one column's values for pasting into a query.
public enum ValueList {
    /// `('a', 'b', 3)` with NULLs dropped, because `IN (NULL)` never matches.
    public static func whereIn(_ values: [CellValue], kind: ColumnKind) -> String {
        "(" + values.compactMap { v -> String? in
            if case .null = v { return nil }
            return SQLQuote.literal(v, kind: kind)
        }.joined(separator: ", ") + ")"
    }

    /// `a, b, 3`, as the text is, NULL as `NULL`.
    public static func commaSeparated(_ values: [CellValue]) -> String {
        values.map { v -> String in
            switch v {
            case .null: return "NULL"
            case .text(let s): return s
            case .bytes(let d): return SQLQuote.hex(d)
            }
        }.joined(separator: ", ")
    }
}
