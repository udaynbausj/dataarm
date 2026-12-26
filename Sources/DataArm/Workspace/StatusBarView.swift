import AppKit

enum ConnectionState {
    case connected, reconnecting, lost, disconnected

    var label: String {
        switch self {
        case .connected: return "Connected"
        case .reconnecting: return "Reconnecting…"
        case .lost: return "Connection lost"
        case .disconnected: return "Not connected"
        }
    }
    var color: NSColor {
        switch self {
        case .connected: return ShellTheme.Colors.connected
        case .reconnecting: return ShellTheme.Colors.reconnecting
        case .lost: return ShellTheme.Colors.lost
        case .disconnected: return .tertiaryLabelColor
        }
    }
}

/// One step of the breadcrumb: `Database › shop › dataarm_shop › tables › ▦ orders`.
struct BreadcrumbSegment: Equatable {
    var title: String
    var symbol: String? = nil
    var path: TreePath
}

/// Bottom row, on the backdrop under the islands. Left: where the active tab (or the tree selection) is, each
/// step clickable. Right: the message a tab sets, then the connection's state and read-only lock.
@MainActor
final class StatusBarView: NSView {
    /// The selection summary ("SUM: 10") was clicked: the tab picks the next aggregate.
    var onCycleAggregate: (() -> Void)?
    /// A breadcrumb step was clicked.
    var onSelectPath: ((TreePath) -> Void)?

    private let crumbs = NSStackView()
    private let message = NSTextField(labelWithString: "")
    private let state = NSTextField(labelWithString: "")
    private let aggregate = AggregateButton()
    private let position = NSTextField(labelWithString: "")
    private let dot = StatusDot()
    private let lock = NSImageView()
    private(set) var databaseName: String?
    private(set) var segments: [BreadcrumbSegment] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        crumbs.orientation = .horizontal
        crumbs.spacing = 2
        crumbs.setClippingResistancePriority(.defaultLow, for: .horizontal)
        crumbs.setHuggingPriority(.defaultHigh, for: .horizontal)
        for f in [message, state, position] {
            f.font = .systemFont(ofSize: 12)
            f.textColor = ShellTheme.Colors.breadcrumbText
            f.lineBreakMode = .byTruncatingTail
        }
        message.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        message.alignment = .right
        lock.image = ShellTheme.symbol("lock.fill", size: 10, description: "Read-only")
        lock.contentTintColor = ShellTheme.Colors.breadcrumbText
        lock.toolTip = "Read-only connection"
        lock.isHidden = true
        aggregate.isHidden = true
        position.isHidden = true
        position.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        aggregate.onClick = { [weak self] in self?.onCycleAggregate?() }
        let right = NSStackView(views: [message, aggregate, position, dot, state, lock])
        right.orientation = .horizontal
        right.spacing = 6
        right.setCustomSpacing(16, after: message)
        right.setCustomSpacing(12, after: aggregate)
        right.setCustomSpacing(16, after: position)
        right.setCustomSpacing(8, after: state)
        for v in [crumbs, right] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: ShellTheme.Metrics.statusBarHeight),
            crumbs.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            crumbs.centerYAnchor.constraint(equalTo: centerYAnchor),
            right.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            right.centerYAnchor.constraint(equalTo: centerYAnchor),
            right.leadingAnchor.constraint(greaterThanOrEqualTo: crumbs.trailingAnchor, constant: 16),
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
        ])
        crumbs.setContentCompressionResistancePriority(.init(150), for: .horizontal)
        setConnectionState(.disconnected)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Status")
    }
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { true }

    private var baseMessage: String?
    private var runningSince: Date?
    private var runningTimer: Timer?

    func setMessage(_ text: String?) {
        baseMessage = text
        if runningSince == nil { showMessage(text) }
    }

    private func showMessage(_ text: String?) {
        message.stringValue = text ?? ""
        message.toolTip = text
    }

    /// "Running… 1.2 s" while the active tab has a statement running; the previous message returns after.
    func setRunning(since: Date?) {
        guard since != runningSince else { return }
        runningSince = since
        runningTimer?.invalidate(); runningTimer = nil
        guard since != nil else { showMessage(baseMessage); return }
        tickRunning()
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tickRunning() } }
        RunLoop.main.add(t, forMode: .common)
        runningTimer = t
    }

    private func tickRunning() {
        guard let since = runningSince else { return }
        showMessage(String(format: "Running… %.1f s", Date().timeIntervalSince(since)))
    }

    var messageText: String { message.stringValue }

    func setConnectionState(_ s: ConnectionState) {
        state.stringValue = s.label
        dot.color = s.color
        state.isHidden = false
    }

    /// "SUM: 10" and "7:3" (row:column) at the right. Both nil hides them.
    func setSelectionSummary(aggregate text: String?, position pos: String?) {
        aggregate.title = text ?? ""
        aggregate.isHidden = text == nil
        position.stringValue = pos ?? ""
        position.isHidden = pos == nil
    }

    var aggregateText: String { aggregate.isHidden ? "" : aggregate.title }
    var positionText: String { position.isHidden ? "" : position.stringValue }

    func setReadOnly(_ readOnly: Bool) { lock.isHidden = !readOnly }

    /// Where new consoles of the active connection start; shown in the state's tooltip.
    func setDatabase(_ name: String?) {
        databaseName = name
        state.toolTip = name.map { "New consoles start in \($0)" }
    }

    func setPath(_ new: [BreadcrumbSegment]) {
        guard new != segments else { return }
        segments = new
        for v in crumbs.arrangedSubviews { v.removeFromSuperview() }
        for (i, s) in new.enumerated() {
            if i > 0 {
                let sep = NSImageView(image: ShellTheme.symbol("chevron.right", size: 8, weight: .semibold, description: nil) ?? NSImage())
                sep.contentTintColor = ShellTheme.Colors.textTertiary
                crumbs.addArrangedSubview(sep)
                crumbs.setCustomSpacing(2, after: sep)
            }
            let b = BreadcrumbButton(segment: s, isLast: i == new.count - 1)
            b.onClick = { [weak self] path in self?.onSelectPath?(path) }
            crumbs.addArrangedSubview(b)
        }
    }
}

/// One clickable breadcrumb step.
@MainActor
private final class BreadcrumbButton: NSControl {
    let segment: BreadcrumbSegment
    var onClick: ((TreePath) -> Void)?
    private let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private var hovering = false { didSet { needsDisplay = true } }

    init(segment: BreadcrumbSegment, isLast: Bool) {
        self.segment = segment
        super.init(frame: .zero)
        label.stringValue = segment.title
        label.font = ShellTheme.Fonts.chrome
        label.textColor = isLast ? ShellTheme.Colors.textPrimary : ShellTheme.Colors.breadcrumbText
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.init(150), for: .horizontal)
        var views: [NSView] = []
        if let s = segment.symbol {
            icon.image = ShellTheme.symbol(s, size: 12, description: nil)
            icon.contentTintColor = ShellTheme.Colors.objectGlyph
            views.append(icon)
        }
        views.append(label)
        let stack = NSStackView(views: views)
        stack.spacing = 5
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 5, bottom: 0, right: 5)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: 22),
        ])
        toolTip = "Show \(segment.title) in the Database Explorer"
        setAccessibilityRole(.button)
        setAccessibilityLabel(segment.title)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for a in trackingAreas { removeTrackingArea(a) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { onClick?(segment.path) }
    override func accessibilityPerformPress() -> Bool { onClick?(segment.path); return true }

    override func draw(_ dirtyRect: NSRect) {
        guard hovering else { return }
        ShellTheme.Colors.buttonHover.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
    }
}

private final class StatusDot: NSView {
    var color: NSColor = .systemGreen { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }
}


/// The aggregate text; a click asks for the next one.
@MainActor
private final class AggregateButton: NSControl {
    var onClick: (() -> Void)?
    private let label = NSTextField(labelWithString: "")
    var title: String {
        get { label.stringValue }
        set { label.stringValue = newValue; invalidateIntrinsicContentSize() }
    }

    init() {
        super.init(frame: .zero)
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        label.textColor = ShellTheme.Colors.breadcrumbText
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        toolTip = "Click to switch between SUM, AVG, MIN, MAX and COUNT"
        setAccessibilityRole(.button)
        setAccessibilityLabel("Selection summary")
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { label.intrinsicContentSize }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
}
