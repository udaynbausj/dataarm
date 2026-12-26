import Foundation
import DataArmCore

/// Sends pending edits to the server in one transaction. All or nothing.
enum EditRunner {
    struct Summary: Equatable {
        var updated = 0
        var inserted = 0
        var deleted = 0
    }

    struct Failure: Error {
        /// The statement that failed. `nil` when COMMIT itself failed.
        var statement: EditStatement?
        var message: String

        /// What to show the person.
        var text: String {
            guard let statement else { return message }
            return "\(statement.preview)\n\n\(message)\n\nNothing was saved."
        }
    }

    /// START TRANSACTION, each statement, COMMIT. An update or delete must touch exactly one row; zero means
    /// the row changed or went away since the page was loaded. Any problem rolls everything back.
    ///
    /// With `insideCallersTransaction`, the caller already has a transaction open (a console in manual
    /// transaction mode): a SAVEPOINT stands in for START, RELEASE for COMMIT, and a failure rolls back to the
    /// savepoint only, so the caller's earlier work in that transaction is kept and nothing is committed.
    ///
    /// `askedBy` is `.person` only from the call that follows a person submitting the edits. It covers the
    /// edit statements and the transaction control around them.
    static func run(_ statements: [EditStatement], on connection: QueryConnection,
                    insideCallersTransaction: Bool = false, askedBy: AskedBy = .dataarm) async throws -> Summary {
        let begin = insideCallersTransaction ? "SAVEPOINT dataarm_apply" : "START TRANSACTION"
        let undo = insideCallersTransaction ? "ROLLBACK TO SAVEPOINT dataarm_apply" : "ROLLBACK"
        let end = insideCallersTransaction ? "RELEASE SAVEPOINT dataarm_apply" : "COMMIT"
        func rollback(_ connection: QueryConnection) async { _ = try? await connection.run(undo, askedBy: askedBy) }
        do {
            _ = try await connection.run(begin, askedBy: askedBy)
        } catch {
            throw Failure(statement: nil, message: error.dataArmMessage)
        }
        var summary = Summary()
        for statement in statements {
            do {
                let result = try await connection.run(statement.sql, askedBy: askedBy)
                if result.affectedRows != 1 {
                    // MySQL counts changed rows. An update that stores a value equal to what is already there
                    // (5.0 into DECIMAL 5.00, 01 into INT 1) reports 0, so look for the row before giving up.
                    var isNoOp = false
                    if result.affectedRows == 0, statement.kind == .update, let exists = statement.existsSQL {
                        isNoOp = !(try await connection.run(exists)).rows.isEmpty
                    }
                    if !isNoOp {
                        await rollback(connection)
                        let what = result.affectedRows == 0
                            ? "The statement changed no rows. The row was changed or deleted by someone else after this page was loaded."
                            : "The statement changed \(result.affectedRows) rows, expected 1."
                        throw Failure(statement: statement, message: what)
                    }
                }
            } catch let failure as Failure {
                throw failure
            } catch {
                await rollback(connection)
                throw Failure(statement: statement, message: error.dataArmMessage)
            }
            switch statement.kind {
            case .update: summary.updated += 1
            case .insert: summary.inserted += 1
            case .delete: summary.deleted += 1
            }
        }
        do {
            _ = try await connection.run(end, askedBy: askedBy)
        } catch {
            await rollback(connection)
            throw Failure(statement: nil, message: "Could not commit: \(error.dataArmMessage)\n\nNothing was saved.")
        }
        return summary
    }

}

/// Applies pending edits and says how it went, for the table tab's Submit and for editable console results.
enum EditApplier {
    struct Applied: Equatable {
        var summary: EditRunner.Summary
        var duration: Duration

        var changeCount: Int { summary.updated + summary.inserted + summary.deleted }

        /// "3 changes applied · 14 ms".
        var statusText: String {
            let ms = Int((Double(duration.components.attoseconds) / 1e15 + Double(duration.components.seconds) * 1000).rounded())
            return "\(changeCount) \(changeCount == 1 ? "change" : "changes") applied · \(ms) ms"
        }
    }

    /// Runs `edits` on `connection`, all or nothing. With `insideCallersTransaction` it neither starts nor
    /// commits a transaction (see `EditRunner.run`). Never throws; a failure carries the statement and message.
    static func apply(edits: PendingEdits, on connection: QueryConnection,
                      insideCallersTransaction: Bool = false,
                      askedBy: AskedBy = .dataarm) async -> Result<Applied, EditRunner.Failure> {
        let start = ContinuousClock.now
        do {
            let summary = try await EditRunner.run(edits.statements(), on: connection,
                                                   insideCallersTransaction: insideCallersTransaction,
                                                   askedBy: askedBy)
            return .success(Applied(summary: summary, duration: ContinuousClock.now - start))
        } catch let failure as EditRunner.Failure {
            return .failure(failure)
        } catch {
            return .failure(EditRunner.Failure(statement: nil, message: error.dataArmMessage))
        }
    }
}
