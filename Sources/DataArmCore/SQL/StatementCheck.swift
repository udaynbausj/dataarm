import Foundation

/// How much damage a statement can do. The UI asks for confirmation above `.none`.
public enum StatementRisk: Int, Comparable, Sendable {
    case none = 0
    case changesData
    case changesSchema
    /// UPDATE or DELETE with no WHERE and no LIMIT, TRUNCATE, DROP.
    case unboundedWrite

    public static func < (a: StatementRisk, b: StatementRisk) -> Bool { a.rawValue < b.rawValue }
}

/// Guards production. Everything here errs on the side of "not read-only".
public enum StatementCheck {
    /// True only if every statement in `sql` is known to be unable to change data or schema.
    /// Anything we do not recognise is false.
    public static func isReadOnly(_ sql: String) -> Bool {
        guard let parsed = parse(sql) else { return false }
        if parsed.statements.isEmpty { return false }
        return parsed.statements.allSatisfy(isReadOnlyStatement)
    }

    /// True only for a read that cannot change data and takes no lock: SELECT (also WITH ... SELECT) with no
    /// INTO, no FOR UPDATE / FOR SHARE / LOCK IN SHARE MODE, no lock function and no function we do not know
    /// (a stored function may write); SHOW; DESCRIBE; EXPLAIN (EXPLAIN ANALYZE only of such a SELECT); USE.
    /// Stricter than `isReadOnly`. Anything unknown is false.
    public static func isPlainRead(_ sql: String) -> Bool {
        guard isReadOnly(sql), let parsed = parse(sql) else { return false }
        return parsed.statements.allSatisfy(isPlainReadStatement)
    }

    /// Built-in functions the tokenizer does not list but that only compute a value.
    private static let extraPlainFunctions: Set<String> = [
        "DENSE_RANK", "CUME_DIST", "IS_UUID", "ST_ISVALID", "ST_LATITUDE", "ST_LONGITUDE", "ST_ENVELOPE",
        "ST_UNION", "ST_WITHIN", "ST_INTERSECTS", "ST_POINTFROMTEXT", "ST_ASWKT", "ST_GEOMFROMGEOJSON",
    ]

    private static func isPlainReadStatement(_ t: [Tok]) -> Bool {
        guard isReadOnlyStatement(t) else { return false }
        let body = t.drop(while: { $0.isPunct("(") })
        guard let first = body.first, first.isWordLike else { return false }
        switch first.up {
        case "SELECT", "WITH": return selectIsPlain(t)
        case "SHOW", "USE": return true
        case "DESCRIBE", "DESC", "EXPLAIN":
            // Plain EXPLAIN never runs the statement; EXPLAIN ANALYZE does, so judge the statement it runs.
            guard let a = t.firstIndex(where: { $0.isWord("ANALYZE") }) else { return true }
            return selectIsPlain(Array(t[(a + 1)...]))
        default: return false
        }
    }

    private static func selectIsPlain(_ t: [Tok]) -> Bool {
        for (i, tok) in t.enumerated() {
            let next = i + 1 < t.count ? t[i + 1] : nil
            if tok.isWordLike {
                switch tok.up {
                case "INTO", "OUTFILE", "DUMPFILE": return false
                case "FOR": if let n = next, n.isWord("UPDATE") || n.isWord("SHARE") { return false }
                case "LOCK": if let n = next, n.isWord("IN") { return false }
                default: break
                }
                if tok.up.hasSuffix("_LOCK") || tok.up.hasSuffix("_LOCKS") { return false }
            }
            // A name followed by "(" is a function call. Only built-in ones that just compute a value are plain.
            if let n = next, n.isPunct("("), tok.kind == .identifier || tok.kind == .quotedIdentifier {
                if tok.kind == .identifier, extraPlainFunctions.contains(tok.up) { continue }
                // `WITH cte (a, b) AS (...)` names the columns of a CTE; that is not a call.
                if isCTEColumnList(t, openAt: i + 1) { continue }
                return false
            }
        }
        return true
    }

    /// True when the bracket opened at `openAt` closes and `AS` follows: a CTE's column list.
    private static func isCTEColumnList(_ t: [Tok], openAt: Int) -> Bool {
        var depth = 0
        for j in openAt..<t.count {
            if t[j].isPunct("(") { depth += 1 }
            if t[j].isPunct(")") {
                depth -= 1
                if depth == 0 { return j + 1 < t.count && t[j + 1].isWord("AS") }
            }
        }
        return false
    }

    /// The handle the server syntax checker uses with PREPARE. Shared so the allow-list below matches it.
    public static let syntaxCheckHandle = "dataarm_chk"

    /// The two statements the syntax checker sends that `isReadOnly` rejects: `PREPARE dataarm_chk FROM '<text>'`
    /// and `DEALLOCATE PREPARE dataarm_chk`. PREPARE only parses the text and never runs it. Nothing else matches:
    /// one string token, one handle name, nothing after it.
    static func isSyntaxCheckHousekeeping(_ sql: String) -> Bool {
        guard let parsed = parse(sql), parsed.statements.count == 1 else { return false }
        let t = parsed.statements[0]
        let handle = syntaxCheckHandle.uppercased()
        if t.count == 4 {
            return t[0].isWord("PREPARE") && t[1].isWord(handle) && t[2].isWord("FROM") && t[3].kind == .string
        }
        if t.count == 3 {
            return t[0].isWord("DEALLOCATE") && t[1].isWord("PREPARE") && t[2].isWord(handle)
        }
        return false
    }

    /// The worst risk among all statements in `sql`.
    public static func risk(_ sql: String) -> StatementRisk {
        guard let parsed = parse(sql) else { return .changesData }
        var worst = StatementRisk.none
        for s in parsed.statements {
            let r = isReadOnlyStatement(s) ? .none : riskOfWrite(s)
            if r > worst { worst = r }
        }
        return worst
    }

    // MARK: Parsing

    fileprivate struct Tok {
        var kind: SQLTokenKind
        var text: String
        /// Upper-case text for words, raw text for everything else.
        var up: String

        func isWord(_ w: String) -> Bool { (kind == .keyword || kind == .identifier || kind == .function) && up == w }
        func isPunct(_ p: String) -> Bool { kind == .punctuation && text == p }
        var isWordLike: Bool { kind == .keyword || kind == .identifier || kind == .function }
    }

    /// Returns nil when the text cannot be judged safely.
    private static func parse(_ sql: String) -> (statements: [[Tok]], Void)? {
        let scanned = StatementSplitter.scan(sql)
        // The server does not understand DELIMITER; the split could differ from what it sees.
        if scanned.usedDelimiterCommand { return nil }
        // Look at the whole script: a `/*! ... */` after the last token is cut off from the statement text.
        // The server runs what is inside, and we cannot see through it, so refuse.
        let whole = Array(sql.utf16)
        for t in SQLTokenizer.tokenize(utf16: whole) where t.kind == .comment && t.range.length >= 3 {
            let a = whole[t.range.location + 2]
            if whole[t.range.location] == 0x2F && whole[t.range.location + 1] == 0x2A
                && (a == 0x21 || (a == 0x4D && t.range.length >= 4 && whole[t.range.location + 3] == 0x21)) { return nil }
        }
        var statements: [[Tok]] = []
        for st in scanned.statements {
            let units = Array(st.text.utf16)
            var toks: [Tok] = []
            for t in SQLTokenizer.tokenize(utf16: units) {
                let text = String(decoding: units[t.range.location..<(t.range.location + t.range.length)], as: UTF16.self)
                if t.kind == .comment { continue }
                let isWord = t.kind == .keyword || t.kind == .identifier || t.kind == .function
                toks.append(Tok(kind: t.kind, text: text, up: isWord ? text.uppercased() : text))
            }
            if !toks.isEmpty { statements.append(toks) }
        }
        return (statements, ())
    }

    // MARK: Read-only rules

    private static let writeVerbs: Set<String> = ["SELECT", "UPDATE", "DELETE", "INSERT", "REPLACE", "TABLE", "VALUES"]

    private static func isReadOnlyStatement(_ t: [Tok]) -> Bool {
        guard let first = t.first else { return false }
        if first.isPunct("(") {
            let body = t.drop(while: { $0.isPunct("(") })
            guard let w = body.first, w.isWord("SELECT") || w.isWord("WITH") else { return false }
            return selectIsSafe(t)
        }
        guard first.isWordLike else { return false }
        switch first.up {
        case "SELECT": return selectIsSafe(t)
        case "WITH": return withIsReadOnly(t)
        case "SHOW", "HELP", "USE": return true
        case "DESCRIBE", "DESC", "EXPLAIN": return explainIsSafe(t)
        case "SET": return setIsSafe(t)
        default: return false
        }
    }

    /// No file output, no row locks, no INTO other than into a user variable.
    private static func selectIsSafe(_ t: [Tok]) -> Bool {
        for (i, tok) in t.enumerated() where tok.isWordLike {
            let nextTok = i + 1 < t.count ? t[i + 1] : nil
            switch tok.up {
            case "OUTFILE", "DUMPFILE": return false
            case "INTO":
                guard let n = nextTok, n.kind == .variable else { return false }
            case "FOR":
                if let n = nextTok, n.isWord("UPDATE") || n.isWord("SHARE") { return false }
            case "LOCK":
                if let n = nextTok, n.isWord("IN") { return false }
            default: break
            }
        }
        return true
    }

    /// The statement after the CTE list decides. Parentheses hide the CTE bodies.
    private static func mainVerbIndexAfterWith(_ t: [Tok]) -> Int? {
        var depth = 0
        for (i, tok) in t.enumerated() {
            if tok.isPunct("(") { depth += 1; continue }
            if tok.isPunct(")") { depth -= 1; if depth < 0 { return nil }; continue }
            if depth == 0, i > 0, tok.isWordLike, writeVerbs.contains(tok.up) { return i }
        }
        return nil
    }

    private static func withIsReadOnly(_ t: [Tok]) -> Bool {
        guard let i = mainVerbIndexAfterWith(t), t[i].up == "SELECT" else { return false }
        return selectIsSafe(t)
    }

    private static func explainIsSafe(_ t: [Tok]) -> Bool {
        // Plain EXPLAIN and DESCRIBE never run the statement. EXPLAIN ANALYZE does.
        guard let a = t.firstIndex(where: { $0.isWord("ANALYZE") }) else { return true }
        var rest = Array(t[(a + 1)...])
        if rest.count >= 3, rest[0].isWord("FORMAT"), rest[1].text == "=" { rest.removeFirst(3) }
        guard let w = rest.first else { return false }
        let startsSelect = w.isWord("SELECT") || w.isWord("WITH") || w.isPunct("(")
        return startsSelect && isReadOnlyStatement(rest)
    }

    private static func setIsSafe(_ t: [Tok]) -> Bool {
        guard t.count >= 2 else { return false }
        for (i, tok) in t.enumerated().dropFirst() {
            let lower = tok.text.lowercased()
            switch tok.kind {
            case .keyword, .identifier, .function, .quotedIdentifier, .variable:
                // transaction_read_only / tx_read_only / read_only could undo our own read-only lock.
                if lower.contains("read_only") { return false }
                if tok.kind == .variable {
                    for p in ["@@global.", "@@persist.", "@@persist_only."] where lower.hasPrefix(p) { return false }
                }
                if tok.kind == .keyword || tok.kind == .identifier {
                    let next = i + 1 < t.count ? t[i + 1] : nil
                    switch tok.up {
                    case "GLOBAL", "PERSIST", "PERSIST_ONLY", "PASSWORD", "ROLE", "RESOURCE", "OUTFILE", "DUMPFILE":
                        return false
                    case "DEFAULT":
                        if let n = next, n.isWord("ROLE") { return false }
                    case "READ":
                        if let n = next, n.isWord("WRITE") { return false }
                    default: break
                    }
                }
            default: break
            }
        }
        return true
    }

    // MARK: Risk

    private static func riskOfWrite(_ t: [Tok]) -> StatementRisk {
        guard let first = t.first, first.isWordLike else { return .changesData }
        switch first.up {
        case "UPDATE", "DELETE":
            return isUnbounded(t[...]) ? .unboundedWrite : .changesData
        case "WITH":
            guard let i = mainVerbIndexAfterWith(t) else { return .changesData }
            switch t[i].up {
            case "UPDATE", "DELETE": return isUnbounded(t[i...]) ? .unboundedWrite : .changesData
            default: return .changesData
            }
        case "DROP", "TRUNCATE":
            return .unboundedWrite
        case "CREATE", "ALTER", "RENAME", "GRANT", "REVOKE", "ANALYZE", "OPTIMIZE", "REPAIR":
            return .changesSchema
        default:
            return .changesData
        }
    }

    /// No WHERE (or a WHERE that is always true) and no LIMIT, looking only at the outer statement.
    private static func isUnbounded(_ t: ArraySlice<Tok>) -> Bool {
        var depth = 0
        var whereAt: Int?
        var hasLimit = false
        var endOfWhere = t.endIndex
        for i in t.indices {
            let tok = t[i]
            if tok.isPunct("(") { depth += 1; continue }
            if tok.isPunct(")") { depth -= 1; continue }
            guard depth == 0, tok.isWordLike else { continue }
            if tok.up == "WHERE", whereAt == nil { whereAt = i }
            else if tok.up == "LIMIT" { hasLimit = true; if whereAt != nil, endOfWhere == t.endIndex { endOfWhere = i } }
            else if tok.up == "ORDER", whereAt != nil, endOfWhere == t.endIndex { endOfWhere = i }
        }
        if hasLimit { return false }
        guard let w = whereAt else { return true }
        let cond = t[(w + 1)..<endOfWhere].map { $0.up }
        let tautologies: [[String]] = [["1"], ["TRUE"], ["1", "=", "1"], ["TRUE", "=", "TRUE"]]
        return cond.isEmpty || tautologies.contains(cond)
    }
}
