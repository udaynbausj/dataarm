import Foundation
import Testing
@testable import DataArmCore

@Suite struct SQLFormatterTests {
    /// The four hard rules, checked on every input: same tokens, same result when formatted again, comments and
    /// strings untouched (part of the tokens), and the result still reads as the same statements.
    @discardableResult
    func check(_ sql: String, sourceLocation: SourceLocation = #_sourceLocation) -> String {
        let once = SQLFormatter.format(sql)
        let twice = SQLFormatter.format(once)
        #expect(SQLFormatter.tokenSignature(sql) == SQLFormatter.tokenSignature(once), "tokens changed", sourceLocation: sourceLocation)
        #expect(once == twice, "not idempotent:\n\(once)\n----\n\(twice)", sourceLocation: sourceLocation)
        return once
    }

    /// Everything the rules must hold for.
    static let corpus: [String] = [
        "select a,b,c from t where x=1 and y=2 order by a desc limit 10",
        "select o.id, c.name from orders o inner join customers c on c.id=o.customer_id and c.active=1 left join x on x.id=o.x where o.status in ('a','b') group by o.id having count(*)>1 order by 1",
        "select o.id from orders o left outer join a on a.id=o.a right join b using (id) cross join c natural join d straight_join e on e.id=o.id",
        "select * from (select id from t where a between 1 and 2 and b=3) s where s.id in (select id from u where exists (select 1 from w where w.id=u.id))",
        "with recursive a(n) as (select 1 union all select n+1 from a where n<5), b as (select 2) select * from a join b",
        "select case when a=1 then 'one' when a=2 then 'two' else 'many and many and many and a lot more text here' end as c, case x when 1 then 2 end d from t",
        "select row_number() over (partition by customer_id order by placed_at desc) rn, sum(total) over (partition by x) from orders",
        "insert into t (a,b) values (1,2),(3,4),(5,6) on duplicate key update a=values(a), b=2",
        "insert into t (a,b) select a,b from u where a>1",
        "insert ignore into t set a=1, b=2",
        "update t set a=1, b=2 where id=3 order by id limit 1",
        "update t join u on u.id=t.id set t.a=u.a where u.x is not null",
        "delete from t where id=1",
        "delete t from t join u on u.id=t.id where u.x=1",
        "select a -- first\n, b /* second */ from t -- tail\n;",
        "select 1;select 2",
        "select * from `my table` t where t.`select` in (" + (1...60).map { "'value\($0)'" }.joined(separator: ", ") + ")",
        "SeLeCt a  FrOm\r\n t\r\n WhErE a=1  -- c\r\n and b=2;\r\nselect 2\r\n",
        "select /* a */ x, -- b\n y from /* c */ t where /* d */ a = 1 -- e",
        "# hash comment\nselect 1 /*! SQL_NO_CACHE */ from t -- x\n/* block\n   over lines */\nwhere a='it''s' and b=\"q\\\"x\"",
        "-- only a comment",
        "select a from t union select b from u union all select c from v order by 1",
        "(select a from t) union (select b from u)",
        "select count(*), max(id), concat(a, ' ', b), coalesce(x, 0) + 1 from t group by a with rollup",
        "select a from t where a not in (1,2,3) and b like 'x%' escape '\\' and c regexp '^a' or d <=> null",
        "select -1, a - -1, a-1, 1e5, 0x1F, b'01', x'ff', @v, @@global.x, :named, ? from dual",
        "set @a = 1; set names utf8mb4; use shop; show tables; explain select * from t",
        "create table t (id int primary key, name varchar(10) not null default '', key idx (name))",
        "select a from t for update",
        "select a from t where a = 1 and (b = 2 or c = 3) and d between 1 and 2 and e between 3 and 4",
        "select a /* c1 */ , /* c2 */ b from /* c3 */ t",
    ]

    @Test func everyInputKeepsTheRules() {
        for sql in Self.corpus { check(sql) }
    }

    @Test func layout() {
        #expect(check("select a,b from t where x=1 and y=2 order by a desc limit 10") == """
        SELECT
            a,
            b
        FROM t
        WHERE x = 1
            AND y = 2
        ORDER BY a DESC
        LIMIT 10
        """)
        #expect(check("select count(*) from t") == "SELECT count(*)\nFROM t")
        #expect(check("select a from t join u on u.id=t.id and u.k=t.k") == """
        SELECT a
        FROM t
        JOIN u
            ON u.id = t.id
            AND u.k = t.k
        """)
        #expect(check("select a from (select b from t) s") == """
        SELECT a
        FROM (
            SELECT b
            FROM t
        ) s
        """)
        #expect(check("with x as (select 1) select * from x") == """
        WITH x AS (
            SELECT 1
        )
        SELECT *
        FROM x
        """)
        #expect(check("insert into t (a,b) values (1,2),(3,4) on duplicate key update a=values(a),b=2") == """
        INSERT INTO t (a, b)
        VALUES
            (1, 2),
            (3, 4)
        ON DUPLICATE KEY UPDATE
            a = VALUES(a),
            b = 2
        """)
        #expect(check("insert into t (a) values (1)") == "INSERT INTO t (a)\nVALUES (1)")
        #expect(check("update t set a=1,b=2 where id=3") == "UPDATE t\nSET\n    a = 1,\n    b = 2\nWHERE id = 3")
        #expect(check("select a from t where a between 1 and 2") == "SELECT a\nFROM t\nWHERE a BETWEEN 1 AND 2")
        #expect(check("select a from t union all select b from u") == "SELECT a\nFROM t\nUNION ALL\nSELECT b\nFROM u")
        #expect(check("select 1;select 2") == "SELECT 1;\n\nSELECT 2")
        #expect(check("select row_number() over (partition by a order by b) from t").contains("OVER (PARTITION BY a ORDER BY b)"))
        #expect(check("select case when a=1 then 2 end from t").contains("CASE WHEN a = 1 THEN 2 END"))
    }

    @Test func longCaseIsBrokenAcrossLines() {
        let out = check("select case when a=1 then 'one' when a=2 then 'two' else 'many and many and many and a lot more text here' end from t")
        #expect(out.contains("CASE\n        WHEN a = 1 THEN 'one'\n        WHEN a = 2 THEN 'two'\n        ELSE"))
        #expect(out.contains("\n    END"))
    }

    @Test func longListsWrapAtTheWidth() {
        let out = check("select * from t where a in (" + (1...60).map { "'value\($0)'" }.joined(separator: ", ") + ")")
        let lines = out.split(separator: "\n")
        #expect(lines.count > 3)
        #expect(lines.allSatisfy { $0.count <= 100 })
        let short = check("select * from t where a in (1, 2, 3)")
        #expect(short.contains("WHERE a IN (1, 2, 3)"))
    }

    @Test func onlyReservedWordsChangeCase() {
        let out = check("select name, status, data, Order_Items.level from Order_Items where `from` = 'select' and t.order = 1")
        #expect(out.contains("name,") && out.contains("status,") && out.contains("data,") && out.contains("Order_Items.level"))
        #expect(out.contains("`from`") && out.contains("'select'") && out.contains("t.order"))
        #expect(out.contains("SELECT") && out.contains("FROM Order_Items") && out.contains("WHERE"))
    }

    @Test func keepCaseOption() {
        let out = SQLFormatter.format("select a from t where b = 1", options: SQLFormatOptions(uppercaseKeywords: false))
        #expect(out == "select a\nfrom t\nwhere b = 1")
    }

    @Test func commentsAndStringsSurviveByteForByte() {
        let sql = "# hash\nselect /*! SQL_NO_CACHE */ 'it''s -- not a comment', \"d\\\"q\" /* block\n   two lines */ from t -- tail  \n;"
        let out = check(sql)
        for piece in ["# hash", "/*! SQL_NO_CACHE */", "'it''s -- not a comment'", "\"d\\\"q\"", "/* block\n   two lines */", "-- tail  "] {
            #expect(out.contains(piece), "\(piece) lost in:\n\(out)")
        }
    }

    @Test func lineCommentNeverSwallowsTheNextToken() {
        for sql in ["select a -- c\n, b from t", "select a from t -- c\n;", "select a, -- c\nb from t", "select (a -- c\n) from t",
                    "select a from t where a = 1 -- c\nand b = 2", "select 1 # c\n+ 2", "select a /* x */ -- y\n from t"] {
            let out = check(sql)
            // Every comment that starts with -- or # is the last thing on its line.
            for line in out.split(separator: "\n") {
                if let r = line.range(of: " -- ") ?? line.range(of: " # ") {
                    let after = line[r.upperBound...]
                    #expect(!after.contains("select") && !after.contains("SELECT") || sql.contains("-- select"), "\(out)")
                }
            }
            #expect(SQLFormatter.tokenSignature(out) == SQLFormatter.tokenSignature(sql))
        }
    }

    @Test func delimiterBlocksAndRoutinesStayAsWritten() {
        let block = "DELIMITER $$\nCREATE PROCEDURE p()\nBEGIN\n  select 1;   select   2;\nEND$$\nDELIMITER ;"
        let out = check("select   1  from t;\n" + block + "\nselect   3  from   t")
        #expect(out.contains(block))
        #expect(out.hasPrefix("SELECT 1\nFROM t;"))
        #expect(out.hasSuffix("SELECT 3\nFROM t"))
        let routine = "CREATE TRIGGER trg BEFORE INSERT ON t FOR EACH ROW BEGIN   SET NEW.a = 1;  END"
        let out2 = check("select 1;\n" + routine)
        #expect(out2.hasSuffix(routine))
        let noBody = "create function f() returns int deterministic return   1;"
        #expect(check(noBody + " select 1").contains(noBody))
        // An open DELIMITER block runs to the end.
        let open = "DELIMITER //\ncreate procedure q() begin select   1; end//"
        #expect(check(open) == open)
    }

    @Test func brokenTextComesBackUnchanged() {
        for sql in ["select 'abc", "select \"abc from t", "select `abc from t", "select 1 /* open", "select 'a\\' from t", "select 1 /*/ from t"] {
            #expect(SQLFormatter.format(sql) == sql)
        }
    }

    @Test func windowsLineEndings() {
        let out = check("select a,b\r\nfrom t\r\nwhere x=1 and y=2\r\n")
        #expect(out.contains("\r\n") && !out.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
        #expect(out.hasSuffix("\r\n"))
    }

    @Test func emptyAndTinyInputs() {
        #expect(SQLFormatter.format("") == "")
        #expect(SQLFormatter.format("   \n") == "   \n")
        #expect(check(";") == ";")
        #expect(check("select") == "SELECT")
    }

    @Test func aFragmentFormatsOnItsOwn() {
        #expect(check("a=1 and b=2") == "a = 1 AND b = 2")
        #expect(check("x.a,y.b") == "x.a, y.b")
    }

    @Test func oneMegabyteIsFast() {
        let one = "select a, b, c from orders o join customers c on c.id = o.customer_id where o.status in ('a','b') and o.total > 10 order by o.id;\n"
        let sql = String(repeating: one, count: 1_000_000 / one.utf8.count + 1)
        #expect(sql.utf8.count >= 1_000_000)
        let t0 = Date()
        let out = SQLFormatter.format(sql)
        let seconds = Date().timeIntervalSince(t0)
        #expect(!out.isEmpty)
        // Debug builds (what the tests use) are several times slower than the app; the app has to stay under a second.
        #expect(seconds < 3, "took \(seconds) s")
        print("format 1 MB: \(seconds) s")
    }

    /// Random mixes of pieces and white space: the rules hold for text that is not even valid SQL.
    @Test func randomTextKeepsTheRules() {
        let pieces = ["select", "from", "where", "and", "or", "(", ")", ",", ";", "a", "t.b", "`x y`", "'s'", "1", "=", "<=", "in", "join", "on",
                      "case", "when", "then", "else", "end", "between", "union", "all", "group", "by", "order", "limit", "values", "set",
                      "update", "insert", "into", "-- c", "/* c */", "# c", "over", "with", "as", "not", "null", "-", "*", "with"]
        let spaces = [" ", "", "\n", "  ", "\r\n", "\t"]
        var seed: UInt64 = 42
        func next(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(n))
        }
        for _ in 0..<1500 {
            var sql = ""
            for _ in 0..<(1 + next(40)) {
                var piece = pieces[next(pieces.count)]
                // A line comment must be followed by a line break, or it would swallow the rest.
                sql += piece
                if piece.hasPrefix("--") || piece.hasPrefix("#") { sql += "\n"; piece = "" }
                sql += spaces[next(spaces.count)]
            }
            let once = SQLFormatter.format(sql)
            let twice = SQLFormatter.format(once)
            #expect(SQLFormatter.tokenSignature(sql) == SQLFormatter.tokenSignature(once), "tokens changed for \(sql.debugDescription) -> \(once.debugDescription)")
            #expect(once == twice, "not idempotent for \(sql.debugDescription):\n\(once.debugDescription)\n\(twice.debugDescription)")
        }
    }
}
