import Foundation
import Testing
@testable import DataArmCore

@Suite struct SyntaxCheckTests {
    func issues(_ s: String) -> [SyntaxIssue] { LocalSyntaxCheck.check(s) }
    func slice(_ s: String, _ r: NSRange) -> String { (s as NSString).substring(with: r) }

    @Test func cleanScriptsGiveNothing() {
        let ok = [
            "", "   ", "SELECT 1", "SELECT 1;", "SELECT * FROM orders WHERE id IN (1,2,3) AND (a = 1 OR b = 2);",
            "SELECT 'it''s', \"say \\\"hi\\\"\", `a``b` FROM t; -- done",
            "/* c */ SELECT 1 /* d */", "# hash\nSELECT 1", "SELECT '(' , \")\" , `(`",
            "INSERT INTO t (a, b) VALUES (1, 2), (3, 4)", "SELECT *", "SET GLOBAL x = ON",
            "SELECT t.from, t.select FROM t", "SELECT x'FF', b'01', n'abc'", "SELECT @a := 1, @@x",
            "SELECT 1 /*! + 2 */", "SELECT a FROM t ORDER BY a DESC",
        ]
        for s in ok { #expect(issues(s).isEmpty, "\(s) -> \(issues(s))") }
    }

    @Test func openString() {
        let s = "SELECT 1;\nSELECT 'abc FROM t;\nSELECT 2"
        let r = issues(s)
        #expect(r.count == 1)
        #expect(slice(s, r[0].range) == "'abc FROM t;")
        #expect(r[0].severity == .error && r[0].code == nil)
    }

    @Test func openDoubleQuoteAndBacktick() {
        #expect(issues("SELECT \"abc").count == 1)
        let s = "SELECT `abc FROM t"
        let r = issues(s)
        #expect(r.count == 1 && slice(s, r[0].range).hasPrefix("`abc"))
    }

    @Test func openBlockComment() {
        let s = "SELECT 1;\n/* never ends\nSELECT 2"
        let r = issues(s)
        #expect(r.count == 1 && slice(s, r[0].range) == "/*")
        #expect(issues("/*/").count == 1)
        #expect(issues("/**/ SELECT 1").isEmpty)
    }

    @Test func quoteInsideCommentIsNotAString() {
        #expect(issues("SELECT 1 -- it's fine\n, 2").isEmpty)
        #expect(issues("# don't\nSELECT 1").isEmpty)
        #expect(issues("/* don't */ SELECT 1").isEmpty)
    }

    @Test func ambiguousBackslashQuoteIsLeftAlone() {
        // With NO_BACKSLASH_ESCAPES, 'C:\' is a complete string. We cannot know the mode.
        #expect(issues("SELECT 'C:\\'").isEmpty)
        #expect(issues("SELECT 'C:\\' , 'x").isEmpty)
    }

    @Test func extraCloseBracket() {
        let s = "SELECT (1 + 2)) FROM t"
        let r = issues(s)
        #expect(r.count == 1 && slice(s, r[0].range) == ")" && r[0].range.location == 14)
    }

    @Test func missingCloseBracketPointsAtOpener() {
        let s = "SELECT * FROM t WHERE a IN ((1, 2;\nSELECT 2"
        let r = issues(s)
        #expect(r.map(\.range.location) == [27, 28])
        #expect(r.allSatisfy { slice(s, $0.range) == "(" })
    }

    @Test func bracketStateDoesNotLeakToNextStatement() {
        #expect(issues("SELECT (1;\nSELECT 2)").count == 2)
        #expect(issues("SELECT (1);\nSELECT (2)").isEmpty)
    }

    @Test func bracketsInsideStringsAndCommentsDoNotCount() {
        #expect(issues("SELECT ')', '(' /* ( */ -- )\n").isEmpty)
    }

    @Test func danglingEnds() {
        for s in ["SELECT * FROM", "SELECT a,", "SELECT * FROM t WHERE", "SELECT * FROM t WHERE a = 1 AND",
                  "SELECT * FROM t ORDER BY", "SELECT a FROM t WHERE a =", "SELECT", "INSERT INTO", "SELECT * FROM a JOIN",
                  "SELECT 1 UNION"] {
            let r = issues(s)
            #expect(r.count == 1, "\(s) -> \(r)")
            if let x = r.first { #expect(x.range.location + x.range.length == s.utf16.count) }
        }
    }

    @Test func danglingOnlyChecksTheRealEnd() {
        let s = "SELECT a,\nFROM t;\nSELECT 1"
        // `a,` is followed by FROM so the statement does not stop there; only the server can tell it is wrong.
        #expect(issues(s).isEmpty)
        #expect(issues("SELECT a FROM t WHERE x = 1 -- AND").isEmpty)
    }

    @Test func missingBracketHidesDanglingNoise() {
        #expect(issues("SELECT (1 +").count == 1) // only the bracket
        #expect(issues("SELECT (1 +").first?.range.location == 7)
    }

    @Test func wordAfterDotIsNeverJudged() {
        #expect(issues("SELECT t.from").isEmpty)
        #expect(issues("SELECT db.select").isEmpty)
    }

    @Test func delimiterScriptHasNoNoise() {
        let s = """
        DELIMITER $$
        CREATE PROCEDURE p(IN x INT)
        BEGIN
          DECLARE y INT DEFAULT 0;
          IF x > 0 THEN SET y = (x + 1); END IF;
          SELECT y;
        END$$
        DELIMITER ;
        SELECT p2(1);
        """
        #expect(issues(s).isEmpty, "\(issues(s))")
    }

    @Test func delimiterScriptStillFindsRealMistakes() {
        let s = "DELIMITER //\nCREATE PROCEDURE p() BEGIN SELECT (1; END//\nDELIMITER ;\nSELECT 2"
        let r = issues(s)
        #expect(r.count == 1 && slice(s, r[0].range) == "(")
    }

    @Test func delimiterLineItselfIsNotChecked() {
        #expect(issues("DELIMITER ;;\nSELECT 1;;\nDELIMITER ;").isEmpty)
        #expect(issues("delimiter //\nSELECT 1//").isEmpty)
    }

    @Test func utf16OffsetsWithEmojiAndAccents() {
        let s = "SELECT '🙂é', (1"
        let r = issues(s)
        #expect(r.count == 1)
        #expect(slice(s, r[0].range) == "(")
        #expect(r[0].range.location == "SELECT '🙂é', ".utf16.count)
    }

    @Test func issuesAreInTextOrder() {
        let s = "SELECT (1;\nSELECT 2));\nSELECT 'x"
        let locs = issues(s).map(\.range.location)
        #expect(locs == locs.sorted() && locs.count == 4)
    }

    @Test func oneMegabyteIsFast() {
        var script = ""
        let line = "SELECT a, b, (c + d) AS e FROM `t1` WHERE x IN (1, 2, 3) AND y = 'it''s' /* c */;\n"
        while script.utf8.count < 1_000_000 { script += line }
        let start = ContinuousClock.now
        let r = LocalSyntaxCheck.check(script)
        let took = ContinuousClock.now - start
        #expect(r.isEmpty)
        #expect(took < .milliseconds(500), "took \(took)")
    }

    @Test func oneMegabyteWithAnErrorAtTheEnd() {
        var script = String(repeating: "SELECT (1);\n", count: 80_000)
        script += "SELECT (2"
        let start = ContinuousClock.now
        let r = LocalSyntaxCheck.check(script)
        #expect(r.count == 1)
        #expect(ContinuousClock.now - start < .milliseconds(500))
    }
}
