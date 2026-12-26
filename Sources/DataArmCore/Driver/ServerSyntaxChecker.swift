import Foundation

/// Asks MySQL to parse a statement without running it.
///
/// It sends `PREPARE dataarm_chk FROM '<statement>'` and then `DEALLOCATE PREPARE dataarm_chk`. PREPARE reads the
/// statement and looks up names, but never runs it, so nothing changes, not even for DROP or DELETE. It works on
/// a read-only session too.
///
/// The checker owns its connection. Create one `QueryConnection` just for checking; do not share it with a tab,
/// because the checker changes that connection's current database.
///
/// Statements MySQL cannot prepare (SET-style commands, USE, CREATE PROCEDURE, LOCK, ...) answer error 1295.
/// That is not a mistake in the statement, so it produces no issue.
public actor ServerSyntaxChecker {
    /// A statement bigger than this is not sent.
    public static let maxStatementBytes = 100_000
    static let handleName = StatementCheck.syntaxCheckHandle

    private let connection: QueryConnection

    private struct Key: Hashable {
        var text: String
        var database: String
    }

    /// What the server said about one statement, with ranges inside the statement text.
    struct Verdict {
        var code: Int
        var message: String
        var range: NSRange
        /// True for errors that depend on what exists in the database (names), so an earlier
        /// CREATE or ALTER in the same script can make them go away.
        var depends: Bool
    }

    private struct Entry {
        var verdict: Verdict?
        var at: ContinuousClock.Instant
    }

    private var cache: [Key: Entry] = [:]
    private let cacheLimit = 5_000
    /// Answers about names can go stale when the schema changes. A syntax error never does.
    var nameAnswerLifetime: Duration = .seconds(60)

    private var generation = 0
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(connection: QueryConnection) {
        self.connection = connection
        connection.identity.set(label: "syntax check", kind: .check)
    }

    func setNameAnswerLifetime(_ d: Duration) { nameAnswerLifetime = d }

    /// Forget what was learned, e.g. after the user ran DDL.
    public func clearCache() { cache.removeAll() }

    public var cachedStatementCount: Int { cache.count }

    // MARK: Checking

    /// Checks one statement. Ranges are in the script's coordinates (`statement.range`).
    public func check(_ statement: SQLStatement, database: String? = nil) async throws -> [SyntaxIssue] {
        try await check([statement], database: database)
    }

    /// Splits `script` and checks every statement.
    public func check(script: String, database: String? = nil) async throws -> [SyntaxIssue] {
        try await check(StatementSplitter.split(script), database: database)
    }

    /// Checks statements in order. A newer call supersedes this one: this one then throws
    /// `DataArmError.cancelled` before the next statement. Cancelling the task does the same.
    ///
    /// `database` is the tab's current database; the connection switches to it first. Pass nil to leave
    /// the connection where it is. A `USE x` inside the script moves the later statements to `x`.
    ///
    /// Server errors about names (unknown table, column, database, routine) become warnings when an earlier
    /// statement in the same script creates, alters or drops things, because the name may exist by then.
    public func check(_ statements: [SQLStatement], database: String? = nil) async throws -> [SyntaxIssue] {
        generation += 1
        let mine = generation
        await acquire()
        defer { release() }

        func stillCurrent() throws {
            if Task.isCancelled || mine != generation { throw DataArmError.cancelled }
        }
        try stillCurrent()

        var issues: [SyntaxIssue] = []
        var usable = true
        if let database, await connection.currentDatabase != database {
            usable = await switchDatabase(database)
        }
        var schemaMayChange = false

        for st in statements {
            try stillCurrent()
            let first = Self.firstWord(of: st.text)
            if first == "USE" {
                if let name = Self.useTarget(st.text) {
                    if await connection.currentDatabase != name {
                        usable = await switchDatabase(name)
                    } else {
                        usable = true
                    }
                }
                continue
            }
            let skip = Self.shouldSkip(st.text, firstWord: first)
            defer { if Self.changesSchema(first) { schemaMayChange = true } }
            if skip || !usable { continue }

            let db = await connection.currentDatabase ?? ""
            let key = Key(text: st.text, database: db)
            var verdict: Verdict?
            let now = ContinuousClock.now
            if let hit = cache[key],
               (hit.verdict.map { !$0.depends } ?? false) || now - hit.at < nameAnswerLifetime {
                verdict = hit.verdict
            } else {
                try stillCurrent()
                let answer = try await ask(st.text)
                verdict = answer.flatMap { Self.verdict(code: $0.code, message: $0.message, text: st.text) }
                if cache.count >= cacheLimit { cache.removeAll() }
                cache[key] = Entry(verdict: verdict, at: .now)
            }
            if let v = verdict {
                let severity: SyntaxIssue.Severity = v.depends && schemaMayChange ? .warning : .error
                issues.append(SyntaxIssue(
                    range: NSRange(location: st.range.location + v.range.location, length: v.range.length),
                    message: v.message, severity: severity, code: v.code))
            }
        }
        return issues
    }

    // MARK: Server round trips

    /// Returns the server's error, or nil when the statement was accepted or cannot be judged.
    private func ask(_ text: String) async throws -> (code: Int, message: String)? {
        let conn = connection
        do {
            _ = try await conn.run("PREPARE \(Self.handleName) FROM " + SQLQuote.string(text))
        } catch DataArmError.server(let code, _, let message) {
            return (code, message)
        }
        // Not tied to the caller's task: a cancelled check must still clean up after itself.
        await Task { _ = try? await conn.run("DEALLOCATE PREPARE \(Self.handleName)") }.value
        return nil
    }

    /// False when the database cannot be selected. Then later statements are not checked, since
    /// every name error would be noise.
    private func switchDatabase(_ name: String) async -> Bool {
        do {
            try await connection.use(database: name)
            return true
        } catch {
            return false
        }
    }

    // MARK: One at a time

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    // MARK: Which statements are sent

    /// First word of the statement in capitals, looking through opening brackets. Empty if it starts with
    /// anything else.
    static func firstWord(of text: String) -> String {
        let units = Array(text.utf16)
        for t in SQLTokenizer.tokenize(utf16: units) {
            switch t.kind {
            case .comment: continue
            case .punctuation where t.range.length == 1 && units[t.range.location] == 0x28: continue
            case .keyword, .identifier, .function:
                return String(decoding: units[t.range.location..<(t.range.location + t.range.length)], as: UTF16.self).uppercased()
            default: return ""
            }
        }
        return ""
    }

    /// Statements that should not be sent: nothing in them, too big, client commands, bodies that
    /// need `DELIMITER`, and anything with a `?` or `:name` placeholder.
    static func shouldSkip(_ text: String, firstWord first: String) -> Bool {
        if text.utf8.count > maxStatementBytes { return true }
        switch first {
        case "", "DELIMITER", "USE", "SOURCE", "BEGIN", "START": return true
        default: break
        }
        let units = Array(text.utf16)
        let tokens = SQLTokenizer.tokenize(utf16: units)
        if !tokens.contains(where: { $0.kind != .comment }) { return true }
        if tokens.contains(where: { $0.kind == .placeholder }) { return true }
        if first == "CREATE" || first == "ALTER" {
            // CREATE [OR REPLACE] [DEFINER = x] PROCEDURE ... cannot be prepared and its body may need DELIMITER.
            var seen = 0
            for t in tokens where t.kind != .comment {
                let w = String(decoding: units[t.range.location..<(t.range.location + t.range.length)], as: UTF16.self).uppercased()
                if ["PROCEDURE", "FUNCTION", "TRIGGER", "EVENT"].contains(w) { return true }
                seen += 1
                if seen > 12 { break }
            }
        }
        return false
    }

    static func changesSchema(_ first: String) -> Bool {
        ["CREATE", "ALTER", "DROP", "RENAME", "CALL", "EXECUTE"].contains(first)
    }

    /// `USE name` or ``USE `name` ``. Nil for anything stranger.
    static func useTarget(_ text: String) -> String? {
        let units = Array(text.utf16)
        let toks = SQLTokenizer.tokenize(utf16: units).filter { $0.kind != .comment }
        guard toks.count == 2 else { return nil }
        let t = toks[1]
        let raw = String(decoding: units[t.range.location..<(t.range.location + t.range.length)], as: UTF16.self)
        switch t.kind {
        case .quotedIdentifier: return unquote(raw)
        case .identifier, .keyword: return raw
        default: return nil
        }
    }

    // MARK: Reading the server's answer

    /// Turns a server error into a mark inside `text`. Nil means "not a mistake in the statement".
    static func verdict(code: Int, message: String, text: String) -> Verdict? {
        let units = Array(text.utf16)
        let tokens = SQLTokenizer.tokenize(utf16: units).filter { $0.kind != .comment }
        let whole = NSRange(location: 0, length: units.count)
        func name(_ t: SQLToken) -> String? {
            switch t.kind {
            case .quotedIdentifier, .identifier, .keyword, .function:
                let raw = String(decoding: units[t.range.location..<(t.range.location + t.range.length)], as: UTF16.self)
                return t.kind == .quotedIdentifier ? unquote(raw) : raw
            default: return nil
            }
        }
        func isDot(_ i: Int) -> Bool { i >= 0 && i < tokens.count && tokens[i].kind == .punctuation && tokens[i].range.length == 1 && units[tokens[i].range.location] == 0x2E }
        func word(_ i: Int) -> String {
            guard i >= 0, i < tokens.count else { return "" }
            let t = tokens[i]
            return String(decoding: units[t.range.location..<(t.range.location + t.range.length)], as: UTF16.self).uppercased()
        }

        switch code {
        case 1064:
            return syntaxVerdict(message: message, units: units, tokens: tokens, whole: whole)

        case 1146, 1049, 1054, 1052, 1305:
            guard let full = quoted(message, code: code) else {
                return Verdict(code: code, message: message, range: whole, depends: true)
            }
            let parts = full.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            let target = parts.last ?? full
            let qualifier = parts.count >= 2 && code == 1054 ? parts[parts.count - 2] : nil
            var matches: [Int] = []
            for (i, t) in tokens.enumerated() {
                guard let n = name(t), n.caseInsensitiveCompare(target) == .orderedSame else { continue }
                if code == 1305, !(i + 1 < tokens.count && word(i + 1) == "(") { continue }
                matches.append(i)
            }
            var pick: Int?
            if let q = qualifier {
                pick = matches.first { i in isDot(i - 1) && i >= 2 && (name(tokens[i - 2])?.caseInsensitiveCompare(q) == .orderedSame) }
            }
            if pick == nil, code == 1146 || code == 1049 {
                let introducers: Set<String> = ["FROM", "JOIN", "INTO", "UPDATE", "TABLE", "DESCRIBE", "DESC", ","]
                pick = matches.first { i in i > 0 && (introducers.contains(word(i - 1)) || isDot(i - 1)) }
            }
            if pick == nil, let first = matches.first { pick = first }
            if let p = pick {
                return Verdict(code: code, message: message, range: tokens[p].range, depends: true)
            }
            return Verdict(code: code, message: message, range: whole, depends: true)

        default:
            // 1295 (cannot be prepared), 1065 (empty) and everything else: not a finding.
            return nil
        }
    }

    private static func syntaxVerdict(message: String, units: [UInt16], tokens: [SQLToken], whole: NSRange) -> Verdict {
        let lastToken = tokens.last?.range ?? whole
        guard let (near, line) = parseNear(message) else {
            return Verdict(code: 1064, message: message, range: whole, depends: false)
        }
        if near.isEmpty {
            return Verdict(code: 1064, message: "Unexpected end of statement", range: lastToken, depends: false)
        }
        let needle = Array(near.utf16)
        var found: Int?
        if units.count >= needle.count, Array(units[(units.count - needle.count)...]) == needle {
            // The server prints everything from the error to the end, unless it is long.
            found = units.count - needle.count
        } else {
            let lineStart = startOfLine(line, units)
            var n = needle
            // A long rest is cut by the server. Try the first line, then shorter starts.
            if let nl = n.firstIndex(of: 0x0A) { n = Array(n[..<nl]) }
            for len in [n.count, min(n.count, 40), min(n.count, 12)] where len > 0 {
                found = indexOf(Array(n[..<len]), in: units, from: lineStart) ?? indexOf(Array(n[..<len]), in: units, from: 0)
                if found != nil { break }
            }
            if found == nil {
                let r = lineRange(line, units)
                let msg = "Syntax error near '\(near.prefix(40))'"
                return Verdict(code: 1064, message: msg, range: r.length > 0 ? r : whole, depends: false)
            }
        }
        let pos = found!
        let msg = "Syntax error near '\(near.prefix(40))'" + (near.count > 40 ? "…" : "")
        // The token that starts here (or holds this offset), cut at the end of its line.
        var range = NSRange(location: pos, length: 1)
        if let t = tokens.first(where: { $0.range.location <= pos && pos < $0.range.location + $0.range.length }) {
            var end = t.range.location + t.range.length
            var p = pos
            while p < end { if units[p] == 0x0A { end = p; break }; p += 1 }
            range = NSRange(location: pos, length: max(end - pos, 1))
        }
        return Verdict(code: 1064, message: msg, range: range, depends: false)
    }

    /// `... right syntax to use near '<text>' at line N`
    static func parseNear(_ message: String) -> (near: String, line: Int)? {
        guard let r = message.range(of: "near '", options: .backwards) else { return nil }
        let rest = message[r.upperBound...]
        guard let at = rest.range(of: "' at line ", options: .backwards) else { return nil }
        let near = String(rest[..<at.lowerBound])
        let digits = rest[at.upperBound...].prefix(while: \.isNumber)
        guard let line = Int(digits) else { return nil }
        return (near, line)
    }

    /// First quoted name in the message. Routine errors have no quotes: `FUNCTION db.f does not exist`.
    private static func quoted(_ message: String, code: Int) -> String? {
        if code == 1305 {
            let parts = message.split(separator: " ")
            guard parts.count >= 2 else { return nil }
            return String(parts[1])
        }
        guard let a = message.firstIndex(of: "'") else { return nil }
        let after = message.index(after: a)
        guard let b = message[after...].firstIndex(of: "'") else { return nil }
        return String(message[after..<b])
    }

    private static func unquote(_ raw: String) -> String {
        var s = raw
        if s.hasPrefix("`") { s.removeFirst() }
        if s.hasSuffix("`") { s.removeLast() }
        return s.replacingOccurrences(of: "``", with: "`")
    }

    private static func startOfLine(_ line: Int, _ u: [UInt16]) -> Int {
        var l = 1
        var i = 0
        while l < line, i < u.count {
            if u[i] == 0x0A { l += 1 }
            i += 1
        }
        return i
    }

    private static func lineRange(_ line: Int, _ u: [UInt16]) -> NSRange {
        let s = startOfLine(line, u)
        var e = s
        while e < u.count, u[e] != 0x0A { e += 1 }
        return NSRange(location: s, length: e - s)
    }

    private static func indexOf(_ needle: [UInt16], in hay: [UInt16], from: Int) -> Int? {
        guard !needle.isEmpty, hay.count >= needle.count, from <= hay.count - needle.count else { return nil }
        var i = from
        let last = hay.count - needle.count
        while i <= last {
            if hay[i] == needle[0] {
                var k = 1
                while k < needle.count, hay[i + k] == needle[k] { k += 1 }
                if k == needle.count { return i }
            }
            i += 1
        }
        return nil
    }
}
