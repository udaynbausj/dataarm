import Foundation

/// Reads MySQL column type text from `information_schema.COLUMNS`.
enum ColumnTypes {
    /// `data_type` is the bare type (`int`, `enum`); `columnType` is the full one (`tinyint(1)`).
    static func kind(dataType: String, columnType: String) -> ColumnKind {
        switch dataType.lowercased() {
        case "tinyint":
            return columnType.lowercased().hasPrefix("tinyint(1)") && !columnType.lowercased().contains("unsigned")
                ? .boolean : .integer
        case "smallint", "mediumint", "int", "integer", "bigint": return .integer
        case "decimal", "numeric": return .decimal
        case "float", "double", "real": return .float
        case "bit": return .bit
        case "char", "varchar", "tinytext", "text", "mediumtext", "longtext": return .text
        case "json": return .json
        case "enum": return .enumeration
        case "set": return .set
        case "date": return .date
        case "time": return .time
        case "datetime", "timestamp": return .datetime
        case "year": return .year
        case "binary", "varbinary", "tinyblob", "blob", "mediumblob", "longblob", "vector": return .binary
        case "geometry", "point", "linestring", "polygon", "multipoint", "multilinestring", "multipolygon",
             "geometrycollection", "geomcollection":
            return .geometry
        default: return .other
        }
    }

    /// The values inside `enum('a','b')` or `set(...)`. In this text MySQL doubles quotes (`''`)
    /// and escapes backslashes (`\\`); values may contain commas.
    static func allowedValues(columnType: String) -> [String] {
        guard let open = columnType.firstIndex(of: "("), columnType.hasSuffix(")") else { return [] }
        let head = columnType[..<open].lowercased()
        guard head == "enum" || head == "set" else { return [] }
        // Scalars, not Characters: "\r\n" inside a value must stay two scalars we can walk.
        let body = Array(columnType[columnType.index(after: open)..<columnType.index(before: columnType.endIndex)].unicodeScalars)

        var values: [String] = []
        var i = 0
        while i < body.count {
            guard body[i] == "'" else { i += 1; continue } // skip commas and spaces between values
            i += 1
            var value = String.UnicodeScalarView()
            while i < body.count {
                let c = body[i]
                if c == "'" {
                    if i + 1 < body.count && body[i + 1] == "'" {
                        value.append("'" as Unicode.Scalar)
                        i += 2
                        continue
                    }
                    i += 1
                    break
                }
                if c == "\\" && i + 1 < body.count {
                    let n = body[i + 1]
                    switch n {
                    case "0": value.append("\0" as Unicode.Scalar)
                    case "n": value.append("\n" as Unicode.Scalar)
                    case "r": value.append("\r" as Unicode.Scalar)
                    case "t": value.append("\t" as Unicode.Scalar)
                    case "Z": value.append("\u{1A}" as Unicode.Scalar)
                    default: value.append(n)
                    }
                    i += 2
                    continue
                }
                value.append(c)
                i += 1
            }
            values.append(String(value))
        }
        return values
    }
}
