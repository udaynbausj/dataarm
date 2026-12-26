import Foundation
import Testing
@testable import DataArmCore

@Suite struct WireTests {
    private func column(type: UInt8, charset: UInt16 = 255, flags: UInt16 = 0, length: UInt32 = 0) -> WireColumn {
        WireColumn(schema: "db", table: "t", orgTable: "t", name: "c", orgName: "c", charset: charset,
                   length: length, type: type, flags: flags, decimals: 0)
    }

    @Test func binaryOnlyForBinaryStringsBitAndGeometry() {
        #expect(column(type: WireType.blob, charset: 63).isBinaryValue)
        #expect(column(type: WireType.string, charset: 63).isBinaryValue)
        #expect(column(type: WireType.varString, charset: 63).isBinaryValue)
        #expect(column(type: WireType.bit, charset: 63).isBinaryValue)
        #expect(column(type: WireType.geometry, charset: 63).isBinaryValue)
        // Numbers, dates and JSON also arrive with charset 63 but are text.
        #expect(!column(type: WireType.longlong, charset: 63).isBinaryValue)
        #expect(!column(type: WireType.datetime, charset: 63).isBinaryValue)
        #expect(!column(type: WireType.json, charset: 63).isBinaryValue)
        #expect(!column(type: WireType.varString, charset: 255).isBinaryValue)
    }

    @Test func blobAndTextSizes() {
        #expect(WireType.describe(column(type: WireType.blob, charset: 63, length: 255)).typeName == "TINYBLOB")
        #expect(WireType.describe(column(type: WireType.blob, charset: 63, length: 65_535)).typeName == "BLOB")
        #expect(WireType.describe(column(type: WireType.blob, charset: 63, length: 16_777_215)).typeName == "MEDIUMBLOB")
        #expect(WireType.describe(column(type: WireType.blob, charset: 63, length: 4_294_967_295)).typeName == "LONGBLOB")
        #expect(WireType.describe(column(type: WireType.blob, length: 1_020)).typeName == "TINYTEXT")
        #expect(WireType.describe(column(type: WireType.blob, length: 262_140)).typeName == "TEXT")
        #expect(WireType.describe(column(type: WireType.blob, length: 67_108_860)).typeName == "MEDIUMTEXT")
        #expect(WireType.describe(column(type: WireType.blob, length: 4_294_967_295)).typeName == "LONGTEXT")
    }

    @Test func enumAndSetComeAsStringsWithFlags() {
        #expect(WireType.describe(column(type: WireType.string, flags: ColumnFlag.enumeration)).kind == .enumeration)
        #expect(WireType.describe(column(type: WireType.string, flags: ColumnFlag.set)).kind == .set)
        #expect(WireType.describe(column(type: WireType.string)).typeName == "CHAR")
    }

    @Test func booleanIsSignedTinyintOfWidthOne() {
        #expect(WireType.describe(column(type: WireType.tiny, length: 1)).kind == .boolean)
        #expect(WireType.describe(column(type: WireType.tiny, flags: ColumnFlag.unsigned, length: 1)).kind == .integer)
        #expect(WireType.describe(column(type: WireType.tiny, length: 4)).kind == .integer)
    }

    @Test func expressionColumnHasNoSource() {
        var c = column(type: WireType.longlong)
        c.orgTable = ""
        c.orgName = "n"
        let r = WireType.resultColumn(c)
        #expect(r.sourceTable.isEmpty && r.sourceColumn.isEmpty)
    }

    @Test func invalidUTF8BecomesBytes() {
        let bad: [UInt8] = [0x61, 0xFF, 0x62]
        let value = bad.withUnsafeBytes { Wire.text($0) }
        #expect(value == .bytes(Data(bad)))
        let good = Array("日本 🙂".utf8)
        #expect(good.withUnsafeBytes { Wire.text($0) } == .text("日本 🙂"))
        #expect([UInt8]().withUnsafeBytes { Wire.text($0) } == .text(""))
    }

    @Test func detectsUseStatements() {
        #expect(QueryConnection.changesDatabase("USE shop"))
        #expect(QueryConnection.changesDatabase("  use `shop`"))
        #expect(QueryConnection.changesDatabase("Use\nshop"))
        #expect(!QueryConnection.changesDatabase("user_count"))
        #expect(!QueryConnection.changesDatabase("SELECT 1"))
        #expect(!QueryConnection.changesDatabase("use"))
    }

    @Test func errorPacketParsing() {
        let bytes: [UInt8] = [0xFF, 0x28, 0x04] + Array("#42000You have an error".utf8) // 0x0428 = 1064
        let error = Wire.parseError(bytes: bytes)
        #expect(error == .server(code: 1064, sqlState: "42000", message: "You have an error"))
    }

    @Test func okPacketParsing() throws {
        let bytes: [UInt8] = [0x00, 0xFC, 0x10, 0x27, 0x05] // affected 10000, insert id 5
            + [0x03, 0x00] // status: in transaction + autocommit
            + [0x02, 0x00] // 2 warnings
            + Array("Rows matched: 1  Changed: 1  Warnings: 2".utf8)
        let ok = try Wire.parseOK(bytes: bytes, isOldEOF: false)
        #expect(ok.affectedRows == 10_000 && ok.lastInsertID == 5 && ok.warnings == 2)
        #expect(ok.status & ServerStatus.inTransaction != 0)
    }
}
