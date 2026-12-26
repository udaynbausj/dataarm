import AppKit

struct TabBarItem: Equatable {
    var id: UUID
    var title: String
    var icon: NSImage?
    var dirty: Bool
    /// The tab's connection colour, drawn as a thin mark along its bottom edge.
    var color: NSColor? = nil
    /// A production connection: a small red PROD marker on the tab.
    var production = false
    var tooltip: String? = nil
    /// The connection the tab belongs to (for "Close Tabs of This Connection").
    var connection: UUID? = nil
    /// A statement is running on the tab's session: a spinner replaces the glyph.
    var busy = false

    static func == (a: TabBarItem, b: TabBarItem) -> Bool {
        a.id == b.id && a.title == b.title && a.dirty == b.dirty && a.icon === b.icon && a.color == b.color
            && a.production == b.production && a.tooltip == b.tooltip && a.connection == b.connection
            && a.busy == b.busy
    }
}

enum TabBarCommand {
    case close, closeOthers, closeAll, closeConnection, toggleGrouping
}

@MainActor
protocol TabBarDelegate: AnyObject {
    func tabBar(_ bar: TabBarView, didSelect id: UUID)
    func tabBar(_ bar: TabBarView, didClose id: UUID)
    func tabBar(_ bar: TabBarView, didReorder ids: [UUID])
    func tabBarDidRequestNewTab(_ bar: TabBarView)
    /// A command from the ⋮ menu or a tab's context menu. `id` is the tab it is about (the selected one from ⋮).
    func tabBar(_ bar: TabBarView, perform command: TabBarCommand, on id: UUID?)
    var tabsGroupedByConnection: Bool { get }
}

/// Tabs as in DataGrip's New UI: text with a small glyph, the active one a rounded blue pill with ✕, the others
/// plain dim text with ✕ on hover. Long titles shorten in the middle and keep their `[Connection]`. When they do
/// not fit, the strip scrolls and ⌄ lists every tab; ⋮ has the close commands and grouping.
@MainActor
final class TabBarView: NSView {
    weak var delegate: TabBarDelegate?

    private let scroll = TabScrollView()
    private let strip = TabStripView()
    private let listButton = HeaderIconButton(symbol: "chevron.down", tip: "All Tabs", size: 11)
    private let menuButton = HeaderIconButton(symbol: "ellipsis", tip: "Tab Actions", size: 12)
    private let bottomLine = NSView()

    static let minTabWidth: CGFloat = 64
    static let maxTabWidth: CGFloat = 300
    let stripPadding: CGFloat = 6
    let tabSpacing: CGFloat = 2

    private(set) var items: [TabBarItem] = []
    private(set) var selectedID: UUID?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel("Tabs")

        scroll.documentView = strip
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.drawsBackground = false
        scroll.horizontalScrollElasticity = .allowed
        scroll.verticalScrollElasticity = .none
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)

        menuButton.image = ShellTheme.symbol("ellipsis", size: 12, weight: .semibold, description: "Tab Actions")?.rotated()
        for b in [listButton, menuButton] {
            b.side = 24
            b.target = self
            b.translatesAutoresizingMaskIntoConstraints = false
            addSubview(b)
        }
        listButton.action = #selector(showList(_:))
        menuButton.action = #selector(showMenu(_:))

        bottomLine.wantsLayer = true
        bottomLine.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bottomLine)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: ShellTheme.Metrics.tabBarHeight),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.trailingAnchor.constraint(equalTo: listButton.leadingAnchor, constant: -4),
            listButton.trailingAnchor.constraint(equalTo: menuButton.leadingAnchor, constant: -2),
            listButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            menuButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            menuButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            bottomLine.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomLine.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomLine.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottomLine.heightAnchor.constraint(equalToConstant: 1),
        ])
        strip.owner = self
    }
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = ShellTheme.Colors.tabBarBackground.cgColor
            bottomLine.layer?.backgroundColor = ShellTheme.Colors.hairline.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        needsDisplay = true
        updateLayer()
        for v in strip.tabViews { v.needsDisplay = true }
    }

    override func layout() {
        super.layout()
        relayoutStrip(animated: false)
    }

    // MARK: API

    func reload(items newItems: [TabBarItem], selected: UUID?) {
        items = newItems
        selectedID = selected
        var existing = Dictionary(uniqueKeysWithValues: strip.tabViews.map { ($0.id, $0) })
        var views: [TabItemView] = []
        for item in newItems {
            let v = existing.removeValue(forKey: item.id) ?? makeTabView(id: item.id)
            v.configure(item)
            v.isSelected = item.id == selected
            views.append(v)
        }
        for v in existing.values { v.removeFromSuperview() }
        strip.tabViews = views
        for v in views where v.superview == nil { strip.addSubview(v) }
        listButton.isEnabled = !newItems.isEmpty
        menuButton.isEnabled = !newItems.isEmpty
        relayoutStrip(animated: false)
        if let selected, let v = views.first(where: { $0.id == selected }) { strip.scrollToVisible(v.frame.insetBy(dx: -24, dy: 0)) }
    }

    /// Titles as drawn now (after shortening), for the self-test.
    var drawnTitles: [String] { strip.tabViews.map(\.drawnTitle) }

    private func makeTabView(id: UUID) -> TabItemView {
        let v = TabItemView(id: id)
        v.onSelect = { [weak self] id in
            guard let self else { return }
            self.delegate?.tabBar(self, didSelect: id)
        }
        v.onClose = { [weak self] id in
            guard let self else { return }
            self.delegate?.tabBar(self, didClose: id)
        }
        v.menuProvider = { [weak self] id in self?.contextMenu(for: id) }
        v.strip = strip
        return v
    }

    // MARK: Menus

    @objc private func showList(_ sender: NSButton) {
        let menu = NSMenu()
        for item in items {
            let mi = NSMenuItem(title: item.title, action: #selector(listPicked(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = item.id
            mi.image = item.icon
            mi.state = item.id == selectedID ? .on : .off
            menu.addItem(mi)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    @objc private func listPicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        delegate?.tabBar(self, didSelect: id)
    }

    @objc private func showMenu(_ sender: NSButton) {
        let menu = commandMenu(for: selectedID, includeClose: false)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    /// A tab's own extra menu entries (a console adds its file menu). Set by the workspace.
    var contextMenuExtras: ((UUID) -> [NSMenuItem])?

    private func contextMenu(for id: UUID) -> NSMenu {
        let menu = commandMenu(for: id, includeClose: true)
        let extras = contextMenuExtras?(id) ?? []
        if !extras.isEmpty {
            menu.addItem(.separator())
            for i in extras { menu.addItem(i) }
        }
        return menu
    }

    /// The menu built last, for the self-test.
    private(set) var lastMenu: NSMenu?

    func commandMenu(for id: UUID?, includeClose: Bool) -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ command: TabBarCommand, enabled: Bool = true) {
            let mi = NSMenuItem(title: title, action: #selector(commandPicked(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = MenuPayload(command: command, id: id)
            mi.isEnabled = enabled
            menu.addItem(mi)
        }
        menu.autoenablesItems = false
        if includeClose { add("Close", .close, enabled: id != nil) }
        add("Close Others", .closeOthers, enabled: id != nil && items.count > 1)
        add("Close All", .closeAll, enabled: !items.isEmpty)
        let connection = items.first(where: { $0.id == id })?.connection
        add("Close Tabs of This Connection", .closeConnection, enabled: connection != nil)
        menu.addItem(.separator())
        add("Group Tabs by Connection", .toggleGrouping)
        menu.items.last?.state = delegate?.tabsGroupedByConnection == true ? .on : .off
        lastMenu = menu
        return menu
    }

    private final class MenuPayload {
        let command: TabBarCommand
        let id: UUID?
        init(command: TabBarCommand, id: UUID?) { self.command = command; self.id = id }
    }

    @objc private func commandPicked(_ sender: NSMenuItem) {
        guard let p = sender.representedObject as? MenuPayload else { return }
        delegate?.tabBar(self, perform: p.command, on: p.id)
    }

    // MARK: Layout

    func relayoutStrip(animated: Bool) {
        let height = ShellTheme.Metrics.tabBarHeight
        var x = stripPadding
        for v in strip.tabViews {
            v.plannedWidth = v.idealWidth
            x += v.plannedWidth + tabSpacing
        }
        let contentWidth = max(scroll.bounds.width, x + stripPadding)
        strip.frame = NSRect(x: 0, y: 0, width: contentWidth, height: height)
        strip.layoutTabs(animated: animated)
    }

    fileprivate func orderChanged() {
        let ids = strip.tabViews.map(\.id)
        items = ids.compactMap { id in items.first { $0.id == id } }
        delegate?.tabBar(self, didReorder: ids)
    }
}

private final class TabScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX), let doc = documentView {
            var origin = contentView.bounds.origin
            let factor: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
            origin.x -= event.scrollingDeltaY * factor
            origin.x = min(max(0, origin.x), max(0, doc.frame.width - contentView.bounds.width))
            contentView.scroll(to: origin)
            reflectScrolledClipView(contentView)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

@MainActor
private final class TabStripView: NSView {
    weak var owner: TabBarView?
    var tabViews: [TabItemView] = []
    private var dragging: TabItemView?
    private var dragOffset: CGFloat = 0
    private var dragStart: CGFloat = 0

    override var isFlipped: Bool { true }

    private func frames() -> [NSRect] {
        guard let owner else { return [] }
        var x = owner.stripPadding
        return tabViews.map { v in
            defer { x += v.plannedWidth + owner.tabSpacing }
            return NSRect(x: x, y: 0, width: v.plannedWidth, height: bounds.height)
        }
    }

    func layoutTabs(animated: Bool) {
        for (v, frame) in zip(tabViews, frames()) where v !== dragging {
            if animated, ShellTheme.Motion.enabled {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.16
                    v.animator().frame = frame
                }
            } else {
                v.frame = frame
            }
        }
    }

    func beginTracking(_ tab: TabItemView, event: NSEvent) {
        dragStart = convert(event.locationInWindow, from: nil).x
        dragOffset = tab.frame.minX - dragStart
    }

    func drag(_ tab: TabItemView, event: NSEvent) {
        guard let owner else { return }
        let x = convert(event.locationInWindow, from: nil).x
        if dragging == nil {
            guard abs(x - dragStart) > 4 else { return }
            dragging = tab
            addSubview(tab, positioned: .above, relativeTo: nil)
            tab.isDragging = true
        }
        let maxX = max(owner.stripPadding, bounds.width - tab.frame.width - owner.stripPadding)
        let newX = min(max(owner.stripPadding, x + dragOffset), maxX)
        tab.frame.origin.x = newX
        // The slot whose middle the dragged tab's middle has passed.
        let mid = newX + tab.frame.width / 2
        let slots = frames()
        var target = tabViews.count - 1
        for (i, f) in slots.enumerated() where mid < f.midX { target = i; break }
        if let current = tabViews.firstIndex(of: tab), current != target {
            tabViews.remove(at: current)
            tabViews.insert(tab, at: min(target, tabViews.count))
            layoutTabs(animated: true)
        }
        scrollToVisible(tab.frame.insetBy(dx: -20, dy: 0))
    }

    func endDrag(_ tab: TabItemView) {
        guard dragging === tab, let owner else { return }
        dragging = nil
        tab.isDragging = false
        if let i = tabViews.firstIndex(of: tab) {
            let frame = frames()[i]
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.12
                tab.animator().frame = frame
            })
        }
        owner.orderChanged()
    }
}

@MainActor
private final class TabItemView: NSView {
    let id: UUID
    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var menuProvider: ((UUID) -> NSMenu?)?
    weak var strip: TabStripView?

    var isSelected = false { didSet { if oldValue != isSelected { refreshState() } } }
    var isDragging = false { didSet { needsDisplay = true } }
    private var hovering = false { didSet { if oldValue != hovering { refreshState() } } }
    private var item = TabBarItem(id: UUID(), title: "", icon: nil, dirty: false)
    var plannedWidth: CGFloat = 120
    private(set) var drawnTitle = ""

    private let closeButton = NSButton()
    private let spinner = NSProgressIndicator()
    private var tracking: NSTrackingArea?

    // Layout constants (points).
    private let padLeft: CGFloat = 10
    private let iconSide: CGFloat = 14
    private let iconGap: CGFloat = 6
    private let closeGap: CGFloat = 5
    private let closeSide: CGFloat = 16
    private let padRight: CGFloat = 7
    private let prodGap: CGFloat = 4

    private static let prodText = NSAttributedString(string: "PROD", attributes: [
        .font: NSFont.systemFont(ofSize: 8.5, weight: .heavy), .foregroundColor: NSColor.systemRed, .kern: 0.3,
    ])

    init(id: UUID) {
        self.id = id
        super.init(frame: .zero)
        closeButton.image = ShellTheme.symbol("xmark", size: 9, weight: .semibold, description: "Close Tab")
        closeButton.isBordered = false
        closeButton.imagePosition = .imageOnly
        closeButton.contentTintColor = ShellTheme.Colors.textSecondary
        closeButton.toolTip = "Close tab (⌘W)"
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        closeButton.setAccessibilityLabel("Close Tab")
        closeButton.isHidden = true
        addSubview(closeButton)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true
        addSubview(spinner)
        setAccessibilityRole(.radioButton)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func configure(_ new: TabBarItem) {
        let changed = new != item
        item = new
        toolTip = [new.title, new.tooltip].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        setAccessibilityLabel(new.title + (new.dirty ? ", unsaved changes" : "") + (new.production ? ", production" : ""))
        if changed { refreshState(); needsLayout = true }
        if new.busy { spinner.isHidden = false; spinner.startAnimation(nil) }
        else { spinner.stopAnimation(nil); spinner.isHidden = true }
    }

    private var font: NSFont { ShellTheme.Fonts.chrome }

    private var prodWidth: CGFloat { item.production ? ceil(Self.prodText.size().width) + prodGap : 0 }

    private var fixedWidth: CGFloat {
        padLeft + (item.icon == nil && !item.busy ? 0 : iconSide + iconGap) + prodWidth + closeGap + closeSide + padRight
    }

    /// The width that shows the whole title, clamped.
    var idealWidth: CGFloat {
        let text = ceil((item.title as NSString).size(withAttributes: [.font: font]).width)
        return min(TabBarView.maxTabWidth, max(TabBarView.minTabWidth, fixedWidth + text))
    }

    private func refreshState() {
        closeButton.isHidden = !(isSelected || hovering) || (item.dirty && !hovering)
        setAccessibilityValue(isSelected ? 1 : 0)
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        closeButton.frame = NSRect(x: bounds.width - padRight - closeSide, y: (h - closeSide) / 2, width: closeSide, height: closeSide)
        spinner.frame = NSRect(x: padLeft, y: (h - iconSide) / 2, width: iconSide, height: iconSide)
    }

    private var pillRect: NSRect {
        let ph = ShellTheme.Metrics.tabPillHeight
        return NSRect(x: 1, y: ((bounds.height - ph) / 2).rounded(), width: bounds.width - 2, height: ph)
    }

    override func draw(_ dirtyRect: NSRect) {
        let pill = pillRect
        if isSelected || isDragging {
            let path = NSBezierPath(roundedRect: pill.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
            ShellTheme.Colors.tabSelected.setFill()
            path.fill()
            ShellTheme.Colors.tabSelectedBorder.setStroke()
            path.lineWidth = 1
            path.stroke()
        } else if hovering {
            ShellTheme.Colors.tabHover.setFill()
            NSBezierPath(roundedRect: pill, xRadius: 7, yRadius: 7).fill()
        }
        var x = padLeft
        let midY = bounds.height / 2
        if item.busy {
            x += iconSide + iconGap   // the spinner sits where the glyph was
        } else if let icon = item.icon {
            let tint = isSelected ? ShellTheme.Colors.textPrimary : ShellTheme.Colors.iconTint
            let size = icon.size
            let scale = min(iconSide / max(size.width, 1), iconSide / max(size.height, 1), 1)
            let w = size.width * scale, hh = size.height * scale
            icon.tinted(tint).draw(in: NSRect(x: x + (iconSide - w) / 2, y: midY - hh / 2, width: w, height: hh),
                                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            x += iconSide + iconGap
        }
        if item.production {
            let s = Self.prodText.size()
            Self.prodText.draw(at: NSPoint(x: x, y: midY - s.height / 2))
            x += prodWidth
        }
        let available = bounds.width - x - closeGap - closeSide - padRight
        let color = isSelected ? ShellTheme.Colors.textPrimary : ShellTheme.Colors.tabText
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        drawnTitle = TabTitle.fit(item.title, width: available, attributes: attrs)
        let s = NSAttributedString(string: drawnTitle, attributes: attrs)
        let size = s.size()
        s.draw(at: NSPoint(x: x, y: (midY - size.height / 2).rounded()))
        if let c = item.color {
            // The connection's colour: a short dash under the glyph, always there but never competing with the title.
            c.withAlphaComponent(isSelected ? 0.95 : 0.8).setFill()
            NSBezierPath(roundedRect: NSRect(x: padLeft - 1, y: pill.maxY - 4, width: iconSide + 2, height: 2),
                         xRadius: 1, yRadius: 1).fill()
        }
        if item.dirty && !hovering {
            let slot = NSRect(x: bounds.width - padRight - closeSide, y: (bounds.height - closeSide) / 2, width: closeSide, height: closeSide)
            ShellTheme.Colors.textSecondary.setFill()
            NSBezierPath(ovalIn: NSRect(x: slot.midX - 3.5, y: slot.midY - 3.5, width: 7, height: 7)).fill()
        }
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func mouseDown(with event: NSEvent) {
        onSelect?(id)
        strip?.beginTracking(self, event: event)
    }

    override func mouseDragged(with event: NSEvent) { strip?.drag(self, event: event) }
    override func mouseUp(with event: NSEvent) { strip?.endDrag(self) }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2, bounds.contains(convert(event.locationInWindow, from: nil)) { onClose?(id) }
    }

    override func menu(for event: NSEvent) -> NSMenu? { menuProvider?(id) }

    override func accessibilityPerformPress() -> Bool {
        onSelect?(id)
        return true
    }

    @objc private func closeClicked() { onClose?(id) }
}

/// Shortening tab titles the way DataGrip does: the name loses its middle, the `[Connection]` part stays.
enum TabTitle {
    static func fit(_ title: String, width: CGFloat, attributes: [NSAttributedString.Key: Any]) -> String {
        func w(_ s: String) -> CGFloat { (s as NSString).size(withAttributes: attributes).width }
        if w(title) <= width { return title }
        var name = title
        var suffix = ""
        if title.hasSuffix("]"), let r = title.range(of: " [", options: .backwards), r.lowerBound > title.startIndex {
            name = String(title[..<r.lowerBound])
            suffix = String(title[r.lowerBound...])
            if w("…" + suffix) > width { name = title; suffix = "" }
        }
        let chars = Array(name)
        // Keep as many characters as fit, split between the start and the end.
        var lo = 0, hi = chars.count
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if w(middle(chars, keep: mid) + suffix) <= width { lo = mid } else { hi = mid - 1 }
        }
        return middle(chars, keep: lo) + suffix
    }

    private static func middle(_ chars: [Character], keep: Int) -> String {
        guard keep < chars.count else { return String(chars) }
        let head = (keep + 1) / 2
        let tail = keep - head
        return String(chars[0..<head]) + "…" + String(chars[(chars.count - tail)...])
    }
}

extension NSImage {
    /// The image turned a quarter, for a vertical ⋮ from the horizontal ellipsis symbol.
    func rotated() -> NSImage {
        let s = size
        return NSImage(size: NSSize(width: s.height, height: s.width), flipped: false) { rect in
            let t = NSAffineTransform()
            t.translateX(by: rect.width / 2, yBy: rect.height / 2)
            t.rotate(byDegrees: 90)
            t.translateX(by: -s.width / 2, yBy: -s.height / 2)
            t.concat()
            self.draw(in: NSRect(origin: .zero, size: s))
            return true
        }.withTemplate()
    }

    func withTemplate() -> NSImage {
        isTemplate = true
        return self
    }
}
