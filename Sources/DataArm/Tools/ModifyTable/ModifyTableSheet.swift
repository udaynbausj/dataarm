import AppKit
import DataArmCore
import SwiftUI

/// Which node the dialog opens on.
enum ModifyTableFocus: Equatable {
    case table
    case column(String)
    case index(String)
    case key(String)
}

/// What OK does on this connection: refuse (read-only), ask for the table's name (production), or run.
enum ModifyApplyGate: Equatable {
    case refuse(String)
    case confirmByTyping(word: String, message: String)
    case run

    static func decide(profile: ConnectionProfile, tableName: String, statements: [String], risks: [TableAlter.Risk]) -> ModifyApplyGate {
        if profile.readOnly { return .refuse("\(profile.name) is read-only, so nothing was changed.") }
        if statements.contains(where: { !StatementCheck.isReadOnly($0) }) == false { return .run }
        guard profile.environment == .production else { return .run }
        var text = "This is PRODUCTION (\(profile.name)). Type \(tableName) to confirm.\n\n"
        if statements.count > 1 {
            text += "MySQL cannot undo DDL: these \(statements.count) statements run one by one, and if one fails the ones before it stay done.\n\n"
        }
        text += statements.map { $0 + ";" }.joined(separator: "\n\n")
        if !risks.isEmpty { text += "\n\n" + risks.map { "⚠︎ " + $0.text }.joined(separator: "\n") }
        return .confirmByTyping(word: tableName, message: text)
    }
}

/// The Modify dialog (Modify Table… ⌘F6, Modify Column…, New ▸ Table…): a sheet on the workspace window.
@MainActor
final class ModifyTableSheet: NSWindowController, NSWindowDelegate {
    private static var open: [ModifyTableSheet] = []
    /// The dialog on screen, if any (debug flags and the self-test).
    static var current: ModifyTableSheet? { open.last }

    let model: ModifyTableModel
    private let live: LiveConnection
    private weak var workspace: WorkspaceWindowController?
    private let tree = ModifyTreeView()
    private let editor = SQLEditorView(frame: .zero)
    private let status = NSTextField(labelWithString: "")
    private let riskLabel = NSTextField(wrappingLabelWithString: "")
    private let previewBox = NSView()
    private let okButton = NSButton(title: "OK", target: nil, action: nil)
    private var previewHeight: NSLayoutConstraint!
    private let disclosure = NSButton()
    private var applying = false

    // MARK: Opening

    /// Opens the dialog on an existing table, after reading its full design. `focus` selects a node first.
    static func present(table: TableSummary, focus: ModifyTableFocus = .table, connection live: LiveConnection,
                        in workspace: WorkspaceWindowController) {
        Task { @MainActor in
            do {
                let design = try await live.session.schema.design(database: table.database, table: table.name)
                let sheet = ModifyTableSheet(design: design, live: live, workspace: workspace)
                sheet.focus(focus)
                sheet.show()
                await sheet.loadLists()
            } catch {
                live.context.setStatusMessage("Could not read \(table.name): \(error.dataArmMessage)")
                NSSound.beep()
            }
        }
    }

    /// New ▸ Table…: the same dialog on an empty design, with `CREATE TABLE` in the Preview.
    static func presentNew(database: String, connection live: LiveConnection, in workspace: WorkspaceWindowController) {
        let sheet = ModifyTableSheet(design: TableDesign.newTable(database: database), live: live, workspace: workspace)
        sheet.show()
        Task { await sheet.loadLists() }
    }

    init(design: TableDesign, live: LiveConnection, workspace: WorkspaceWindowController) {
        model = ModifyTableModel(original: design, connectionName: live.profile.name, readOnly: live.profile.readOnly)
        self.live = live
        self.workspace = workspace
        let window = ModifyWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 780),
                                  styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
        window.title = "Modify"
        window.minSize = NSSize(width: 760, height: 560)
        super.init(window: window)
        window.delegate = self
        window.onUndo = { [weak self] in self?.model.undo() }
        window.onRedo = { [weak self] in self?.model.redo() }
        build()
        model.onChange = { [weak self] in self?.refresh() }
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func show() {
        Self.open.append(self)
        guard let host = workspace?.window, let window else { return }
        host.beginSheet(window)
        window.makeFirstResponder(tree.outline)
    }

    private func close(_ code: NSApplication.ModalResponse) {
        guard let window else { return }
        window.sheetParent?.endSheet(window, returnCode: code)
        window.orderOut(nil)
        Self.open.removeAll { $0 === self }
    }

    func focus(_ f: ModifyTableFocus) {
        switch f {
        case .table: model.select(.table, remember: false)
        case .column(let n): if let c = model.design.column(named: n) { model.select(.column(c.id), remember: false) }
        case .index(let n), .key(let n):
            if let i = model.design.indexes.first(where: { $0.name == n }) {
                let inKeys: Bool = { if case .key = f { return true }; return false }()
                model.select(.index(i.id, inKeys: inKeys && i.isKey), remember: false)
            }
        }
        tree.reveal(model.selection)
    }

    /// Engines, collations and tables for the popups. Read on the control connection.
    private func loadLists() async {
        let schema = live.session.schema
        if let e = try? await schema.engines(), !e.isEmpty { model.engines = e }
        if let c = try? await schema.collations() { model.collations = c }
        if let t = try? await schema.tables(in: model.design.database) { model.tables = t.filter { $0.kind == .table }.map(\.name) }
        for f in model.design.foreignKeys { await loadTarget(f.referencedTable, database: f.referencedDatabase) }
    }

    private func loadTarget(_ table: String, database: String? = nil) async {
        guard !table.isEmpty, model.targetColumns[table] == nil else { return }
        if table == model.design.name {
            model.targetColumns[table] = model.design.columns.map { ($0.name, $0.type) }
            return
        }
        if let s = try? await live.session.schema.structure(database: database ?? model.design.database, table: table) {
            model.targetColumns[table] = s.columns.sorted { $0.position < $1.position }.map { ($0.name, $0.columnType) }
        }
    }

    // MARK: Layout

    private func build() {
        guard let content = window?.contentView else { return }
        content.wantsLayer = true

        // Left: toolbar over the tree.
        let toolbar = ModifyToolbar(model: model)
        toolbar.onAddMenu = { [weak self] button in self?.showAddMenu(from: button) }
        tree.model = model
        let left = NSStackView(views: [toolbar, tree])
        left.orientation = .vertical
        left.spacing = 0
        left.alignment = .leading
        for v in [toolbar, tree] { v.widthAnchor.constraint(equalTo: left.widthAnchor).isActive = true }
        let leftIsland = ModifyIsland(content: left)

        // Right: the selected node's chip over its form.
        let form = NSHostingView(rootView: ModifyTableForm(model: model, loadTarget: { [weak self] t in Task { await self?.loadTarget(t) } }))
        let chip = ModifyChip(model: model)
        let right = NSStackView(views: [chip, form])
        right.orientation = .vertical
        right.alignment = .leading
        right.spacing = 6
        right.edgeInsets = NSEdgeInsets(top: 8, left: 6, bottom: 0, right: 0)
        form.widthAnchor.constraint(equalTo: right.widthAnchor, constant: -6).isActive = true
        let rightIsland = ModifyIsland(content: right)

        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(leftIsland)
        split.addArrangedSubview(rightIsland)
        leftIsland.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
        let preferred = leftIsland.widthAnchor.constraint(equalToConstant: 380)
        preferred.priority = .init(200)
        preferred.isActive = true
        rightIsland.widthAnchor.constraint(greaterThanOrEqualToConstant: 380).isActive = true
        split.setHoldingPriority(.defaultHigh, forSubviewAt: 0)

        // Bottom: the Preview.
        disclosure.setButtonType(.pushOnPushOff)
        disclosure.bezelStyle = .disclosure
        disclosure.title = ""
        disclosure.state = .on
        disclosure.target = self
        disclosure.action = #selector(togglePreview)
        let previewTitle = NSTextField(labelWithString: "Preview")
        previewTitle.font = .systemFont(ofSize: 13, weight: .medium)
        let rule = NSBox()
        rule.boxType = .separator
        status.font = .systemFont(ofSize: 12)
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let copy = ModifyIconButton(symbol: "doc.on.doc", tip: "Copy the SQL") { [weak self] in
            guard let self else { return }
            WorkspaceWindowController.copyToPasteboard(self.model.previewSQL)
        }
        let console = ModifyIconButton(symbol: "arrow.up.forward.square", tip: "Open in Console (does not run it)") { [weak self] in self?.openInConsole() }
        let header = NSStackView(views: [disclosure, previewTitle, rule, status, copy, console])
        header.orientation = .horizontal
        header.spacing = 8
        header.alignment = .centerY
        rule.widthAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        rule.setContentHuggingPriority(.init(1), for: .horizontal)

        editor.isEditable = false
        editor.translatesAutoresizingMaskIntoConstraints = false
        riskLabel.font = .systemFont(ofSize: 12)
        riskLabel.textColor = ModifyTheme.amber
        riskLabel.translatesAutoresizingMaskIntoConstraints = false
        previewBox.translatesAutoresizingMaskIntoConstraints = false
        let editorIsland = ModifyIsland(content: editor, inset: 0)
        editorIsland.translatesAutoresizingMaskIntoConstraints = false
        previewBox.addSubview(editorIsland)
        previewBox.addSubview(riskLabel)
        NSLayoutConstraint.activate([
            editorIsland.topAnchor.constraint(equalTo: previewBox.topAnchor),
            editorIsland.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor),
            editorIsland.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor),
            riskLabel.topAnchor.constraint(equalTo: editorIsland.bottomAnchor, constant: 6),
            riskLabel.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor, constant: 4),
            riskLabel.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor, constant: -4),
            riskLabel.bottomAnchor.constraint(equalTo: previewBox.bottomAnchor),
        ])
        previewHeight = previewBox.heightAnchor.constraint(equalToConstant: 250)
        previewHeight.isActive = true

        // Buttons.
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel(_:)))
        cancel.keyEquivalent = "\u{1b}"
        okButton.target = self
        okButton.action = #selector(apply(_:))
        okButton.keyEquivalent = "\r"
        okButton.bezelColor = .controlAccentColor
        let mode = NSTextField(labelWithString: model.readOnly ? "View only · read-only connection" : "")
        mode.textColor = .secondaryLabelColor
        mode.font = .systemFont(ofSize: 12)
        let buttons = NSStackView(views: [mode, NSView(), cancel, okButton])
        buttons.orientation = .horizontal
        buttons.spacing = 10
        for b in [cancel, okButton] { b.widthAnchor.constraint(greaterThanOrEqualToConstant: 84).isActive = true }

        for v in [split, header, previewBox, buttons] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        let m: CGFloat = 12
        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: content.topAnchor, constant: m),
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: m),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -m),
            header.topAnchor.constraint(equalTo: split.bottomAnchor, constant: 10),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: m),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -m),
            previewBox.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6),
            previewBox.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: m),
            previewBox.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -m),
            buttons.topAnchor.constraint(equalTo: previewBox.bottomAnchor, constant: 12),
            buttons.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: m + 4),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -m),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -m),
        ])
    }

    @objc private func togglePreview() {
        let open = disclosure.state == .on
        previewBox.isHidden = !open
        previewHeight.constant = open ? 250 : 0
    }

    private func showAddMenu(from view: NSView) {
        if let k = model.defaultAddKind { model.add(k); return }
        let menu = NSMenu()
        for k in ModifyTableModel.AddKind.allCases {
            menu.addItem(MenuAction(k.rawValue) { [weak self] in self?.model.add(k) })
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 2), in: view)
    }

    // MARK: Refresh

    private func refresh() {
        tree.reload()
        if editor.text != model.previewSQL { editor.text = model.previewSQL }
        if model.readOnly && model.isNew {
            setStatus("Read-only connection", .secondaryLabelColor)
        } else if let failure = model.failure {
            setStatus(failure, .systemRed)
        } else if model.statements.isEmpty {
            setStatus("✓ No changes", .systemGreen)
        } else {
            setStatus(model.statements.count == 1 ? "1 statement" : "\(model.statements.count) statements", .secondaryLabelColor)
        }
        riskLabel.stringValue = model.risks.map { "⚠︎ " + $0.text }.joined(separator: "\n")
        riskLabel.isHidden = model.risks.isEmpty
        okButton.isEnabled = model.canApply && !applying
    }

    private func setStatus(_ s: String, _ color: NSColor) {
        status.stringValue = s
        status.textColor = color
        status.toolTip = s
    }

    // MARK: Buttons

    @objc func cancel(_ sender: Any?) {
        guard !model.readOnly, model.hasChanges, !model.statements.isEmpty || model.failure != nil, !model.isNew || model.design != model.original,
              let window else { close(.cancel); return }
        let a = NSAlert()
        a.messageText = "Discard your changes to \(model.design.name)?"
        a.informativeText = "Nothing has been sent to the server."
        a.addButton(withTitle: "Discard")
        a.addButton(withTitle: "Keep Editing")
        a.beginSheetModal(for: window) { [weak self] r in if r == .alertFirstButtonReturn { self?.close(.cancel) } }
    }

    @objc func apply(_ sender: Any?) {
        guard model.canApply, let window else { return }
        let gate = ModifyApplyGate.decide(profile: live.profile, tableName: model.original.originalName ?? model.design.name,
                                          statements: model.statements, risks: model.risks)
        switch gate {
        case .refuse(let m):
            let a = NSAlert()
            a.messageText = "Read-only connection"
            a.informativeText = m
            a.beginSheetModal(for: window)
        case .run:
            run()
        case .confirmByTyping(let word, let message):
            let a = ModifyTableSheet.productionConfirm(word: word, message: message, table: model.design.name)
            a.beginSheetModal(for: window) { [weak self] r in
                guard r == .alertFirstButtonReturn else { return }
                if (a.accessoryView as? NSTextField)?.stringValue != word { NSSound.beep(); return }
                self?.run()
            }
        }
    }

    /// The production confirm: the SQL and risks, and a field that must hold the table's name.
    static func productionConfirm(word: String, message: String, table: String) -> NSAlert {
        let a = NSAlert()
        a.alertStyle = .critical
        a.messageText = "Modify \(table) on production?"
        a.informativeText = message
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = word
        a.accessoryView = field
        a.window.initialFirstResponder = field
        let go = a.addButton(withTitle: "Modify")
        go.hasDestructiveAction = true
        a.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        return a
    }

    private func run() {
        applying = true
        refresh()
        let statements = model.statements
        let db = model.design.database
        let isNew = model.isNew
        Task { @MainActor in
            var report = TableAlterRunner.Report()
            do {
                let qc = try await live.session.makeQueryConnection(database: db)
                report = await TableAlterRunner.run(statements, on: qc, askedBy: .person)
                await qc.close()
            } catch {
                report.failed = statements.first
                report.error = error.dataArmMessage
                report.notRun = Array(statements.dropFirst())
            }
            applying = false
            await live.schema.refresh(db)
            if report.succeeded {
                let ms = Int((Double(report.duration.components.seconds) * 1000 + Double(report.duration.components.attoseconds) / 1e15).rounded())
                live.context.setStatusMessage("\(isNew ? "Table created" : "Table modified") · \(statements.count) statement\(statements.count == 1 ? "" : "s") · \(ms) ms")
                close(.OK)
            } else {
                showFailure(report)
            }
        }
    }

    private func showFailure(_ r: TableAlterRunner.Report) {
        guard let window else { return }
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = r.ran.isEmpty ? "The server refused the change" : "The change stopped part way"
        var text = (r.error ?? "") + "\n\n"
        for s in r.ran { text += "✓ ran: \(s);\n" }
        if let f = r.failed { text += "✗ failed: \(f);\n" }
        for s in r.notRun { text += "– not run: \(s);\n" }
        if !r.ran.isEmpty { text += "\nMySQL cannot undo DDL; the statements that ran stay done. The dialog closes so you can look at the table as it is now." }
        a.informativeText = text
        a.beginSheetModal(for: window) { [weak self] _ in
            if !r.ran.isEmpty { self?.close(.abort) } else { self?.refresh() }
        }
    }

    private func openInConsole() {
        QueryTabs.open(sql: model.previewSQL, database: model.design.database, context: live.context)
        close(.cancel)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { cancel(nil); return false }

    // MARK: Self-test access

    var previewText: String { editor.text }
    var okEnabled: Bool { okButton.isEnabled }
    var treeRowTitles: [String] { tree.rowTitles }
    func scrollTreeToBottom() { tree.outline.scrollRowToVisible(tree.outline.numberOfRows - 1) }
}

/// Takes ⌘Z / ⇧⌘Z for the dialog's own undo, so one step undoes one edit whichever field has focus.
@MainActor
final class ModifyWindow: NSWindow {
    var onUndo: (() -> Void)?
    var onRedo: (() -> Void)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.charactersIgnoringModifiers?.lowercased() == "z", mods.contains(.command) {
            makeFirstResponder(contentView)
            if mods.contains(.shift) { onRedo?() } else { onUndo?() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

extension WorkspaceWindowController {
    /// Modify Table… / Modify Column… from the tree or the Database menu.
    func presentModify(_ table: TableSummary, focus: ModifyTableFocus, connection id: UUID) {
        guard let l = live[id] else { NSSound.beep(); return }
        ModifyTableSheet.present(table: table, focus: focus, connection: l, in: self)
    }

    /// New ▸ Table… on a database.
    func presentNewTable(database: String, connection id: UUID) {
        guard let l = live[id] else { NSSound.beep(); return }
        ModifyTableSheet.presentNew(database: database, connection: l, in: self)
    }
}
