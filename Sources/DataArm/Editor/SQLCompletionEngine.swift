import Foundation
import DataArmCore

/// A table named in a statement: `FROM shop.orders AS o`.
struct CompletionTableRef: Hashable, Sendable {
    var database: String?
    var table: String
    var alias: String?
}

/// What the caret is in. Pure text in, plain values out: no AppKit, no database.
struct CompletionAnalysis: Sendable {
    enum Mode: Sendable {
        /// Start of a statement.
        case statementStart
        /// After FROM / JOIN / UPDATE / INTO / TABLE, or a comma in a FROM list.
        case tables
        /// After USE.
        case databases
        /// Inside an expression: SELECT list, WHERE, ON, SET, ORDER BY ...
        case expression
        /// After a table name: the next word is a keyword (WHERE, JOIN, ...).
        case keywordsOnly
    }

    /// The word typed so far, without an opening backtick.
    var prefix = ""
    /// How many UTF-16 units before the caret get replaced (includes an opening backtick).
    var replaceLength = 0
    /// `a` or `a.b` typed before the dot, backticks removed. Empty when there is no dot.
    var qualifier: [String] = []
    var mode = Mode.expression
    var refs: [CompletionTableRef] = []
    /// The caret is inside a string, a comment, a number or a variable: no suggestions.
    var inLiteral = false
    /// Keywords that must come first (JOIN after LEFT).
    var expected: [String] = []
}

@MainActor
enum SQLCompletionEngine {
    // MARK: Analyse

    /// `caret` is a UTF-16 offset in `statement`.
    static func analyze(_ statement: String, caret: Int) -> CompletionAnalysis {
        let ns = statement as NSString
        let tokens = SQLTokenizer.tokenize(statement)
        var result = CompletionAnalysis()

        func text(_ t: SQLToken) -> String { ns.substring(with: t.range) }
        func end(_ t: SQLToken) -> Int { t.range.location + t.range.length }
        func isNameToken(_ t: SQLToken) -> Bool {
            switch t.kind {
            case .identifier, .quotedIdentifier: return true
            case .keyword: return !reservedWords.contains(text(t).uppercased())
            default: return false
            }
        }

        // The token the caret touches.
        var prefixIndex: Int?
        for (i, t) in tokens.enumerated() {
            let start = t.range.location, stop = end(t)
            if caret <= start { break }
            switch t.kind {
            case .keyword, .function, .identifier:
                if caret <= stop { prefixIndex = i }
            case .quotedIdentifier:
                let s = text(t)
                let closed = s.count >= 2 && s.hasSuffix("`")
                if caret < stop || !closed { prefixIndex = i }
            case .comment:
                let s = text(t)
                if s.hasPrefix("/*") {
                    if caret < stop || !(s.count >= 4 && s.hasSuffix("*/")) { result.inLiteral = true }
                } else if caret <= stop {
                    result.inLiteral = true
                }
            case .string:
                let s = text(t)
                let closed = s.count >= 2 && s.last == s.first
                if caret < stop || !closed { result.inLiteral = true }
            case .number, .variable, .placeholder:
                if caret <= stop { result.inLiteral = true }
            case .operator, .punctuation:
                break
            }
            if prefixIndex != nil || result.inLiteral { break }
        }
        if result.inLiteral { return result }

        var beforeCount: Int
        if let p = prefixIndex {
            let t = tokens[p]
            var s = ns.substring(with: NSRange(location: t.range.location, length: caret - t.range.location))
            result.replaceLength = caret - t.range.location
            if s.hasPrefix("`") { s.removeFirst() }
            result.prefix = s
            beforeCount = p
        } else {
            beforeCount = tokens.prefix { end($0) <= caret }.count
        }
        let before = Array(tokens[0..<beforeCount])

        // `a.` or `a.b.` before the word being typed.
        func name(_ t: SQLToken) -> String {
            var s = text(t)
            if t.kind == .quotedIdentifier { s = unquote(s) }
            return s
        }
        func isDot(_ t: SQLToken) -> Bool { t.kind == .punctuation && t.range.length == 1 && ns.character(at: t.range.location) == 0x2E }
        func isWordLike(_ t: SQLToken) -> Bool {
            [.identifier, .quotedIdentifier, .keyword, .function].contains(t.kind)
        }
        if let last = before.last, isDot(last), before.count >= 2, isWordLike(before[before.count - 2]) {
            var q = [name(before[before.count - 2])]
            if before.count >= 4, isDot(before[before.count - 3]), isWordLike(before[before.count - 4]) {
                q.insert(name(before[before.count - 4]), at: 0)
            }
            result.qualifier = q
        }

        result.refs = tableRefs(tokens: tokens, ns: ns)

        // Where are we in the statement? Walk the tokens before the caret, remembering the clause
        // that is open at each bracket depth.
        enum Clause { case none, select, from, join, update, into, table, expr, values, use }
        var clause = Clause.none
        var stack: [Clause] = []
        for t in before {
            switch t.kind {
            case .punctuation where t.range.length == 1:
                let c = ns.character(at: t.range.location)
                if c == 0x28 { // (
                    stack.append(clause)
                    if clause != .into { clause = .none }
                } else if c == 0x29, let top = stack.popLast() { // )
                    clause = top
                }
            case .keyword:
                switch text(t).uppercased() {
                case "SELECT": clause = .select
                case "FROM": clause = .from
                case "JOIN", "STRAIGHT_JOIN": clause = .join
                case "UPDATE": clause = .update
                case "INTO": clause = .into
                case "TABLE": clause = .table
                case "WHERE", "HAVING", "ON", "SET", "GROUP", "ORDER", "USING": clause = .expr
                case "VALUES", "VALUE": clause = .values
                case "USE": clause = .use
                case "LIMIT", "UNION", "OFFSET": clause = .none
                default: break
                }
            default: break
            }
        }

        guard let prev = before.last else {
            result.mode = .statementStart
            return result
        }
        let prevWord = prev.kind == .keyword ? text(prev).uppercased() : ""
        let prevIsComma = prev.kind == .punctuation && ns.character(at: prev.range.location) == 0x2C

        if !result.qualifier.isEmpty {
            result.mode = .expression // the qualifier decides; mode is not used
        } else if prevWord == "USE" {
            result.mode = .databases
        } else if ["FROM", "JOIN", "UPDATE", "INTO", "TABLE", "STRAIGHT_JOIN"].contains(prevWord) {
            result.mode = .tables
        } else if prevIsComma && (clause == .from || clause == .update || clause == .table) {
            result.mode = .tables
        } else if ["LEFT", "RIGHT", "INNER", "CROSS", "NATURAL", "OUTER", "FULL"].contains(prevWord) {
            result.mode = .keywordsOnly
            result.expected = prevWord == "OUTER" ? ["JOIN"] : ["JOIN", "OUTER"]
        } else if (clause == .from || clause == .join || clause == .update || clause == .table) && isNameToken(prev) {
            result.mode = .keywordsOnly
        } else {
            result.mode = .expression
        }
        return result
    }

    /// Tables named after FROM / JOIN / UPDATE / INTO / TABLE anywhere in the statement
    /// (also after the caret, so `SELECT | FROM orders o` knows `o`).
    static func tableRefs(tokens: [SQLToken], ns: NSString) -> [CompletionTableRef] {
        func text(_ i: Int) -> String { ns.substring(with: tokens[i].range) }
        func isName(_ i: Int) -> Bool {
            guard i < tokens.count else { return false }
            switch tokens[i].kind {
            case .identifier, .quotedIdentifier: return true
            case .keyword: return !reservedWords.contains(text(i).uppercased())
            default: return false
            }
        }
        func value(_ i: Int) -> String {
            let s = text(i)
            return tokens[i].kind == .quotedIdentifier ? unquote(s) : s
        }
        func isPunct(_ i: Int, _ c: UInt16) -> Bool {
            i < tokens.count && tokens[i].kind == .punctuation && ns.character(at: tokens[i].range.location) == c
        }

        var refs: [CompletionTableRef] = []
        var i = 0
        let starters: Set<String> = ["FROM", "JOIN", "UPDATE", "INTO", "TABLE", "STRAIGHT_JOIN"]
        while i < tokens.count {
            guard tokens[i].kind == .keyword, starters.contains(text(i).uppercased()) else { i += 1; continue }
            let listed = ["FROM", "UPDATE"].contains(text(i).uppercased())
            var j = i + 1
            while true {
                guard isName(j) else { break }
                var ref = CompletionTableRef(database: nil, table: value(j), alias: nil)
                j += 1
                if isPunct(j, 0x2E), !isName(j + 1) { break } // `db.` is still being typed
                if isPunct(j, 0x2E), isName(j + 1) {
                    ref.database = ref.table
                    ref.table = value(j + 1)
                    j += 2
                }
                if j < tokens.count, tokens[j].kind == .keyword, text(j).uppercased() == "AS", isName(j + 1) {
                    ref.alias = value(j + 1)
                    j += 2
                } else if isName(j) {
                    ref.alias = value(j)
                    j += 1
                }
                if !refs.contains(ref) { refs.append(ref) }
                if listed, isPunct(j, 0x2C) { j += 1; continue }
                break
            }
            i = max(i + 1, j)
        }
        return refs
    }

    // MARK: Suggest

    static func suggest(_ a: CompletionAnalysis, source: SQLCompletionSource?, forced: Bool,
                        limit: Int = 200) -> [CompletionItem] {
        if a.inLiteral { return [] }
        var pool: [(item: CompletionItem, group: Int, loose: Bool)] = []

        func addTables(_ database: String?, group: Int) {
            guard let source else { return }
            for t in source.tables(in: database) {
                pool.append((CompletionItem(kind: t.isView ? .view : .table, title: t.name, insertText: quoted(t.name),
                                            detail: database ?? (t.isView ? "view" : "table")), group, true))
            }
        }
        func addDatabases(group: Int) {
            guard let source else { return }
            for d in source.databases {
                pool.append((CompletionItem(kind: .database, title: d, insertText: quoted(d), detail: "database",
                                            reopens: true), group, true))
            }
        }
        func addColumns(of ref: CompletionTableRef, group: Int, showOwner: Bool) {
            guard let source else { return }
            for c in source.columns(of: ref.table, in: ref.database) {
                let owner = ref.alias ?? ref.table
                let detail = showOwner ? (c.type.isEmpty ? owner : "\(owner)  \(c.type)") : c.type
                pool.append((CompletionItem(kind: .column, title: c.name, insertText: quoted(c.name), detail: detail), group, true))
            }
        }
        func addKeywords(common: Bool, group: Int, startOnly: Bool = false) {
            let words = startOnly ? statementStarters : (common ? commonKeywords : otherKeywords)
            for w in words {
                pool.append((CompletionItem(kind: .keyword, title: w, insertText: w, detail: ""), group, false))
            }
        }
        func addFunctions(group: Int) {
            for f in functionNames {
                pool.append((CompletionItem(kind: .function, title: f, insertText: f + "()", detail: "function", caretBack: 1), group, false))
            }
        }

        if !a.qualifier.isEmpty {
            let q = a.qualifier
            if q.count == 2 {
                addColumns(of: CompletionTableRef(database: q[0], table: q[1], alias: nil), group: 0, showOwner: false)
            } else {
                let key = q[0].lowercased()
                if let ref = a.refs.first(where: { $0.alias?.lowercased() == key })
                    ?? a.refs.first(where: { $0.alias == nil && $0.table.lowercased() == key }) {
                    addColumns(of: ref, group: 0, showOwner: false)
                } else if let db = source?.databases.first(where: { $0.lowercased() == key }) {
                    addTables(db, group: 0)
                } else if source?.tables(in: nil).contains(where: { $0.name.lowercased() == key }) == true {
                    addColumns(of: CompletionTableRef(database: nil, table: q[0], alias: nil), group: 0, showOwner: false)
                }
            }
            return rank(pool, prefix: a.prefix, limit: limit)
        }

        switch a.mode {
        case .statementStart:
            addKeywords(common: true, group: 0, startOnly: true)
            addKeywords(common: true, group: 1)
            if a.prefix.count >= 2 { addKeywords(common: false, group: 4) }
        case .databases:
            addDatabases(group: 0)
        case .tables:
            addTables(nil, group: 0)
            addDatabases(group: 1)
            addKeywords(common: true, group: 3)
        case .keywordsOnly:
            for w in a.expected {
                pool.append((CompletionItem(kind: .keyword, title: w, insertText: w, detail: ""), -1, false))
            }
            addKeywords(common: true, group: 0)
            if a.prefix.count >= 2 { addKeywords(common: false, group: 4) }
        case .expression:
            let several = a.refs.count > 1
            for ref in a.refs { addColumns(of: ref, group: 0, showOwner: several) }
            addKeywords(common: true, group: 1)
            addFunctions(group: 2)
            if !a.prefix.isEmpty {
                for ref in a.refs {
                    pool.append((CompletionItem(kind: .table, title: ref.alias ?? ref.table, insertText: quoted(ref.alias ?? ref.table),
                                                detail: ref.alias == nil ? "table" : "alias for \(ref.table)"), 1, true))
                }
                addTables(nil, group: 3)
                addDatabases(group: 3)
                if a.prefix.count >= 2 { addKeywords(common: false, group: 4) }
            }
        }
        return rank(pool, prefix: a.prefix, limit: limit)
    }

    private static func rank(_ pool: [(item: CompletionItem, group: Int, loose: Bool)], prefix: String,
                             limit: Int) -> [CompletionItem] {
        let query = FuzzyMatcher.Query(prefix)
        var scored: [(item: CompletionItem, tier: Int, group: Int)] = []
        scored.reserveCapacity(pool.count)
        var seen = Set<String>()
        for entry in pool {
            let tier: Int
            if prefix.isEmpty {
                tier = 0
            } else if let t = query.tier(of: entry.item.title, allowSubsequence: entry.loose) {
                tier = t
            } else {
                continue
            }
            // Same name from several tables stays: the detail tells them apart.
            let key = "\(entry.item.kind.rawValue)|\(entry.item.title)|\(entry.item.detail)"
            if !seen.insert(key).inserted { continue }
            scored.append((entry.item, tier, entry.group))
        }
        scored.sort { l, r in
            if l.tier != r.tier { return l.tier < r.tier }
            if l.group != r.group { return l.group < r.group }
            let li = popularity[l.item.title] ?? Int.max, ri = popularity[r.item.title] ?? Int.max
            if li != ri { return li < ri }
            if !prefix.isEmpty, l.item.title.count != r.item.title.count { return l.item.title.count < r.item.title.count }
            return l.item.title.localizedCaseInsensitiveCompare(r.item.title) == .orderedAscending
        }
        return scored.prefix(limit).map(\.item)
    }

    // MARK: Names

    private static func unquote(_ s: String) -> String {
        var t = s
        if t.hasPrefix("`") { t.removeFirst() }
        if t.hasSuffix("`") { t.removeLast() }
        return t.replacingOccurrences(of: "``", with: "`")
    }

    /// Backticks only when the name would not parse bare.
    static func quoted(_ name: String) -> String {
        if !needsQuotes(name) { return name }
        return "`" + name.replacingOccurrences(of: "`", with: "``") + "`"
    }

    static func needsQuotes(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first else { return true }
        let startsOK = (first.value >= 0x41 && first.value <= 0x5A) || (first.value >= 0x61 && first.value <= 0x7A)
            || first == "_" || first.value >= 0x80
        if !startsOK { return true }
        for u in name.unicodeScalars {
            let ok = (u.value >= 0x41 && u.value <= 0x5A) || (u.value >= 0x61 && u.value <= 0x7A)
                || (u.value >= 0x30 && u.value <= 0x39) || u == "_" || u == "$" || u.value >= 0x80
            if !ok { return true }
        }
        return reservedWords.contains(name.uppercased())
    }

    // MARK: Word lists

    static let statementStarters = ["SELECT", "INSERT", "UPDATE", "DELETE", "WITH", "CREATE", "ALTER", "DROP", "TRUNCATE",
                                    "SHOW", "DESCRIBE", "EXPLAIN", "USE", "SET", "BEGIN", "COMMIT", "ROLLBACK", "START",
                                    "CALL", "REPLACE"]

    static let commonKeywords: [String] = {
        let list = """
        SELECT FROM WHERE AND OR NOT IN IS NULL LIKE BETWEEN EXISTS JOIN INNER LEFT RIGHT OUTER CROSS ON USING GROUP BY ORDER
        HAVING LIMIT OFFSET DISTINCT AS ASC DESC UNION ALL INSERT INTO VALUES UPDATE SET DELETE CREATE TABLE ALTER DROP INDEX
        VIEW DATABASE TRUNCATE CASE WHEN THEN ELSE END EXPLAIN DESCRIBE SHOW USE BEGIN COMMIT ROLLBACK START TRANSACTION WITH
        DUPLICATE KEY PRIMARY FOREIGN REFERENCES DEFAULT AUTO_INCREMENT UNIQUE IF TRUE FALSE REPLACE CALL
        """
        return list.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
    }()

    private static let popularity: [String: Int] = Dictionary(
        commonKeywords.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })

    static let otherKeywords: [String] = {
        let common = Set(commonKeywords)
        return SQLTokenizer.keywords.subtracting(common).sorted()
    }()

    static let functionNames: [String] = SQLTokenizer.functions.sorted()

    /// MySQL 8.0 reserved words. These always need backticks when used as names.
    static let reservedWords: Set<String> = Set("""
    ACCESSIBLE ADD ALL ALTER ANALYZE AND AS ASC ASENSITIVE BEFORE BETWEEN BIGINT BINARY BLOB BOTH BY CALL CASCADE CASE CHANGE
    CHAR CHARACTER CHECK COLLATE COLUMN CONDITION CONSTRAINT CONTINUE CONVERT CREATE CROSS CUBE CUME_DIST CURRENT_DATE
    CURRENT_TIME CURRENT_TIMESTAMP CURRENT_USER CURSOR DATABASE DATABASES DAY_HOUR DAY_MICROSECOND DAY_MINUTE DAY_SECOND
    DEC DECIMAL DECLARE DEFAULT DELAYED DELETE DENSE_RANK DESC DESCRIBE DETERMINISTIC DISTINCT DISTINCTROW DIV DOUBLE DROP
    DUAL EACH ELSE ELSEIF EMPTY ENCLOSED ESCAPED EXCEPT EXISTS EXIT EXPLAIN FALSE FETCH FIRST_VALUE FLOAT FLOAT4 FLOAT8 FOR
    FORCE FOREIGN FROM FULLTEXT FUNCTION GENERATED GET GRANT GROUP GROUPING GROUPS HAVING HIGH_PRIORITY HOUR_MICROSECOND
    HOUR_MINUTE HOUR_SECOND IF IGNORE IN INDEX INFILE INNER INOUT INSENSITIVE INSERT INT INT1 INT2 INT3 INT4 INT8 INTEGER
    INTERSECT INTERVAL INTO IO_AFTER_GTIDS IO_BEFORE_GTIDS IS ITERATE JOIN JSON_TABLE KEY KEYS KILL LAG LAST_VALUE LATERAL
    LEAD LEADING LEAVE LEFT LIKE LIMIT LINEAR LINES LOAD LOCALTIME LOCALTIMESTAMP LOCK LONG LONGBLOB LONGTEXT LOOP
    LOW_PRIORITY MASTER_BIND MASTER_SSL_VERIFY_SERVER_CERT MATCH MAXVALUE MEDIUMBLOB MEDIUMINT MEDIUMTEXT MIDDLEINT
    MINUTE_MICROSECOND MINUTE_SECOND MOD MODIFIES NATURAL NOT NO_WRITE_TO_BINLOG NTH_VALUE NTILE NULL NUMERIC OF ON OPTIMIZE
    OPTIMIZER_COSTS OPTION OPTIONALLY OR ORDER OUT OUTER OUTFILE OVER PARTITION PERCENT_RANK PRECISION PRIMARY PROCEDURE
    PURGE RANGE RANK READ READS READ_WRITE REAL RECURSIVE REFERENCES REGEXP RELEASE RENAME REPEAT REPLACE REQUIRE RESIGNAL
    RESTRICT RETURN REVOKE RIGHT RLIKE ROW ROWS ROW_NUMBER SCHEMA SCHEMAS SECOND_MICROSECOND SELECT SENSITIVE SEPARATOR SET
    SHOW SIGNAL SMALLINT SPATIAL SPECIFIC SQL SQLEXCEPTION SQLSTATE SQLWARNING SQL_BIG_RESULT SQL_CALC_FOUND_ROWS
    SQL_SMALL_RESULT SSL STARTING STORED STRAIGHT_JOIN SYSTEM TABLE TERMINATED THEN TINYBLOB TINYINT TINYTEXT TO TRAILING
    TRIGGER TRUE UNDO UNION UNIQUE UNLOCK UNSIGNED UPDATE USAGE USE USING UTC_DATE UTC_TIME UTC_TIMESTAMP VALUES VARBINARY
    VARCHAR VARCHARACTER VARYING VIRTUAL WHEN WHERE WHILE WINDOW WITH WRITE XOR YEAR_MONTH ZEROFILL
    """.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init))
}

/// Case-insensitive matching used to filter and rank suggestions.
/// Tier 0: the title starts with the typed text. Tier 1: the typed letters start words
/// (`id` in `customer_id`, `cid` in `customer_id`). Tier 2: the letters appear in order anywhere.
enum FuzzyMatcher {
    struct Query {
        let chars: [UInt16]

        init(_ text: String) {
            chars = Array(text.lowercased().utf16)
        }

        func tier(of title: String, allowSubsequence: Bool) -> Int? {
            if chars.isEmpty { return 0 }
            let c = Array(title.lowercased().utf16)
            if c.count < chars.count { return nil }
            if c.starts(with: chars) { return 0 }
            if wordStartMatch(c) { return 1 }
            if allowSubsequence && subsequence(c) { return 2 }
            return nil
        }

        private func subsequence(_ c: [UInt16]) -> Bool {
            var qi = 0
            for ch in c where qi < chars.count && ch == chars[qi] { qi += 1 }
            return qi == chars.count
        }

        /// Every typed letter is either the first letter of a word or follows the previous typed letter directly.
        private func wordStartMatch(_ c: [UInt16]) -> Bool {
            func isStart(_ i: Int) -> Bool {
                if i == 0 { return true }
                let p = c[i - 1]
                return p == 0x5F || p == 0x20 || p == 0x2E || p == 0x2D || (p >= 0x30 && p <= 0x39 && !(c[i] >= 0x30 && c[i] <= 0x39))
            }
            var reach = [Bool](repeating: false, count: c.count)
            for i in 0..<c.count where c[i] == chars[0] && isStart(i) { reach[i] = true }
            for qi in 1..<max(chars.count, 1) {
                var next = [Bool](repeating: false, count: c.count)
                var anyReach = false
                var startAllowedFrom = Int.max // earliest position a new word start may match
                for p in 0..<c.count where reach[p] {
                    startAllowedFrom = min(startAllowedFrom, p + 1)
                    if p + 1 < c.count, c[p + 1] == chars[qi] { next[p + 1] = true; anyReach = true }
                }
                if startAllowedFrom != Int.max {
                    var i = startAllowedFrom + 1
                    while i < c.count {
                        if c[i] == chars[qi] && isStart(i) { next[i] = true; anyReach = true }
                        i += 1
                    }
                }
                if !anyReach { return false }
                reach = next
            }
            return reach.contains(true)
        }
    }
}
