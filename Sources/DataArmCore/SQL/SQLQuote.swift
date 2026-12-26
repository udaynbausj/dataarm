import Foundation

/// Quoting for identifiers and values. All SQL we build from user input goes through here.
public enum SQLQuote {
    /// `` `name` `` with inner backticks doubled.
    public static func identifier(_ name: String) -> String {
        "`" + name.replacingOccurrences(of: "`", with: "``") + "`"
    }

    /// `` `db`.`table` ``. An empty database gives just the table.
    public static func qualified(database: String, table: String) -> String {
        database.isEmpty ? identifier(table) : identifier(database) + "." + identifier(table)
    }

    /// `'text'` with `\`, `'`, NUL, newlines, carriage returns and Ctrl-Z escaped.
    public static func string(_ s: String) -> String {
        var out = "'"
        out.reserveCapacity(s.utf8.count + 2)
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "'": out += "\\'"
            case "\0": out += "\\0"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\u{1A}": out += "\\Z"
            default: out.unicodeScalars.append(scalar)
            }
        }
        out += "'"
        return out
    }

    /// A value as SQL text.
    /// - `.null` is `NULL`.
    /// - Text in a number column is bare only if it really is a number; otherwise it is quoted.
    /// - Bytes are `0x…` hex (`''` when empty).
    public static func literal(_ value: CellValue, kind: ColumnKind) -> String {
        switch value {
        case .null:
            return "NULL"
        case .bytes(let data):
            return hex(data)
        case .text(let s):
            if kind.isNumeric && isPlainNumber(s) { return s }
            return string(s)
        }
    }

    public static func hex(_ data: Data) -> String {
        if data.isEmpty { return "''" }
        var out = "0x"
        out.reserveCapacity(2 + data.count * 2)
        let digits = Array("0123456789ABCDEF".utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(data.count * 2)
        for b in data {
            bytes.append(digits[Int(b >> 4)])
            bytes.append(digits[Int(b & 0x0F)])
        }
        out += String(decoding: bytes, as: UTF8.self)
        return out
    }

    /// `-?digits[.digits][e[+-]digits]` or `-?.digits...`. No spaces, no `+`, no `NaN`.
    public static func isPlainNumber(_ s: String) -> Bool {
        let u = Array(s.utf8)
        var i = 0
        let n = u.count
        if i < n && u[i] == 0x2D { i += 1 }
        var digits = 0
        while i < n, u[i] >= 0x30, u[i] <= 0x39 { i += 1; digits += 1 }
        if i < n && u[i] == 0x2E {
            i += 1
            while i < n, u[i] >= 0x30, u[i] <= 0x39 { i += 1; digits += 1 }
        }
        if digits == 0 { return false }
        if i < n && (u[i] | 0x20) == 0x65 {
            i += 1
            if i < n && (u[i] == 0x2B || u[i] == 0x2D) { i += 1 }
            var e = 0
            while i < n, u[i] >= 0x30, u[i] <= 0x39 { i += 1; e += 1 }
            if e == 0 { return false }
        }
        return i == n
    }
}

extension ColumnKind {
    /// Kinds whose text can be written without quotes when it is a valid number.
    public var isNumeric: Bool {
        switch self {
        case .integer, .decimal, .float, .year, .boolean: return true
        default: return false
        }
    }
}
