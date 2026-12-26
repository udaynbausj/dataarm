import AppKit
import DataArmCore

/// Hidden flags for screenshots of the three-pane layout (they need `--open-test-connection`):
///   --layout-expand a,b          expand these databases in the tree
///   --layout-filter <text>       type into the tree's filter
///   --layout-panel scratchpads|favourites|history|closed   the right sidebar's page, or hide it
///   --layout-seed                add a few scratchpads first (in the `--store-dir` folder only)
///   --window-size <w>x<h>        resize the window
///   --refresh-spinner            keep the tree's refresh spinner showing on every connection row
@MainActor
enum WorkspaceDebugFlags {
    static func apply(to wc: WorkspaceWindowController, arguments: [String] = CommandLine.arguments) {
        func value(_ flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        if let size = value("--window-size"), let window = wc.window {
            let parts = size.split(separator: "x").compactMap { Double($0) }
            if parts.count == 2 {
                var f = window.frame
                f.size = NSSize(width: parts[0], height: parts[1])
                // A programmatic resize skips windowWillResize, so fold the sidebars the way a drag would.
                wc.fold(forWidth: f.width)
                window.setFrame(f, display: true)
            }
        }
        if arguments.contains("--fake-fullscreen") { wc.debugSimulateFullScreen() }
        if arguments.contains("--layout-seed") { seed(wc) }
        if arguments.contains("--services-open") {
            // Services open after the first statements have landed, so there is something to look at.
            Task {
                try? await Task.sleep(for: .milliseconds(value("--services-delay").flatMap(Int.init) ?? 2200))
                wc.toggleServices(nil)
            }
        }
        if arguments.contains("--shell-demo") { shellDemo(wc) }
        if let kind = value("--reconnect-demo") { reconnectDemo(wc, kind) }
        if arguments.contains("--refresh-spinner") {
            Task {
                for _ in 0..<100 where wc.connectedConnections.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                wc.sideTree.debugShowRefreshSpinner()
            }
        }
        if arguments.contains("--shell-disconnect") {
            // The window with nothing connected: the calm empty state, connections listed but closed.
            Task {
                try? await Task.sleep(for: .seconds(2.5))
                for l in wc.connectedConnections { _ = await wc.disconnect(l.id) }
            }
        }
        if arguments.contains("--debug-titlebar") {
            if let style = value("--titlebar-style"), let w = wc.window {
                w.toolbar = NSToolbar(identifier: "probe")
                w.toolbarStyle = style == "compact" ? .unifiedCompact : .unified
            }
            Task {
                try? await Task.sleep(for: .seconds(1))
                if let w = wc.window, let frame = w.contentView?.superview {
                    let h = wc.debugHeader
                    for (name, v) in [("switcher", h.switcher as NSView), ("explorer", h.explorerButton), ("settings", h.settingsButton)] {
                        let p = v.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil)
                        let hit = frame.hitTest(frame.convert(p, from: nil))
                        print("titlebar hit \(name) at \(p): \(hit.map { String(describing: type(of: $0)) } ?? "nil") ok=\(hit?.isDescendant(of: v) == true)")
                    }
                }
                var v: NSView? = wc.window?.standardWindowButton(.closeButton)
                while let view = v {
                    print("titlebar: \(type(of: view)) frame=\(view.frame) flipped=\(view.isFlipped) tamic=\(view.translatesAutoresizingMaskIntoConstraints)")
                    v = view.superview
                }
                fflush(stdout)
            }
        }
        if arguments.contains("--ddl-sheet") {
            // The SQL Generator sheet on the first connection's `dataarm_shop`, for a screenshot.
            Task {
                try? await Task.sleep(for: .seconds(3.0))
                guard let l = wc.connectedConnections.first, let window = wc.window else { return }
                let sheet = DDLSheet(scope: .database("dataarm_shop"), label: "dataarm_shop", templates: nil, reader: l.session.schema) { _ in }
                sheet.present(on: window)
            }
        }
        if let kind = value("--shell-menu") {
            // Pops the tree's real context menu for a short moment so a screenshot can catch it, then closes it.
            Task {
                try? await Task.sleep(for: .seconds(3.5))
                guard let l = wc.connectedConnections.first, let view = wc.window?.contentView else { return }
                let node: TreeNode
                if kind == "table", let t = l.schema.tables.first(where: { $0.name == "orders" }) {
                    node = .table(l.id, t)
                } else {
                    node = .connection(l.profile)
                }
                let menu = NSMenu()
                for item in wc.treeMenuItems(for: node) { menu.addItem(item) }
                print("menu: " + menu.items.map { $0.isSeparatorItem ? "—" : $0.title }.joined(separator: " | "))
                fflush(stdout)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { menu.cancelTracking() }
                menu.popUp(positioning: nil, at: NSPoint(x: 140, y: view.bounds.height - 150), in: view)
            }
        }
        if arguments.contains("--debug-titlebar") {
            if let style = value("--titlebar-style"), let w = wc.window {
                w.toolbar = NSToolbar(identifier: "probe")
                w.toolbarStyle = style == "compact" ? .unifiedCompact : .unified
            }
            Task {
                try? await Task.sleep(for: .seconds(1))
                if let w = wc.window, let frame = w.contentView?.superview {
                    let h = wc.debugHeader
                    for (name, v) in [("switcher", h.switcher as NSView), ("explorer", h.explorerButton), ("settings", h.settingsButton)] {
                        let p = v.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil)
                        let hit = frame.hitTest(frame.convert(p, from: nil))
                        print("titlebar hit \(name) at \(p): \(hit.map { String(describing: type(of: $0)) } ?? "nil") ok=\(hit?.isDescendant(of: v) == true)")
                    }
                }
                var v: NSView? = wc.window?.standardWindowButton(.closeButton)
                while let view = v {
                    print("titlebar: \(type(of: view)) frame=\(view.frame) flipped=\(view.isFlipped) tamic=\(view.translatesAutoresizingMaskIntoConstraints)")
                    v = view.superview
                }
                fflush(stdout)
            }
        }
        if arguments.contains("--debug-titlebar") {
            if let style = value("--titlebar-style"), let w = wc.window {
                w.toolbar = NSToolbar(identifier: "probe")
                w.toolbarStyle = style == "compact" ? .unifiedCompact : .unified
            }
            Task {
                try? await Task.sleep(for: .seconds(1))
                if let w = wc.window, let frame = w.contentView?.superview {
                    let h = wc.debugHeader
                    for (name, v) in [("switcher", h.switcher as NSView), ("explorer", h.explorerButton), ("settings", h.settingsButton)] {
                        let p = v.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil)
                        let hit = frame.hitTest(frame.convert(p, from: nil))
                        print("titlebar hit \(name) at \(p): \(hit.map { String(describing: type(of: $0)) } ?? "nil") ok=\(hit?.isDescendant(of: v) == true)")
                    }
                }
                var v: NSView? = wc.window?.standardWindowButton(.closeButton)
                while let view = v {
                    print("titlebar: \(type(of: view)) frame=\(view.frame) flipped=\(view.isFlipped) tamic=\(view.translatesAutoresizingMaskIntoConstraints)")
                    v = view.superview
                }
                fflush(stdout)
            }
        }
        if let kind = value("--shell-menu") {
            // Pops the tree's real context menu for a short moment so a screenshot can catch it, then closes it.
            Task {
                try? await Task.sleep(for: .seconds(3.5))
                guard let l = wc.connectedConnections.first, let view = wc.window?.contentView else { return }
                let node: TreeNode
                if kind == "table", let t = l.schema.tables.first(where: { $0.name == "orders" }) {
                    node = .table(l.id, t)
                } else {
                    node = .connection(l.profile)
                }
                let menu = NSMenu()
                for item in wc.treeMenuItems(for: node) { menu.addItem(item) }
                print("menu: " + menu.items.map { $0.isSeparatorItem ? "—" : $0.title }.joined(separator: " | "))
                fflush(stdout)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { menu.cancelTracking() }
                menu.popUp(positioning: nil, at: NSPoint(x: 140, y: view.bounds.height - 150), in: view)
            }
        }
        if arguments.contains("--debug-titlebar") {
            if let style = value("--titlebar-style"), let w = wc.window {
                w.toolbar = NSToolbar(identifier: "probe")
                w.toolbarStyle = style == "compact" ? .unifiedCompact : .unified
            }
            Task {
                try? await Task.sleep(for: .seconds(1))
                if let w = wc.window, let frame = w.contentView?.superview {
                    let h = wc.debugHeader
                    for (name, v) in [("switcher", h.switcher as NSView), ("explorer", h.explorerButton), ("settings", h.settingsButton)] {
                        let p = v.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil)
                        let hit = frame.hitTest(frame.convert(p, from: nil))
                        print("titlebar hit \(name) at \(p): \(hit.map { String(describing: type(of: $0)) } ?? "nil") ok=\(hit?.isDescendant(of: v) == true)")
                    }
                }
                var v: NSView? = wc.window?.standardWindowButton(.closeButton)
                while let view = v {
                    print("titlebar: \(type(of: view)) frame=\(view.frame) flipped=\(view.isFlipped) tamic=\(view.translatesAutoresizingMaskIntoConstraints)")
                    v = view.superview
                }
                fflush(stdout)
            }
        }
        if arguments.contains("--shell-menu") {
            // The switcher's menu, as it would drop down (screenshots cannot catch a real popup).
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                let menu = wc.switcherMenu()
                print("switcher menu: " + menu.items.map { $0.isSeparatorItem ? "—" : $0.title }.joined(separator: " | "))
                fflush(stdout)
            }
        }
        Task {
            guard let l = wc.activeConnection else { return }
            for _ in 0..<50 where l.schema.state != .loaded { try? await Task.sleep(for: .milliseconds(100)) }
            for db in value("--layout-expand")?.split(separator: ",").map(String.init) ?? [] {
                wc.sideTree.expand(database: db, connection: l.id)
            }
            try? await Task.sleep(for: .milliseconds(300))
            if let f = value("--layout-filter") { wc.sideTree.setFilter(f) }
            switch value("--layout-panel") {
            case "closed": wc.setPanelOpen(false)
            case "favourites": wc.sidePanel.show(page: .favourites)
            case "history": wc.sidePanel.show(page: .history)
            case "scratchpads": wc.sidePanel.show(page: .scratchpads)
            default: break
            }
        }
    }

    /// `--reconnect-demo change|readonly|over-form`: the "Reconnect now?" sheet, for a screenshot. The saved copy of
    /// the open connection is changed in memory only. `over-form` opens the edit form first, so the sheet has to
    /// wait for the form to close, as it does when a form is saved in the main window.
    private static func reconnectDemo(_ wc: WorkspaceWindowController, _ kind: String) {
        Task {
            for _ in 0..<100 where wc.connectedConnections.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
            try? await Task.sleep(for: .seconds(1.5))
            guard let l = wc.connectedConnections.first else { return }
            var saved = l.profile
            if kind == "readonly" { saved.readOnly = true } else { saved.database = "mysql" }
            if kind == "over-form" {
                wc.presentForm(for: l.profile)
                try? await Task.sleep(for: .seconds(1.5))
            }
            wc.savedProfileChanged(saved, passwordChanged: false)
            if kind == "over-form" {
                try? await Task.sleep(for: .seconds(2))
                if let w = wc.window, let sheet = w.attachedSheet { w.endSheet(sheet) }
            }
        }
    }

    /// `--shell-demo` (with `--open-second-connection`): a full window to look at. The first
    /// connection open down to its tables with one selected, a table tab active, a console and a production tab.
    private static func shellDemo(_ wc: WorkspaceWindowController) {
        Task {
            for _ in 0..<100 where wc.connectedConnections.count < 2 { try? await Task.sleep(for: .milliseconds(100)) }
            let all = wc.connectedConnections
            guard let dev = all.first(where: { $0.profile.environment != .production }) else { return }
            for _ in 0..<50 where dev.schema.state != .loaded { try? await Task.sleep(for: .milliseconds(100)) }
            let db = dev.schema.currentDatabase ?? "dataarm_shop"
            wc.sideTree.expand(database: db, connection: dev.id)
            try? await Task.sleep(for: .milliseconds(300))
            let tables = dev.schema.tables
            if let prod = all.first(where: { $0.profile.environment == .production }) {
                for _ in 0..<50 where prod.schema.state != .loaded { try? await Task.sleep(for: .milliseconds(100)) }
                if let t = prod.schema.tables.first(where: { $0.name == "orders" }) { wc.debugOpenTable(t, connection: prod.id) }
            }
            wc.debugOpenQueryTab("SELECT * FROM orders WHERE status = 'PAID' LIMIT 100;", connection: dev.id)
            if let t = tables.first(where: { $0.name == "customers" }) { wc.debugOpenTable(t, connection: dev.id) }
            if let t = tables.first(where: { $0.name == "order_tags" }) { wc.debugOpenTable(t, connection: dev.id) }
            try? await Task.sleep(for: .milliseconds(200))
            _ = wc.sideTree.selectEntry("\(db).order_tags")
        }
    }

    /// Scratchpads that look like a few days of work, closed, so the list has something in it.
    private static func seed(_ wc: WorkspaceWindowController) {
        guard AppServices.shared?.options.storeDirectory != nil else { return }
        guard let id = wc.activeConnectionID else { return }
        let store = QueryStores.scratchpads(for: id)
        let now = Date()
        let pads = [
            Scratchpad(title: "refunds this month", text: "SELECT o.id, o.status, o.placed_at\nFROM orders o\nWHERE o.status = 'CANCELLED'\n  AND o.placed_at >= '2024-01-01';",
                       order: 10, updatedAt: now.addingTimeInterval(-3_600), database: "dataarm_shop", renamed: true, isOpen: false),
            Scratchpad(title: "customers by country", text: "SELECT country, COUNT(*) FROM customers GROUP BY country ORDER BY 2 DESC;",
                       order: 11, updatedAt: now.addingTimeInterval(-86_400 * 2), database: "dataarm_shop", renamed: false, isOpen: false),
            Scratchpad(title: "top products", text: "SELECT p.name, SUM(o.quantity) AS sold\nFROM orders o JOIN products p ON p.id = o.product_id\nGROUP BY p.name ORDER BY sold DESC LIMIT 20;",
                       order: 12, updatedAt: now.addingTimeInterval(-86_400 * 6), database: "dataarm_shop", renamed: true, isOpen: false),
        ]
        Task {
            for p in pads { await store.save(p) }
            NotificationCenter.default.post(name: .dataArmScratchpadsDidChange, object: id)
        }
    }
}
