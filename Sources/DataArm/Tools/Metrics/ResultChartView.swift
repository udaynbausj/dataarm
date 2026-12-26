import AppKit
import DataArmCore

extension Notification.Name {
    /// Posted after a board was changed from outside the Metrics tab (Add to Metrics Board).
    static let dataArmMetricsBoardsChanged = Notification.Name("dataarm.metricsBoardsChanged")
}

/// Lets the user pick a widget kind and which result columns feed it, and draws the result that way with the
/// same code the Metrics board uses. The query tab embeds one as its "Chart" view.
///
///     let chart = ResultChartView()
///     chart.setResult(columns: result.columns, rows: result.rows)   // call again for each new result
///     chart.onChange = { kind, mapping in /* remember them if you like */ }
@MainActor
final class ResultChartView: NSView {
    private(set) var kind: WidgetKind
    private(set) var mapping = WidgetMapping()
    var onChange: ((WidgetKind, WidgetMapping) -> Void)?

    private var columns: [ResultColumn] = []
    private var rows: [Row] = []
    private let kindControl = NSSegmentedControl(labels: ["Bar", "Line", "Pie", "Number", "Table"],
                                                 trackingMode: .selectOne, target: nil, action: nil)
    private let xPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let yButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private let xLabel = NSTextField(labelWithString: "")
    private let yLabel = NSTextField(labelWithString: "")
    private let content = WidgetContentView()
    private let controls = NSStackView()
    private let kinds: [WidgetKind] = [.bar, .line, .pie, .scoreboard, .table]

    init(kind: WidgetKind = .bar) {
        self.kind = kind
        super.init(frame: .zero)
        kindControl.segmentStyle = .rounded
        kindControl.target = self
        kindControl.action = #selector(kindPicked)
        kindControl.selectedSegment = kinds.firstIndex(of: kind) ?? 0
        for l in [xLabel, yLabel] { l.font = .systemFont(ofSize: 11); l.textColor = .secondaryLabelColor }
        for p in [xPopup, yButton] { p.controlSize = .small }
        xPopup.target = self
        xPopup.action = #selector(mappingPicked)
        let spacer = NSView()
        controls.setViews([kindControl, spacer, xLabel, xPopup, yLabel, yButton], in: .leading)
        controls.orientation = .horizontal
        controls.spacing = 8
        controls.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        controls.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(controls)
        addSubview(content)
        NSLayoutConstraint.activate([
            controls.topAnchor.constraint(equalTo: topAnchor), controls.leadingAnchor.constraint(equalTo: leadingAnchor),
            controls.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: controls.bottomAnchor), content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Shows a new result. Columns the current mapping still has are kept; the rest are picked for you.
    func setResult(columns: [ResultColumn], rows: [Row]) {
        self.columns = columns
        self.rows = rows
        fixMapping(keeping: mapping)
        refill()
        redraw()
    }

    func setKind(_ kind: WidgetKind) {
        self.kind = kind
        kindControl.selectedSegment = kinds.firstIndex(of: kind) ?? 0
        mapping = WidgetMapping()
        fixMapping(keeping: mapping)
        refill()
        redraw()
    }

    private func fixMapping(keeping old: WidgetMapping) {
        let pick = WidgetMapping.autoPick(kind: kind, columns: columns)
        func ok(_ n: String?) -> String? { n.flatMap { name in columns.contains { $0.name == name } ? name : nil } }
        var m = WidgetMapping()
        m.x = ok(old.x) ?? pick.x
        m.y = old.y.filter { ok($0) != nil }
        if m.y.isEmpty { m.y = pick.y }
        m.label = ok(old.label) ?? pick.label
        m.value = ok(old.value) ?? pick.value
        m.score = ok(old.score) ?? pick.score
        m.detail = ok(old.detail) ?? pick.detail
        mapping = m
    }

    private func refill() {
        let two = kind == .bar || kind == .line || kind == .pie || kind == .scoreboard
        xLabel.isHidden = !two
        xPopup.isHidden = !two
        yLabel.isHidden = !(kind == .bar || kind == .line || kind == .pie)
        yButton.isHidden = yLabel.isHidden
        switch kind {
        case .bar, .line: xLabel.stringValue = "X"; yLabel.stringValue = "Y"
        case .pie: xLabel.stringValue = "Label"; yLabel.stringValue = "Value"
        case .scoreboard: xLabel.stringValue = "Number"
        case .table: break
        }
        let current: String?
        switch kind {
        case .pie: current = mapping.label
        case .scoreboard: current = mapping.score
        default: current = mapping.x
        }
        xPopup.removeAllItems()
        for c in columns { xPopup.addItem(withTitle: c.name) }
        if let current { xPopup.selectItem(withTitle: current) }
        let menu = NSMenu()
        let selected = kind == .pie ? [mapping.value].compactMap { $0 } : mapping.y
        menu.addItem(NSMenuItem(title: selected.isEmpty ? "Choose" : selected.joined(separator: ", "), action: nil, keyEquivalent: ""))
        for c in columns {
            let item = NSMenuItem(title: c.name, action: #selector(yPicked(_:)), keyEquivalent: "")
            item.target = self
            item.state = selected.contains(c.name) ? .on : .off
            menu.addItem(item)
        }
        yButton.menu = menu
    }

    private func redraw() {
        content.show(kind: kind, columns: columns, rows: rows, mapping: mapping)
        onChange?(kind, mapping)
    }

    @objc private func kindPicked() {
        kind = kinds[max(kindControl.selectedSegment, 0)]
        mapping = WidgetMapping()
        fixMapping(keeping: mapping)
        refill()
        redraw()
    }

    @objc private func mappingPicked() {
        guard let title = xPopup.titleOfSelectedItem else { return }
        switch kind {
        case .pie: mapping.label = title
        case .scoreboard: mapping.score = title
        default: mapping.x = title
        }
        redraw()
    }

    @objc private func yPicked(_ item: NSMenuItem) {
        if kind == .pie {
            mapping.value = item.title
        } else {
            var y = mapping.y
            if let i = y.firstIndex(of: item.title) { y.remove(at: i) } else { y.append(item.title) }
            mapping.y = columns.map(\.name).filter { y.contains($0) }
        }
        refill()
        redraw()
    }
}

/// "Add to Metrics Board" for a query: opens a small popover that runs the statement once, lets the user pick a
/// board (or make one), the widget kind and its columns, and adds the widget.
///
///     MetricsQuickAdd.addWidget(sql: statement, title: "Orders per day", context: context, relativeTo: addButton)
@MainActor
enum MetricsQuickAdd {
    private static var live: QuickAddController?

    static func addWidget(sql: String, title: String, context: WorkspaceContext, relativeTo anchor: NSView? = nil) {
        guard let view = anchor ?? NSApp.keyWindow?.contentView else { return }
        live?.close()
        let c = QuickAddController(sql: sql, title: title, context: context)
        live = c
        c.show(relativeTo: view)
    }
}

@MainActor
private final class QuickAddController: NSObject, NSPopoverDelegate {
    private let sql: String
    private let context: WorkspaceContext
    private let popover = NSPopover()
    private let boardPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let titleField = NSTextField()
    private let chart = ResultChartView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let addButton = NSButton(title: "Add", target: nil, action: nil)
    private var boards: [MetricsBoard] = []
    private var connection: QueryConnection?
    private var loaded = false

    init(sql: String, title: String, context: WorkspaceContext) {
        self.sql = sql
        self.context = context
        super.init()
        titleField.stringValue = title
        titleField.placeholderString = "Widget title"
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        addButton.bezelStyle = .rounded
        addButton.keyEquivalent = "\r"
        addButton.target = self
        addButton.action = #selector(add)
        addButton.isEnabled = false
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        boardPopup.target = self
        boardPopup.action = #selector(boardChanged)

        let boardLabel = NSTextField(labelWithString: "Board")
        boardLabel.textColor = .secondaryLabelColor
        let titleLabel = NSTextField(labelWithString: "Title")
        titleLabel.textColor = .secondaryLabelColor
        let grid = NSGridView(views: [[boardLabel, boardPopup], [titleLabel, titleField]])
        grid.rowSpacing = 8
        grid.columnSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        chart.translatesAutoresizingMaskIntoConstraints = false
        let spacer = NSView()
        let buttons = NSStackView(views: [status, spacer, cancel, addButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        let stack = NSStackView(views: [grid, chart, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 12, right: 14)
        let vc = NSViewController()
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 560, height: 430))
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor), stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor), stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            chart.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28),
            chart.heightAnchor.constraint(equalToConstant: 270),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28),
            titleField.widthAnchor.constraint(greaterThanOrEqualToConstant: 280),
        ])
        vc.view = content
        popover.contentViewController = vc
        popover.behavior = .transient
        popover.delegate = self
    }

    func show(relativeTo view: NSView) {
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: .maxY)
        Task { await load() }
    }

    func close() { popover.performClose(nil) }

    func popoverDidClose(_ notification: Notification) {
        let c = connection
        connection = nil
        Task { await c?.close() }
    }

    private func load() async {
        do {
            let store = MetricsStores.store
            _ = try await store.load()
            boards = try await store.boards(for: context.profile.id)
        } catch { status.stringValue = error.dataArmMessage }
        boardPopup.removeAllItems()
        for b in boards { boardPopup.addItem(withTitle: b.name) }
        boardPopup.menu?.addItem(.separator())
        boardPopup.addItem(withTitle: "New board…")
        if boards.isEmpty { boardPopup.selectItem(at: boardPopup.numberOfItems - 1) }
        await runPreview()
    }

    @objc private func boardChanged() {
        Task { await runPreview() }
    }

    private func selectedBoard() -> MetricsBoard? {
        let i = boardPopup.indexOfSelectedItem
        return boards.indices.contains(i) ? boards[i] : nil
    }

    private func runPreview() async {
        status.textColor = .secondaryLabelColor
        status.stringValue = "Running…"
        do {
            let board = selectedBoard()
            let built = try WidgetQuery.build(sql: sql, inputs: board?.inputs ?? [], values: board?.defaultInputValues ?? [:],
                                              timeLimit: .seconds(20))
            if connection == nil { connection = try await context.session.makeQueryConnection() }
            let result = try await connection!.run(built, rowLimit: 2_000)
            chart.setResult(columns: result.columns, rows: result.rows)
            status.stringValue = "\(result.rows.count.formatted()) rows"
            addButton.isEnabled = true
        } catch {
            status.textColor = .systemRed
            status.stringValue = error.dataArmMessage
            addButton.isEnabled = false
        }
    }

    @objc private func cancel() { popover.performClose(nil) }

    @objc private func add() {
        addButton.isEnabled = false
        let title = titleField.stringValue.trimmingCharacters(in: .whitespaces)
        let isProduction = context.profile.environment == .production
        let widget = MetricsWidget(title: title.isEmpty ? "Untitled" : title, kind: chart.kind, sql: sql,
                                   refreshSeconds: isProduction ? 60 : 30, mapping: chart.mapping)
        let existing = selectedBoard()
        let profileID = context.profile.id
        Task {
            do {
                let store = MetricsStores.store
                var board = existing ?? MetricsBoard(name: "Metrics", connectionID: profileID)
                var w = widget
                let size = WidgetLayout.defaultSize(for: w.kind)
                w.layout = WidgetLayout(column: 0, row: board.nextFreeRow, width: size.width, height: size.height)
                board.widgets.append(w)
                if existing == nil { try await store.add(board) } else { try await store.update(board) }
                NotificationCenter.default.post(name: .dataArmMetricsBoardsChanged, object: nil)
                popover.performClose(nil)
            } catch {
                status.textColor = .systemRed
                status.stringValue = error.dataArmMessage
                addButton.isEnabled = true
            }
        }
    }
}
