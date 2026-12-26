import AppKit
import DataArmCore

// The Database Explorer's context menu, in DataGrip's order and grouping, and the same menu in the menu bar
// (Database). Every item does something real; what we cannot do honestly is left out, not shown greyed.

/// A menu item that runs a closure. In the menu bar, `needsTreeFocus` keeps keys like ⌘⌫ from firing while
/// the user is typing somewhere else.
@MainActor
final class MenuAction: NSMenuItem {
    private let handler: () -> Void
    private let allowed: Bool
    var needsTreeFocus = false

    init(_ title: String, key: String = "", mods: NSEvent.ModifierFlags = .command, enabled: Bool = true,
         symbol: String? = nil, handler: @escaping () -> Void) {
        self.handler = handler
        self.allowed = enabled
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        keyEquivalentModifierMask = key.isEmpty ? [] : mods
        target = self
        if let symbol { image = ShellTheme.symbol(symbol, size: 13) }
    }
    required init(coder: NSCoder) { fatalError() }

    @objc private func fire() { handler() }

    override var isEnabled: Bool {
        get {
            guard allowed else { return false }
            guard needsTreeFocus else { return true }
            return AppServices.shared?.mainWindow?.sideTree.isFirstResponderInside == true
        }
        set {}
    }
}

@MainActor
private func submenu(_ title: String, _ items: [NSMenuItem], symbol: String? = nil) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    let menu = NSMenu(title: title)
    for i in items { menu.addItem(i) }
    item.submenu = menu
    if let symbol { item.image = ShellTheme.symbol(symbol, size: 13) }
    return item
}

// MARK: - Pure helpers (tested by --selftest-shell)

/// `mysql://user@host:port/database` (no password is ever read from it).
enum ConnectionURL {
    struct Parts: Equatable { var user: String; var host: String; var port: Int; var database: String? }

    static func parse(_ text: String) -> Parts? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let c = URLComponents(string: t), let scheme = c.scheme?.lowercased(), scheme == "mysql" || scheme == "jdbc:mysql",
              let host = c.host, !host.isEmpty else {
            if t.lowercased().hasPrefix("jdbc:") { return parse(String(t.dropFirst(5))) }
            return nil
        }
        let db = c.path.split(separator: "/").first.map(String.init)
        return Parts(user: c.user ?? "root", host: host, port: c.port ?? 3306, database: db?.isEmpty == false ? db : nil)
    }
}

/// SQL a table's structure gives: its DDL and statement templates with its real columns.
enum SQLGenerator {
    static func templates(for s: TableStructure) -> String {
        let t = s.table
        let name = SQLQuote.qualified(database: t.database, table: t.name)
        let cols = s.columns.sorted { $0.position < $1.position }
        let list = cols.map { SQLQuote.identifier($0.name) }
        let key = s.primaryKey.isEmpty ? [cols.first?.name].compactMap { $0 } : s.primaryKey
        let whereKey = key.map { "\(SQLQuote.identifier($0)) = ?" }.joined(separator: " AND ")
        let editable = cols.filter { !key.contains($0.name) && !$0.isAutoIncrement }
        var out = "-- DDL\n\(s.createStatement.trimmingCharacters(in: .whitespacesAndNewlines));\n\n"
        out += "-- SELECT\nSELECT \(list.joined(separator: ", "))\nFROM \(name)\nLIMIT 100;\n\n"
        let insertCols = cols.filter { !$0.isAutoIncrement }
        out += "-- INSERT\nINSERT INTO \(name) (\(insertCols.map { SQLQuote.identifier($0.name) }.joined(separator: ", ")))\nVALUES ("
            + insertCols.map { "? /* \($0.columnType) */" }.joined(separator: ", ") + ");\n\n"
        out += "-- UPDATE\nUPDATE \(name)\nSET " + editable.map { "\(SQLQuote.identifier($0.name)) = ?" }.joined(separator: ",\n    ")
            + "\nWHERE \(whereKey);\n\n"
        out += "-- DELETE\nDELETE FROM \(name)\nWHERE \(whereKey);\n"
        if s.primaryKey.isEmpty { out = "-- This table has no primary key: UPDATE and DELETE use its first column.\n" + out }
        return out
    }
}

/// The `mysqldump` command line for a connection, without its password (`-p` asks for it).
enum MysqldumpCommand {
    static func build(_ p: ConnectionProfile, database: String?, table: String? = nil) -> String {
        func q(_ s: String) -> String { s.allSatisfy { $0.isLetter || $0.isNumber || "._-/@:".contains($0) } ? s : "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        var lines: [String] = []
        var host = p.host, port = p.port
        if let ssh = p.ssh {
            lines.append("# Through SSH: open a tunnel first, then dump through it.")
            lines.append("ssh -N -L 3307:\(q(p.host)):\(p.port) \(q(ssh.user))@\(q(ssh.host)) -p \(ssh.port) &")
            host = "127.0.0.1"
            port = 3307
        }
        var args = ["mysqldump", "--host=\(q(host))", "--port=\(port)", "--user=\(q(p.user))", "-p",
                    "--single-transaction", "--routines", "--triggers", "--set-gtid-purged=OFF"]
        switch p.tls {
        case .disabled: args.append("--ssl-mode=DISABLED")
        case .required: args.append("--ssl-mode=REQUIRED")
        case .verifyFull: args.append("--ssl-mode=VERIFY_IDENTITY")
        default: break
        }
        let db = database ?? p.database ?? "<database>"
        args.append(q(db))
        if let table { args.append(q(table)) }
        lines.append(args.joined(separator: " ") + " > " + q((table.map { "\(db).\($0)" } ?? db) + ".sql"))
        return lines.joined(separator: "\n")
    }
}

// MARK: - Text panel (sheets and the documentation popover)

/// Monospaced text with a few buttons: SQL Generator, mysqldump, Connection Details, Quick Documentation.
@MainActor
final class TextPanelController: NSViewController {
    struct Button { let title: String; let action: (String) -> Void }
    private let text: String
    private let heading: String
    private let buttons: [Button]
    private let textView = NSTextView()
    var onClose: (() -> Void)?
    private let size: NSSize

    init(title: String, text: String, buttons: [Button], size: NSSize = NSSize(width: 620, height: 420)) {
        self.heading = title
        self.text = text
        self.buttons = buttons
        self.size = size
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        let title = NSTextField(labelWithString: heading)
        title.font = ShellTheme.Fonts.chromeSemibold
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = Theme.Fonts.cell
        textView.textColor = ShellTheme.Colors.textPrimary
        textView.string = text
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        scroll.documentView = textView
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8
        for b in buttons {
            let button = ClosureButton(title: b.title) { [weak self] in b.action(self?.textView.string ?? "") }
            row.addArrangedSubview(button)
        }
        let close = ClosureButton(title: "Close") { [weak self] in self?.onClose?() }
        close.keyEquivalent = "\u{1b}"
        row.addArrangedSubview(close)
        for v in [title, scroll, row] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            title.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            scroll.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: row.topAnchor, constant: -10),
            row.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            row.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            root.widthAnchor.constraint(equalToConstant: size.width),
            root.heightAnchor.constraint(equalToConstant: size.height),
        ])
        view = root
    }

    func setText(_ s: String) { textView.string = s }
}

@MainActor
final class ClosureButton: NSButton {
    private let handler: () -> Void
    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .rounded
        target = self
        action = #selector(fire)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}

// MARK: - The menu

extension WorkspaceWindowController {
    func sidebar(_ sidebar: SidebarViewController, fill menu: NSMenu, for node: TreeNode, forMenuBar: Bool) {
        for item in treeMenuItems(for: node, forMenuBar: forMenuBar) { menu.addItem(item) }
    }

    func sidebar(_ sidebar: SidebarViewController, menuItemsForSelection nodes: [TreeNode]) -> [NSMenuItem]? {
        ddlTarget(for: nodes) == nil ? nil : treeMenuItems(forSelection: nodes)
    }

    /// The menu for one node, top to bottom as in DataGrip: Properties | New, Copy/Paste, Refresh, Deactivate |
    /// Rename, Move, Set Color (+ Environment, Read-Only) | Quick Documentation, Navigation | SQL Scripts,
    /// Object Actions, Tools, Import/Export | Diagnostics | Remove Data Source….
    func treeMenuItems(for node: TreeNode, forMenuBar: Bool = false) -> [NSMenuItem] {
        var groups: [[NSMenuItem]] = []
        let id = node.connection
        let p = id.flatMap { profile($0) }
        let l = id.flatMap { live[$0] }
        let connected = l != nil
        let readOnly = l?.profile.readOnly ?? p?.readOnly ?? false
        func act(_ title: String, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command, enabled: Bool = true,
                 symbol: String? = nil, focus: Bool = false, _ h: @escaping () -> Void) -> MenuAction {
            // In the menu bar, ⌘R and ⌘T already belong to the tab; keep them off the copies.
            let k = forMenuBar && (key == "r" || key == "t") && mods == .command ? "" : key
            let m = MenuAction(title, key: k, mods: mods, enabled: enabled, symbol: symbol, handler: h)
            m.needsTreeFocus = forMenuBar && focus
            return m
        }

        // Properties
        if case .connection(let cp) = node {
            groups.append([act("Properties", ";", symbol: "slider.horizontal.3") { [weak self] in self?.presentForm(for: self?.profile(cp.id) ?? cp) }])
        }

        // New, Copy/Paste, Refresh, Deactivate
        var g2: [NSMenuItem] = []
        var new: [NSMenuItem] = []
        if let id {
            new.append(act("Query Console", "t", symbol: "apple.terminal") { [weak self] in
                guard let self else { return }
                if let db = node.database, let l = self.live[id] { QueryTabs.open(sql: nil, database: db, context: l.context) } else { self.newConsole(for: id) }
            })
        }
        if case .connection(let cp) = node {
            new.append(.separator())
            new.append(act("Connection…") { [weak self] in self?.presentForm(for: nil) })
            new.append(act("Connection from URL…") { [weak self] in self?.newConnectionFromURL() })
            new.append(act("Folder…") { [weak self] in self?.askFolder(for: cp.id) })
        }
        switch node {
        case .database(let cid, let db), .section(let cid, let db, _):
            if !readOnly { new.append(act("Table…", enabled: connected, symbol: "tablecells") { [weak self] in self?.presentNewTable(database: db, connection: cid) }) }
        default: break
        }
        if case .folder = node {
            new.append(act("Connection…") { [weak self] in self?.presentForm(for: nil) })
            new.append(act("Connection from URL…") { [weak self] in self?.newConnectionFromURL() })
        }
        if !new.isEmpty { g2.append(submenu("New", new, symbol: "plus")) }
        // Modify Table… (⌘F6) right after New, as in DataGrip; a column opens the same dialog on itself.
        if case .table(let cid, let t) = node, t.kind == .table {
            g2.append(act("Modify Table…", String(UnicodeScalar(NSF6FunctionKey)!), .command, enabled: connected, focus: true) { [weak self] in
                self?.presentModify(t, focus: .table, connection: cid)
            })
        }
        if case .column(let cid, let t, let c) = node, t.kind == .table {
            g2.append(act("Modify Column…", String(UnicodeScalar(NSF6FunctionKey)!), .command, enabled: connected, focus: true) { [weak self] in
                self?.presentModify(t, focus: .column(c.name), connection: cid)
            })
        }
        g2.append(submenu("Copy/Paste", copyItems(for: node, act: act)))
        if case .table(let cid, let t) = node {
            g2.append(act("Edit Data", String(UnicodeScalar(NSDownArrowFunctionKey)!), .command, enabled: connected, symbol: "tablecells", focus: true) { [weak self] in
                self?.debugOpenTable(t, connection: cid)
            })
        }
        if id != nil {
            g2.append(act("Refresh", "r", enabled: connected, symbol: "arrow.clockwise") { [weak self] in self?.refreshNode(node) })
        }
        if case .connection(let cp) = node {
            g2.append(act("Deactivate", enabled: connected, symbol: "stop.circle") { [weak self] in Task { await self?.disconnect(cp.id) } })
            if connected {
                g2.append(act("Reconnect") { [weak self] in self?.reconnectConnection(cp.id) })
            } else {
                g2.append(act("Connect") { [weak self] in if let p = self?.profile(cp.id) { self?.connect(p) } })
            }
        }
        groups.append(g2)

        // Rename, Move, Set Color, Environment, Read-Only
        var g3: [NSMenuItem] = []
        switch node {
        case .connection, .folder:
            g3.append(act("Rename…", String(UnicodeScalar(NSF6FunctionKey)!), .shift, focus: true) { [weak self] in self?.sidebar_beginRename() })
        case .table(_, let t) where !readOnly && t.kind == .table:
            g3.append(act("Rename…", String(UnicodeScalar(NSF6FunctionKey)!), .shift, focus: true) { [weak self] in self?.sidebar_beginRename() })
        default: break
        }
        if case .connection(let cp) = node {
            g3.append(submenu("Move", moveItems(cp.id)))
            g3.append(submenu("Set Color", ColorTag.allCases.map { tag in
                let m = act(tag == .gray ? "None (gray)" : tag.rawValue.capitalized) { [weak self] in self?.updateProfile(cp.id) { $0.color = tag } }
                m.image = Self.swatch(Theme.Colors.connection(tag))
                m.state = profile(cp.id)?.color == tag ? .on : .off
                return m
            }))
            g3.append(submenu("Environment", ConnectionEnvironment.allCases.map { env in
                let m = act(ShellTheme.environmentLabel(env).capitalized) { [weak self] in self?.updateProfile(cp.id) { $0.environment = env } }
                m.state = profile(cp.id)?.environment == env ? .on : .off
                return m
            }))
            let ro = act("Read-Only") { [weak self] in self?.toggleReadOnly(cp.id) }
            ro.state = readOnly ? .on : .off
            g3.append(ro)
        }
        if !g3.isEmpty { groups.append(g3) }

        // Quick Documentation, Navigation
        var g4: [NSMenuItem] = []
        if id != nil {
            g4.append(act("Quick Documentation", String(UnicodeScalar(NSF1FunctionKey)!), [], focus: true) { [weak self] in self?.sideTree.showDocumentation() })
            g4.append(submenu("Navigation", [
                act("Jump to Query Console", "j", [.command, .shift]) { [weak self] in self?.jumpToConsole(id!) },
                act("Select in Consoles") { [weak self] in guard let self else { return }; self.sidebarJumpToConsoles(self.sideTree, connection: id) },
                act("Scroll from Active Tab") { [weak self] in self?.revealActiveTab() },
            ]))
        }
        if !g4.isEmpty { groups.append(g4) }

        // SQL Scripts, Object Actions, Tools, Import/Export
        var g5: [NSMenuItem] = []
        if id != nil {
            let ddlNodes = [node]
            g5.append(sqlScriptsMenu(for: ddlNodes, connected: connected, forMenuBar: forMenuBar, act: act))
        }
        if case .table(let cid, let t) = node {
            var objects: [NSMenuItem] = [
                act("Structure", enabled: connected) { [weak self] in self?.showStructure(of: t, connection: cid) },
            ]
            // Destructive ones do not exist on a read-only connection.
            if !readOnly {
                objects.append(.separator())
                if t.kind == .table {
                    objects.append(act("Truncate…", enabled: connected) { [weak self] in
                        self?.runGuarded("TRUNCATE TABLE \(SQLQuote.qualified(database: t.database, table: t.name))", connection: cid,
                                         database: t.database, title: "Truncate \(t.name)?", confirmWord: t.name, button: "Truncate")
                    })
                }
            }
            if objects.last?.isSeparatorItem == true { objects.removeLast() }
            g5.append(submenu("Object Actions", objects))
        }
        switch node {
        case .connection, .database, .section, .table:
            g5.append(submenu("Diagrams", [
                act("Show Diagram…", forMenuBar ? "" : "u", [.command, .option, .shift], enabled: connected, symbol: "point.3.connected.trianglepath.dotted") { [weak self] in
                    self?.showDiagram(for: node)
                },
            ], symbol: "point.3.connected.trianglepath.dotted"))
        default: break
        }
        if case .connection(let cp) = node {
            let sessions = tabSummaries(of: cp.id)
            let manage: [NSMenuItem] = sessions.isEmpty
                ? [act("No open tabs", enabled: false) {}]
                : sessions.map { s in act("Close “\(s.title)”") { [weak self] in self?.closeTabByID(s.id) } }
            g5.append(submenu("Tools", [
                act("Process List", enabled: connected) { [weak self] in self?.sidebar(self!.sideTree, perform: .processList, on: cp) },
                act("Metrics Board", enabled: connected) { [weak self] in self?.sidebar(self!.sideTree, perform: .metrics, on: cp) },
                submenu("Manage Sessions", manage),
            ]))
        }
        if let id, let p {
            var io: [NSMenuItem] = []
            if case .table(_, let t) = node {
                io.append(act("Export Table…", enabled: connected) { [weak self] in self?.presentExport(t, connection: id) })
            } else if case .connection = node {
                io.append(act("Export Table…", enabled: connected) { [weak self] in self?.exportTable(nil) })
            }
            let table: String? = { if case .table(_, let t) = node { return t.name }; return nil }()
            io.append(act("Export with ‘mysqldump’…") { [weak self] in
                self?.showText(title: "Export with mysqldump", text: MysqldumpCommand.build(p, database: node.database, table: table),
                               buttons: [.init(title: "Copy") { Self.copyToPasteboard($0) }])
            })
            let imp = act("Import Data from File…", enabled: false) {}
            imp.toolTip = "Not yet"
            io.append(imp)
            g5.append(submenu("Import/Export", io))
        }
        if !g5.isEmpty { groups.append(g5) }

        // Drop… (⌦) last, as in DataGrip; it does not exist on a read-only connection.
        if case .table(let cid, let t) = node, !readOnly {
            let kind = t.kind == .view ? "VIEW" : "TABLE"
            groups.append([act("Drop…", String(UnicodeScalar(NSDeleteFunctionKey)!), [], enabled: connected, focus: true) { [weak self] in
                self?.runGuarded("DROP \(kind) \(SQLQuote.qualified(database: t.database, table: t.name))", connection: cid,
                                 database: t.database, title: "Drop \(t.name)?", confirmWord: t.name, button: "Drop")
            }])
        }

        // Diagnostics
        if case .connection(let cp) = node {
            groups.append([submenu("Diagnostics", [
                act("Connection Details", enabled: connected) { [weak self] in self?.showConnectionDetails(cp.id, copy: false) },
                act("Copy Diagnostics", enabled: connected) { [weak self] in self?.showConnectionDetails(cp.id, copy: true) },
            ])])
            // Remove Data Source
            groups.append([act("Remove Data Source…", "\u{8}", .command, focus: true) { [weak self] in
                if let p = self?.profile(cp.id) { self?.confirmDelete(p) }
            }])
        }

        var out: [NSMenuItem] = []
        for g in groups where !g.isEmpty {
            if !out.isEmpty { out.append(.separator()) }
            out += g
        }
        Self.alignTitles(out)
        return out
    }

    /// DataGrip keeps every title in one column; an empty icon slot on items without a glyph does the same here.
    private static func alignTitles(_ items: [NSMenuItem]) {
        guard items.contains(where: { $0.image != nil }) else { return }
        let blank = NSImage(size: NSSize(width: 14, height: 14))
        for i in items where !i.isSeparatorItem && i.image == nil { i.image = blank }
    }

    private static func swatch(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { r in
            color.setFill()
            NSBezierPath(roundedRect: r.insetBy(dx: 1, dy: 1), xRadius: 3, yRadius: 3).fill()
            return true
        }
    }

    private func copyItems(for node: TreeNode, act: (String, String, NSEvent.ModifierFlags, Bool, String?, Bool, @escaping () -> Void) -> MenuAction) -> [NSMenuItem] {
        func a(_ t: String, enabled: Bool = true, _ h: @escaping () -> Void) -> MenuAction { act(t, "", .command, enabled, nil, false, h) }
        let copy = Self.copyToPasteboard
        switch node {
        case .connection(let cp):
            let p = profile(cp.id) ?? cp
            return [
                a("Copy Name") { copy(p.name) },
                a("Copy URL") { copy(LiveConnection.url(for: p)) },
                a("Copy as JSON") { copy(Self.json(p)) },
                .separator(),
                a("Duplicate") { [weak self] in self?.duplicate(p) },
                a("Paste Connection") { [weak self] in self?.pasteConnection() },
            ]
        case .folder(let f):
            return [a("Copy Name") { copy(f) }, a("Paste Connection") { [weak self] in self?.pasteConnection() }]
        case .database(_, let d), .section(_, let d, _):
            return [a("Copy Name") { copy(d) }]
        case .table(let id, let t):
            return [
                a("Copy Name") { copy(t.name) },
                a("Copy Qualified Name") { copy(SQLQuote.qualified(database: t.database, table: t.name)) },
                a("Copy DDL", enabled: live[id] != nil) { [weak self] in self?.withStructure(t, connection: id) { copy($0.createStatement + ";") } },
                a("Copy SELECT") { copy(SidebarViewController.selectStatement(t)) },
            ]
        case .routine(_, let r):
            return [a("Copy Name") { copy(r.name) }, a("Copy Qualified Name") { copy(SQLQuote.qualified(database: r.database, table: r.name)) }]
        case .column(_, let t, let c):
            return [a("Copy Name") { copy(c.name) },
                    a("Copy Qualified Name") { copy(SQLQuote.qualified(database: t.database, table: t.name) + "." + SQLQuote.identifier(c.name)) }]
        }
    }

    private func moveItems(_ id: UUID) -> [NSMenuItem] {
        let current = profile(id)?.group
        var items: [NSMenuItem] = []
        let groups = Set((storeProfiles + extraProfiles).compactMap(\.group).filter { !$0.isEmpty }).sorted()
        for g in groups {
            let m = MenuAction(g, handler: { [weak self] in self?.updateProfile(id) { $0.group = g } })
            m.state = current == g ? .on : .off
            items.append(m)
        }
        if !items.isEmpty { items.append(.separator()) }
        items.append(MenuAction("New Folder…", handler: { [weak self] in self?.askFolder(for: id) }))
        let top = MenuAction("Top Level", enabled: current?.isEmpty == false, handler: { [weak self] in self?.updateProfile(id) { $0.group = nil } })
        items.append(top)
        return items
    }

    // MARK: Behaviours

    static func copyToPasteboard(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    /// The profile as JSON. Passwords live in the Keychain, never in the profile, so none can leak here.
    static func json(_ p: ConnectionProfile) -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? e.encode(p)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    func sidebar_beginRename() { sideTree.beginRename() }

    /// Changes a saved connection (name, folder, colour, environment) and everything that shows it.
    func updateProfile(_ id: UUID, _ change: (inout ConnectionProfile) -> Void) {
        // Start from the saved copy: the live one may be read-only only because "Open Read-Only" forced it.
        guard var p = savedProfile(id) ?? profile(id) else { return }
        change(&p)
        if let l = live[id] {
            var lp = l.profile
            lp.name = p.name; lp.group = p.group; lp.color = p.color; lp.environment = p.environment
            l.profile = lp
            l.context.profile = lp
        }
        if let i = extraProfiles.firstIndex(where: { $0.id == id }) {
            extraProfiles[i] = p
            pushProfiles()
        } else if let services = AppServices.shared {
            if let i = storeProfiles.firstIndex(where: { $0.id == id }) { storeProfiles[i] = p }
            pushProfiles()
            Task { try? await services.store.update(p) }
        }
        refreshTabBar()
        updateChrome(animated: true)
    }

    // MARK: Saved settings versus the open connection

    /// The saved profile, never the live copy.
    func savedProfile(_ id: UUID) -> ConnectionProfile? {
        storeProfiles.first { $0.id == id } ?? extraProfiles.first { $0.id == id }
    }

    /// A saved profile changed (form save or the tree's Read-Only toggle). Applies what is safe at once and
    /// returns what to ask, or nil. No sheet here, so tests call it directly.
    /// - Name, folder, colour and environment follow at once.
    /// - Read-only turning ON follows at once; OFF, and every connection setting, waits for a reconnect.
    /// `keepForcedReadOnly: false` means the person chose write access on purpose.
    @discardableResult
    func applySavedProfile(_ saved: ConnectionProfile, passwordChanged: Bool, keepForcedReadOnly: Bool = true) -> ReconnectPrompt? {
        let id = saved.id
        if let i = extraProfiles.firstIndex(where: { $0.id == id }) { extraProfiles[i] = saved }
        if let i = storeProfiles.firstIndex(where: { $0.id == id }) { storeProfiles[i] = saved }
        guard let l = live[id] else { pushProfiles(); return nil }
        if !keepForcedReadOnly { l.forcedReadOnly = false }
        if passwordChanged { l.passwordChangedSinceOpen = true }
        var shown = l.profile
        shown.name = saved.name; shown.group = saved.group; shown.color = saved.color; shown.environment = saved.environment
        if saved.readOnly { shown.readOnly = true }
        l.profile = shown
        l.context.profile = shown
        l.context.writeAfterReconnect = shown.readOnly && !saved.readOnly
        NotificationCenter.default.post(name: .dataArmConnectionReadOnlyDidChange, object: l.context)
        let change = l.change(saved: saved, passwordChanged: passwordChanged)
        pushProfiles()
        refreshTabBar()
        return change.prompt(connectionName: shown.name)
    }

    /// `applySavedProfile`, then the "Reconnect now?" sheet.
    func savedProfileChanged(_ saved: ConnectionProfile, passwordChanged: Bool, keepForcedReadOnly: Bool = true) {
        guard let prompt = applySavedProfile(saved, passwordChanged: passwordChanged, keepForcedReadOnly: keepForcedReadOnly),
              showsReconnectSheet, let window, window.isVisible else { return }
        let alert = NSAlert()
        alert.messageText = prompt.title
        alert.informativeText = prompt.detail
        alert.addButton(withTitle: ReconnectPrompt.reconnectButton)
        alert.addButton(withTitle: ReconnectPrompt.laterButton)
        let id = saved.id
        alert.beginSheetModal(for: window) { [weak self] r in
            guard r == .alertFirstButtonReturn else { return }
            Task { @MainActor in await self?.reconnectWithSaved(id) }
        }
    }

    /// The Read-Only toggle: saves the new value, then goes the same way as the form.
    func toggleReadOnly(_ id: UUID) {
        guard let p = profile(id) else { return }
        let newValue = !(live[id]?.profile.readOnly ?? p.readOnly)
        updateProfile(id) { $0.readOnly = newValue }
        guard live[id] != nil, let saved = savedProfile(id) else { return }
        savedProfileChanged(saved, passwordChanged: false, keepForcedReadOnly: newValue)
    }

    private func askText(_ title: String, info: String, placeholder: String, initial: String = "", done: @escaping (String) -> Void) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = placeholder
        field.stringValue = initial
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { r in
            let v = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if r == .alertFirstButtonReturn, !v.isEmpty { done(v) }
        }
    }

    func askFolder(for id: UUID) {
        askText("New Folder", info: "The connection moves into it.", placeholder: "Folder name") { [weak self] name in
            self?.updateProfile(id) { $0.group = name }
        }
    }

    func newConnectionFromURL() {
        let clip = NSPasteboard.general.string(forType: .string) ?? ""
        askText("Connection from URL", info: "mysql://user@host:port/database (no password; you type it in the form).",
                placeholder: "mysql://root@127.0.0.1:3306/shop", initial: ConnectionURL.parse(clip) != nil ? clip : "") { [weak self] text in
            guard let parts = ConnectionURL.parse(text) else { NSSound.beep(); return }
            self?.presentForm(for: nil) { m in
                m.host = parts.host
                m.port = String(parts.port)
                m.user = parts.user
                m.database = parts.database ?? ""
                m.name = parts.database.map { "\($0) on \(parts.host)" } ?? parts.host
            }
        }
    }

    /// Paste Connection: a profile copied as JSON is added as a copy (no password); a URL opens the form.
    func pasteConnection() {
        let clip = NSPasteboard.general.string(forType: .string) ?? ""
        if let data = clip.data(using: .utf8), var p = try? JSONDecoder().decode(ConnectionProfile.self, from: data) {
            p.id = UUID()
            p.name += " copy"
            guard let services = AppServices.shared else { return }
            Task { try? await services.store.add(p); await loadProfiles() }
        } else if let parts = ConnectionURL.parse(clip) {
            presentForm(for: nil) { m in
                m.host = parts.host; m.port = String(parts.port); m.user = parts.user; m.database = parts.database ?? ""
                m.name = parts.host
            }
        } else {
            NSSound.beep()
        }
    }

    private func refreshNode(_ node: TreeNode) {
        guard let id = node.connection, let l = live[id] else { return }
        if let db = node.database { Task { await l.schema.refresh(db) } } else { Task { await l.schema.reload() } }
    }

    func jumpToConsole(_ id: UUID) {
        if focusConsole(of: id) { return }
        if live[id] != nil { newConsole(for: id) } else { sidebarJumpToConsoles(sideTree, connection: id) }
    }

    /// Run SQL Script…: the file opens in a new console of this connection. It does not run.
    func runSQLScript(connection id: UUID, database: String?) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "sql") ?? .plainText, .plainText]
        panel.beginSheetModal(for: window) { [weak self] r in
            guard r == .OK, let url = panel.url, let text = try? String(contentsOf: url, encoding: .utf8) else { return }
            guard let self else { return }
            if let l = self.live[id] {
                QueryTabs.open(sql: text, database: database, context: l.context)
            } else if let p = self.profile(id) {
                self.connect(p)
                Task { [weak self] in
                    for _ in 0..<300 {
                        if let l = self?.live[id] { QueryTabs.open(sql: text, database: database, context: l.context); return }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                }
            }
        }
    }

    private func withStructure(_ t: TableSummary, connection id: UUID, _ done: @escaping (TableStructure) -> Void) {
        guard let l = live[id] else { return }
        if let s = l.schema.structure(of: t) { done(s); return }
        Task {
            do { done(try await l.session.schema.structure(database: t.database, table: t.name)) } catch { showError(error) }
        }
    }

    func showError(_ error: Error) {
        guard let window else { return }
        let a = NSAlert()
        a.messageText = "That did not work"
        a.informativeText = error.dataArmMessage
        a.beginSheetModal(for: window)
    }

    @discardableResult
    func showText(title: String, text: String, buttons: [TextPanelController.Button]) -> TextPanelController {
        let vc = TextPanelController(title: title, text: text, buttons: buttons)
        let sheet = NSWindow(contentViewController: vc)
        vc.onClose = { [weak self, weak sheet] in if let sheet { self?.window?.endSheet(sheet) } }
        window?.beginSheet(sheet)
        return vc
    }

    /// Runs a statement that changes schema or data, behind the same checks a console uses: never on a
    /// read-only connection, always confirmed (with the object's name typed on production).
    func runGuarded(_ sql: String, connection id: UUID, database: String?, title: String, confirmWord: String, button: String) {
        guard let l = live[id], let window else { return }
        if l.profile.readOnly && !StatementCheck.isReadOnly(sql) {
            let a = NSAlert()
            a.messageText = "\(l.profile.name) is read-only"
            a.informativeText = "This statement changes data or schema, so it was not sent."
            a.beginSheetModal(for: window)
            return
        }
        let production = l.profile.environment == .production
        let alert = NSAlert()
        alert.alertStyle = StatementCheck.risk(sql) >= .changesSchema ? .critical : .warning
        alert.messageText = title
        alert.informativeText = (production ? "This is PRODUCTION (\(l.profile.name)). Type \(confirmWord) to confirm.\n\n" : "") + sql
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        if production {
            field.placeholderString = confirmWord
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
        }
        let go = alert.addButton(withTitle: button)
        go.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self] r in
            guard r == .alertFirstButtonReturn else { return }
            if production, field.stringValue != confirmWord { NSSound.beep(); return }
            Task { @MainActor in
                do {
                    let qc = try await l.session.makeQueryConnection(database: database)
                    defer { Task { await qc.close() } }
                    _ = try await qc.run(sql, askedBy: .person)
                    self?.statusBar_message("Done: \(sql)")
                    if let database { await l.schema.refresh(database) } else { await l.schema.reload() }
                } catch {
                    self?.showError(error)
                }
            }
        }
    }

    private func statusBar_message(_ s: String) { live.values.first?.context.setStatusMessage(s) }

    /// Rename in the tree: connections and folders change their profile; a table runs `RENAME TABLE`.
    func sidebar(_ sidebar: SidebarViewController, rename node: TreeNode, to name: String) {
        switch node {
        case .connection(let p): updateProfile(p.id) { $0.name = name }
        case .folder(let old):
            for p in (storeProfiles + extraProfiles) where p.group == old { updateProfile(p.id) { $0.group = name } }
        case .table(let id, let t):
            runGuarded("RENAME TABLE \(SQLQuote.qualified(database: t.database, table: t.name)) TO \(SQLQuote.qualified(database: t.database, table: name))",
                       connection: id, database: t.database, title: "Rename \(t.name) to \(name)?", confirmWord: t.name, button: "Rename")
        default: break
        }
    }

    // MARK: Quick Documentation and Diagnostics

    func sidebar(_ sidebar: SidebarViewController, showDocumentationFor node: TreeNode, at rect: NSRect, in view: NSView) {
        docPopover?.close()
        let (pop, vc) = QuickDocController.show(title: Self.docTitle(node), relativeTo: rect, of: view)
        docPopover = pop
        Task { vc.setText(await documentation(for: node)) }
    }

    private static func docTitle(_ node: TreeNode) -> String {
        switch node {
        case .folder(let f): return f
        case .connection(let p): return p.name
        case .database(_, let d), .section(_, let d, _): return d
        case .table(_, let t): return t.name
        case .routine(_, let r): return r.name
        case .column(_, _, let c): return c.name
        }
    }

    /// The text of the documentation popover. Reads only (SELECT / SHOW) on its own short-lived connection.
    func documentation(for node: TreeNode) async -> String {
        func pad(_ k: String) -> String { k.padding(toLength: 18, withPad: " ", startingAt: 0) }
        var lines: [String] = []
        let id = node.connection
        let l = id.flatMap { live[$0] }
        func query(_ sql: String, db: String? = nil) async -> [[String]] {
            guard let l, let qc = try? await l.session.makeQueryConnection(database: db) else { return [] }
            defer { Task { await qc.close() } }
            guard let r = try? await qc.run(sql) else { return [] }
            return r.rows.map { $0.map { if case .text(let s) = $0 { return s }; return "" } }
        }
        switch node {
        case .folder(let f):
            lines.append("Folder \(f): " + (storeProfiles + extraProfiles).filter { $0.group == f }.map(\.name).joined(separator: ", "))
        case .connection(let cp):
            let p = profile(cp.id) ?? cp
            lines += [pad("Host") + "\(p.host):\(p.port)", pad("User") + p.user, pad("Default database") + (p.database ?? "—"),
                      pad("TLS") + p.tls.rawValue, pad("SSH") + (p.ssh.map { "\($0.user)@\($0.host):\($0.port)" } ?? "no"),
                      pad("Environment") + ShellTheme.environmentLabel(p.environment).capitalized,
                      pad("Read-only") + ((l?.profile.readOnly ?? p.readOnly) ? "yes" : "no")]
            if let l {
                lines.append(pad("Server") + "MySQL \(l.serverVersion)")
                for row in await query("SELECT @@character_set_server, @@collation_server") where row.count == 2 {
                    lines.append(pad("Charset") + "\(row[0]) / \(row[1])")
                }
                let status = await query("SHOW GLOBAL STATUS WHERE Variable_name IN ('Uptime','Threads_connected','Questions','Slow_queries')")
                for row in status where row.count == 2 {
                    let v = row[0] == "Uptime" ? Self.duration(seconds: Int(row[1]) ?? 0) : row[1]
                    lines.append(pad(row[0].replacingOccurrences(of: "_", with: " ")) + v)
                }
            } else {
                lines.append("\nNot connected. Expand it to connect.")
            }
        case .database(_, let d), .section(_, let d, _):
            let info = await query("SELECT DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = \(SQLQuote.string(d))")
            if let r = info.first, r.count == 2 { lines.append(pad("Charset") + "\(r[0]) / \(r[1])") }
            let size = await query("SELECT COUNT(*), COALESCE(SUM(DATA_LENGTH + INDEX_LENGTH), 0) FROM information_schema.TABLES WHERE TABLE_SCHEMA = \(SQLQuote.string(d))")
            if let r = size.first, r.count == 2 {
                lines.append(pad("Tables") + r[0])
                lines.append(pad("Size") + ByteCountFormatter.string(fromByteCount: Int64(r[1]) ?? 0, countStyle: .file))
            }
            if l == nil { lines.append("Not connected.") }
        case .table(let cid, let t), .column(let cid, let t, _):
            lines += [pad("Kind") + t.kind.rawValue, pad("Engine") + (t.engine ?? "—"),
                      pad("Rows (estimate)") + (ShellTheme.estimatedRows(t.estimatedRows) ?? "—"),
                      pad("Data size") + (t.dataBytes.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? "—")]
            if !t.comment.isEmpty { lines.append(pad("Comment") + t.comment) }
            if let l = live[cid], let s = try? await l.session.schema.structure(database: t.database, table: t.name) {
                lines.append("\nColumns")
                for c in s.columns.sorted(by: { $0.position < $1.position }) {
                    lines.append("  " + (c.isPrimaryKey ? "🔑 " : "   ") + c.name.padding(toLength: 24, withPad: " ", startingAt: 0)
                                 + c.columnType + (c.isNullable ? "" : " not null"))
                }
                if !s.indexes.isEmpty {
                    lines.append("\nIndexes")
                    for i in s.indexes { lines.append("  \(i.name) (\(i.columns.joined(separator: ", ")))\(i.isUnique ? " unique" : "")") }
                }
                lines.append("\n" + s.createStatement)
            }
        case .routine(_, let r):
            lines.append("\(r.kind.rawValue) \(r.database).\(r.name)")
        }
        return lines.joined(separator: "\n")
    }

    private static func duration(seconds: Int) -> String {
        let d = seconds / 86_400, h = seconds % 86_400 / 3600, m = seconds % 3600 / 60
        return d > 0 ? "\(d)d \(h)h \(m)m" : "\(h)h \(m)m"
    }

    /// Diagnostics ▸ Connection Details / Copy Diagnostics. Measured now, on a fresh connection.
    func showConnectionDetails(_ id: UUID, copy: Bool) {
        guard let l = live[id] else { return }
        Task {
            var lines = ["Connection: \(l.profile.name)", "Address: \(l.profile.host):\(l.profile.port)", "Server: MySQL \(l.serverVersion)",
                         "Read-only: \(l.profile.readOnly ? "yes" : "no")", "Reconnects: \(reconnectCounts[id] ?? 0)",
                         "Open tabs (one server connection each): \(tabSummaries(of: id).count)"]
            do {
                let qc = try await l.session.makeQueryConnection()
                defer { Task { await qc.close() } }
                let clock = ContinuousClock()
                let start = clock.now
                _ = try await qc.run("SELECT 1")
                let ping = clock.now - start
                lines.append("Ping (SELECT 1): " + String(format: "%.1f ms", Double(ping.components.attoseconds) / 1e15 + Double(ping.components.seconds) * 1000))
                let r = try await qc.run("SELECT CONNECTION_ID()")
                if case .text(let cid)? = r.rows.first?.first { lines.append("This check's connection id: \(cid)") }
                let tls = try await qc.run("SHOW SESSION STATUS WHERE Variable_name IN ('Ssl_cipher','Ssl_version')")
                for row in tls.rows {
                    if case .text(let k)? = row.first, case .text(let v)? = row.dropFirst().first { lines.append("\(k): \(v.isEmpty ? "none" : v)") }
                }
                let ids = try await qc.run("SELECT ID FROM information_schema.PROCESSLIST WHERE USER = CURRENT_USER() OR USER = SUBSTRING_INDEX(USER(), '@', 1)")
                lines.append("Server connections for this user: " + ids.rows.compactMap { if case .text(let s)? = $0.first { return s }; return nil }.joined(separator: ", "))
            } catch {
                lines.append("Check failed: \(error.dataArmMessage)")
            }
            let text = lines.joined(separator: "\n")
            if copy { Self.copyToPasteboard(text); l.context.setStatusMessage("Diagnostics copied") } else {
                showText(title: "Connection Details", text: text, buttons: [.init(title: "Copy") { Self.copyToPasteboard($0) }])
            }
        }
    }

    // MARK: Menu bar: Database

    /// Fills the menu bar's Database menu from the tree's selected row.
    func fillDatabaseMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let picked = sideTree.selectedNodes
        if picked.count > 1, ddlTarget(for: picked) != nil {
            for item in treeMenuItems(forSelection: picked, forMenuBar: true) { menu.addItem(item) }
            return
        }
        guard let node = sideTree.selectedNode else {
            let none = NSMenuItem(title: "Select something in the Database Explorer", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
            return
        }
        for item in treeMenuItems(for: node, forMenuBar: true) { menu.addItem(item) }
    }
}
