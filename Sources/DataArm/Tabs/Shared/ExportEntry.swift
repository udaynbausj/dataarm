import AppKit
import DataArmCore

/// The one place the tree, consoles and menus reach the export sheet, so a change to its API is one edit.
@MainActor
enum ExportEntry {
    struct Choice {
        enum Kind {
            case table(TableSummary)
            case query(sql: String, name: String)
            case rows(columns: [ResultColumn], rows: [Row], name: String)
        }
        var title: String
        var detail: String
        var kind: Kind
    }

    /// The first choice is the default.
    static func present(on window: NSWindow, choices: [Choice], context: WorkspaceContext, database: String?) {
        guard !choices.isEmpty else { return }
        let mapped = choices.map { c -> ExportChoice in
            let source: ExportSource
            switch c.kind {
            case .table(let t): source = .table(t, filterSQL: nil, orderSQL: nil)
            case .query(let sql, let name): source = .query(sql: sql, suggestedName: name)
            case .rows(let cols, let rows, let name): source = .rows(columns: cols, rows: rows, suggestedName: name)
            }
            return ExportChoice(title: c.title, detail: c.detail, source: source)
        }
        ExportSheet.present(on: window, sources: mapped, context: context, database: database)
    }
}
