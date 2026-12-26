import AppKit
import DataArmCore

/// `--console-ui <kind>`: puts the console features on screen for screenshots. Store folder only.
@MainActor
enum ConsoleUIDemo {
    static func run(_ kind: String, tab: QueryTab, wc: WorkspaceWindowController) async {
        guard AppServices.shared?.options.storeDirectory != nil else { return }
        let store = QueryStores.consoles(for: tab.context.profile.id)
        let ref = ConsoleRef(id: tab.scratchpadID, connection: tab.context.profile)
        switch kind {
        case "format":
            let messy = "select o.id,o.status,c.name, sum(oi.qty*oi.price) as total from orders o inner join customers c on c.id=o.customer_id left join order_items oi on oi.order_id=o.id where o.status in ('PAID','SHIPPED') and o.placed_at>='2026-01-01' -- this year\\ngroup by o.id,o.status,c.name having total>100 order by total desc limit 20;"
            tab.editor.text = messy.replacingOccurrences(of: "\\n", with: "\n")
            let delay = Double(CommandLine.arguments.drop { $0 != "--console-ui-delay" }.dropFirst().first ?? "2.5") ?? 2.5
            try? await Task.sleep(for: .seconds(delay))
            tab.reformatCode()
        case "history":
            tab.editor.text = "SELECT o.id, o.status\nFROM orders o\nWHERE o.status = 'PAID'\nORDER BY o.id DESC\nLIMIT 10;"
            await tab.saveNow()
            let now = Date()
            let versions: [(TimeInterval, String)] = [
                (-86_400 * 3, "SELECT * FROM orders;"),
                (-86_400, "SELECT id, status FROM orders WHERE status = 'PAID';"),
                (-7_200, "SELECT o.id, o.status\nFROM orders o\nWHERE o.status = 'PAID';"),
                (-900, "SELECT o.id, o.status\nFROM orders o\nWHERE o.status = 'PAID'\nORDER BY o.id DESC;"),
            ]
            for (offset, sql) in versions { await store.snapshot(tab.scratchpadID, text: sql, reason: .run, now: now.addingTimeInterval(offset)) }
            if let s = await store.snapshots(of: tab.scratchpadID).first(where: { $0.firstLine.hasPrefix("SELECT id, status") }) {
                await store.labelSnapshot(of: tab.scratchpadID, s, "before the join")
            }
            if let window = wc.window { ConsoleHistorySheet.present(on: window, ref: ref) }
        case "compare":
            tab.editor.text = "SELECT o.id, o.status\nFROM orders o\nWHERE o.status = 'PAID'\nORDER BY o.id DESC\nLIMIT 10;"
            await tab.saveNow()
            let other = await store.create(text: "SELECT o.id, o.status, c.name\nFROM orders o\nJOIN customers c ON c.id = o.customer_id\nWHERE o.status = 'PAID'\nORDER BY o.placed_at DESC\nLIMIT 10;",
                                           database: "dataarm_shop", isOpen: false)
            await ConsoleCompareSheet.show(on: wc.window, a: ref, b: ConsoleRef(id: other.id, connection: tab.context.profile))
        case "menu", "menu-connection":
            wc.setPanelOpen(true)
            await tab.saveNow()
            await wc.sidePanel.waitForLoad()
            wc.sidePanel.expandAllClicked()
            try? await Task.sleep(for: .milliseconds(300))
            let panel = wc.sidePanel
            panel.select(key: kind == "menu" ? "console:\(tab.scratchpadID.uuidString)" : "conn:\(tab.context.profile.id.uuidString)")
            let row = panel.outline.selectedRow
            guard row >= 0, let menu = panel.outline.menu else { return }
            panel.outline.window?.makeFirstResponder(panel.outline)
            let rect = panel.outline.rect(ofRow: row)
            // popUp runs until the menu closes; the capture timer fires meanwhile and then quits the app.
            menu.popUp(positioning: nil, at: NSPoint(x: rect.minX + 60, y: rect.maxY), in: panel.outline)
        default: break
        }
    }
}
