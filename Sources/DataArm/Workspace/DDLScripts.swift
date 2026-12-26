import AppKit
import DataArmCore

// SQL Scripts ▸ SQL Generator…, Request and Copy Original DDL, Generate DDL to Clipboard / to Query Console.
// All of it only reads (SHOW CREATE …), so it is allowed on read-only and production connections.

/// The options the user last picked, kept between runs. `includeDatabase` is decided by the scope each time.
enum DDLPreferences {
    private static let key = "dataarm.ddl.options"

    static func load(for scope: DDLScope) -> DDLOptions {
        var o = UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(DDLOptions.self, from: $0) } ?? DDLOptions()
        o.includeDatabase = scope.isDatabaseLevel
        return o
    }

    static func save(_ o: DDLOptions) {
        if let d = try? JSONEncoder().encode(o) { UserDefaults.standard.set(d, forKey: key) }
    }
}

/// What a menu or shortcut acts on: one connection, one database, and the chosen nodes.
struct DDLTarget {
    let connection: UUID
    let database: String
    let nodes: [TreeNode]
}

extension WorkspaceWindowController {
    /// The target for these tree rows, or nil when there is nothing sensible (a folder, rows of two connections).
    func ddlTarget(for nodes: [TreeNode]) -> DDLTarget? {
        guard let first = nodes.first, let id = first.connection, nodes.allSatisfy({ $0.connection == id }) else { return nil }
        if nodes.count > 1 {
            guard nodes.allSatisfy({ if case .table = $0 { return true }; return false }), let db = first.database else { return nil }
            return DDLTarget(connection: id, database: db, nodes: nodes)
        }
        if case .connection(let p) = first {
            guard let db = profile(id)?.database ?? p.database, !db.isEmpty else { return nil }
            return DDLTarget(connection: id, database: db, nodes: nodes)
        }
        guard let db = first.database else { return nil }
        return DDLTarget(connection: id, database: db, nodes: nodes)
    }

    /// Turns the rows into one DDL scope and a short name for messages ("5 tables", "orders").
    func ddlScope(for target: DDLTarget) async throws -> (scope: DDLScope, label: String) {
        let db = target.database
        if target.nodes.count > 1 {
            let objects: [DDLObject] = target.nodes.compactMap { if case .table(_, let t) = $0 { return DDLObject(t) }; return nil }
            return (.tables(objects), "\(objects.count) tables")
        }
        switch target.nodes[0] {
        case .table(_, let t), .column(_, let t, _):
            return t.kind == .view ? (.view(database: t.database, name: t.name), t.name) : (.table(database: t.database, name: t.name), t.name)
        case .routine(_, let r):
            return (.routine(database: r.database, name: r.name, kind: r.kind), r.name)
        case .section(let id, _, let kind):
            guard let l = live[id] else { throw DataArmError.invalid("Not connected.") }
            switch kind {
            case .tables, .views:
                let want: TableKind = kind == .tables ? .table : .view
                let objects = try await l.session.schema.tables(in: db).filter { $0.kind == want }.map(DDLObject.init)
                return (.tables(objects), "\(objects.count) \(kind.rawValue)")
            case .routines:
                let objects = try await l.session.schema.routines(in: db).map(DDLObject.init)
                return (.tables(objects), "\(objects.count) routines")
            }
        default:
            return (.database(db), db)
        }
    }

    /// The text for one of the three actions. Progress is reported on the main actor.
    func ddlText(for target: DDLTarget, original: Bool, options: DDLOptions? = nil,
                 progress: (@MainActor (Int, Int) -> Void)? = nil) async throws -> (text: String, label: String) {
        guard let l = live[target.connection] else { throw DataArmError.invalid("Not connected.") }
        let (scope, label) = try await ddlScope(for: target)
        let reader = l.session.schema
        let tick: DDLGenerator.Progress? = progress.map { p in { done, total in Task { @MainActor in p(done, total) } } }
        let text = original
            ? try await DDLGenerator.originalDDL(for: scope, reader: reader, progress: tick)
            : try await DDLGenerator.script(for: scope, options: options ?? DDLPreferences.load(for: scope), reader: reader, progress: tick)
        return (text, label)
    }

    private func ddlMessage(_ target: DDLTarget, _ s: String?) { live[target.connection]?.context.setStatusMessage(s) }

    /// Request and Copy Original DDL / Generate DDL to Clipboard.
    @discardableResult
    func copyDDL(_ nodes: [TreeNode], original: Bool, pasteboard: NSPasteboard = .general) async -> String? {
        guard let target = ddlTarget(for: nodes) else { NSSound.beep(); return nil }
        let task = Task { @MainActor in
            try await ddlText(for: target, original: original) { [weak self] done, total in
                if total > 20 { self?.ddlMessage(target, "Reading DDL… \(done) of \(total)") }
            }
        }
        do {
            let r = try await task.value
            pasteboard.clearContents()
            pasteboard.setString(r.text, forType: .string)
            ddlMessage(target, "Copied DDL of \(r.label)")
            return r.text
        } catch {
            ddlMessage(target, nil)
            showError(error)
            return nil
        }
    }

    /// Generate DDL to Query Console: a new console with the script. It is not run.
    @discardableResult
    func openDDLConsole(_ nodes: [TreeNode]) async -> String? {
        guard let target = ddlTarget(for: nodes), let l = live[target.connection] else { NSSound.beep(); return nil }
        do {
            let r = try await ddlText(for: target, original: false) { [weak self] done, total in
                if total > 20 { self?.ddlMessage(target, "Reading DDL… \(done) of \(total)") }
            }
            QueryTabs.open(sql: r.text, title: "ddl_\(r.label).sql", database: target.database, context: l.context)
            ddlMessage(target, "Opened DDL of \(r.label) in a console")
            return r.text
        } catch {
            showError(error)
            return nil
        }
    }

    func showDDLSheet(_ nodes: [TreeNode]) {
        guard let target = ddlTarget(for: nodes), let l = live[target.connection], let window else { NSSound.beep(); return }
        Task { @MainActor in
            do {
                let (scope, label) = try await ddlScope(for: target)
                var templates: String?
                if case .table(let d, let n) = scope { templates = SQLGenerator.templates(for: try await l.session.schema.structure(database: d, table: n)) }
                let sheet = DDLSheet(scope: scope, label: label, templates: templates, reader: l.session.schema) { [weak self] text in
                    QueryTabs.open(sql: text, title: "ddl_\(label).sql", database: target.database, context: l.context)
                    _ = self
                }
                sheet.present(on: window)
            } catch { showError(error) }
        }
    }

    /// SQL Scripts ▸ for these rows. `act` is the menu builder of the caller.
    func sqlScriptsMenu(for nodes: [TreeNode], connected: Bool, forMenuBar: Bool,
                        act: (String, String, NSEvent.ModifierFlags, Bool, String?, Bool, @escaping () -> Void) -> MenuAction) -> NSMenuItem {
        let ok = connected && ddlTarget(for: nodes) != nil
        var items: [NSMenuItem] = [
            act("SQL Generator…", "g", [.command, .option], ok, "cylinder.split.1x2", true) { [weak self] in self?.showDDLSheet(nodes) },
            .separator(),
            act("Request and Copy Original DDL", "", .command, ok, "square.and.arrow.up", true) { [weak self] in Task { await self?.copyDDL(nodes, original: true) } },
            act("Generate DDL to Clipboard", "g", [.command, .option, .shift], ok, "square.and.arrow.up", true) { [weak self] in Task { await self?.copyDDL(nodes, original: false) } },
            act("Generate DDL to Query Console", "b", [.command, .option, .shift], ok, "square.and.arrow.up", true) { [weak self] in Task { await self?.openDDLConsole(nodes) } },
            .separator(),
        ]
        if let first = nodes.first, let id = first.connection, nodes.count == 1 {
            items.append(act("Run SQL Script…", "", .command, true, nil, false) { [weak self] in self?.runSQLScript(connection: id, database: first.database) })
        } else if let id = nodes.first?.connection {
            items.append(act("Run SQL Script…", "", .command, true, nil, false) { [weak self] in self?.runSQLScript(connection: id, database: nodes.first?.database) })
        }
        let item = NSMenuItem(title: "SQL Scripts", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "SQL Scripts")
        for i in items { menu.addItem(i) }
        item.submenu = menu
        return item
    }

    /// The menu when several tables are selected: just SQL Scripts.
    func treeMenuItems(forSelection nodes: [TreeNode], forMenuBar: Bool = false) -> [NSMenuItem] {
        let id = nodes.first?.connection
        let connected = id.map { live[$0] != nil } ?? false
        func act(_ title: String, _ key: String, _ mods: NSEvent.ModifierFlags, _ enabled: Bool, _ symbol: String?, _ focus: Bool,
                 _ h: @escaping () -> Void) -> MenuAction {
            let m = MenuAction(title, key: key, mods: mods, enabled: enabled, symbol: symbol, handler: h)
            m.needsTreeFocus = forMenuBar && focus
            return m
        }
        return [sqlScriptsMenu(for: nodes, connected: connected, forMenuBar: forMenuBar, act: act)]
    }
}

// MARK: - The sheet

/// Options on the left, a live preview on the right. Reads again (off the main thread) when an option changes.
@MainActor
final class DDLSheet: NSObject {
    private let scope: DDLScope
    private let label: String
    private let reader: SchemaReader
    private let openConsole: (String) -> Void
    private let window: NSWindow
    private let preview = SQLEditorView()
    private let bar = NSProgressIndicator()
    private let status = NSTextField(labelWithString: "")
    private let cancel = NSButton(title: "Cancel", target: nil, action: nil)
    private let tabs = NSSegmentedControl()
    private var options: DDLOptions
    private var task: Task<Void, Never>?
    private var generated = ""
    private var chunks: [String] = []
    private weak var parent: NSWindow?
    private var boxes: [(NSButton, WritableKeyPath<DDLOptions, Bool>)] = []
    private let foreignKeys = NSPopUpButton()

    /// For the self-test and the screenshot.
    var previewText: String { preview.text }
    var sheetWindow: NSWindow { window }

    init(scope: DDLScope, label: String, templates: String?, reader: SchemaReader, openConsole: @escaping (String) -> Void) {
        self.scope = scope
        self.label = label
        self.reader = reader
        self.openConsole = openConsole
        self.options = DDLPreferences.load(for: scope)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        if let t = templates { chunks = Self.split(templates: t) }
        build()
    }

    /// The template text cut at its `-- SELECT`, `-- INSERT`, … markers.
    private static func split(templates: String) -> [String] {
        var parts: [String] = []
        for name in ["SELECT", "INSERT", "UPDATE", "DELETE"] {
            guard let r = templates.range(of: "-- \(name)\n") else { continue }
            let rest = templates[r.upperBound...]
            let end = ["-- SELECT\n", "-- INSERT\n", "-- UPDATE\n", "-- DELETE\n"].compactMap { rest.range(of: $0)?.lowerBound }.min() ?? rest.endIndex
            parts.append(String(rest[..<end]).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return parts
    }

    /// The open sheet; nothing else holds it while its window is up.
    private static var open: DDLSheet?

    func present(on parent: NSWindow) {
        self.parent = parent
        Self.open = self
        parent.beginSheet(window) { _ in MainActor.assumeIsolated { Self.open = nil } }
        regenerate()
    }

    func startForScreenshot() { regenerate() }

    private func build() {
        window.title = "SQL Generator"
        let content = NSView()
        window.contentView = content

        let heading = NSTextField(labelWithString: "SQL Generator: \(label)")
        heading.font = ShellTheme.Fonts.chromeSemibold

        let side = NSStackView()
        side.orientation = .vertical
        side.alignment = .leading
        side.spacing = 7
        func caption(_ s: String) -> NSTextField {
            let t = NSTextField(labelWithString: s)
            t.font = .systemFont(ofSize: 11, weight: .semibold)
            t.textColor = .secondaryLabelColor
            return t
        }
        func box(_ title: String, _ kp: WritableKeyPath<DDLOptions, Bool>) {
            let b = NSButton(checkboxWithTitle: title, target: self, action: #selector(optionChanged(_:)))
            b.state = options[keyPath: kp] ? .on : .off
            boxes.append((b, kp))
            side.addArrangedSubview(b)
        }
        side.addArrangedSubview(caption("Script"))
        box("Create database and USE it", \.includeDatabase)
        box("Qualify names with the database", \.qualifyNames)
        box("IF NOT EXISTS on tables", \.ifNotExists)
        box("DROP … IF EXISTS first", \.dropIfExists)
        side.addArrangedSubview(caption("Clean up"))
        box("Remove AUTO_INCREMENT counter", \.stripAutoIncrementCounter)
        box("Remove DEFINER", \.stripDefiner)
        if scope.isDatabaseLevel {
            side.addArrangedSubview(caption("Include"))
            box("Views", \.includeViews)
            box("Routines", \.includeRoutines)
            box("Triggers", \.includeTriggers)
            box("Events", \.includeEvents)
        }
        side.addArrangedSubview(caption("Foreign keys"))
        foreignKeys.addItems(withTitles: ["Order tables by dependency", "Turn checks off while loading"])
        foreignKeys.selectItem(at: options.foreignKeyHandling == .orderTables ? 0 : 1)
        foreignKeys.target = self
        foreignKeys.action = #selector(optionChanged(_:))
        side.addArrangedSubview(foreignKeys)

        if !chunks.isEmpty {
            tabs.segmentCount = 5
            for (i, t) in ["DDL", "SELECT", "INSERT", "UPDATE", "DELETE"].enumerated() { tabs.setLabel(t, forSegment: i) }
            tabs.selectedSegment = 0
            tabs.segmentStyle = .rounded
            tabs.target = self
            tabs.action = #selector(tabChanged)
        }

        preview.isEditable = false
        preview.wantsLayer = true
        preview.layer?.masksToBounds = true
        bar.style = .bar
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        bar.isHidden = true
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        cancel.bezelStyle = .rounded
        cancel.controlSize = .small
        cancel.isHidden = true
        cancel.target = self
        cancel.action = #selector(cancelRun)

        let copy = ClosureButton(title: "Copy to Clipboard") { [weak self] in
            guard let self else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(self.preview.text, forType: .string)
        }
        let console = ClosureButton(title: "Open in Query Console") { [weak self] in
            guard let self else { return }
            self.openConsole(self.preview.text)
            self.close()
        }
        let save = ClosureButton(title: "Save to File…") { [weak self] in self?.save() }
        let close = ClosureButton(title: "Close") { [weak self] in self?.close() }
        close.keyEquivalent = "\u{1b}"
        let buttons = NSStackView(views: [copy, console, save, close])
        buttons.spacing = 8

        let divider = NSBox()
        divider.boxType = .separator
        for v in [heading, side, preview, divider, bar, status, cancel, buttons, tabs] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        let top: NSLayoutYAxisAnchor = chunks.isEmpty ? heading.bottomAnchor : tabs.bottomAnchor
        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            heading.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            tabs.centerYAnchor.constraint(equalTo: heading.centerYAnchor),
            tabs.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            side.topAnchor.constraint(equalTo: top, constant: 14),
            side.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            side.widthAnchor.constraint(equalToConstant: 250),
            preview.topAnchor.constraint(equalTo: top, constant: 10),
            preview.leadingAnchor.constraint(equalTo: side.trailingAnchor, constant: 14),
            preview.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            preview.bottomAnchor.constraint(equalTo: divider.topAnchor),
            divider.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -10),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            status.centerYAnchor.constraint(equalTo: buttons.centerYAnchor),
            bar.leadingAnchor.constraint(equalTo: status.trailingAnchor, constant: 10),
            bar.widthAnchor.constraint(equalToConstant: 160),
            bar.centerYAnchor.constraint(equalTo: buttons.centerYAnchor),
            cancel.leadingAnchor.constraint(equalTo: bar.trailingAnchor, constant: 8),
            cancel.centerYAnchor.constraint(equalTo: buttons.centerYAnchor),
            content.widthAnchor.constraint(equalToConstant: 900),
            content.heightAnchor.constraint(equalToConstant: 600),
        ])
        if chunks.isEmpty { tabs.isHidden = true }
    }

    @objc private func optionChanged(_ sender: Any?) {
        for (b, kp) in boxes { options[keyPath: kp] = b.state == .on }
        options.foreignKeyHandling = foreignKeys.indexOfSelectedItem == 0 ? .orderTables : .disableChecks
        DDLPreferences.save(options)
        regenerate()
    }

    @objc private func tabChanged() {
        let i = tabs.selectedSegment
        preview.text = i <= 0 ? generated : (i - 1 < chunks.count ? chunks[i - 1] : "")
    }

    @objc private func cancelRun() { task?.cancel() }

    private func regenerate() {
        task?.cancel()
        let opts = options
        let scope = scope, reader = reader
        task = Task { [weak self] in
            // A short pause so ticking several boxes quickly reads once.
            try? await Task.sleep(for: .milliseconds(150))
            if Task.isCancelled { return }
            self?.setBusy(true, "Reading…", 0)
            do {
                let text = try await DDLGenerator.script(for: scope, options: opts, reader: reader) { done, total in
                    Task { @MainActor [weak self] in self?.setBusy(true, "\(done) of \(total)", total == 0 ? 0 : Double(done) / Double(total)) }
                }
                if Task.isCancelled { return }
                self?.generated = text
                self?.tabChanged()
                self?.setBusy(false, "", 1)
            } catch is CancellationError {
                self?.setBusy(false, "Cancelled", 0)
            } catch {
                self?.generated = "-- \(error.dataArmMessage)"
                self?.tabChanged()
                self?.setBusy(false, "", 0)
            }
        }
    }

    private func setBusy(_ busy: Bool, _ text: String, _ fraction: Double) {
        bar.isHidden = !busy
        cancel.isHidden = !busy
        bar.doubleValue = fraction
        status.stringValue = text
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(label).sql"
        panel.allowedContentTypes = [.init(filenameExtension: "sql") ?? .plainText]
        let text = preview.text
        panel.beginSheetModal(for: window) { r in
            guard r == .OK, let url = panel.url else { return }
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private func close() {
        task?.cancel()
        parent?.endSheet(window)
    }
}
