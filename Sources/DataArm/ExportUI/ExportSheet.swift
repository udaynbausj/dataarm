import AppKit
import DataArmCore

/// What to export.
enum ExportSource {
    /// A whole table, or the rows that match a filter, in a sort order. `filterSQL` and `orderSQL` are
    /// the bodies of the WHERE and ORDER BY clauses, without the keywords.
    case table(TableSummary, filterSQL: String? = nil, orderSQL: String? = nil)
    /// Runs the statement again and streams every row.
    case query(sql: String, suggestedName: String)
    /// Rows already in memory: a selection, a page, a loaded result. No database is touched.
    case rows(columns: [ResultColumn], rows: [Row], suggestedName: String)

    var suggestedName: String {
        switch self {
        case .table(let t, _, _): return t.name
        case .query(_, let name), .rows(_, _, let name): return name.isEmpty ? "query_result" : name
        }
    }

    var input: ExportInput {
        switch self {
        case .table(let t, let filter, let order):
            return .table(database: t.database, table: t.name, filterSQL: filter, orderSQL: order)
        case .query(let sql, let name): return .query(sql: sql, tableName: name)
        case .rows(let columns, let rows, let name): return .rows(columns: columns, rows: rows, tableName: name)
        }
    }

    /// The table, when the rows come from one. Gives the key columns for SQL UPDATE and the generated columns.
    var table: TableSummary? {
        if case .table(let t, _, _) = self { return t }
        return nil
    }
}

/// One scope the user can pick in the sheet: "Selected rows (12)", "This page (1,000)", "Whole table".
struct ExportChoice {
    var title: String
    var detail: String
    var source: ExportSource

    init(title: String, detail: String = "", source: ExportSource) {
        self.title = title
        self.detail = detail
        self.source = source
    }
}

/// A sheet any tab can show to export a table, a query result or rows in memory to a file or the clipboard.
@MainActor
enum ExportSheet {
    private static var live: [ObjectIdentifier: ExportSheetController] = [:]

    /// The scopes to offer; the first is the default. `database` is only for queries: the database the query ran in.
    @discardableResult
    static func present(on window: NSWindow, sources choices: [ExportChoice], context: WorkspaceContext,
                        database: String? = nil) -> ExportSheetController {
        precondition(!choices.isEmpty, "ExportSheet needs at least one source")
        let controller = ExportSheetController(choices: choices, context: context, database: database)
        let sheet = NSWindow(contentViewController: controller)
        sheet.styleMask = [.titled]
        controller.sheetWindow = sheet
        let key = ObjectIdentifier(controller)
        live[key] = controller
        controller.onClose = { [weak window, weak sheet] in
            if let window, let sheet { window.endSheet(sheet) }
            live[key] = nil
        }
        window.beginSheet(sheet)
        return controller
    }

    /// One source, no choice to make.
    @discardableResult
    static func present(on window: NSWindow, source: ExportSource, context: WorkspaceContext,
                        database: String? = nil) -> ExportSheetController {
        present(on: window, sources: [ExportChoice(title: source.suggestedName, source: source)],
                context: context, database: database)
    }
}
