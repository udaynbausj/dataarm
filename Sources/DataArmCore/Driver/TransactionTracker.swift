import Foundation

/// What a console in Manual commit mode knows about its open transaction, judged from the statements it sent.
///
/// With autocommit off, the first SELECT opens a transaction and every later SELECT reads the same snapshot
/// (REPEATABLE READ). So after a plain read with nothing pending, the caller ends the transaction quietly.
public struct TransactionTracker: Sendable {
    /// A statement has run since the last COMMIT or ROLLBACK.
    public private(set) var isOpen = false
    /// A statement that can change data has run since then.
    public private(set) var hasChanges = false
    /// The person typed BEGIN, START TRANSACTION, XA START or SET autocommit and has not ended it.
    public private(set) var openedByPerson = false
    /// When the first read of this transaction ran: its reads show the data as it was then.
    public private(set) var snapshotAt: Date?

    public init() {}

    public struct Step: Equatable, Sendable {
        /// The statement ended an open transaction on its own (DDL).
        public var committedImplicitly = false
        /// A plain read with nothing pending: the caller should COMMIT quietly now.
        public var endQuietly = false
        /// A SELECT that leaves the transaction open: its rows are as of this time.
        public var frozenSince: Date?
    }

    /// Call after each statement that ran in Manual mode.
    public mutating func after(_ sql: String, ranAt: Date) -> Step {
        var step = Step()
        let words = Self.words(sql)
        let word = words.first ?? ""
        if (word == "COMMIT" || word == "ROLLBACK") && !Self.continuesTransaction(words) {
            reset()
            return step
        }
        if Self.commitsImplicitly(sql) {
            step.committedImplicitly = hasChanges
            reset()
            return step
        }
        isOpen = true
        if Self.startsTransaction(words) {
            openedByPerson = true
            if Self.contains(words, ["CONSISTENT", "SNAPSHOT"]) { snapshotAt = snapshotAt ?? ranAt }
        } else if word == "SET", words.contains(where: { $0.hasSuffix("AUTOCOMMIT") }) {
            openedByPerson = true
        } else if !StatementCheck.isReadOnly(sql) {
            hasChanges = true
        }
        let isSelect = ["SELECT", "WITH"].contains(word) && StatementCheck.isReadOnly(sql)
        if isSelect { snapshotAt = snapshotAt ?? ranAt }
        if StatementCheck.isPlainRead(sql), !hasChanges, !openedByPerson {
            step.endQuietly = true
        } else if isSelect {
            step.frozenSince = snapshotAt
        }
        return step
    }

    /// The caller ended the transaction (COMMIT / ROLLBACK button), switched mode, or lost the connection.
    public mutating func reset() {
        isOpen = false
        hasChanges = false
        openedByPerson = false
        snapshotAt = nil
    }

    // MARK: Reading statements

    /// MySQL commits on its own before these statements (DDL and a few others).
    public static func commitsImplicitly(_ sql: String) -> Bool {
        let word = words(sql).first ?? ""
        // CREATE / DROP TEMPORARY TABLE are the exception: they leave the transaction alone.
        if word == "CREATE" || word == "DROP", words(sql).dropFirst().first == "TEMPORARY" { return false }
        return ["CREATE", "ALTER", "DROP", "RENAME", "TRUNCATE", "GRANT", "REVOKE", "LOCK", "UNLOCK"].contains(word)
    }

    /// Every word and @variable of the statement in capitals, without comments, strings and numbers. Opening
    /// brackets before the first word are skipped, so `(SELECT 1)` starts with SELECT.
    static func words(_ sql: String) -> [String] {
        let units = Array(sql.utf16)
        var out: [String] = []
        for t in SQLTokenizer.tokenize(utf16: units) {
            switch t.kind {
            case .keyword, .identifier, .function, .variable:
                out.append(String(decoding: units[t.range.location..<t.range.upperBound], as: UTF16.self).uppercased())
            case .punctuation where out.isEmpty && t.range.length == 1 && units[t.range.location] == 0x28: continue
            default: continue
            }
        }
        return out
    }

    private static func contains(_ words: [String], _ run: [String]) -> Bool {
        guard words.count >= run.count else { return false }
        return (0...(words.count - run.count)).contains { Array(words[$0..<($0 + run.count)]) == run }
    }

    private static func startsTransaction(_ words: [String]) -> Bool {
        guard let first = words.first else { return false }
        if first == "BEGIN" { return true }
        if first == "START" { return words.count > 1 && words[1] == "TRANSACTION" }
        if first == "XA" { return words.count > 1 && (words[1] == "START" || words[1] == "BEGIN") }
        return false
    }

    /// `ROLLBACK TO SAVEPOINT x` and `COMMIT AND CHAIN` leave a transaction open.
    private static func continuesTransaction(_ words: [String]) -> Bool {
        (words.count > 1 && words[1] == "TO") || contains(words, ["AND", "CHAIN"])
    }
}
