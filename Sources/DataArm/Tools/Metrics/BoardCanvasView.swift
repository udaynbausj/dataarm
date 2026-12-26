import AppKit
import QuartzCore
import DataArmCore

enum CardAction { case refresh, edit, duplicate, delete }

/// A thin bar of light that slides along the top edge of a card while it loads.
@MainActor
final class ShimmerBar: NSView {
    private let glow = CAGradientLayer()
    private var running = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        glow.startPoint = CGPoint(x: 0, y: 0.5)
        glow.endPoint = CGPoint(x: 1, y: 0.5)
        layer?.addSublayer(glow)
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func setRunning(_ on: Bool) {
        guard on != running else { return }
        running = on
        isHidden = !on
        glow.removeAllAnimations()
        if on { restart() }
    }

    override func layout() {
        super.layout()
        if running { restart() }
    }

    override func viewDidChangeEffectiveAppearance() { if running { restart() } }

    private func restart() {
        glow.removeAllAnimations()
        let w = bounds.width
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let c = NSColor.controlAccentColor
            glow.colors = [c.withAlphaComponent(0).cgColor, c.withAlphaComponent(0.85).cgColor, c.withAlphaComponent(0).cgColor]
        }
        glow.frame = CGRect(x: 0, y: 0, width: max(w * 0.4, 40), height: bounds.height)
        let a = CABasicAnimation(keyPath: "position.x")
        a.fromValue = -glow.bounds.width / 2
        a.toValue = w + glow.bounds.width / 2
        a.duration = 1.2
        a.repeatCount = .infinity
        a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        glow.add(a, forKey: "slide")
    }
}

/// Sits over a card in edit mode and takes the mouse: drag to move, drag an edge or the corner to resize.
@MainActor
final class CardEditOverlay: NSView {
    enum Mode { case move, resizeRight, resizeBottom, resizeCorner }
    var onBegin: ((Mode, NSPoint, NSEvent) -> Void)?
    var onDrag: ((NSPoint) -> Void)?
    var onEnd: (() -> Void)?
    var onClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var isSelected = false { didSet { needsDisplay = true } }

    private let edge: CGFloat = 8
    private var downPoint: NSPoint?
    private var moved = false

    override var isFlipped: Bool { true }

    private func mode(at p: NSPoint) -> Mode {
        let right = p.x > bounds.width - edge * 1.5, bottom = p.y > bounds.height - edge * 1.5
        if right && bottom { return .resizeCorner }
        if right { return .resizeRight }
        if bottom { return .resizeBottom }
        return .move
    }

    override func resetCursorRects() {
        let w = bounds.width, h = bounds.height
        addCursorRect(NSRect(x: 0, y: 0, width: max(w - edge * 1.5, 0), height: max(h - edge * 1.5, 0)), cursor: .openHand)
        addCursorRect(NSRect(x: w - edge * 1.5, y: 0, width: edge * 1.5, height: max(h - edge * 1.5, 0)), cursor: .resizeLeftRight)
        addCursorRect(NSRect(x: 0, y: h - edge * 1.5, width: max(w - edge * 1.5, 0), height: edge * 1.5), cursor: .resizeUpDown)
        addCursorRect(NSRect(x: w - edge * 1.5, y: h - edge * 1.5, width: edge * 1.5, height: edge * 1.5), cursor: .crosshair)
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        downPoint = local
        moved = false
        onClick?()
        if event.clickCount == 2 { onDoubleClick?(); downPoint = nil; return }
        onBegin?(mode(at: local), event.locationInWindow, event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard downPoint != nil else { return }
        moved = true
        onDrag?(event.locationInWindow)
    }

    override func mouseUp(with event: NSEvent) {
        guard downPoint != nil else { return }
        downPoint = nil
        onEnd?()
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: r, xRadius: 10, yRadius: 10)
        if isSelected {
            NSColor.controlAccentColor.withAlphaComponent(0.08).setFill()
            path.fill()
            NSColor.controlAccentColor.setStroke()
            path.lineWidth = 2
        } else {
            NSColor.tertiaryLabelColor.setStroke()
            path.lineWidth = 1
            path.setLineDash([4, 3], count: 2, phase: 0)
        }
        path.stroke()
        // A small grip in the corner shows where to resize.
        NSColor.secondaryLabelColor.withAlphaComponent(0.7).setStroke()
        let g = NSBezierPath()
        for i in 0..<3 {
            let o = CGFloat(i) * 4
            g.move(to: NSPoint(x: bounds.maxX - 6 - o, y: bounds.maxY - 5))
            g.line(to: NSPoint(x: bounds.maxX - 5, y: bounds.maxY - 6 - o))
        }
        g.lineWidth = 1
        g.stroke()
    }
}

/// One card: title, small status line, a menu, and the widget's content.
@MainActor
final class WidgetCardView: NSView {
    let widgetID: UUID
    var onAction: ((CardAction) -> Void)?
    let overlay = CardEditOverlay()

    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let menuButton = NSButton()
    private let content = WidgetContentView()
    private let shimmer = ShimmerBar()
    private let errorBox = NSView()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let retryButton = NSButton(title: "Retry", target: nil, action: nil)
    private var loadingTask: Task<Void, Never>?
    private static let headerHeight: CGFloat = 46

    private let timeFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .medium
        return f
    }()

    init(widgetID: UUID) {
        self.widgetID = widgetID
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 0.5
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.font = .systemFont(ofSize: 10.5)
        subtitleLabel.textColor = .tertiaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        menuButton.isBordered = false
        menuButton.image = ShellTheme.symbol("ellipsis", size: 13, weight: .semibold, description: "Widget menu")
        menuButton.contentTintColor = .secondaryLabelColor
        menuButton.target = self
        menuButton.action = #selector(showMenu(_:))
        menuButton.toolTip = "Widget menu"
        errorLabel.font = .systemFont(ofSize: 12)
        errorLabel.textColor = .labelColor
        errorLabel.maximumNumberOfLines = 6
        errorLabel.alignment = .center
        retryButton.bezelStyle = .rounded
        retryButton.controlSize = .small
        retryButton.target = self
        retryButton.action = #selector(retry)
        let icon = NSImageView(image: ShellTheme.symbol("exclamationmark.triangle", size: 18, weight: .regular, description: "Error") ?? NSImage())
        icon.contentTintColor = .systemOrange
        let box = NSStackView(views: [icon, errorLabel, retryButton])
        box.orientation = .vertical
        box.spacing = 8
        box.alignment = .centerX
        box.translatesAutoresizingMaskIntoConstraints = false
        errorBox.addSubview(box)
        NSLayoutConstraint.activate([
            box.centerXAnchor.constraint(equalTo: errorBox.centerXAnchor),
            box.centerYAnchor.constraint(equalTo: errorBox.centerYAnchor),
            box.leadingAnchor.constraint(greaterThanOrEqualTo: errorBox.leadingAnchor, constant: 16),
            box.trailingAnchor.constraint(lessThanOrEqualTo: errorBox.trailingAnchor, constant: -16),
        ])
        errorBox.isHidden = true
        overlay.isHidden = true
        for v in [content, errorBox, titleLabel, subtitleLabel, menuButton, shimmer, overlay] { addSubview(v) }
        updateLayer()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() { updateLayer() }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        titleLabel.frame = NSRect(x: 14, y: 9, width: max(w - 56, 20), height: 18)
        subtitleLabel.frame = NSRect(x: 14, y: 27, width: max(w - 28, 20), height: 14)
        menuButton.frame = NSRect(x: w - 34, y: 6, width: 26, height: 22)
        let body = NSRect(x: 0, y: Self.headerHeight, width: w, height: max(h - Self.headerHeight, 0))
        content.frame = body
        errorBox.frame = body
        shimmer.frame = NSRect(x: 0, y: 0, width: w, height: 2)
        overlay.frame = bounds
        overlay.window?.invalidateCursorRects(for: overlay)
    }

    func setEditing(_ editing: Bool, selected: Bool) {
        overlay.isHidden = !editing
        overlay.isSelected = selected
        menuButton.isHidden = editing
        overlay.window?.invalidateCursorRects(for: overlay)
    }

    /// Shows the latest state. `running` starts the shimmer, but only after 150 ms.
    func apply(widget: MetricsWidget, result: WidgetResult?, running: Bool, previousScore: Double?) {
        titleLabel.stringValue = widget.title
        if running {
            if loadingTask == nil {
                loadingTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(150))
                    if !Task.isCancelled { self?.shimmer.setRunning(true) }
                }
            }
        } else {
            loadingTask?.cancel()
            loadingTask = nil
            shimmer.setRunning(false)
        }
        guard let result, result.hasRun else {
            subtitleLabel.stringValue = running ? "Loading…" : "Not run yet"
            errorBox.isHidden = true
            content.show(kind: widget.kind, columns: [], rows: [], mapping: widget.mapping)
            return
        }
        if let error = result.error {
            errorBox.isHidden = false
            content.isHidden = true
            var text = error
            if result.autoRefreshStopped { text += "\nAuto-refresh stopped after \(WidgetResult.failureLimit) failures." }
            errorLabel.stringValue = text
            subtitleLabel.stringValue = result.lastUpdated.map { "Last good data \(timeFormat.string(from: $0))" } ?? "Failed"
            return
        }
        errorBox.isHidden = true
        content.isHidden = false
        var parts: [String] = []
        if let u = result.lastUpdated { parts.append(timeFormat.string(from: u)) }
        parts.append(Self.durationText(result.duration))
        if result.truncated { parts.append("truncated at \(result.rows.count.formatted()) rows") }
        if result.skippedTicks > 0 { parts.append("\(result.skippedTicks) skipped") }
        subtitleLabel.stringValue = parts.joined(separator: " · ")
        content.show(kind: widget.kind, columns: result.columns, rows: result.rows, mapping: widget.mapping,
                     previousScore: previousScore)
    }

    func debugContent() -> String { content.debugDescribe() }
    func outerScrollChanged() { content.outerScrollChanged() }

    static func durationText(_ d: Duration) -> String {
        let ms = d.seconds * 1000
        return ms < 1000 ? "\(Int(ms.rounded())) ms" : String(format: "%.1f s", ms / 1000)
    }

    @objc private func retry() { onAction?(.refresh) }

    @objc private func showMenu(_ sender: NSButton) {
        let menu = NSMenu()
        for (title, action) in [("Refresh", CardAction.refresh), ("Edit…", .edit), ("Duplicate", .duplicate), ("Delete…", .delete)] {
            if action == .delete { menu.addItem(.separator()) }
            let item = NSMenuItem(title: title, action: #selector(menuPicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = action
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: sender.bounds.minX, y: sender.bounds.maxY + 2), in: sender)
    }

    @objc private func menuPicked(_ sender: NSMenuItem) {
        if let a = sender.representedObject as? CardAction { onAction?(a) }
    }
}

/// The 12-column grid of cards.
@MainActor
final class BoardCanvasView: NSView {
    static let margin: CGFloat = 16
    static let gap: CGFloat = 12
    static let unit: CGFloat = 64

    var onCommitLayout: (([MetricsWidget]) -> Void)?
    var onEditWidget: ((UUID) -> Void)?
    var onCardAction: ((UUID, CardAction) -> Void)?
    var onDeleteSelected: ((UUID) -> Void)?
    /// Asked for each card's current state when it needs drawing.
    var stateProvider: ((UUID) -> (result: WidgetResult?, running: Bool, previousScore: Double?))?

    private(set) var widgets: [MetricsWidget] = []
    private var cards: [UUID: WidgetCardView] = [:]
    private(set) var selectedID: UUID?
    var editing = false {
        didSet {
            guard editing != oldValue else { return }
            if !editing { selectedID = nil }
            refreshEditState()
        }
    }
    private let ghost = NSView()

    private struct Drag {
        var id: UUID
        var mode: CardEditOverlay.Mode
        var start: NSPoint
        var origin: WidgetLayout
        var originFrame: NSRect
        var resolved: [MetricsWidget]
    }
    private var drag: Drag?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private var scrollObserver: NSObjectProtocol?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let o = scrollObserver { NotificationCenter.default.removeObserver(o); scrollObserver = nil }
        guard let clip = enclosingScrollView?.contentView else { return }
        clip.postsBoundsChangedNotifications = true
        scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip,
                                                                queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cards.values.forEach { $0.outerScrollChanged() } }
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        ghost.wantsLayer = true
        ghost.layer?.cornerRadius = 10
        ghost.isHidden = true
        addSubview(ghost)
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Geometry

    private var columnWidth: CGFloat {
        max((bounds.width - 2 * Self.margin - 11 * Self.gap) / CGFloat(WidgetLayout.columns), 10)
    }

    func frame(for l: WidgetLayout) -> NSRect {
        let cw = columnWidth
        return NSRect(x: Self.margin + CGFloat(l.column) * (cw + Self.gap),
                      y: Self.margin + CGFloat(l.row) * (Self.unit + Self.gap),
                      width: CGFloat(l.width) * cw + CGFloat(l.width - 1) * Self.gap,
                      height: CGFloat(l.height) * Self.unit + CGFloat(l.height - 1) * Self.gap)
    }

    private var contentHeight: CGFloat {
        let rows = widgets.map { $0.layout.row + $0.layout.height }.max() ?? 0
        return 2 * Self.margin + CGFloat(rows) * (Self.unit + Self.gap)
    }

    override func layout() {
        super.layout()
        let want = max(contentHeight, enclosingScrollView?.contentSize.height ?? 0)
        if abs(frame.height - want) > 0.5 { setFrameSize(NSSize(width: frame.width, height: want)) }
        positionCards(animated: false)
    }

    private func positionCards(animated: Bool, except: UUID? = nil) {
        for w in widgets {
            guard let card = cards[w.id], w.id != except else { continue }
            let f = frame(for: w.layout)
            if animated {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.16
                    ctx.allowsImplicitAnimation = true
                    card.animator().frame = f
                }
            } else if card.frame != f {
                card.frame = f
            }
        }
    }

    // MARK: Content

    /// Brings the cards in line with `widgets`: adds, removes, retitles. Existing cards keep their views.
    func reload(widgets newWidgets: [MetricsWidget]) {
        widgets = newWidgets
        let ids = Set(newWidgets.map(\.id))
        for (id, card) in cards where !ids.contains(id) {
            card.removeFromSuperview()
            cards[id] = nil
        }
        for w in newWidgets where cards[w.id] == nil {
            let card = WidgetCardView(widgetID: w.id)
            card.onAction = { [weak self] a in self?.onCardAction?(w.id, a) }
            card.overlay.onBegin = { [weak self] mode, point, _ in self?.beginDrag(id: w.id, mode: mode, at: point) }
            card.overlay.onDrag = { [weak self] p in self?.updateDrag(to: p) }
            card.overlay.onEnd = { [weak self] in self?.endDrag() }
            card.overlay.onClick = { [weak self] in self?.select(w.id) }
            card.overlay.onDoubleClick = { [weak self] in self?.onEditWidget?(w.id) }
            addSubview(card)
            cards[w.id] = card
        }
        if let selectedID, !ids.contains(selectedID) { self.selectedID = nil }
        for w in newWidgets { refreshCard(w.id) }
        refreshEditState()
        needsLayout = true
    }

    func debugDescribe() -> [String] { cards.values.map { $0.debugContent() } }

    func refreshCard(_ id: UUID) {
        guard let card = cards[id], let w = widgets.first(where: { $0.id == id }) else { return }
        let s: (result: WidgetResult?, running: Bool, previousScore: Double?) = stateProvider?(id) ?? (nil, false, nil)
        card.apply(widget: w, result: s.result, running: s.running, previousScore: s.previousScore)
    }

    private func refreshEditState() {
        for (id, card) in cards { card.setEditing(editing, selected: editing && id == selectedID) }
    }

    func select(_ id: UUID?) {
        selectedID = id
        refreshEditState()
        // Keys (Delete) go to the tab's root view, which hands them back to the canvas.
        var v: NSView? = superview
        while let current = v, !(current is VisibilityView) { v = current.superview }
        window?.makeFirstResponder(v ?? self)
    }

    /// Delete key in edit mode.
    func handleKey(_ event: NSEvent) -> Bool {
        guard editing, let id = selectedID, event.keyCode == 51 || event.keyCode == 117 else { return false }
        onDeleteSelected?(id)
        return true
    }

    // MARK: Dragging

    private func beginDrag(id: UUID, mode: CardEditOverlay.Mode, at windowPoint: NSPoint) {
        guard let w = widgets.first(where: { $0.id == id }), let card = cards[id] else { return }
        drag = Drag(id: id, mode: mode, start: convert(windowPoint, from: nil), origin: w.layout,
                    originFrame: card.frame, resolved: widgets)
        ghost.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
        ghost.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.6).cgColor
        ghost.layer?.borderWidth = 1.5
        ghost.frame = card.frame
        ghost.isHidden = false
        addSubview(card, positioned: .above, relativeTo: nil)
        card.shadow = {
            let s = NSShadow()
            s.shadowBlurRadius = 14
            s.shadowOffset = NSSize(width: 0, height: -4)
            s.shadowColor = NSColor.black.withAlphaComponent(0.25)
            return s
        }()
    }

    private func updateDrag(to windowPoint: NSPoint) {
        guard var d = drag, let card = cards[d.id] else { return }
        let p = convert(windowPoint, from: nil)
        let dx = p.x - d.start.x, dy = p.y - d.start.y
        let stepX = columnWidth + Self.gap, stepY = Self.unit + Self.gap
        var layout = d.origin
        var f = d.originFrame
        switch d.mode {
        case .move:
            layout.column += Int((dx / stepX).rounded())
            layout.row += Int((dy / stepY).rounded())
            f.origin = NSPoint(x: d.originFrame.minX + dx, y: d.originFrame.minY + dy)
        case .resizeRight, .resizeBottom, .resizeCorner:
            if d.mode != .resizeBottom {
                layout.width += Int((dx / stepX).rounded())
                f.size.width = max(d.originFrame.width + dx, columnWidth)
            }
            if d.mode != .resizeRight {
                layout.height += Int((dy / stepY).rounded())
                f.size.height = max(d.originFrame.height + dy, Self.unit)
            }
        }
        layout.clamp()
        var trial = widgets
        if let i = trial.firstIndex(where: { $0.id == d.id }) { trial[i].layout = layout }
        d.resolved = MetricsBoard.resolveLayout(trial, anchor: d.id)
        drag = d
        card.frame = f
        // Everyone else moves out of the way; the dragged card follows the mouse.
        let previous = widgets
        widgets = d.resolved
        positionCards(animated: true, except: d.id)
        if let mine = d.resolved.first(where: { $0.id == d.id }) { ghost.frame = frame(for: mine.layout) }
        _ = previous
        let want = max(contentHeight, enclosingScrollView?.contentSize.height ?? 0)
        if abs(frame.height - want) > 0.5 { setFrameSize(NSSize(width: frame.width, height: want)) }
    }

    private func endDrag() {
        guard let d = drag, let card = cards[d.id] else { return }
        drag = nil
        ghost.isHidden = true
        card.shadow = nil
        widgets = d.resolved
        positionCards(animated: true)
        onCommitLayout?(d.resolved)
        needsLayout = true
    }
}
