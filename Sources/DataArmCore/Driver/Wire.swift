import Foundation
import MySQLNIO

// Packet parsing we do ourselves instead of using MySQLNIO's helpers:
// - its column-definition decoder rejects collation ids above 255 and drops most column flags;
// - its OK-packet decoder misreads the `info` text when the server has session tracking but we do not.

/// One column definition as it came off the wire.
struct WireColumn: Sendable {
    var schema: String
    var table: String
    var orgTable: String
    var name: String
    var orgName: String
    var charset: UInt16
    var length: UInt32
    var type: UInt8
    var flags: UInt16
    var decimals: UInt8

    /// The value is raw bytes, not text: binary strings/blobs, BIT and geometry.
    var isBinaryValue: Bool { WireType.isBinary(type: type, charset: charset) }
}

/// Column flag bits from the MySQL protocol.
enum ColumnFlag {
    static let notNull: UInt16 = 0x0001
    static let primaryKey: UInt16 = 0x0002
    static let uniqueKey: UInt16 = 0x0004
    static let multipleKey: UInt16 = 0x0008
    static let blob: UInt16 = 0x0010
    static let unsigned: UInt16 = 0x0020
    static let zerofill: UInt16 = 0x0040
    static let binary: UInt16 = 0x0080
    static let enumeration: UInt16 = 0x0100
    static let autoIncrement: UInt16 = 0x0200
    static let timestamp: UInt16 = 0x0400
    static let set: UInt16 = 0x0800
}

/// Server status bits we read from OK/EOF packets.
enum ServerStatus {
    static let inTransaction: UInt16 = 0x0001
    static let moreResults: UInt16 = 0x0008
}

/// What an OK packet (or the OK/EOF that ends a result set) tells us.
struct WireSummary: Sendable {
    var affectedRows: UInt64 = 0
    var lastInsertID: UInt64 = 0
    var status: UInt16 = 0
    var warnings: UInt16 = 0
}

extension ByteBuffer {
    mutating func dataArmReadLenencInt() -> UInt64? {
        guard let first = readInteger(as: UInt8.self) else { return nil }
        switch first {
        case 0xFC: return readInteger(endianness: .little, as: UInt16.self).map(UInt64.init)
        case 0xFD:
            guard let bytes = readBytes(length: 3) else { return nil }
            return UInt64(bytes[0]) | UInt64(bytes[1]) << 8 | UInt64(bytes[2]) << 16
        case 0xFE: return readInteger(endianness: .little, as: UInt64.self)
        case 0xFB, 0xFF: return nil
        default: return UInt64(first)
        }
    }

    mutating func dataArmReadLenencString() -> String? {
        guard let length = dataArmReadLenencInt(), length <= UInt64(readableBytes) else { return nil }
        return readString(length: Int(length))
    }
}

enum Wire {
    static func protocolError(_ what: String) -> DataArmError {
        .connectionLost("The server sent something unexpected (\(what)). The connection was closed.")
    }

    static func parseColumn(_ packet: inout MySQLPacket) throws -> WireColumn {
        var p = packet.payload
        guard p.dataArmReadLenencString() != nil, // catalog, always "def"
              let schema = p.dataArmReadLenencString(),
              let table = p.dataArmReadLenencString(),
              let orgTable = p.dataArmReadLenencString(),
              let name = p.dataArmReadLenencString(),
              let orgName = p.dataArmReadLenencString(),
              p.dataArmReadLenencInt() != nil, // length of the fixed part, always 0x0c
              let charset = p.readInteger(endianness: .little, as: UInt16.self),
              let length = p.readInteger(endianness: .little, as: UInt32.self),
              let type = p.readInteger(as: UInt8.self),
              let flags = p.readInteger(endianness: .little, as: UInt16.self),
              let decimals = p.readInteger(as: UInt8.self)
        else { throw protocolError("column definition") }
        return WireColumn(schema: schema, table: table, orgTable: orgTable, name: name, orgName: orgName,
                          charset: charset, length: length, type: type, flags: flags, decimals: decimals)
    }

    /// Parses an OK packet, or the 0xFE packet that ends a result set (OK-style when the server
    /// supports CLIENT_DEPRECATE_EOF, otherwise an old EOF packet).
    static func parseOK(_ packet: MySQLPacket, isOldEOF: Bool) throws -> WireSummary {
        var p = packet.payload
        _ = p.readInteger(as: UInt8.self)
        var s = WireSummary()
        if isOldEOF {
            s.warnings = p.readInteger(endianness: .little, as: UInt16.self) ?? 0
            s.status = p.readInteger(endianness: .little, as: UInt16.self) ?? 0
            return s
        }
        guard let affected = p.dataArmReadLenencInt(), let lastID = p.dataArmReadLenencInt() else {
            throw protocolError("OK packet")
        }
        s.affectedRows = affected
        s.lastInsertID = lastID
        s.status = p.readInteger(endianness: .little, as: UInt16.self) ?? 0
        s.warnings = p.readInteger(endianness: .little, as: UInt16.self) ?? 0
        return s
    }

    static func parseError(_ packet: MySQLPacket) -> DataArmError {
        var p = packet.payload
        _ = p.readInteger(as: UInt8.self)
        let code = Int(p.readInteger(endianness: .little, as: UInt16.self) ?? 0)
        var state = ""
        if p.getString(at: p.readerIndex, length: 1) == "#" {
            p.moveReaderIndex(forwardBy: 1)
            state = p.readString(length: 5) ?? ""
        }
        let message = p.readString(length: p.readableBytes) ?? ""
        return .server(code: code, sqlState: state, message: message)
    }

    /// Same as above, from raw payload bytes. Lets tests build packets without MySQLNIO.
    static func parseError(bytes: [UInt8]) -> DataArmError {
        parseError(MySQLPacket(payload: ByteBuffer(bytes: bytes)))
    }

    static func parseOK(bytes: [UInt8], isOldEOF: Bool) throws -> WireSummary {
        try parseOK(MySQLPacket(payload: ByteBuffer(bytes: bytes)), isOldEOF: isOldEOF)
    }

    /// Decodes one text-protocol row. `binary[i]` says whether column i keeps raw bytes.
    static func parseRow(_ packet: inout MySQLPacket, binary: [Bool]) throws -> Row {
        var row = Row()
        row.reserveCapacity(binary.count)
        for isBinary in binary {
            guard let header = packet.payload.getInteger(at: packet.payload.readerIndex, as: UInt8.self) else {
                throw protocolError("short row")
            }
            if header == 0xFB {
                packet.payload.moveReaderIndex(forwardBy: 1)
                row.append(.null)
                continue
            }
            guard let length = packet.payload.dataArmReadLenencInt(), length <= UInt64(packet.payload.readableBytes) else {
                throw protocolError("bad value length")
            }
            let count = Int(length)
            let start = packet.payload.readerIndex
            let cell: CellValue = packet.payload.withUnsafeReadableBytes { raw in
                let bytes = UnsafeRawBufferPointer(rebasing: raw[0..<count])
                return isBinary ? .bytes(Data(bytes)) : text(bytes)
            }
            packet.payload.moveReaderIndex(to: start + count)
            row.append(cell)
        }
        return row
    }

    /// Text if the bytes are valid UTF-8, otherwise the raw bytes.
    static func text(_ bytes: UnsafeRawBufferPointer) -> CellValue {
        var ascii = true
        for b in bytes where b >= 0x80 { ascii = false; break }
        if ascii { return .text(String(decoding: bytes, as: UTF8.self)) }
        if #available(macOS 15, *) {
            if let s = String(validating: bytes, as: UTF8.self) { return .text(s) }
        } else if let s = String(bytes: bytes, encoding: .utf8) {
            return .text(s)
        }
        return .bytes(Data(bytes))
    }
}

/// Maps wire column types to what the UI shows.
enum WireType {
    // Protocol type codes.
    static let decimal: UInt8 = 0, tiny: UInt8 = 1, short: UInt8 = 2, long: UInt8 = 3
    static let float: UInt8 = 4, double: UInt8 = 5, null: UInt8 = 6, timestamp: UInt8 = 7
    static let longlong: UInt8 = 8, int24: UInt8 = 9, date: UInt8 = 10, time: UInt8 = 11
    static let datetime: UInt8 = 12, year: UInt8 = 13, newdate: UInt8 = 14, varchar: UInt8 = 15
    static let bit: UInt8 = 16, timestamp2: UInt8 = 17, datetime2: UInt8 = 18, time2: UInt8 = 19
    static let vector: UInt8 = 242, json: UInt8 = 245, newdecimal: UInt8 = 246
    static let enumType: UInt8 = 247, setType: UInt8 = 248, tinyBlob: UInt8 = 249, mediumBlob: UInt8 = 250
    static let longBlob: UInt8 = 251, blob: UInt8 = 252, varString: UInt8 = 253, string: UInt8 = 254
    static let geometry: UInt8 = 255

    static let binaryCharset: UInt16 = 63

    static func isStringLike(_ type: UInt8) -> Bool {
        switch type {
        case varchar, varString, string, tinyBlob, mediumBlob, longBlob, blob, enumType, setType: return true
        default: return false
        }
    }

    static func isBinary(type: UInt8, charset: UInt16) -> Bool {
        switch type {
        case bit, geometry, vector: return true
        case json: return false
        default: return isStringLike(type) && charset == binaryCharset
        }
    }

    /// Size word for BLOB/TEXT. The server sends one type code for all four sizes and gives the
    /// size as the max length in bytes (times bytes-per-char for text, at most 4).
    private static func blobSize(_ length: UInt32) -> String {
        switch length {
        case 0...1_020: return "TINY"
        case 0...262_140: return ""
        case 0...67_108_860: return "MEDIUM"
        default: return "LONG"
        }
    }

    static func describe(_ c: WireColumn) -> (typeName: String, kind: ColumnKind) {
        let unsigned = c.flags & ColumnFlag.unsigned != 0 ? " UNSIGNED" : ""
        let binary = c.charset == binaryCharset
        switch c.type {
        case tiny:
            return ("TINYINT" + unsigned, c.length == 1 && unsigned.isEmpty ? .boolean : .integer)
        case short: return ("SMALLINT" + unsigned, .integer)
        case int24: return ("MEDIUMINT" + unsigned, .integer)
        case long: return ("INT" + unsigned, .integer)
        case longlong: return ("BIGINT" + unsigned, .integer)
        case decimal, newdecimal: return ("DECIMAL" + unsigned, .decimal)
        case float: return ("FLOAT" + unsigned, .float)
        case double: return ("DOUBLE" + unsigned, .float)
        case bit: return ("BIT", .bit)
        case null: return ("NULL", .other)
        case timestamp, timestamp2: return ("TIMESTAMP", .datetime)
        case datetime, datetime2: return ("DATETIME", .datetime)
        case date, newdate: return ("DATE", .date)
        case time, time2: return ("TIME", .time)
        case year: return ("YEAR", .year)
        case json: return ("JSON", .json)
        case geometry: return ("GEOMETRY", .geometry)
        case vector: return ("VECTOR", .binary)
        case enumType: return ("ENUM", .enumeration)
        case setType: return ("SET", .set)
        case varchar, varString, string:
            if c.flags & ColumnFlag.enumeration != 0 { return ("ENUM", .enumeration) }
            if c.flags & ColumnFlag.set != 0 { return ("SET", .set) }
            let fixed = c.type == string
            if binary { return (fixed ? "BINARY" : "VARBINARY", .binary) }
            return (fixed ? "CHAR" : "VARCHAR", .text)
        case tinyBlob, mediumBlob, longBlob, blob:
            return (blobSize(c.length) + (binary ? "BLOB" : "TEXT"), binary ? .binary : .text)
        default:
            return ("UNKNOWN(\(c.type))", .other)
        }
    }

    static func resultColumn(_ c: WireColumn) -> ResultColumn {
        let (typeName, kind) = describe(c)
        return ResultColumn(
            name: c.name,
            sourceDatabase: c.schema,
            sourceTable: c.orgTable,
            // Without a real table there is no real column; some servers still fill in the alias.
            sourceColumn: c.orgTable.isEmpty ? "" : c.orgName,
            typeName: typeName,
            kind: kind,
            isPrimaryKey: c.flags & ColumnFlag.primaryKey != 0,
            isNullable: c.flags & ColumnFlag.notNull == 0,
            isAutoIncrement: c.flags & ColumnFlag.autoIncrement != 0
        )
    }
}
