import AppKit
import DataArmCore

/// Hidden flags for screenshot runs of Modify Table and Quick Documentation (they need `--open-test-connection`):
///
/// - `--show-quickdoc <db.table>`: selects the table in the tree and opens Quick Documentation on it.
/// - `--show-modify <db.table>`: opens the Modify dialog on that table.
///   `--modify-select <path>`: selects a node first (`column:name`, `keys`, `indexes`, `index:name`, `fk:name`).
///   `--modify-demo-edits`: makes a few pending edits so the tree marks and the Preview show.
///   `--modify-confirm`: then presses OK, to show the production confirm (use with `--test-env production`).
/// - `--show-new-table <db>`: the same dialog for New ▸ Table….
@MainActor
enum ModifyTableDebug {
    static func installIfRequested(arguments: [String] = CommandLine.arguments) {
        func value(_ flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        let doc = value("--show-quickdoc")
        let modify = value("--show-modify")
        let newTable = value("--show-new-table")
        guard doc != nil || modify != nil || newTable != nil else { return }
        Task {
            var workspace: WorkspaceWindowController?
            for _ in 0..<100 {
                workspace = AppServices.shared?.workspaces.values.first
                if workspace?.connectedConnections.isEmpty == false { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let wc = workspace, let l = wc.connectedConnections.first else { return }
            try? await Task.sleep(for: .seconds(1.2))
            if let doc {
                let parts = doc.split(separator: ".", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { return }
                wc.sideTree.expand(database: parts[0], connection: l.id)
                for _ in 0..<40 where !wc.sideTree.selectEntry(doc) { try? await Task.sleep(for: .milliseconds(100)) }
                wc.sideTree.showDocumentation()
            }
            if let modify {
                let parts = modify.split(separator: ".", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { return }
                await openModify(wc, l, database: parts[0], table: parts[1], arguments: arguments, select: value("--modify-select"))
            }
            if let newTable { ModifyTableSheet.presentNew(database: newTable, connection: l, in: wc) }
        }
    }

    private static func openModify(_ wc: WorkspaceWindowController, _ l: LiveConnection, database: String, table: String,
                                   arguments: [String], select: String?) async {
        if let w = wc.window { var f = w.frame; f.size = NSSize(width: 1280, height: 900); w.setFrame(f, display: true) }
        ModifyTableSheet.present(table: TableSummary(database: database, name: table, kind: .table), connection: l, in: wc)
        var sheet: ModifyTableSheet?
        for _ in 0..<50 {
            sheet = ModifyTableSheet.current
            if sheet != nil { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let sheet else { return }
        try? await Task.sleep(for: .milliseconds(600))
        let m = sheet.model
        if arguments.contains("--modify-demo-edits") {
            // Nothing is sent: the screenshot run quits before anyone could press OK.
            if let c = m.design.columns.first(where: { $0.name == "note" }) {
                m.select(.column(c.id))
                m.renameColumn(c.id, to: "remark")
                m.updateColumn(c.id, field: "type") { $0.type = "varchar(500)" }
                m.updateColumn(c.id, field: "comment") { $0.comment = "Shown to the customer" }
            }
            if let q = m.design.columns.first(where: { $0.name == "quantity" }) {
                m.updateColumn(q.id, field: "type") { $0.type = "smallint unsigned" }
            }
            m.edit { $0.columns.append(.init(name: "shipped_at", type: "datetime(3)")) }
            m.edit { $0.indexes.append(.init(name: "ix_orders_status", kind: .normal, parts: [.init(column: "status"), .init(column: "placed_at", descending: true)])) }
            if let ix = m.design.indexes.first(where: { $0.name == "idx_orders_customer" }) { m.updateIndex(ix.id, field: "visible") { $0.visible = false } }
        }
        if let select {
            let parts = select.split(separator: ":", maxSplits: 1).map(String.init)
            switch parts[0] {
            case "column": if parts.count == 2, let c = m.design.column(named: parts[1]) { m.select(.column(c.id)) }
            case "index": if parts.count == 2, let i = m.design.indexes.first(where: { $0.name == parts[1] }) { m.select(.index(i.id, inKeys: false)) }
            case "key": if parts.count == 2, let i = m.design.indexes.first(where: { $0.name == parts[1] }) { m.select(.index(i.id, inKeys: true)) }
            case "fk": if parts.count == 2, let f = m.design.foreignKeys.first(where: { $0.name == parts[1] }) { m.select(.foreignKey(f.id)) }
            case "keys": m.select(.folder(.keys))
            case "indexes": m.select(.folder(.indexes))
            default: break
            }
            if parts[0] == "keys" || parts[0] == "indexes" { sheet.scrollTreeToBottom() }
        }
        if arguments.contains("--modify-confirm"), let window = sheet.window {
            // What production would ask, shown on a writable copy of the profile; the alert is never answered.
            var p = l.profile
            p.environment = .production
            p.readOnly = false
            if case .confirmByTyping(let word, let message) = ModifyApplyGate.decide(profile: p, tableName: table, statements: m.statements, risks: m.risks) {
                ModifyTableSheet.productionConfirm(word: word, message: message, table: table).beginSheetModal(for: window) { _ in }
            }
        }
    }
}
