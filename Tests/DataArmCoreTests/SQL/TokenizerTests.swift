import Foundation
import Testing
@testable import DataArmCore

func lex(_ s: String) -> [(SQLTokenKind, String)] {
    let ns = s as NSString
    return SQLTokenizer.tokenize(s).map { ($0.kind, ns.substring(with: $0.range)) }
}

@Suite struct TokenizerTests {
    struct Case: CustomTestStringConvertible {
        var sql: String
        var expected: [(SQLTokenKind, String)]
        var testDescription: String { sql }
    }

    static let cases: [Case] = [
        Case(sql: "SELECT a FROM t", expected: [(.keyword, "SELECT"), (.identifier, "a"), (.keyword, "FROM"), (.identifier, "t")]),
        Case(sql: "select `my col`, 1", expected: [(.keyword, "select"), (.quotedIdentifier, "`my col`"), (.punctuation, ","), (.number, "1")]),
        Case(sql: "`a``b`", expected: [(.quotedIdentifier, "`a``b`")]),
        Case(sql: "'it''s'", expected: [(.string, "'it''s'")]),
        Case(sql: #"'it\'s'"#, expected: [(.string, #"'it\'s'"#)]),
        Case(sql: #""say \"hi\"" "#, expected: [(.string, #""say \"hi\"""#)]),
        Case(sql: "\"a\"\"b\"", expected: [(.string, "\"a\"\"b\"")]),
        Case(sql: "1 1.5 .5 1e10 1.5E-3 0xFF 0b101", expected: [
            (.number, "1"), (.number, "1.5"), (.number, ".5"), (.number, "1e10"), (.number, "1.5E-3"), (.number, "0xFF"), (.number, "0b101")]),
        Case(sql: "2024_sales", expected: [(.identifier, "2024_sales")]),
        Case(sql: "t1.col", expected: [(.identifier, "t1"), (.punctuation, "."), (.identifier, "col")]),
        Case(sql: "a -- note\nb", expected: [(.identifier, "a"), (.comment, "-- note"), (.identifier, "b")]),
        Case(sql: "a --b", expected: [(.identifier, "a"), (.operator, "-"), (.operator, "-"), (.identifier, "b")]),
        Case(sql: "a # note\nb", expected: [(.identifier, "a"), (.comment, "# note"), (.identifier, "b")]),
        Case(sql: "a /* x\n y */ b", expected: [(.identifier, "a"), (.comment, "/* x\n y */"), (.identifier, "b")]),
        Case(sql: "/*!40101 SET x */ a", expected: [(.comment, "/*!40101 SET x */"), (.identifier, "a")]),
        Case(sql: "@x @@session.sql_mode @`odd name`", expected: [
            (.variable, "@x"), (.variable, "@@session.sql_mode"), (.variable, "@`odd name`")]),
        Case(sql: "a = ? and b = :name", expected: [
            (.identifier, "a"), (.operator, "="), (.placeholder, "?"), (.keyword, "and"), (.identifier, "b"),
            (.operator, "="), (.placeholder, ":name")]),
        Case(sql: "@a := 1", expected: [(.variable, "@a"), (.operator, ":="), (.number, "1")]),
        Case(sql: "a<=>b a<>b a>=b a!=b", expected: [
            (.identifier, "a"), (.operator, "<=>"), (.identifier, "b"), (.identifier, "a"), (.operator, "<>"), (.identifier, "b"),
            (.identifier, "a"), (.operator, ">="), (.identifier, "b"), (.identifier, "a"), (.operator, "!="), (.identifier, "b")]),
        Case(sql: "j->>'$.a'", expected: [(.identifier, "j"), (.operator, "->>"), (.string, "'$.a'")]),
        Case(sql: "COUNT(*)", expected: [(.function, "COUNT"), (.punctuation, "("), (.operator, "*"), (.punctuation, ")")]),
        Case(sql: "count", expected: [(.identifier, "count")]),
        Case(sql: "LEFT JOIN", expected: [(.keyword, "LEFT"), (.keyword, "JOIN")]),
        Case(sql: "LEFT(a,1)", expected: [(.function, "LEFT"), (.punctuation, "("), (.identifier, "a"), (.punctuation, ","), (.number, "1"), (.punctuation, ")")]),
        Case(sql: "x'4D79' b'101'", expected: [(.string, "x'4D79'"), (.string, "b'101'")]),
        Case(sql: "naïve_col 日本語", expected: [(.identifier, "naïve_col"), (.identifier, "日本語")]),
        Case(sql: "emoji '😀' x", expected: [(.identifier, "emoji"), (.string, "'😀'"), (.identifier, "x")]),
    ]

    @Test(arguments: cases)
    func tokens(c: Case) {
        let got = lex(c.sql)
        #expect(got.count == c.expected.count, "got \(got)")
        for (g, e) in zip(got, c.expected) {
            #expect(g.0 == e.0 && g.1 == e.1, "got \(g) expected \(e)")
        }
    }

    @Test func rangesAreUTF16() {
        // The emoji is two UTF-16 units; the token after it must start after both.
        let s = "'😀' abc"
        let t = SQLTokenizer.tokenize(s)
        #expect(t[0].range == NSRange(location: 0, length: 4))
        #expect(t[1].range == NSRange(location: 5, length: 3))
    }

    @Test(arguments: ["'abc", "\"abc", "`abc", "/* abc", "-- abc", "'abc\\", "@", "@@", "0x", "1e", "x'", "/*", "'", "'\\", "\\"])
    func unterminatedNeverCrashes(s: String) {
        let t = SQLTokenizer.tokenize(s)
        // Tokens cover valid ranges.
        let len = s.utf16.count
        for tok in t { #expect(tok.range.location + tok.range.length <= len) }
    }

    @Test func unterminatedStringRunsToEnd() {
        let t = lex("select 'abc; def")
        #expect(t.last?.0 == .string)
        #expect(t.last?.1 == "'abc; def")
        let c = lex("a /* never closed")
        #expect(c.last?.0 == .comment)
    }

    @Test func randomBytesNeverCrash() {
        var rng = SystemRandomNumberGenerator()
        let alphabet = Array("'\"`\\/*-#@:?;()., \n\t0123456789abcxX_$😀é<>=!&|".unicodeScalars)
        for _ in 0..<2000 {
            let n = Int.random(in: 0..<60, using: &rng)
            var s = ""
            for _ in 0..<n { s.unicodeScalars.append(alphabet.randomElement(using: &rng)!) }
            let toks = SQLTokenizer.tokenize(s)
            var end = 0
            for t in toks {
                #expect(t.range.location >= end)
                end = t.range.location + t.range.length
            }
            #expect(end <= s.utf16.count)
            _ = StatementSplitter.split(s)
            _ = StatementCheck.isReadOnly(s)
        }
    }

    @Test func keywordAndFunctionLists() {
        for w in ["SELECT", "INSERT", "UPDATE", "DELETE", "WHERE", "GROUP", "ORDER", "HAVING", "LIMIT", "JOIN", "UNION", "WITH",
                  "RECURSIVE", "WINDOW", "OVER", "PARTITION", "LATERAL", "EXPLAIN", "DESCRIBE", "TRUNCATE", "ALTER", "CREATE", "DROP"] {
            #expect(SQLTokenizer.isKeyword(w), "\(w)")
        }
        for f in ["COUNT", "SUM", "NOW", "CONCAT", "IFNULL", "JSON_EXTRACT", "DATE_FORMAT", "COALESCE", "GROUP_CONCAT"] {
            #expect(SQLTokenizer.isFunction(f), "\(f)")
        }
        #expect(SQLTokenizer.keywords.count > 300)
        #expect(SQLTokenizer.functions.count > 200)
    }

    @Test func noHashCollisionsInWordLists() {
        // The tokenizer looks words up by 64-bit hash, so two listed words must never share one.
        var seen: [UInt64: String] = [:]
        for w in SQLTokenizer.keywords.union(SQLTokenizer.functions) {
            let h = SQLWords.hash(of: w)
            if let other = seen[h] { Issue.record("\(w) collides with \(other)") }
            seen[h] = w
        }
    }

    @Test func oneMegabyteIsFast() {
        let line = "SELECT a.id, COUNT(*) AS n, 'it''s a string; with semicolon' /* c */ FROM `db`.`t` a WHERE a.x >= 10 AND a.y = @v; -- tail\n"
        var script = ""
        while script.utf8.count < 1_000_000 { script += line }
        let units = Array(script.utf16)
        let clock = ContinuousClock()
        var count = 0
        let elapsed = clock.measure { count = SQLTokenizer.tokenize(utf16: units).count }
        #expect(count > 100_000)
        // The goal is well under 50 ms in a release build. Debug builds are many times slower, so the
        // bound here is generous; it still catches an accidental quadratic loop.
        #expect(elapsed < .seconds(2), "took \(elapsed)")
        print("tokenize 1 MB: \(elapsed)")
    }
}
