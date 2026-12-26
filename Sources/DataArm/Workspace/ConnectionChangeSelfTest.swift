import AppKit
import DataArmCore

/// Part of `--selftest-shell`: saved settings and the open connection never differ silently.
/// Runs against the Docker database (port 33306). No sheet is ever shown: it calls the parts under the sheet.
@MainActor
enum ConnectionChangeSelfTest {
    typealias Check = (String, Bool, String) -> Void

    private static func wait(_ seconds: Double = 8, until condition: () -> Bool) async -> Bool {
        let start = ContinuousClock.now
        while !condition() {
            if ContinuousClock.now - start > .seconds(seconds) { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    private static func newConsole(_ wc: WorkspaceWindowController, _ l: LiveConnection) -> QueryTab? {
        let before = wc.tabContents.count
        l.context.openQueryTab(initialSQL: "")
        guard wc.tabContents.count == before + 1 else { return nil }
        return wc.tabContents.last as? QueryTab
    }

    /// Runs one statement in the console. The first result's first cell, as text.
    private static func run(_ tab: QueryTab, _ sql: String) async -> (report: QueryRunReport?, cell: String?) {
        tab.editor.text = sql
        tab.editor.selectedRange = NSRange(location: 0, length: 0)
        tab.marker.recheckAll()
        tab.run(.current)
        let report = await tab.runTask?.value
        var cell: String?
        if let item = tab.items.first, case .rows(let r) = item.outcome, case .text(let s)? = r.rows.first?.first { cell = s }
        return (report, cell)
    }

    private static func quantity(_ tab: QueryTab) async -> String? {
        await run(tab, "SELECT quantity FROM orders WHERE id = 1").cell
    }

    private static func blockedCount(_ tab: QueryTab) -> Int { tab.output.entries.filter { $0.kind == .blocked }.count }

    private static func lastBlockedText(_ tab: QueryTab) -> String {
        tab.output.entries.last(where: { $0.kind == .blocked })?.summary ?? ""
    }

    static func run(services: AppServices, check report: Check) async {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { report(name, ok, detail) }
        let wc = WorkspaceWindowController()
        _ = wc.window
        wc.showsReconnectSheet = false
        _ = try? await services.store.load()

        var p = ConnectionProfile(name: "change-test", group: nil, environment: .local, color: .green, host: "127.0.0.1", port: 33306,
                                  user: "root", database: "dataarm_shop", tls: .preferred, readOnly: true)
        try? await services.store.add(p)
        try? services.secrets.setPassword("dataarm", for: p.id)
        await wc.loadProfiles()

        // 1. Connect read-only: blocked. Save with read-only off, choose Reconnect: the same UPDATE runs.
        try? await wc.connectNow(p, forceReadOnly: false)
        guard var l = wc.live[p.id], var tab = newConsole(wc, l) else { check("change: connect read-only", false, ""); return }
        let start = await quantity(tab) ?? "nil"
        let q0 = Int(start) ?? -1
        let bump = "UPDATE orders SET quantity = quantity + 1 WHERE id = 1"
        var blocked = blockedCount(tab)
        var r = await run(tab, bump)
        check("change 1: read-only blocks the UPDATE", blockedCount(tab) == blocked + 1 && lastBlockedText(tab).contains("Read-only"),
              lastBlockedText(tab))
        check("change 1: the blocked message is the plain one before any save", !lastBlockedText(tab).contains("Reconnect"))
        p.readOnly = false
        try? await services.store.update(p)
        await wc.loadProfiles()
        var prompt = wc.applySavedProfile(p, passwordChanged: false)
        check("change 1: turning read-only off asks to reconnect", prompt?.title == "Reconnect change-test now?"
              && prompt?.detail.contains("keeps its old settings") == true, prompt?.detail ?? "nil")
        check("change 1: turning read-only off does not apply live", wc.live[p.id]?.profile.readOnly == true
              && wc.live[p.id]?.context.profile.readOnly == true)
        let reconnected = await wc.reconnectWithSaved(p.id)
        _ = await wait { wc.live[p.id] != nil && wc.phases[p.id] == .connected }
        check("change 1: Reconnect opens a new session", reconnected && wc.live[p.id] != nil && wc.live[p.id] !== l)
        guard let l1 = wc.live[p.id], let tab1 = newConsole(wc, l1) else { check("change 1: console after reconnect", false, ""); return }
        l = l1; tab = tab1
        r = await run(tab, bump)
        let after = await quantity(tab)
        check("change 1: after the reconnect the same UPDATE runs", r.report?.blocked.isEmpty == true && after == String(q0 + 1),
              "\(after ?? "nil") vs \(q0 + 1)")
        _ = await run(tab, "UPDATE orders SET quantity = quantity - 1 WHERE id = 1")
        check("change 1: the value is put back", await quantity(tab) == String(q0))

        // 2. Write access. Save with read-only on, choose Later: blocked at once, an older table tab cannot edit.
        guard let orders = l.schema.tables.first(where: { $0.name == "orders" }) else { check("change 2: orders exists", false, ""); return }
        wc.debugOpenTable(orders, connection: p.id)
        _ = await wait { (wc.tabContents.last as? TableTab)?.engine.page != nil }
        guard let table = wc.tabContents.last as? TableTab else { check("change 2: table tab", false, ""); return }
        let noteColumn = table.engine.columnNames.firstIndex(of: "note") ?? 5
        check("change 2: the table tab edits before the change", table.engine.canEdit)
        table.engine.mutateEdits { _ = $0.setValue(.text("pending"), row: 0, column: noteColumn) }
        check("change 2: a pending edit exists", table.engine.hasChanges)
        let tabsBefore = wc.tabContents.count
        p.readOnly = true
        try? await services.store.update(p)
        await wc.loadProfiles()
        prompt = wc.applySavedProfile(p, passwordChanged: false)
        check("change 2: read-only on applies at once", wc.live[p.id]?.profile.readOnly == true && l.context.profile.readOnly
              && !l.context.writeAfterReconnect)
        check("change 2: the sheet says writes are already blocked", prompt?.detail.contains("writes are already blocked") == true,
              prompt?.detail ?? "nil")
        check("change 2: Later closes nothing", wc.tabContents.count == tabsBefore && wc.live[p.id] === l)
        blocked = blockedCount(tab)
        r = await run(tab, bump)
        check("change 2: the UPDATE is blocked at once", blockedCount(tab) == blocked + 1)
        check("change 2: a table tab opened before cannot edit", !table.engine.canEdit
              && table.engine.readOnlyReason == "Read-only connection", table.engine.readOnlyReason ?? "nil")
        let applied = await table.applyFlow()
        check("change 2: pending edits cannot be applied", !applied && table.engine.hasChanges)
        table.engine.mutateEdits { $0.discardAll() }
        check("change 2: the status bar lock and the shown profile follow the open connection", wc.profile(p.id)?.readOnly == true)

        // 3. Save with read-only off, choose Later: still blocked, and the message names the reconnect.
        p.readOnly = false
        try? await services.store.update(p)
        await wc.loadProfiles()
        prompt = wc.applySavedProfile(p, passwordChanged: false)
        check("change 3: read-only off asks", prompt != nil)
        check("change 3: the open connection stays read-only", wc.live[p.id]?.profile.readOnly == true && l.context.profile.readOnly
              && wc.sideTree.connection(p.id)?.profile.readOnly == true)
        blocked = blockedCount(tab)
        r = await run(tab, bump)
        check("change 3: the UPDATE is still blocked", blockedCount(tab) == blocked + 1)
        check("change 3: the message names the reconnect", lastBlockedText(tab) == "This connection was opened read-only. Reconnect to use write access.",
              lastBlockedText(tab))
        check("change 3: the table tab says why", table.engine.readOnlyDetail == ReadOnlyWording.reconnectForWrite
              && !table.engine.canEdit, table.engine.readOnlyDetail ?? "nil")

        // 4. Plain Reconnect uses the saved settings.
        wc.reconnectConnection(p.id)
        _ = await wait { if let n = wc.live[p.id], n !== l, wc.phases[p.id] == .connected { return true } else { return false } }
        guard let l4 = wc.live[p.id], l4 !== l, let tab4 = newConsole(wc, l4) else { check("change 4: plain Reconnect made a new session", false, ""); return }
        r = await run(tab4, bump)
        check("change 4: plain Reconnect after case 3 gives write access", r.report?.blocked.isEmpty == true
              && l4.profile.readOnly == false && !l4.context.writeAfterReconnect)
        _ = await run(tab4, "UPDATE orders SET quantity = quantity - 1 WHERE id = 1")
        check("change 4: the value is put back", await quantity(tab4) == String(q0))

        // 5. A name or colour change alone asks nothing and closes no tabs.
        let open = wc.tabContents.count
        p.name = "change-test-renamed"; p.color = .purple
        try? await services.store.update(p)
        await wc.loadProfiles()
        prompt = wc.applySavedProfile(p, passwordChanged: false)
        check("change 5: name and colour ask nothing", prompt == nil)
        check("change 5: no tab closed, new look applied", wc.tabContents.count == open && l4.profile.name == "change-test-renamed"
              && l4.context.profile.color == .purple && wc.live[p.id] === l4)

        // A changed password is a connection setting.
        check("change 6: a changed password asks", wc.applySavedProfile(p, passwordChanged: true) != nil)
        check("change 6: and keeps asking until reconnected", wc.applySavedProfile(p, passwordChanged: false) != nil)

        // "Open Read-Only" on a writable connection: a plain reconnect keeps it.
        p.name = "change-test"; p.readOnly = false
        try? await services.store.update(p)
        await wc.loadProfiles()
        _ = wc.applySavedProfile(p, passwordChanged: false)
        _ = await wc.disconnect(p.id)
        try? await wc.connectNow(p, forceReadOnly: true)
        guard let l7 = wc.live[p.id] else { check("change 7: open read-only", false, ""); return }
        check("change 7: forced read-only is no difference", wc.applySavedProfile(p, passwordChanged: false) == nil
              && l7.context.profile.readOnly)
        wc.reconnectConnection(p.id)
        check("change 7: a plain reconnect keeps the session (nothing differs)", wc.live[p.id] === l7)
        _ = await wait { wc.phases[p.id] == .connected }
        check("change 7: and it is still read-only", l7.context.profile.readOnly && l7.session.profile.readOnly)
        wc.updateProfile(p.id) { $0.name = "renamed-while-forced" }
        let saved = await services.store.profile(id: p.id)
        check("change 7: renaming a forced session does not save read-only", saved?.readOnly == false, "\(String(describing: saved?.readOnly))")

        _ = await wc.disconnect(p.id)
        try? await services.store.update(p)
    }
}
