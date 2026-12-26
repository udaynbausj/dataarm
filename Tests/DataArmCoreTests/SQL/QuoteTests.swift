import Foundation
import Testing
@testable import DataArmCore

@Suite struct QuoteTests {
    @Test(arguments: [
        ("users", "`users`"),
        ("my table", "`my table`"),
        ("we`ird", "`we``ird`"),
        ("`", "````"),
        ("", "``"),
        ("a.b", "`a.b`"),
        ("日本", "`日本`"),
    ])
    func identifier(_ name: String, _ expected: String) {
        #expect(SQLQuote.identifier(name) == expected)
    }

    @Test func qualified() {
        #expect(SQLQuote.qualified(database: "shop", table: "orders") == "`shop`.`orders`")
        #expect(SQLQuote.qualified(database: "", table: "orders") == "`orders`")
        #expect(SQLQuote.qualified(database: "a`b", table: "c`d") == "`a``b`.`c``d`")
    }

    @Test(arguments: [
        ("plain", "'plain'"),
        ("it's", "'it\\'s'"),
        ("back\\slash", "'back\\\\slash'"),
        ("line1\nline2", "'line1\\nline2'"),
        ("cr\rhere", "'cr\\rhere'"),
        ("nul\0byte", "'nul\\0byte'"),
        ("ctrlz\u{1A}", "'ctrlz\\Z'"),
        ("", "''"),
        ("\\'", "'\\\\\\''"),
        ("日本 😀", "'日本 😀'"),
        ("a\"b", "'a\"b'"),
        ("%_", "'%_'"),
    ])
    func stringEscaping(_ input: String, _ expected: String) {
        #expect(SQLQuote.string(input) == expected)
    }

    @Test func nullAndBytes() {
        #expect(SQLQuote.literal(.null, kind: .text) == "NULL")
        #expect(SQLQuote.literal(.null, kind: .integer) == "NULL")
        #expect(SQLQuote.literal(.bytes(Data([0xDE, 0xAD, 0xBE, 0xEF])), kind: .binary) == "0xDEADBEEF")
        #expect(SQLQuote.literal(.bytes(Data([0x00, 0x0F])), kind: .binary) == "0x000F")
        #expect(SQLQuote.literal(.bytes(Data()), kind: .binary) == "''")
        #expect(SQLQuote.literal(.bytes(Data([1])), kind: .text) == "0x01")
    }

    @Test(arguments: [
        ("42", ColumnKind.integer, "42"),
        ("-7", .integer, "-7"),
        ("3.14", .decimal, "3.14"),
        ("-0.5", .decimal, "-0.5"),
        (".5", .decimal, ".5"),
        ("1e10", .float, "1e10"),
        ("1.5E-3", .float, "1.5E-3"),
        ("2024", .year, "2024"),
        ("1", .boolean, "1"),
        ("12345678901234567890", .integer, "12345678901234567890"),
        // not really numbers: stay quoted
        ("abc", .integer, "'abc'"),
        ("1; DROP TABLE t", .integer, "'1; DROP TABLE t'"),
        ("1 OR 1=1", .integer, "'1 OR 1=1'"),
        ("", .integer, "''"),
        ("-", .integer, "'-'"),
        ("1e", .float, "'1e'"),
        ("+5", .integer, "'+5'"),
        ("NaN", .float, "'NaN'"),
        ("0x10", .integer, "'0x10'"),
        (" 5", .integer, "' 5'"),
        ("5 ", .integer, "'5 '"),
        ("1,5", .decimal, "'1,5'"),
        ("1.2.3", .decimal, "'1.2.3'"),
        // text kinds are always quoted, even if they look numeric
        ("42", .text, "'42'"),
        ("42", .enumeration, "'42'"),
        ("2024-01-01", .date, "'2024-01-01'"),
        ("2024-01-01 10:00:00", .datetime, "'2024-01-01 10:00:00'"),
    ])
    func numericText(_ s: String, _ kind: ColumnKind, _ expected: String) {
        #expect(SQLQuote.literal(.text(s), kind: kind) == expected)
    }

    @Test func quotedValueCannotBreakOut() {
        let evil = "x'; DROP TABLE users; -- "
        let sql = "SELECT * FROM t WHERE a = " + SQLQuote.literal(.text(evil), kind: .text)
        // The whole value stays one string token.
        let toks = lex(sql)
        #expect(toks.last?.0 == .string)
        #expect(StatementSplitter.split(sql).count == 1)
        #expect(StatementCheck.isReadOnly(sql))
    }

    @Test func isPlainNumber() {
        #expect(SQLQuote.isPlainNumber("0"))
        #expect(SQLQuote.isPlainNumber("007"))
        #expect(!SQLQuote.isPlainNumber("."))
        #expect(!SQLQuote.isPlainNumber("-."))
    }
}
