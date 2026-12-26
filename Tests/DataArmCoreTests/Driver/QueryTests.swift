import Foundation
import Testing
@testable import DataArmCore

private func text(_ s: String) -> CellValue { .text(s) }
private func bytes(_ b: [UInt8]) -> CellValue { .bytes(Data(b)) }

/// A geometry value as MySQL sends it: 4-byte SRID, then WKB (byte order, type, x, y).
private func point(_ x: Double, _ y: Double) -> CellValue {
    var d = Data([0, 0, 0, 0, 1, 1, 0, 0, 0])
    withUnsafeBytes(of: x.bitPattern.littleEndian) { d.append(contentsOf: $0) }
    withUnsafeBytes(of: y.bitPattern.littleEndian) { d.append(contentsOf: $0) }
    return .bytes(d)
}

/// UTF-8 text read as MySQL's latin1 (which is Windows-1252), as a latin1 client does to it.
private func doubleEncoded(_ s: String) -> String {
    String(data: Data(s.utf8), encoding: .windowsCP1252) ?? s
}

@Suite(.enabled(if: TestDB.available))
struct QueryTests {
    static let allTypesColumns = [
        "id", "c_tinyint", "c_utinyint", "c_smallint", "c_mediumint", "c_int", "c_bigint", "c_ubigint",
        "c_decimal", "c_float", "c_double", "c_bit", "c_bool",
        "c_char", "c_varchar", "c_tinytext", "c_text", "c_longtext",
        "c_binary", "c_varbinary", "c_blob",
        "c_date", "c_time", "c_datetime", "c_timestamp", "c_year",
        "c_enum", "c_set", "c_json", "c_point",
    ]

    @Test func allTypesRowOne() async throws {
        try await TestDB.withTab { _, tab in
            // If dev/seed.sql was loaded through a latin1 client, the non-ASCII text in the table is
            // double-encoded. Ask the server for the stored bytes and expect exactly those back.
            let check = try await tab.run("SELECT HEX(c_varchar) = HEX('héllo wörld') FROM all_types WHERE id = 1")
            let seedIsUTF8 = check.rows == [[text("1")]]
            func seeded(_ s: String) -> CellValue {
                seedIsUTF8 ? text(s) : text(doubleEncoded(s))
            }
            let r = try await tab.run("SELECT * FROM all_types WHERE id = 1")
            #expect(r.columns.map(\.name) == Self.allTypesColumns)
            let expected: Row = [
                text("1"), text("-128"), text("255"), text("-32768"), text("8388607"), text("-2147483648"),
                text("9223372036854775807"), text("18446744073709551615"),
                text("12345678901234567890.1234567890"), text("3.14"), text("2.718281828459045"),
                bytes([0xAA]), text("1"),
                text("char"), seeded("héllo wörld"), text("tiny"), text("plain text"),
                text(String(repeating: "long ", count: 2000)),
                bytes([0xDE, 0xAD, 0xBE, 0xEF]), bytes([0x00, 0xFF, 0x10]),
                bytes([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
                text("2026-11-18"), text("13:45:10.123"), text("2026-11-18 13:45:10.123456"),
                text("2026-11-18 13:45:10"), text("2026"),
                text("b"), text("x,z"), seeded("{\"k\": [1, 2, {\"n\": null}], \"s\": \"日本語 🙂\"}"),
                point(1.5, 2.5),
            ]
            #expect(r.rows.count == 1)
            let row = try #require(r.rows.first)
            for (i, name) in Self.allTypesColumns.enumerated() {
                #expect(row[i] == expected[i], "column \(name)")
            }
            if case .text(let long) = row[17] { #expect(long.count == 10_000) }
        }
    }

    @Test func allTypesRowOfNulls() async throws {
        try await TestDB.withTab { _, tab in
            let r = try await tab.run("SELECT * FROM all_types WHERE id = 2")
            let row = try #require(r.rows.first)
            #expect(row[0] == text("2"))
            #expect(row.dropFirst().allSatisfy { $0 == .null })
            #expect(row.count == Self.allTypesColumns.count)
        }
    }

    @Test func allTypesEdgeCases() async throws {
        try await TestDB.withTab { _, tab in
            let r = try await tab.run("SELECT * FROM all_types WHERE id = 3")
            let row = try #require(r.rows.first)
            let expected: Row = [
                text("3"), text("0"), text("0"), text("0"), text("0"), text("0"), text("0"), text("0"),
                text("0.0000000000"), text("0"), text("0"), bytes([0x00]), text("0"),
                text(""), text(""), text(""), text("line one\nline two\ttabbed, with \"quotes\" and a comma"), text(""),
                bytes([0, 0, 0, 0]), bytes([]), bytes([]),
                text("1000-01-01"), text("-838:59:59.000"), text("1000-01-01 00:00:00.000000"),
                text("1970-01-01 00:00:01"), text("1901"),
                text("a"), text(""), text("[]"), .null,
            ]
            for (i, name) in Self.allTypesColumns.enumerated() {
                #expect(row[i] == expected[i], "column \(name)")
            }
        }
    }

    @Test func allTypesColumnKinds() async throws {
        try await TestDB.withTab { _, tab in
            let r = try await tab.run("SELECT * FROM all_types LIMIT 0")
            let byName = Dictionary(uniqueKeysWithValues: r.columns.map { ($0.name, $0) })
            let expected: [String: (String, ColumnKind)] = [
                "id": ("INT", .integer), "c_utinyint": ("TINYINT UNSIGNED", .integer),
                "c_tinyint": ("TINYINT", .integer), "c_mediumint": ("MEDIUMINT", .integer),
                "c_ubigint": ("BIGINT UNSIGNED", .integer), "c_decimal": ("DECIMAL", .decimal),
                "c_float": ("FLOAT", .float), "c_double": ("DOUBLE", .float), "c_bit": ("BIT", .bit),
                "c_bool": ("TINYINT", .boolean), "c_char": ("CHAR", .text), "c_varchar": ("VARCHAR", .text),
                "c_tinytext": ("TINYTEXT", .text), "c_text": ("TEXT", .text), "c_longtext": ("LONGTEXT", .text),
                "c_binary": ("BINARY", .binary), "c_varbinary": ("VARBINARY", .binary), "c_blob": ("BLOB", .binary),
                "c_date": ("DATE", .date), "c_time": ("TIME", .time), "c_datetime": ("DATETIME", .datetime),
                "c_timestamp": ("TIMESTAMP", .datetime), "c_year": ("YEAR", .year),
                "c_enum": ("ENUM", .enumeration), "c_set": ("SET", .set), "c_json": ("JSON", .json),
                "c_point": ("GEOMETRY", .geometry),
            ]
            for (name, (typeName, kind)) in expected {
                #expect(byName[name]?.typeName == typeName, "type of \(name)")
                #expect(byName[name]?.kind == kind, "kind of \(name)")
            }
            #expect(byName["c_tinyint"]?.sourceTable == "all_types")
            #expect(byName["c_tinyint"]?.sourceDatabase == "dataarm_shop")
        }
    }

    @Test func columnFlagsOnCustomers() async throws {
        try await TestDB.withTab { _, tab in
            // No window functions here: they go through a temporary table and the server drops the key flags.
            let r = try await tab.run("SELECT id, email AS mail, country, created_at, 1 + 1 AS n FROM customers LIMIT 1")
            let c = r.columns
            #expect(c.map(\.name) == ["id", "mail", "country", "created_at", "n"])
            #expect(c[0].isPrimaryKey && !c[0].isNullable && c[0].isAutoIncrement)
            #expect(c[0].typeName == "BIGINT UNSIGNED")
            #expect(!c[1].isPrimaryKey && !c[1].isNullable && !c[1].isAutoIncrement)
            #expect(c[1].sourceColumn == "email" && c[1].sourceTable == "customers")
            #expect(!c[2].isPrimaryKey && c[2].isNullable)
            #expect(!c[3].isNullable && c[3].kind == .datetime)
            #expect(c[4].sourceTable.isEmpty && c[4].sourceColumn.isEmpty)
        }
    }

    @Test func columnFlagsOnOrderTags() async throws {
        try await TestDB.withTab { _, tab in
            let r = try await tab.run("SELECT * FROM order_tags ORDER BY order_id, tag")
            #expect(r.columns.map(\.isPrimaryKey) == [true, true, false])
            #expect(r.columns.map(\.isNullable) == [false, false, true])
            #expect(r.columns.map(\.isAutoIncrement) == [false, false, false])
            #expect(r.rows == [
                [text("1"), text("gift"), text("ops")],
                [text("1"), text("rush"), .null],
                [text("2"), text("gift"), text("ops")],
            ])
        }
    }

    @Test func unicodeAndEmojiRoundTrip() async throws {
        try await TestDB.withTab { _, tab in
            let r = try await tab.run(#"SELECT 'héllo wörld', CAST('{"s": "日本語 🙂"}' AS JSON), '🙂' = _utf8mb4 x'F09F9982'"#, askedBy: .person)
            #expect(r.rows == [[text("héllo wörld"), text(#"{"s": "日本語 🙂"}"#), text("1")]])
        }
    }

    @Test func expressionValues() async throws {
        try await TestDB.withTab { _, tab in
            let r = try await tab.run("SELECT 1, NULL, x'00ff', 'a' = 'a', CAST('{\"a\":1}' AS JSON), ''")
            #expect(r.rows == [[text("1"), .null, bytes([0x00, 0xFF]), text("1"), text("{\"a\": 1}"), text("")]])
            #expect(r.columns[4].kind == .json)
        }
    }

    @Test func insertUpdateDeleteReportAffectedRowsAndInsertID() async throws {
        try await TestDB.withScratchDatabase { _, tab, _ in
            let create = try await tab.run("CREATE TABLE t (id INT AUTO_INCREMENT PRIMARY KEY, v VARCHAR(10))", askedBy: .person)
            #expect(create.columns.isEmpty && !create.returnsRows)

            let insert = try await tab.run("INSERT INTO t (v) VALUES ('a'), ('b'), ('c')", askedBy: .person)
            #expect(insert.affectedRows == 3)
            #expect(insert.lastInsertID == 1) // first id of a multi-row insert

            let one = try await tab.run("INSERT INTO t (v) VALUES ('d')", askedBy: .person)
            #expect(one.affectedRows == 1 && one.lastInsertID == 4)

            let update = try await tab.run("UPDATE t SET v = 'z' WHERE id <= 2", askedBy: .person)
            #expect(update.affectedRows == 2 && update.lastInsertID == nil)

            let same = try await tab.run("UPDATE t SET v = 'z' WHERE id <= 2", askedBy: .person)
            #expect(same.affectedRows == 0) // matched but unchanged

            let warn = try await tab.run("INSERT IGNORE INTO t (id, v) VALUES (1, 'dup')", askedBy: .person)
            #expect(warn.affectedRows == 0 && warn.warningCount == 1)

            let delete = try await tab.run("DELETE FROM t", askedBy: .person)
            #expect(delete.affectedRows == 4)
        }
    }

    @Test func syntaxErrorIsAServerError() async throws {
        try await TestDB.withTab { _, tab in
            await expectDataArmError({ try await tab.run("SELEC 1", askedBy: .person) }) {
                if case .server(1064, "42000", let message) = $0 { return message.contains("SQL syntax") }
                return false
            }
            await expectDataArmError({ try await tab.run("SELECT * FROM no_such_table") }) {
                if case .server(1146, _, _) = $0 { return true }
                return false
            }
            let got1 = try await tab.run("SELECT 2")
            #expect(got1.rows == [[text("2")]])
        }
    }

    @Test func useChangesTheCurrentDatabase() async throws {
        try await TestDB.withTab { _, tab in
            #expect(await tab.currentDatabase == "dataarm_shop")
            try await tab.use(database: "dataarm_empty")
            #expect(await tab.currentDatabase == "dataarm_empty")
            let got2 = try await tab.run("SELECT DATABASE()")
            #expect(got2.rows == [[text("dataarm_empty")]])
            _ = try await tab.run("  use `dataarm_shop`", askedBy: .person)
            #expect(await tab.currentDatabase == "dataarm_shop")
            await expectDataArmError({ try await tab.use(database: "no_such_db") }) {
                if case .server(1049, _, _) = $0 { return true }
                return false
            }
            #expect(await tab.currentDatabase == "dataarm_shop")
        }
    }

    @Test func tabWithoutDatabase() async throws {
        try await TestDB.withTab(database: nil) { _, tab in
            #expect(await tab.currentDatabase == nil)
            let got3 = try await tab.run("SELECT DATABASE()")
            #expect(got3.rows == [[.null]])
        }
    }

    @Test func secondQueryWhileOneRunsIsRejected() async throws {
        try await TestDB.withTab { _, tab in
            let slow = Task { try await tab.run("SELECT SLEEP(0.5)") }
            try await Task.sleep(for: .milliseconds(100))
            await expectDataArmError({ try await tab.run("SELECT 1") }) {
                if case .invalid = $0 { return true }
                return false
            }
            _ = try await slow.value
        }
    }

    @Test func closedTabRefusesQueries() async throws {
        try await TestDB.withTab { _, tab in
            await tab.close()
            await expectDataArmError({ try await tab.run("SELECT 1") }) {
                if case .invalid = $0 { return true }
                return false
            }
        }
    }

    /// MySQLNIO does not tell the server we can read several result sets (CLIENT_MULTI_RESULTS),
    /// so a procedure that returns rows is refused by the server. Pinned here so a fix shows up.
    @Test func procedureReturningRowsIsRefusedByTheServer() async throws {
        try await TestDB.withTab { _, tab in
            await expectDataArmError({ try await tab.run("CALL customer_order_count(1)", askedBy: .person) }) {
                if case .server(1312, _, _) = $0 { return true }
                return false
            }
            let next = try await tab.run("SELECT 1")
            #expect(next.rows == [[text("1")]])
        }
    }

    @Test func procedureWithoutResultSetAndFunction() async throws {
        try await TestDB.withTab { _, tab in
            let got4 = try await tab.run("SELECT price_with_tax(10.00)")
            #expect(got4.rows == [[text("11.80")]])
        }
    }
}
