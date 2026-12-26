import Foundation

public struct JSONExportOptions: Sendable {
    /// One JSON object per line instead of one big array.
    public var lines: Bool
    /// Write DECIMAL and BIGINT numbers that a JavaScript reader would round (more than 15 digits) as strings.
    /// Off by default: JSON allows any digits, so the number text is kept as it is.
    public var bigNumbersAsStrings: Bool
    /// One key per line, indented. Ignored for JSON Lines, which is one object per line by definition.
    public var pretty: Bool
    /// `{"columns": […], "rows": [[…], …]}` instead of an array of objects. Ignored for JSON Lines.
    public var arrays: Bool

    public init(lines: Bool = false, bigNumbersAsStrings: Bool = false, pretty: Bool = false, arrays: Bool = false) {
        self.lines = lines
        self.bigNumbersAsStrings = bigNumbersAsStrings
        self.pretty = pretty
        self.arrays = arrays
    }
}

/// Streams rows as a JSON array of objects (or JSON Lines). Never holds more than one batch.
/// - Number columns are bare when the text is a valid JSON number, otherwise strings.
/// - JSON columns are embedded as they are when valid.
/// - NULL is `null`; binary is base64.
public final class JSONWriter: ExportWriter {
    private let out: BufferedOutput
    private let options: JSONExportOptions
    private var keys: [String] = []
    private var kinds: [ColumnKind] = []
    private var count = 0

    public init(sink: ExportSink, options: JSONExportOptions = JSONExportOptions()) {
        out = BufferedOutput(sink: sink)
        self.options = options
    }

    public func begin(columns: [ResultColumn]) throws {
        kinds = columns.map(\.kind)
        let pretty = options.pretty && !options.lines && !options.arrays
        keys = columns.map { JSONWriter.quote($0.name) + (pretty ? ": " : ":") }
        if options.arrays && !options.lines {
            try out.append("{\"columns\":[" + columns.map { JSONWriter.quote($0.name) }.joined(separator: ",") + "],\"rows\":[")
        } else if !options.lines {
            try out.append("[")
        }
    }

    public func write(rows: [Row]) throws {
        if options.arrays && !options.lines {
            for row in rows {
                try out.append(count == 0 ? "\n  [" : ",\n  [")
                count += 1
                for i in 0..<min(row.count, kinds.count) {
                    if i > 0 { try out.append(",") }
                    try out.append(value(row[i], kind: kinds[i]))
                }
                try out.append("]")
            }
            return
        }
        let pretty = options.pretty && !options.lines
        for row in rows {
            if pretty {
                try out.append(count == 0 ? "\n  {" : ",\n  {")
                count += 1
                for i in 0..<min(row.count, keys.count) {
                    try out.append(i == 0 ? "\n    " : ",\n    ")
                    try out.append(keys[i])
                    try out.append(value(row[i], kind: kinds[i]))
                }
                try out.append("\n  }")
                continue
            }
            if options.lines {
                if count > 0 { try out.append("\n") }
            } else {
                try out.append(count == 0 ? "\n  " : ",\n  ")
            }
            count += 1
            try out.append("{")
            for i in 0..<min(row.count, keys.count) {
                if i > 0 { try out.append(",") }
                try out.append(keys[i])
                try out.append(value(row[i], kind: kinds[i]))
            }
            try out.append("}")
        }
    }

    public func finish() throws {
        if options.lines {
            if count > 0 { try out.append("\n") }
        } else if options.arrays {
            try out.append(count == 0 ? "]}\n" : "\n]}\n")
        } else {
            try out.append(count == 0 ? "]\n" : "\n]\n")
        }
        try out.finish()
    }

    func value(_ cell: CellValue, kind: ColumnKind) -> String {
        switch cell {
        case .null: return "null"
        case .bytes(let d): return "\"" + d.base64EncodedString() + "\""
        case .text(let s):
            if kind.isNumeric, JSONWriter.isJSONNumber(s) {
                if options.bigNumbersAsStrings, kind != .float, JSONWriter.significantDigits(s) > 15 {
                    return "\"" + s + "\""
                }
                return s
            }
            if kind == .json, let compact = JSONWriter.compactJSON(s) { return compact }
            return JSONWriter.quote(s)
        }
    }

    static func quote(_ s: String) -> String {
        var out = "\""
        out.reserveCapacity(s.utf8.count + 2)
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }

    /// `-?(0|[1-9]\d*)(\.\d+)?([eE][+-]?\d+)?`
    static func isJSONNumber(_ s: String) -> Bool {
        let u = Array(s.utf8)
        var i = 0
        let n = u.count
        func digit(_ k: Int) -> Bool { k < n && u[k] >= 0x30 && u[k] <= 0x39 }
        if i < n && u[i] == 0x2D { i += 1 }
        guard digit(i) else { return false }
        if u[i] == 0x30 { i += 1 } else { while digit(i) { i += 1 } }
        if i < n && u[i] == 0x2E {
            i += 1
            guard digit(i) else { return false }
            while digit(i) { i += 1 }
        }
        if i < n && (u[i] | 0x20) == 0x65 {
            i += 1
            if i < n && (u[i] == 0x2B || u[i] == 0x2D) { i += 1 }
            guard digit(i) else { return false }
            while digit(i) { i += 1 }
        }
        return i == n
    }

    static func significantDigits(_ s: String) -> Int {
        var count = 0
        var leading = true
        for b in s.utf8 {
            if b == 0x65 || b == 0x45 { break }
            guard b >= 0x30 && b <= 0x39 else { continue }
            if leading && b == 0x30 { continue }
            leading = false
            count += 1
        }
        return count
    }

    /// Returns the JSON with white space outside strings removed (so it fits on one line),
    /// or nil if the text is not valid JSON.
    static func compactJSON(_ s: String) -> String? {
        guard let data = s.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil
        else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(data.count)
        var inString = false
        var escaped = false
        for b in data {
            if inString {
                out.append(b)
                if escaped { escaped = false } else if b == 0x5C { escaped = true } else if b == 0x22 { inString = false }
            } else if b == 0x22 {
                inString = true
                out.append(b)
            } else if b != 0x20 && b != 0x0A && b != 0x0D && b != 0x09 {
                out.append(b)
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}
