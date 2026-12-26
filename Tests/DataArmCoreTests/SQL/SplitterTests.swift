import Foundation
import Testing
@testable import DataArmCore

@Suite struct SplitterTests {
    struct Case: CustomTestStringConvertible {
        var script: String
        var expected: [String]
        var testDescription: String { script.replacingOccurrences(of: "\n", with: "\\n") }
    }

    static let cases: [Case] = [
        Case(script: "", expected: []),
        Case(script: "   \n  ", expected: []),
        Case(script: ";;;", expected: []),
        Case(script: "SELECT 1", expected: ["SELECT 1"]),
        Case(script: "SELECT 1;", expected: ["SELECT 1"]),
        Case(script: "SELECT 1; SELECT 2;", expected: ["SELECT 1", "SELECT 2"]),
        Case(script: "SELECT 1;SELECT 2", expected: ["SELECT 1", "SELECT 2"]),
        Case(script: "SELECT ';' ; SELECT 2", expected: ["SELECT ';'", "SELECT 2"]),
        Case(script: "SELECT \";\"; SELECT 2", expected: ["SELECT \";\"", "SELECT 2"]),
        Case(script: "SELECT `a;b` FROM t; SELECT 2", expected: ["SELECT `a;b` FROM t", "SELECT 2"]),
        Case(script: "SELECT 'it''s;'; SELECT 2", expected: ["SELECT 'it''s;'", "SELECT 2"]),
        Case(script: #"SELECT 'it\';x'; SELECT 2"#, expected: [#"SELECT 'it\';x'"#, "SELECT 2"]),
        Case(script: "SELECT 1 -- ; not here\n; SELECT 2", expected: ["SELECT 1", "SELECT 2"]),
        Case(script: "SELECT 1 # ; not here\n; SELECT 2", expected: ["SELECT 1", "SELECT 2"]),
        Case(script: "SELECT 1 /* ; */; SELECT 2", expected: ["SELECT 1", "SELECT 2"]),
        Case(script: "-- only a comment\n", expected: []),
        Case(script: "/* only */ ; # more\n", expected: []),
        Case(script: "-- lead\nSELECT 1; -- trail\n/* c */ SELECT 2 -- end", expected: ["SELECT 1", "SELECT 2"]),
        Case(script: "SELECT 'unterminated; SELECT 2", expected: ["SELECT 'unterminated; SELECT 2"]),
        Case(script: "SELECT 1; /* unterminated ; SELECT 2", expected: ["SELECT 1"]),
        Case(script: "SELECT 1;\n\n\nSELECT 2;\n", expected: ["SELECT 1", "SELECT 2"]),
        Case(script: "SELECT 1 /* a */ , 2;", expected: ["SELECT 1 /* a */ , 2"]),
        // DELIMITER
        Case(script: "DELIMITER //\nCREATE PROCEDURE p() BEGIN SELECT 1; SELECT 2; END //\nDELIMITER ;\nSELECT 3;",
             expected: ["CREATE PROCEDURE p() BEGIN SELECT 1; SELECT 2; END", "SELECT 3"]),
        Case(script: "DELIMITER $$\nCREATE FUNCTION f() RETURNS INT BEGIN RETURN 1; END$$\nSELECT 2$$",
             expected: ["CREATE FUNCTION f() RETURNS INT BEGIN RETURN 1; END", "SELECT 2"]),
        Case(script: "delimiter //\nSELECT 1; SELECT 2//\nSELECT 3//",
             expected: ["SELECT 1; SELECT 2", "SELECT 3"]),
        Case(script: "DELIMITER //\nSELECT '//' //\nSELECT 2 //", expected: ["SELECT '//'", "SELECT 2"]),
        Case(script: "DELIMITER //\nSELECT 1 /* // */ //\nSELECT 2 -- //\n//", expected: ["SELECT 1", "SELECT 2"]),
        Case(script: "DELIMITER ;;\nSELECT 1;; SELECT 2;;\nDELIMITER ;\nSELECT 3;",
             expected: ["SELECT 1", "SELECT 2", "SELECT 3"]),
        Case(script: "DELIMITER //\r\nSELECT 1//\r\nDELIMITER ;\r\nSELECT 2;", expected: ["SELECT 1", "SELECT 2"]),
        Case(script: "SELECT delimiter FROM t; SELECT 2", expected: ["SELECT delimiter FROM t", "SELECT 2"]),
    ]

    @Test(arguments: cases)
    func splits(c: Case) {
        #expect(StatementSplitter.split(c.script).map(\.text) == c.expected)
    }

    @Test func rangesPointAtTheText() {
        let script = "  SELECT 'é;😀'; \n  SELECT 2 ;"
        let ns = script as NSString
        for s in StatementSplitter.split(script) {
            #expect(ns.substring(with: s.range) == s.text)
        }
    }

    @Test func emojiOffsets() {
        let script = "SELECT '😀'; SELECT 2"
        let parts = StatementSplitter.split(script)
        #expect(parts.count == 2)
        // "SELECT '" is 8 units, the emoji 2, then `'` and `;` put the end at 12 and the next statement at 13.
        #expect(parts[1].range.location == 13)
        #expect(parts[0].endOffset == 12)
    }

    // MARK: statement(at:)

    private let two = "SELECT 1;\n\nSELECT 2;\n"

    @Test func cursorInsideStatement() {
        #expect(StatementSplitter.statement(at: 3, in: two)?.text == "SELECT 1")
        #expect(StatementSplitter.statement(at: 0, in: two)?.text == "SELECT 1")
        #expect(StatementSplitter.statement(at: 8, in: two)?.text == "SELECT 1")
        #expect(StatementSplitter.statement(at: 13, in: two)?.text == "SELECT 2")
    }

    @Test func cursorJustAfterSemicolonMeansPreviousStatement() {
        #expect(StatementSplitter.statement(at: 9, in: two)?.text == "SELECT 1")
        #expect(StatementSplitter.statement(at: 9, in: "SELECT 1;SELECT 2")?.text == "SELECT 1")
        #expect(StatementSplitter.statement(at: 19, in: two)?.text == "SELECT 2")
    }

    @Test func cursorInBlankSpaceMeansNextOrPrevious() {
        #expect(StatementSplitter.statement(at: 10, in: two)?.text == "SELECT 2")
        #expect(StatementSplitter.statement(at: 11, in: two)?.text == "SELECT 2")
        #expect(StatementSplitter.statement(at: 20, in: two)?.text == "SELECT 2")
        #expect(StatementSplitter.statement(at: 50, in: two)?.text == "SELECT 2")
        let lead = "\n\n  SELECT 1;"
        #expect(StatementSplitter.statement(at: 0, in: lead)?.text == "SELECT 1")
    }

    @Test func cursorInCommentBeforeStatementMeansThatStatement() {
        let s = "SELECT 1;\n-- about two\nSELECT 2;"
        #expect(StatementSplitter.statement(at: 15, in: s)?.text == "SELECT 2")
    }

    @Test func cursorWithoutTerminator() {
        #expect(StatementSplitter.statement(at: 8, in: "SELECT 1")?.text == "SELECT 1")
        #expect(StatementSplitter.statement(at: 3, in: "SELECT 1  \n")?.text == "SELECT 1")
        #expect(StatementSplitter.statement(at: 10, in: "SELECT 1  \n")?.text == "SELECT 1")
    }

    @Test func cursorInEmptyScript() {
        #expect(StatementSplitter.statement(at: 0, in: "") == nil)
        #expect(StatementSplitter.statement(at: 3, in: "-- just a comment") == nil)
    }

    @Test func cursorInProcedureBody() {
        let s = "DELIMITER //\nCREATE PROCEDURE p() BEGIN SELECT 1; END //\nSELECT 2 //"
        let pos = (s as NSString).range(of: "SELECT 1").location + 2
        #expect(StatementSplitter.statement(at: pos, in: s)?.text == "CREATE PROCEDURE p() BEGIN SELECT 1; END")
    }

    @Test func splitsOneMegabyteQuickly() {
        var script = ""
        while script.utf8.count < 1_000_000 { script += "INSERT INTO t VALUES (1, 'a;b', `c;`); -- x\n" }
        let clock = ContinuousClock()
        var n = 0
        let elapsed = clock.measure { n = StatementSplitter.split(script).count }
        #expect(n > 10_000)
        #expect(elapsed < .seconds(3), "took \(elapsed)")
    }
}
