import Foundation

/// Who wants a statement sent. CalmQL sends reads on its own (tree, counts, health checks, boards).
/// It changes data or schema only when a person asked for that exact action, and the call site
/// says so with `.person`. The default is `.calmql`, so new code cannot write by accident.
public enum AskedBy: Sendable {
    case calmql
    case person
}

/// The check behind `AskedBy`. It runs before anything is sent or logged.
enum WriteGuard {
    static let refusal = "CalmQL does not change data on its own. This statement was not sent."

    static func check(_ sql: String, askedBy: AskedBy) throws {
        if askedBy == .person { return }
        if StatementCheck.isReadOnly(sql) || StatementCheck.isSyntaxCheckHousekeeping(sql) { return }
        throw CalmQLError.invalid(refusal)
    }

    /// The control connection only reads, and cancels one query of ours. Nothing else, ever.
    static func checkControl(_ sql: String) throws {
        if StatementCheck.isReadOnly(sql) || isKillQuery(sql) { return }
        throw CalmQLError.invalid(refusal)
    }

    /// Exactly `KILL QUERY <digits>`. Not `KILL <id>`: that drops a whole connection.
    static func isKillQuery(_ sql: String) -> Bool {
        let parts = sql.split(whereSeparator: { $0 == " " })
        return parts.count == 3 && parts[0] == "KILL" && parts[1] == "QUERY"
            && !parts[2].isEmpty && parts[2].allSatisfy { $0 >= "0" && $0 <= "9" }
    }
}
