import AppKit
import DataArmCore
import UniformTypeIdentifiers

/// One saved-state store for the running app. Follows `--store-dir`, so test runs never touch real files.
@MainActor
enum DiagramStores {
    static var directoryOverride: URL?

    static var store: DiagramStateStore {
        let dir = directoryOverride
            ?? AppServices.shared?.options.storeDirectory?.appendingPathComponent("diagrams", isDirectory: true)
            ?? ConnectionStore.defaultDirectory.appendingPathComponent("diagrams", isDirectory: true)
        return DiagramStateStore(directory: dir)
    }
}

/// Key equivalents that must work while focus is anywhere in the tab (⌘1 would otherwise switch tabs).
@MainActor
final class DiagramRootView: NSView {
    weak var tab: DiagramTab?
    override var isFlipped: Bool { true }
    override var clipsToBounds: Bool {
        get { true }
        set {}
    }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard e.modifierFlags.intersection([.command, .option, .control, .shift]).subtracting(.shift) == .command,
              let key = e.charactersIgnoringModifiers, let tab else { return super.performKeyEquivalent(with: e) }
        switch key {
        case "0": tab.fitAll()
        case "1": tab.actualSize()
        case "+", "=": tab.zoomIn()
        case "-", "_": tab.zoomOut()
        case "f": tab.focusSearch()
        default: return super.performKeyEquivalent(with: e)
        }
        return true
    }
}

@MainActor
final class DiagramTab: NSObject, WorkspaceTabContent, DiagramCanvasDelegate, NSSearchFieldDelegate, NSMenuItemValidation {
    let database: String
    private(set) var focusTable: String?
    private let context: WorkspaceContext
    private var scene: DiagramScene?
    private var fullModel: DiagramModel?
    private var loadTask: Task<Void, Never>?
    private var generation = 0

    private let root = DiagramRootView()
    private let canvas = DiagramCanvasView(frame: .zero)
    private let bar = NSView()
    private let zoomLabel = NSButton(title: "100%", target: nil, action: nil)
    private let search = NSSearchField()
    private let wholeButton = NSButton(title: "Show Whole Database", target: nil, action: nil)
    private let overlay = NSStackView()
    private let overlayLabel = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let retryButton = NSButton(title: "Retry", target: nil, action: nil)

    var tabTitle: String { "diagram: \(database) [\(context.profile.name)]" }
    var tabIcon: NSImage? { ShellTheme.symbol("point.3.connected.trianglepath.dotted", size: 12, description: "Diagram") }
    var hasUnsavedChanges: Bool { false }
    var view: NSView { root }

    private var stateKey: String { focusTable.map { "\(database)\u{1}focus:\($0)" } ?? database }

    init(context: WorkspaceContext, database: String, focus: String?) {
        self.context = context
        self.database = database
        focusTable = focus
        super.init()
        root.tab = self
        buildViews()
        reload()
    }

    func tabWillClose() async -> Bool { loadTask?.cancel(); return true }

    // MARK: Views

    private func buildViews() {
        canvas.delegate = self
        canvas.translatesAutoresizingMaskIntoConstraints = false
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.wantsLayer = true

        func symbolButton(_ name: String, _ tip: String, _ action: Selector) -> NSButton {
            let b = NSButton(image: ShellTheme.symbol(name, size: 13, description: tip) ?? NSImage(), target: self, action: action)
            b.isBordered = false
            b.contentTintColor = Theme.Colors.toolbarIcon
            b.toolTip = tip
            b.setAccessibilityLabel(tip)
            return b
        }
        func menuButton(_ name: String, _ tip: String, _ build: @escaping () -> NSMenu) -> NSButton {
            let b = MenuPopButton(image: ShellTheme.symbol(name, size: 13, description: tip) ?? NSImage(), build: build)
            b.isBordered = false
            b.contentTintColor = Theme.Colors.toolbarIcon
            b.toolTip = tip
            b.setAccessibilityLabel(tip)
            return b
        }
        zoomLabel.isBordered = false
        zoomLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        zoomLabel.target = self
        zoomLabel.action = #selector(actualSizeAction(_:))
        zoomLabel.toolTip = "Actual size (⌘1)"
        search.placeholderString = "Find table"
        search.controlSize = .small
        search.delegate = self
        search.sendsSearchStringImmediately = true
        search.target = self
        search.action = #selector(searchChanged(_:))
        wholeButton.bezelStyle = .rounded
        wholeButton.controlSize = .small
        wholeButton.target = self
        wholeButton.action = #selector(showWholeAction(_:))
        wholeButton.isHidden = focusTable == nil

        let sep = { () -> NSView in let v = NSBox(); (v as! NSBox).boxType = .separator; v.widthAnchor.constraint(equalToConstant: 1).isActive = true; v.heightAnchor.constraint(equalToConstant: 16).isActive = true; return v }
        let items: [NSView] = [
            symbolButton("minus.magnifyingglass", "Zoom Out (⌘−)", #selector(zoomOutAction(_:))), zoomLabel,
            symbolButton("plus.magnifyingglass", "Zoom In (⌘+)", #selector(zoomInAction(_:))), sep(),
            symbolButton("arrow.up.left.and.down.right.magnifyingglass", "Fit All (⌘0)", #selector(fitAction(_:))),
            symbolButton("square.grid.3x3.topleft.filled", "Layout Again", #selector(layoutAgainAction(_:))), sep(),
            menuButton("eye", "Show") { [weak self] in self?.makeShowMenu() ?? NSMenu() },
            menuButton("link", "Links: declared, guessed and manual") { [weak self] in self?.makeLinksMenu() ?? NSMenu() },
            menuButton("square.and.arrow.up", "Export") { [weak self] in self?.makeExportMenu() ?? NSMenu() }, sep(),
            wholeButton,
        ]
        let left = NSStackView(views: items)
        left.orientation = .horizontal
        left.spacing = 6
        left.translatesAutoresizingMaskIntoConstraints = false
        search.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(left)
        bar.addSubview(search)
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(line)

        overlay.orientation = .vertical
        overlay.spacing = 10
        overlay.alignment = .centerX
        overlay.translatesAutoresizingMaskIntoConstraints = false
        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.isIndeterminate = true
        overlayLabel.alignment = .center
        overlayLabel.font = .systemFont(ofSize: 13)
        overlayLabel.textColor = .secondaryLabelColor
        overlayLabel.maximumNumberOfLines = 6
        retryButton.bezelStyle = .rounded
        retryButton.target = self
        retryButton.action = #selector(retry(_:))
        for v in [spinner, overlayLabel, retryButton] as [NSView] { overlay.addArrangedSubview(v) }
        overlay.isHidden = true

        root.addSubview(canvas)
        root.addSubview(bar)
        root.addSubview(overlay)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: root.topAnchor), bar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor), bar.heightAnchor.constraint(equalToConstant: 34),
            left.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10), left.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            search.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10), search.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            search.widthAnchor.constraint(equalToConstant: 200),
            line.leadingAnchor.constraint(equalTo: bar.leadingAnchor), line.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            canvas.topAnchor.constraint(equalTo: bar.bottomAnchor), canvas.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: root.trailingAnchor), canvas.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            overlay.centerXAnchor.constraint(equalTo: canvas.centerXAnchor), overlay.centerYAnchor.constraint(equalTo: canvas.centerYAnchor),
            overlay.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
        ])
    }

    // MARK: Loading

    @objc func refresh(_ sender: Any?) { reload() }
    @objc private func retry(_ sender: Any?) { reload() }

    func reload() {
        loadTask?.cancel()
        generation += 1
        let mine = generation
        let session = context.session, db = database
        showOverlay("Reading tables…", spinning: true, retry: false, delay: true)
        loadTask = Task { [weak self] in
            do {
                let model = try await DiagramModel.load(session: session, database: db) { count in
                    Task { @MainActor in
                        if let self, self.generation == mine { self.overlayLabel.stringValue = "Reading \(count) tables…" }
                    }
                }
                guard let self, self.generation == mine, !Task.isCancelled else { return }
                self.finishLoad(model)
            } catch {
                guard let self, self.generation == mine, !Task.isCancelled else { return }
                self.showOverlay((error as? DataArmError)?.message ?? error.localizedDescription, spinning: false, retry: true)
            }
        }
    }

    private func finishLoad(_ full: DiagramModel) {
        fullModel = full
        overlayTask?.cancel()
        let model = focusTable.map { full.neighbourhood(of: $0) } ?? full
        let saved = DiagramStores.store.load(connection: context.profile.id, database: stateKey)
        let firstTime = scene == nil
        if let scene {
            scene.replace(model: model)
        } else {
            scene = DiagramScene(model: model, state: saved)
            canvas.scene = scene
            canvas.showsMinimap = saved.showMinimap
        }
        if model.tables.isEmpty {
            showOverlay("No tables in \(database).", spinning: false, retry: false)
        } else {
            overlay.isHidden = true
        }
        saveState()
        canvas.needsDisplay = true
        if firstTime {
            root.layoutSubtreeIfNeeded()
            canvas.fit(animated: false)
        }
        updateStatus()
        context.contentDidChange(self)
        viewChanged()
    }

    private func updateStatus() {
        guard let scene else { return }
        let declared = scene.model.relations.count
        var text = "\(scene.model.tables.count) tables · \(declared) foreign key\(declared == 1 ? "" : "s") · \(scene.guessedCount) guessed link\(scene.guessedCount == 1 ? "" : "s")"
        let own = scene.relations.filter { $0.source == .manual }.count + scene.relations.filter { if case .confirmed = $0.source { return true }; return false }.count
        if own > 0 { text += " · \(own) confirmed or manual" }
        context.setStatusMessage(text)
    }

    /// Something about the links changed: save, redraw, refresh the status text. Boxes stay where they are.
    private func linksChanged() {
        saveState()
        updateStatus()
        canvas.needsDisplay = true
    }

    // MARK: Links

    private func legendItems() -> [NSMenuItem] {
        let rows = [("Solid line: declared foreign key", nil as NSColor?), ("Dashed, light: guessed from names", DiagramVirtualStyle.color.withAlphaComponent(0.72)),
                    ("Dashed: confirmed or drawn by hand", DiagramVirtualStyle.color)]
        return rows.map { title, color in
            let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            i.isEnabled = false
            let a = NSMutableAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 12), .foregroundColor: color ?? NSColor.secondaryLabelColor])
            i.attributedTitle = a
            return i
        }
    }

    private func makeLinksMenu() -> NSMenu {
        let m = NSMenu(title: "Links")
        guard let scene else { return m }
        func toggle(_ title: String, _ on: Bool, _ h: @escaping (DiagramScene) -> Void) -> NSMenuItem {
            let i = ClosureItem(title) { [weak self] in guard let self, let s = self.scene else { return }; h(s); s.linkChanged(); self.linksChanged() }
            i.state = on ? .on : .off
            return i
        }
        m.addItem(toggle("Declared Foreign Keys", scene.state.showDeclared) { $0.state.showDeclared.toggle() })
        let guessed = NSMenu(title: "Guessed Links")
        for level in GuessLevel.allCases { guessed.addItem(toggle(level.title, scene.state.guessLevel == level) { $0.state.guessLevel = level }) }
        let g = NSMenuItem(title: "Guessed Links", action: nil, keyEquivalent: "")
        g.submenu = guessed
        m.addItem(g)
        m.addItem(toggle("Manual and Confirmed Links", scene.state.showManual) { $0.state.showManual.toggle() })
        m.addItem(.separator())
        m.addItem(ClosureItem("Review Guessed Links…") { [weak self] in self?.reviewLinks() })
        m.addItem(.separator())
        for i in legendItems() { m.addItem(i) }
        let hint = NSMenuItem(title: "Drag from the icon left of a column to link it", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        m.addItem(hint)
        return m
    }

    private var sheet: DiagramLinksSheet?
    func reviewLinks() {
        guard let scene, let window = root.window else { return }
        let s = DiagramLinksSheet(scene: scene) { [weak self] in self?.linksChanged() }
        sheet = s
        window.beginSheet(s.panel) { [weak self] _ in self?.sheet = nil }
    }

    func canvas(_ canvas: DiagramCanvasView, menuForRelation index: Int) -> NSMenu? {
        guard let scene, index < scene.relations.count else { return nil }
        let r = scene.relations[index]
        let m = NSMenu()
        func copy(_ text: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
        switch r.source {
        case .declared:
            m.addItem(ClosureItem("Copy JOIN") { copy(VirtualKeys.joinStatement(r)) })
            return m
        case .guessed:
            m.addItem(ClosureItem("Confirm Link") { [weak self] in self?.scene?.confirm(r); self?.linksChanged() })
            m.addItem(ClosureItem("Reject Link (never suggest again)") { [weak self] in self?.scene?.reject(r); self?.linksChanged() })
        case .confirmed:
            m.addItem(ClosureItem("Remove Link") { [weak self] in self?.scene?.remove(r); self?.linksChanged() })
        case .manual:
            m.addItem(ClosureItem("Remove Link") { [weak self] in self?.scene?.remove(r); self?.linksChanged() })
        }
        m.addItem(.separator())
        m.addItem(ClosureItem("Copy as ALTER TABLE … ADD FOREIGN KEY") { [database] in copy(VirtualKeys.alterStatement(r, database: database)) })
        m.addItem(ClosureItem("Copy JOIN") { copy(VirtualKeys.joinStatement(r)) })
        return m
    }

    func canvas(_ canvas: DiagramCanvasView, createLinkFrom from: (table: String, column: String), to: (table: String, column: String)) -> String? {
        guard let scene, let ft = scene.tableByName[from.table], let tt = scene.tableByName[to.table],
              let fc = ft.columns.first(where: { $0.name == from.column }), let tc = tt.columns.first(where: { $0.name == to.column }) else { return "Unknown column" }
        guard VirtualKeys.typesFit(fc.type, tc.type) else { return "Types do not fit: \(fc.type) and \(tc.type)" }
        scene.addManual(from: from, to: to)
        linksChanged()
        return nil
    }

    /// Keyboard route to a manual link: pick the target table and column in a small dialog.
    private func addLink(from table: String, column: String) {
        guard let scene, let window = root.window else { return }
        let tablePop = NSPopUpButton(frame: NSRect(x: 0, y: 30, width: 280, height: 24))
        let colPop = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        let names = scene.tables.map(\.name).sorted()
        tablePop.addItems(withTitles: names)
        func fill() {
            colPop.removeAllItems()
            let cols = scene.tableByName[tablePop.titleOfSelectedItem ?? ""]?.columns ?? []
            colPop.addItems(withTitles: cols.map(\.name))
            if let pk = cols.first(where: \.isPrimaryKey) { colPop.selectItem(withTitle: pk.name) }
        }
        let fillHandler = ClosureTarget { fill() }
        tablePop.target = fillHandler; tablePop.action = #selector(ClosureTarget.fire)
        fill()
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 56))
        box.addSubview(tablePop); box.addSubview(colPop)
        let alert = NSAlert()
        alert.messageText = "Link \(table).\(column) to…"
        alert.informativeText = "Saved in DataArm only; your database is not changed."
        alert.accessoryView = box
        alert.addButton(withTitle: "Add Link")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] r in
            _ = fillHandler
            guard r == .alertFirstButtonReturn, let self, let t = tablePop.titleOfSelectedItem, let c = colPop.titleOfSelectedItem else { return }
            if let why = self.canvas(self.canvas, createLinkFrom: (table, column), to: (t, c)) {
                let a = NSAlert(); a.messageText = why; a.beginSheetModal(for: window)
            }
        }
    }

    private var overlayTask: Task<Void, Never>?
    private func showOverlay(_ text: String, spinning: Bool, retry: Bool, delay: Bool = false) {
        overlayTask?.cancel()
        overlayLabel.stringValue = text
        retryButton.isHidden = !retry
        spinner.isHidden = !spinning
        if spinning { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        if delay, scene == nil {
            overlay.isHidden = true
            overlayTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                if !Task.isCancelled { self?.overlay.isHidden = false }
            }
        } else {
            overlay.isHidden = false
        }
    }

    // MARK: Focus (one table and its neighbours) and the whole database

    func show(focus: String?) {
        guard focus != focusTable else { return }
        focusTable = focus
        wholeButton.isHidden = focus == nil
        scene = nil
        canvas.scene = nil
        if let full = fullModel { finishLoad(full) } else { reload() }
        context.contentDidChange(self)
    }

    @objc private func showWholeAction(_ sender: Any?) { show(focus: nil) }

    // MARK: Toolbar actions

    func fitAll() { canvas.fit() }
    func actualSize() { canvas.zoomTo(1) }
    func zoomIn() { canvas.zoom(by: 1.25) }
    func zoomOut() { canvas.zoom(by: 0.8) }
    func focusSearch() { root.window?.makeFirstResponder(search) }

    @objc private func fitAction(_ sender: Any?) { fitAll() }
    @objc private func actualSizeAction(_ sender: Any?) { actualSize() }
    @objc private func zoomInAction(_ sender: Any?) { zoomIn() }
    @objc private func zoomOutAction(_ sender: Any?) { zoomOut() }
    @objc private func layoutAgainAction(_ sender: Any?) { layoutAgain() }

    func layoutAgain() {
        guard let scene else { return }
        scene.rebuild(relayout: true)
        saveState()
        canvas.fit()
    }

    private func saveState() {
        guard let scene else { return }
        DiagramStores.store.save(scene.state, connection: context.profile.id, database: stateKey)
    }

    // MARK: Search

    @objc private func searchChanged(_ sender: NSSearchField) { findTable(sender.stringValue) }
    func controlTextDidChange(_ obj: Notification) { findTable(search.stringValue) }

    @discardableResult
    func findTable(_ text: String) -> String? {
        let q = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard let scene, !q.isEmpty else { return nil }
        let names = scene.tables.map(\.name)
        guard let hit = names.first(where: { $0.lowercased().hasPrefix(q) }) ?? names.first(where: { $0.lowercased().contains(q) }),
              let r = scene.rect(of: hit) else { return nil }
        scene.selection = [hit]
        canvas.center(on: r, scale: max(canvas.scale, 0.8))
        canvas.flash(hit)
        return hit
    }

    // MARK: Menus

    private func makeShowMenu() -> NSMenu {
        let m = NSMenu(title: "Show")
        guard let scene else { return m }
        func item(_ title: String, on: Bool, _ h: @escaping (DiagramScene) -> Void) -> NSMenuItem {
            let i = ClosureItem(title) { [weak self] in
                guard let self, let s = self.scene else { return }
                h(s)
                self.optionsChanged()
            }
            i.state = on ? .on : .off
            return i
        }
        let cols = NSMenu(title: "Columns")
        for (title, mode) in [("All", DiagramColumnMode.all), ("Keys Only", .keysOnly), ("None", .none)] {
            cols.addItem(item(title, on: scene.state.columnMode == mode) { $0.state.columnMode = mode; $0.changeStyle(); $0.rebuild(relayout: true) })
        }
        let c = NSMenuItem(title: "Columns", action: nil, keyEquivalent: "")
        c.submenu = cols
        m.addItem(c)
        m.addItem(item("Comments", on: scene.state.showComments) { $0.state.showComments.toggle(); $0.changeStyle(); $0.rebuild(relayout: true) })
        m.addItem(item("Views", on: scene.state.showViews) { $0.state.showViews.toggle(); $0.rebuild(relayout: false, keeping: $0.origins) })
        m.addItem(item("Unrelated Tables", on: scene.state.showUnrelated) { $0.state.showUnrelated.toggle(); $0.rebuild(relayout: false, keeping: $0.origins) })
        let styles = NSMenuItem(title: "Link Styles", action: nil, keyEquivalent: "")
        let sm = NSMenu(title: "Link Styles")
        for i in legendItems() { sm.addItem(i) }
        styles.submenu = sm
        m.addItem(styles)
        m.addItem(.separator())
        m.addItem(item("Minimap", on: scene.state.showMinimap) { [weak self] s in s.state.showMinimap.toggle(); self?.canvas.showsMinimap = s.state.showMinimap })
        m.addItem(.separator())
        let hidden = scene.state.hidden.sorted()
        let h = NSMenuItem(title: "Show Hidden Tables…", action: nil, keyEquivalent: "")
        let hm = NSMenu(title: "Hidden")
        if hidden.isEmpty {
            let none = NSMenuItem(title: "No hidden tables", action: nil, keyEquivalent: "")
            none.isEnabled = false
            hm.addItem(none)
        } else {
            hm.addItem(item("Show All", on: false) { $0.state.hidden = []; $0.rebuild(relayout: false, keeping: $0.origins) })
            hm.addItem(.separator())
            for name in hidden {
                hm.addItem(item(name, on: false) { $0.state.hidden.remove(name); $0.rebuild(relayout: false, keeping: $0.origins) })
            }
        }
        h.submenu = hm
        h.isEnabled = !hidden.isEmpty
        m.addItem(h)
        return m
    }

    private func optionsChanged() {
        saveState()
        canvas.needsDisplay = true
        if scene?.tables.isEmpty == false { overlay.isHidden = true }
        if scene?.state.columnMode != nil { canvas.fit() }
    }

    private func makeExportMenu() -> NSMenu {
        let m = NSMenu(title: "Export")
        m.addItem(ClosureItem("PNG…") { [weak self] in self?.export(.png) })
        m.addItem(ClosureItem("PDF…") { [weak self] in self?.export(.pdf) })
        m.addItem(.separator())
        m.addItem(ClosureItem("Copy Image") { [weak self] in self?.copyImage() })
        return m
    }

    func canvas(_ canvas: DiagramCanvasView, menuFor tables: [String], column: String?) -> NSMenu? {
        let m = NSMenu()
        if let first = tables.first, let scene {
            let multi = tables.count > 1
            _ = scene
            m.addItem(ClosureItem("Edit Data") { [weak self] in
                guard let self else { return }
                for n in tables { self.context.openTable(self.summary(n), inNewTab: false) }
            })
            let s = ClosureItem("Structure") { [weak self] in
                guard let self else { return }
                for n in tables { self.context.showStructure(of: self.summary(n)) }
            }
            m.addItem(s)
            if !multi, let column {
                m.addItem(.separator())
                m.addItem(ClosureItem("Add Link from \(column)…") { [weak self] in self?.addLink(from: first, column: column) })
            }
            m.addItem(.separator())
            m.addItem(ClosureItem(multi ? "Copy Names" : "Copy Name") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(tables.joined(separator: "\n"), forType: .string)
            })
            m.addItem(ClosureItem("Hide from Diagram") { [weak self] in
                self?.scene?.hide(Set(tables))
                self?.optionsChanged()
            })
        } else {
            m.addItem(ClosureItem("Fit") { [weak self] in self?.fitAll() })
            m.addItem(ClosureItem("Layout Again") { [weak self] in self?.layoutAgain() })
            m.addItem(.separator())
            for item in makeShowMenu().items { m.addItem(item.copy() as? NSMenuItem ?? item) }
        }
        return m
    }

    private func summary(_ name: String) -> TableSummary {
        let t = scene?.tableByName[name]
        return TableSummary(database: database, name: name, kind: t?.kind ?? .table, comment: t?.comment ?? "")
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool { true }

    // MARK: DiagramCanvasDelegate

    func canvas(_ canvas: DiagramCanvasView, openTable name: String) { context.openTable(summary(name), inNewTab: false) }
    func canvasDidMoveBoxes(_ canvas: DiagramCanvasView) { saveState() }
    func canvasViewChanged(_ canvas: DiagramCanvasView) { viewChanged() }

    private func viewChanged() {
        zoomLabel.title = "\(Int((canvas.scale * 100).rounded()))%"
    }

    // MARK: Export

    enum ExportKind { case png, pdf }

    private func export(_ kind: ExportKind) {
        guard scene != nil, let window = root.window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(database).\(kind == .png ? "png" : "pdf")"
        panel.allowedContentTypes = [kind == .png ? .png : .pdf]
        panel.beginSheetModal(for: window) { [weak self] r in
            guard r == .OK, let url = panel.url, let self else { return }
            let data = kind == .png ? self.pngData() : self.pdfData()
            try? data?.write(to: url)
        }
    }

    private var isDark: Bool { canvas.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

    func pngData() -> Data? {
        guard let scene else { return nil }
        return DiagramExporter.png(scene: scene, scale: canvas.scale * 2, appearance: canvas.effectiveAppearance)
    }

    func pdfData() -> Data? {
        guard let scene else { return nil }
        return DiagramExporter.pdf(scene: scene, appearance: canvas.effectiveAppearance)
    }

    func copyImage() {
        guard let data = pngData(), let image = NSImage(data: data) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
    }

    // MARK: Test access

    var testScene: DiagramScene? { scene }
    var testCanvas: DiagramCanvasView { canvas }
    var isLoaded: Bool { scene != nil && overlay.isHidden }
    var overlayText: String? { overlay.isHidden ? nil : overlayLabel.stringValue }
    func testUpdateStatus() { updateStatus() }
    func testSetState(_ edit: (DiagramScene) -> Void) { if let scene { edit(scene); optionsChanged() } }
}

/// Lets a control call a closure (a popup's target must be an object).
@MainActor
final class ClosureTarget: NSObject {
    private let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func fire() { handler() }
}

/// A menu item that runs a closure.
@MainActor
final class ClosureItem: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
    override func copy(with zone: NSZone? = nil) -> Any {
        let c = ClosureItem(title, handler: handler)
        c.state = state
        c.submenu = submenu?.copy() as? NSMenu
        c.isEnabled = isEnabled
        return c
    }
}

/// A button that pops a menu below itself when pressed.
@MainActor
final class MenuPopButton: NSButton {
    private let build: () -> NSMenu
    init(image: NSImage, build: @escaping () -> NSMenu) {
        self.build = build
        super.init(frame: .zero)
        self.image = image
        target = self
        action = #selector(pop)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func pop() {
        build().popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.maxY + 4), in: self)
    }
}

/// Pictures of the whole diagram, drawn without the box cache so PDF text stays vector.
@MainActor
enum DiagramExporter {
    static func png(scene: DiagramScene, scale: CGFloat, appearance: NSAppearance) -> Data? {
        let world = scene.contentBounds.insetBy(dx: -30, dy: -30)
        guard !world.isNull, world.width > 0 else { return nil }
        let s = min(scale, 16000 / max(world.width, world.height))
        let w = Int((world.width * s).rounded(.up)), h = Int((world.height * s).rounded(.up))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        render(scene: scene, ctx: ctx, size: CGSize(width: w, height: h), scale: s, origin: world.origin, appearance: appearance)
        guard let cg = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
    }

    static func pdf(scene: DiagramScene, appearance: NSAppearance) -> Data? {
        let world = scene.contentBounds.insetBy(dx: -30, dy: -30)
        guard !world.isNull, world.width > 0 else { return nil }
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: world.width, height: world.height)
        guard let consumer = CGDataConsumer(data: data), let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else { return nil }
        ctx.beginPDFPage(nil)
        ctx.translateBy(x: 0, y: world.height)
        ctx.scaleBy(x: 1, y: -1)
        render(scene: scene, ctx: ctx, size: world.size, scale: 1, origin: world.origin, appearance: appearance)
        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }

    private static func render(scene: DiagramScene, ctx: CGContext, size: CGSize, scale: CGFloat, origin: CGPoint,
                               appearance: NSAppearance) {
        let saved = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        // Hover and selection are screen aids; leave them out of pictures.
        let (sel, ht, hr, hrow) = (scene.selection, scene.hoverTable, scene.hoverRelation, scene.hoverRow)
        scene.selection = []; scene.hoverTable = nil; scene.hoverRelation = nil; scene.hoverRow = nil
        appearance.performAsCurrentDrawingAppearance {
            DiagramRenderer.draw(scene: scene, ctx: ctx, area: CGRect(origin: .zero, size: size), scale: scale,
                                 offset: CGPoint(x: -origin.x * scale, y: -origin.y * scale), backing: 1, cache: nil,
                                 dark: dark, time: 0)
        }
        (scene.selection, scene.hoverTable, scene.hoverRelation, scene.hoverRow) = (sel, ht, hr, hrow)
        NSGraphicsContext.current = saved
    }
}

/// Where the workspace gets the diagram tab.
@MainActor
enum DiagramTabs {
    static func make(context: WorkspaceContext, database: String, focus: String?) -> DiagramTab {
        DiagramTab(context: context, database: database, focus: focus)
    }
}
