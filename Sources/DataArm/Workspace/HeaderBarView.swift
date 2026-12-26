import AppKit
import DataArmCore

/// The row in the title bar, after the traffic lights: the connection switcher on the left, the panel and tool
/// buttons in the middle, the safety pills, search and settings on the right. A faint wash of the active
/// connection's colour runs in from the left, so production is visible even here.
@MainActor
final class HeaderBarView: NSView {
    /// Room the traffic lights take; the window controller sets it (0 in full screen).
    var leadingInset: CGFloat = 78 { didSet { if oldValue != leadingInset { leading.constant = leadingInset } } }

    let switcher = ConnectionSwitcherButton()
    let explorerButton = HeaderIconButton(symbol: "cylinder.split.1x2", tip: "Database Explorer (⌃⌘S)", size: 17)
    let servicesButton = HeaderIconButton(symbol: "play.rectangle", tip: "Services (⌘8)", size: 17)
    /// Red dot on the Services button: a statement failed while the panel was hidden.
    private let servicesDot = NSView()
    func setServicesAlert(_ on: Bool) { servicesDot.isHidden = !on }
    let consolesButton = HeaderIconButton(symbol: "sidebar.right", tip: "Consoles (⌥⌘0)", size: 16)
    let processButton = HeaderIconButton(symbol: "list.bullet.rectangle", tip: "Process List (⌥⌘P)", size: 16)
    let metricsButton = HeaderIconButton(symbol: "chart.xyaxis.line", tip: "Metrics (⌥⌘M)", size: 16)
    let moreButton = HeaderIconButton(symbol: "ellipsis", tip: "More", size: 16)
    let searchButton = HeaderIconButton(symbol: "magnifyingglass", tip: "Search Everywhere (⌘P)", size: 16)
    let settingsButton = HeaderIconButton(symbol: "gearshape", tip: "Settings", size: 16)
    /// PRODUCTION / READ-ONLY for the active tab's connection.
    let badgeStack = NSStackView()

    private var leading: NSLayoutConstraint!
    private var tint: NSColor = .clear

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        badgeStack.orientation = .horizontal
        badgeStack.spacing = 6
        badgeStack.setAccessibilityLabel("Connection")

        let middle = NSStackView(views: [explorerButton, servicesButton, consolesButton, processButton, metricsButton, moreButton])
        middle.orientation = .horizontal
        middle.spacing = 10
        servicesDot.wantsLayer = true
        servicesDot.layer?.backgroundColor = NSColor.systemRed.cgColor
        servicesDot.layer?.cornerRadius = 3.5
        servicesDot.isHidden = true
        servicesDot.translatesAutoresizingMaskIntoConstraints = false
        servicesButton.addSubview(servicesDot)
        NSLayoutConstraint.activate([servicesDot.widthAnchor.constraint(equalToConstant: 7), servicesDot.heightAnchor.constraint(equalToConstant: 7),
                                     servicesDot.topAnchor.constraint(equalTo: servicesButton.topAnchor, constant: 4),
                                     servicesDot.trailingAnchor.constraint(equalTo: servicesButton.trailingAnchor, constant: -4)])
        for b in [explorerButton, servicesButton, consolesButton, processButton, metricsButton, moreButton] { b.side = 30 }
        let right = NSStackView(views: [badgeStack, searchButton, settingsButton])
        right.orientation = .horizontal
        right.spacing = 8
        right.setCustomSpacing(14, after: badgeStack)
        for v in [switcher, middle, right] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        leading = switcher.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingInset)
        let centre = middle.centerXAnchor.constraint(equalTo: centerXAnchor)
        centre.priority = .defaultHigh
        NSLayoutConstraint.activate([
            leading,
            switcher.centerYAnchor.constraint(equalTo: topAnchor, constant: ShellTheme.Metrics.headerControlsCenter),
            switcher.trailingAnchor.constraint(lessThanOrEqualTo: middle.leadingAnchor, constant: -16),
            middle.centerYAnchor.constraint(equalTo: topAnchor, constant: ShellTheme.Metrics.headerControlsCenter),
            centre,
            right.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            right.centerYAnchor.constraint(equalTo: topAnchor, constant: ShellTheme.Metrics.headerControlsCenter),
            right.leadingAnchor.constraint(greaterThanOrEqualTo: middle.trailingAnchor, constant: 16),
        ])
        switcher.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setAccessibilityRole(.toolbar)
        setAccessibilityLabel("Window")
    }
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { true }

    /// A double-click on the empty row does what a double-click on a title bar does.
    override func mouseUp(with event: NSEvent) {
        guard event.clickCount == 2, let window else { return super.mouseUp(with: event) }
        if UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") == "Minimize" {
            window.performMiniaturize(nil)
        } else {
            window.performZoom(nil)
        }
    }

    func setTint(_ color: NSColor) {
        tint = color
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard tint != .clear, tint.alphaComponent > 0 else { return }
        // A short wash of the connection colour from the left edge, like DataGrip's project colour.
        let width = min(bounds.width * 0.45, 560)
        let strength: CGFloat = effectiveAppearance.isDark ? 0.20 : 0.14
        let gradient = NSGradient(colors: [tint.withAlphaComponent(strength), tint.withAlphaComponent(0)])
        gradient?.draw(in: NSRect(x: 0, y: 0, width: width, height: bounds.height), angle: 0)
    }

    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }

    func setBadges(_ views: [NSView]) {
        for v in badgeStack.arrangedSubviews { v.removeFromSuperview() }
        for v in views { badgeStack.addArrangedSubview(v) }
    }
}

extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
}

/// A borderless icon button with a rounded hover and "on" background, as in the reference's title bar.
@MainActor
final class HeaderIconButton: NSButton {
    var isOn = false { didSet { if oldValue != isOn { needsDisplay = true; setAccessibilityValue(isOn ? 1 : 0) } } }
    var side: CGFloat = 28 { didSet { invalidateIntrinsicContentSize() } }
    var tint: NSColor? { didSet { contentTintColor = tint ?? ShellTheme.Colors.iconTint } }
    private var hovering = false { didSet { if oldValue != hovering { needsDisplay = true } } }

    init(symbol: String, tip: String, size: CGFloat = 15) {
        super.init(frame: .zero)
        image = ShellTheme.symbol(symbol, size: size, weight: .regular, description: tip)
        imagePosition = .imageOnly
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        contentTintColor = ShellTheme.Colors.iconTint
        toolTip = tip
        setAccessibilityLabel(tip.components(separatedBy: " (").first ?? tip)
        focusRingType = .none
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: side, height: side) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for a in trackingAreas { removeTrackingArea(a) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        if isOn || hovering || isHighlighted {
            (isOn ? ShellTheme.Colors.buttonOn : ShellTheme.Colors.buttonHover).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        super.draw(dirtyRect)
    }
}

/// "▣ Connection name ⌄": the active connection (or DataArm) with a menu of connections and the environment filter.
@MainActor
final class ConnectionSwitcherButton: NSControl {
    private let tile = InitialsTileView()
    private let label = NSTextField(labelWithString: "DataArm")
    private let chevron = NSImageView()
    private var hovering = false { didSet { needsDisplay = true } }
    var onClick: ((ConnectionSwitcherButton) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = ShellTheme.Fonts.chromeMedium
        label.textColor = ShellTheme.Colors.textPrimary
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        chevron.image = ShellTheme.symbol("chevron.down", size: 9, weight: .semibold, description: nil)
        chevron.contentTintColor = ShellTheme.Colors.textSecondary
        let stack = NSStackView(views: [tile, label, chevron])
        stack.orientation = .horizontal
        stack.spacing = 7
        stack.setCustomSpacing(5, after: label)
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 5, bottom: 0, right: 7)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: 28),
            tile.widthAnchor.constraint(equalToConstant: 20),
            tile.heightAnchor.constraint(equalToConstant: 20),
        ])
        setAccessibilityRole(.popUpButton)
        toolTip = "Connections"
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(name: String?, color: NSColor?) {
        label.stringValue = name ?? "DataArm"
        tile.text = name.map(InitialsTileView.initials(of:)) ?? ""
        tile.color = color
        setAccessibilityLabel("Connection: \(name ?? "none")")
    }

    var title: String { label.stringValue }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for a in trackingAreas { removeTrackingArea(a) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { onClick?(self) }
    override func accessibilityPerformPress() -> Bool { onClick?(self); return true }

    override func draw(_ dirtyRect: NSRect) {
        guard hovering else { return }
        ShellTheme.Colors.buttonHover.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }
}

/// A small rounded square with a connection's initials in its colour; the DataArm mark when there is none.
@MainActor
final class InitialsTileView: NSView {
    var text = "" { didSet { needsDisplay = true } }
    var color: NSColor? { didSet { needsDisplay = true } }

    static func initials(of name: String) -> String {
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).filter { !$0.isEmpty }
        let letters = words.prefix(2).compactMap(\.first).map { String($0).uppercased() }
        return letters.joined().isEmpty ? "S" : letters.joined()
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds
        let path = NSBezierPath(roundedRect: r, xRadius: 4.5, yRadius: 4.5)
        if text.isEmpty {
            NSGradient(starting: ShellTheme.Logo.tileTop, ending: ShellTheme.Logo.tileBottom)?.draw(in: path, angle: -90)
            if let mark = ShellTheme.symbol("cylinder.split.1x2.fill", size: (r.height * 0.5).rounded(), weight: .semibold) {
                let tinted = mark.tinted(.white)
                let s = tinted.size
                tinted.draw(in: NSRect(x: r.midX - s.width / 2, y: r.midY - s.height / 2, width: s.width, height: s.height))
            }
            return
        }
        (color ?? ShellTheme.Colors.accent).blended(withFraction: 0.15, of: .black)?.setFill()
        path.fill()
        let font = NSFont.systemFont(ofSize: text.count > 1 ? 9.5 : 11, weight: .bold)
        let s = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
        let size = s.size()
        s.draw(at: NSPoint(x: r.midX - size.width / 2, y: r.midY - size.height / 2))
    }
}

extension NSImage {
    /// A copy drawn in one colour (for template symbols drawn by hand).
    func tinted(_ color: NSColor) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            self.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        return image
    }
}
