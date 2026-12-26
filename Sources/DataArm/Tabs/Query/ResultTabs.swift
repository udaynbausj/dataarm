import AppKit
import DataArmCore

/// What the strip over the results lists: Output first, then one tab per result set, like DataGrip.
enum ResultTab: Equatable {
    case output
    /// Index into the console's `items`.
    case item(Int)
}

/// What the console remembers about one result besides its rows. Kept next to `QueryTab.items`, same order.
struct ResultMeta: Equatable {
    /// Survives the next run of the console.
    var pinned = false
    /// The name the user typed; it wins over the generated one.
    var customTitle: String?
    /// The chart is on screen instead of the grid.
    var showsChart = false
}

enum ResultTabNaming {
    struct Entry: Equatable {
        var tab: ResultTab
        var title: String
        var pinned: Bool
    }

    /// `database.table` when every column of the result comes from the same single table, else nil.
    static func sourceTitle(of result: StatementResult) -> String? {
        let cols = result.columns
        guard !cols.isEmpty, cols.allSatisfy({ !$0.sourceTable.isEmpty }) else { return nil }
        let sources = Set(cols.map { "\($0.sourceDatabase)\u{0}\($0.sourceTable)" })
        guard sources.count == 1, let first = cols.first else { return nil }
        return first.sourceDatabase.isEmpty ? first.sourceTable : "\(first.sourceDatabase).\(first.sourceTable)"
    }

    /// The single source table of a result: where DDL and the table's structure come from.
    static func sourceTable(of result: StatementResult) -> (database: String, table: String)? {
        guard sourceTitle(of: result) != nil, let c = result.columns.first else { return nil }
        return (c.sourceDatabase, c.sourceTable)
    }

    /// Output, then one entry per result that returned rows. Statements without rows have no tab: they are in
    /// Output. A name the user typed wins, then `Plan` for Explain, then the table, else `Result 1`, `Result 2` …
    /// (only results with no table name use up a number).
    static func entries(for items: [QueryResultItem], meta: [ResultMeta] = []) -> [Entry] {
        var out = [Entry(tab: .output, title: "Output", pinned: false)]
        var n = 0
        for (i, item) in items.enumerated() {
            guard case .rows(let r) = item.outcome else { continue }
            let m = i < meta.count ? meta[i] : ResultMeta()
            let title: String
            if let named = m.customTitle ?? item.title ?? sourceTitle(of: r) {
                title = named
            } else {
                n += 1
                title = "Result \(n)"
            }
            out.append(Entry(tab: .item(i), title: title, pinned: m.pinned))
        }
        return out
    }
}

/// The tab strip: Output, then the results. The selected tab is an outlined pill; a result tab has a ✕ while it
/// is selected or under the pointer, and a pin when it is pinned. Right-click for the tab menu.
@MainActor
final class ResultTabsView: NSView, NSMenuDelegate {
    var onSelect: ((ResultTab) -> Void)?
    var onClose: ((ResultTab) -> Void)?
    var onTogglePin: ((ResultTab) -> Void)?
    var onCloseOthers: ((ResultTab) -> Void)?
    var onCloseUnpinned: (() -> Void)?
    var onRename: ((ResultTab) -> Void)?

    static let height: CGFloat = 30
    private let stack = NSStackView()
    private var buttons: [(ResultTab, ResultTabButton)] = []
    private var entries: [ResultTabNaming.Entry] = []
    private(set) var selected: ResultTab = .output
    var titles: [String] { entries.map(\.title) }
    var pinnedTitles: [String] { entries.filter(\.pinned).map(\.title) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        let fill = ColorView(Theme.Colors.islandBackground)
        fill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(fill)
        addSubview(stack)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            fill.leadingAnchor.constraint(equalTo: leadingAnchor), fill.trailingAnchor.constraint(equalTo: trailingAnchor),
            fill.topAnchor.constraint(equalTo: topAnchor), fill.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel("Results")
    }
    required init?(coder: NSCoder) { fatalError() }

    func reload(_ entries: [ResultTabNaming.Entry], selected: ResultTab) {
        for (_, b) in buttons { b.removeFromSuperview() }
        self.entries = entries
        buttons = entries.map { entry in
            let isOutput = entry.tab == .output
            let symbol = isOutput ? "terminal" : (entry.title == "Plan" ? "list.bullet.indent" : "tablecells")
            let b = ResultTabButton(title: entry.title, symbol: symbol, closable: !isOutput, pinned: entry.pinned)
            b.onClick = { [weak self] in self?.clicked(entry.tab) }
            b.onClose = { [weak self] in self?.onClose?(entry.tab) }
            b.menu = NSMenu()
            b.menu?.delegate = self
            b.tabForMenu = entry.tab
            stack.addArrangedSubview(b)
            return (entry.tab, b)
        }
        select(selected)
    }

    func select(_ tab: ResultTab) {
        selected = tab
        for (t, b) in buttons { b.isSelected = t == tab }
    }

    /// For the screenshots and the self-test.
    var selectedTitle: String? { buttons.first { $0.0 == selected }?.1.plainTitle }

    /// Whether the ✕ of this tab shows right now (selected, or under the pointer).
    func showsClose(_ tab: ResultTab) -> Bool { buttons.first { $0.0 == tab }?.1.showsClose ?? false }
    func button(for tab: ResultTab) -> ResultTabButton? { buttons.first { $0.0 == tab }?.1 }

    private func clicked(_ tab: ResultTab) {
        select(tab)
        onSelect?(tab)
    }

    // MARK: Tab menu

    /// The items the right-click menu of `tab` shows. Output has none to offer but Close All Unpinned.
    func menuItems(for tab: ResultTab) -> [NSMenuItem] {
        func item(_ title: String, _ action: Selector, enabled: Bool = true) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            i.isEnabled = enabled
            return i
        }
        let entry = entries.first { $0.tab == tab }
        let isResult = tab != .output
        let resultCount = entries.count - 1
        var out: [NSMenuItem] = []
        if isResult {
            out.append(item(entry?.pinned == true ? "Unpin Tab" : "Pin Tab", #selector(menuPin(_:))))
            out.append(.separator())
            out.append(item("Close", #selector(menuClose(_:))))
            out.append(item("Close Others", #selector(menuCloseOthers(_:)), enabled: resultCount > 1))
        }
        out.append(item("Close All Unpinned", #selector(menuCloseUnpinned),
                        enabled: entries.contains { $0.tab != .output && !$0.pinned }))
        if isResult {
            out.append(.separator())
            out.append(item("Rename…", #selector(menuRename(_:))))
        }
        for i in out where i.action != nil { i.representedObject = tab }
        return out
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let tab = buttons.first(where: { $0.1.menu === menu })?.0 else { return }
        menu.removeAllItems()
        menuItems(for: tab).forEach(menu.addItem)
    }

    private func tab(of sender: NSMenuItem) -> ResultTab { (sender.representedObject as? ResultTab) ?? selected }
    @objc private func menuPin(_ sender: NSMenuItem) { onTogglePin?(tab(of: sender)) }
    @objc private func menuClose(_ sender: NSMenuItem) { onClose?(tab(of: sender)) }
    @objc private func menuCloseOthers(_ sender: NSMenuItem) { onCloseOthers?(tab(of: sender)) }
    @objc private func menuCloseUnpinned() { onCloseUnpinned?() }
    @objc private func menuRename(_ sender: NSMenuItem) { onRename?(tab(of: sender)) }
}

/// One tab: icon, title, a pin when pinned and a ✕ for results. The selected one is an outlined rounded pill.
@MainActor
final class ResultTabButton: NSView {
    var onClick: (() -> Void)?
    var onClose: (() -> Void)?
    var tabForMenu: ResultTab = .output
    let plainTitle: String
    var isSelected = false { didSet { refresh() } }
    private let closable: Bool
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let pin = NSImageView()
    private let close = ResultCloseButton()
    private var hovering = false { didSet { refresh() } }

    static let pillHeight: CGFloat = 24

    init(title: String, symbol: String, closable: Bool, pinned: Bool) {
        plainTitle = title
        self.closable = closable
        super.init(frame: .zero)
        icon.image = ShellTheme.symbol(symbol, size: 12, description: nil)
        icon.contentTintColor = Theme.Colors.toolbarIcon
        label.stringValue = title
        label.font = .systemFont(ofSize: 12.5)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pin.image = ShellTheme.symbol("pin.fill", size: 9, description: "Pinned")
        pin.contentTintColor = Theme.Colors.secondaryText
        pin.isHidden = !pinned
        close.target = self
        close.action = #selector(closeTapped)
        close.setAccessibilityLabel("Close \(title)")
        close.toolTip = "Close result tab"
        toolTip = title
        close.isHidden = true
        let row = NSStackView(views: [icon, label, pin, close])
        row.orientation = .horizontal
        row.spacing = 5
        row.alignment = .centerY
        row.edgeInsets = NSEdgeInsets(top: 0, left: 9, bottom: 0, right: closable ? 5 : 9)
        row.detachesHiddenViews = true
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.heightAnchor.constraint(equalToConstant: Self.pillHeight),
            heightAnchor.constraint(equalToConstant: ResultTabsView.height),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 260),
        ])
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The ✕ shows on the selected tab and under the pointer, never on Output.
    var showsClose: Bool { closable && (isSelected || hovering) }
    var isPinned: Bool { !pin.isHidden }

    private func refresh() {
        close.isHidden = !showsClose
        label.font = .systemFont(ofSize: 12.5, weight: .regular)
        label.textColor = isSelected ? Theme.Colors.gridText : ShellTheme.Colors.tabText
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let pill = NSRect(x: 0.5, y: (bounds.height - Self.pillHeight) / 2 + 0.5, width: bounds.width - 1, height: Self.pillHeight - 1)
        let path = NSBezierPath(roundedRect: pill, xRadius: 7, yRadius: 7)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isSelected {
                Theme.Colors.pair(0xFFFFFF, 0x25272A).setFill()
                path.fill()
                Theme.Colors.pair(0xC9CCD6, 0x3E4045).setStroke()
                path.lineWidth = 1
                path.stroke()
            } else if hovering {
                ShellTheme.Colors.tabHover.setFill()
                path.fill()
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { onClick?() }

    /// Pretend the pointer is over the tab (screenshots and tests).
    func simulateHover(_ on: Bool) { hovering = on }

    @objc private func closeTapped() { onClose?() }
    func performClose() { onClose?() }
}

/// The small ✕ on a result tab, with its own soft square under the pointer.
final class ResultCloseButton: NSButton {
    private var hovering = false { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        imagePosition = .imageOnly
        image = ShellTheme.symbol("xmark", size: 9, weight: .semibold, description: "Close")
        contentTintColor = Theme.Colors.secondaryText
        setButtonType(.momentaryChange)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 16).isActive = true
        heightAnchor.constraint(equalToConstant: 16).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        if hovering {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                Theme.Colors.pair(0xDFE1E5, 0x3B3D42).setFill()
                NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
            }
        }
        super.draw(dirtyRect)
    }
}

/// The line under a result: `200 rows · execution 41 ms · fetch 6 ms · total 47 ms · 18.4 KB` and an amber
/// "2 warnings" pill. Click the line for the details. Export lives in the result toolbar.
@MainActor
final class ResultInfoBar: NSView {
    var onDetails: ((NSView) -> Void)?
    var onWarnings: (() -> Void)?
    private let label = NSButton()
    private let warnings = NSButton()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        label.isBordered = false
        label.setButtonType(.momentaryChange)
        label.target = self
        label.action = #selector(details)
        label.toolTip = "Details: when it started, timings, bytes, warnings"
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        (label.cell as? NSButtonCell)?.lineBreakMode = .byTruncatingTail
        warnings.isBordered = false
        warnings.setButtonType(.momentaryChange)
        warnings.target = self
        warnings.action = #selector(showWarnings)
        warnings.toolTip = "Show the warnings in Output (⌥⌘O)"
        let line = HairlineView()
        for v in [label, warnings, line] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            line.topAnchor.constraint(equalTo: topAnchor),
            line.leadingAnchor.constraint(equalTo: leadingAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.heightAnchor.constraint(equalToConstant: 1),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: ShellTheme.Spacing.s),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            warnings.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 8),
            warnings.centerYAnchor.constraint(equalTo: centerYAnchor),
            warnings.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -ShellTheme.Spacing.xs),
        ])
        setAccessibilityRole(.group)
        setAccessibilityLabel("Result details")
    }
    required init?(coder: NSCoder) { fatalError() }

    private(set) var text = ""

    func show(_ item: QueryResultItem) {
        text = ResultInfo.line(item)
        label.attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor])
        let n = item.warnings.isEmpty ? (item.result?.warningCount ?? 0) : item.warnings.count
        warnings.isHidden = n == 0
        warnings.attributedTitle = NSAttributedString(string: n == 1 ? " 1 warning " : " \(n) warnings ", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: ConsoleTheme.warning])
        warnings.image = ShellTheme.symbol("exclamationmark.triangle.fill", size: 10, description: "Warnings")
        warnings.contentTintColor = ConsoleTheme.warning
        warnings.imagePosition = .imageLeading
    }

    var warningText: String? { warnings.isHidden ? nil : warnings.attributedTitle.string.trimmingCharacters(in: .whitespaces) }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = Theme.Colors.islandBackground.cgColor }
    }

    @objc private func details() { onDetails?(label) }
    @objc private func showWarnings() { onWarnings?() }
}
