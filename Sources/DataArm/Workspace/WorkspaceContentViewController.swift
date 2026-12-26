import AppKit

/// The centre island: banner, tab strip, tab content. The connection-colour strip runs along its top edge.
@MainActor
final class WorkspaceContentViewController: NSViewController {
    let tabBar = TabBarView()
    /// The 3 pt strip in the active connection's colour, over the top edge of the tab strip.
    let strip = ColorStripView()
    private let container = NSView()
    private let emptyState = EmptyStateView()
    private let banner = BannerView()
    private var shownContent: NSView?
    /// 2 pt accent bar over the top edge of the tab content while the active tab's session is busy.
    private let loadingBar = LoadingBarView()

    func setContentBusy(_ busy: Bool) { loadingBar.setActive(busy) }

    override func loadView() {
        let root = NSView()
        view = root
        container.wantsLayer = true
        container.setContentHuggingPriority(.defaultLow, for: .vertical)
        container.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        banner.isHidden = true

        let stack = NSStackView(views: [banner, tabBar, container])
        stack.orientation = .vertical
        stack.spacing = 0
        stack.alignment = .leading
        stack.distribution = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        for v in [banner, tabBar, container] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        strip.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(strip, positioned: .above, relativeTo: stack)

        emptyState.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(emptyState)
        loadingBar.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(loadingBar)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            strip.topAnchor.constraint(equalTo: root.topAnchor),
            strip.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            strip.heightAnchor.constraint(equalToConstant: ShellTheme.Metrics.colorStripHeight),
            loadingBar.topAnchor.constraint(equalTo: container.topAnchor),
            loadingBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            loadingBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            loadingBar.heightAnchor.constraint(equalToConstant: LoadingBarView.height),
            emptyState.topAnchor.constraint(equalTo: container.topAnchor),
            emptyState.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            emptyState.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
    }

    /// Shows `content` in the area under the tab bar. `nil` shows the empty state.
    func show(_ content: NSView?) {
        tabBar.isHidden = content == nil
        if shownContent === content { return }
        shownContent?.removeFromSuperview()
        shownContent = content
        emptyState.isHidden = content != nil
        tabBar.isHidden = content == nil
        guard let content else { return }
        content.translatesAutoresizingMaskIntoConstraints = false
        // No tab's content may ever draw over the tab strip or the status bar, whatever it does inside.
        container.clipsToBounds = true
        content.clipsToBounds = true
        container.addSubview(content, positioned: .below, relativeTo: loadingBar)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: container.topAnchor),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
    }

    /// The empty state says what to do next, which depends on whether anything is connected.
    func setEmptyHint(anyConnected: Bool) { emptyState.setConnected(anyConnected) }

    func showBanner(_ text: String, actionTitle: String?, busy: Bool = false, action: (() -> Void)?) {
        banner.configure(text: text, actionTitle: actionTitle, busy: busy, action: action)
        banner.isHidden = false
    }

    func hideBanner() { banner.isHidden = true }
}

/// The 3 pt strip in the active connection's colour. Changes colour with a short fade, so moving between a
/// production tab and a dev tab is impossible to miss.
final class ColorStripView: NSView {
    private(set) var color: NSColor = .clear

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = color.cgColor }
    }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true; updateLayer() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setColor(_ new: NSColor, animated: Bool) {
        guard new != color else { return }
        color = new
        guard let layer else { return }
        var cg: CGColor = .clear
        effectiveAppearance.performAsCurrentDrawingAppearance { cg = new.cgColor }
        if animated, ShellTheme.Motion.enabled {
            let a = CABasicAnimation(keyPath: "backgroundColor")
            a.fromValue = layer.presentation()?.backgroundColor ?? layer.backgroundColor
            a.toValue = cg
            a.duration = 0.15
            layer.add(a, forKey: "color")
        }
        layer.backgroundColor = cg
    }
}

private final class BannerView: NSView {
    private let icon = NSImageView()
    private let label = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton(title: "", target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private let closeButton = NSButton()
    private var handler: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        icon.image = ShellTheme.symbol("exclamationmark.triangle.fill", size: 13, description: "Warning")
        icon.contentTintColor = .systemOrange
        label.font = .systemFont(ofSize: 12)
        label.maximumNumberOfLines = 2
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.target = self
        button.action = #selector(clicked)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        closeButton.image = ShellTheme.symbol("xmark", size: 11, description: "Dismiss")
        closeButton.isBordered = false
        closeButton.imagePosition = .imageOnly
        closeButton.contentTintColor = ShellTheme.Colors.textSecondary
        closeButton.target = self
        closeButton.action = #selector(dismissClicked)
        closeButton.toolTip = "Dismiss"
        closeButton.setAccessibilityLabel("Dismiss")
        for v in [icon, label, button, spinner, closeButton] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: ShellTheme.Spacing.m),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: ShellTheme.Spacing.s),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
            spinner.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: ShellTheme.Spacing.s),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            button.leadingAnchor.constraint(equalTo: spinner.trailingAnchor, constant: ShellTheme.Spacing.s),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.leadingAnchor.constraint(equalTo: button.trailingAnchor, constant: ShellTheme.Spacing.s),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -ShellTheme.Spacing.m),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 20),
            closeButton.heightAnchor.constraint(equalToConstant: 20),
        ])
        setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = ShellTheme.Colors.bannerBackground.cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true; updateLayer() }

    func configure(text: String, actionTitle: String?, busy: Bool, action: (() -> Void)?) {
        label.stringValue = text
        button.title = actionTitle ?? ""
        button.isHidden = actionTitle == nil
        button.isEnabled = !busy
        handler = action
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        setAccessibilityLabel(text)
    }

    @objc private func clicked() { handler?() }
    /// Only hides the message. The connection stays lost; its tree row and the next query still say so.
    @objc private func dismissClicked() { isHidden = true }
}

/// Shown when no tab is open: the DataArm mark and the next step, quiet enough to sit under any work.
private final class EmptyStateView: NSView {
    private let title = NSTextField(labelWithString: "")
    private let keys = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        let mark = InitialsTileView()
        mark.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([mark.widthAnchor.constraint(equalToConstant: 44), mark.heightAnchor.constraint(equalToConstant: 44)])
        mark.alphaValue = 0.55
        title.font = ShellTheme.Fonts.chromeMedium
        title.textColor = ShellTheme.Colors.textSecondary
        keys.font = ShellTheme.Fonts.chrome
        keys.textColor = ShellTheme.Colors.textTertiary
        keys.alignment = .center
        let stack = NSStackView(views: [mark, title, keys])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.setCustomSpacing(16, after: mark)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -20),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
        ])
        setConnected(false)
        setAccessibilityLabel("No tab open")
    }
    required init?(coder: NSCoder) { fatalError() }

    func setConnected(_ connected: Bool) {
        title.stringValue = connected ? "No tab open" : "Expand a connection to connect"
        keys.stringValue = connected ? "⌘T New Console  ·  ⌘P Open Table  ·  ⌥⌘0 Consoles"
                                     : "⌘N New Connection  ·  ⌘T New Console"
    }
}
