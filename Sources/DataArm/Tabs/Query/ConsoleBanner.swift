import AppKit
import DataArmCore

/// The strip over a console whose connection is not live yet: "Connecting to Local Docker…", or why it failed
/// with Retry. The text stays editable underneath.
@MainActor
final class ConnectBannerView: NSView {
    enum State { case connecting, failed, idle }

    var onRetry: (() -> Void)?
    private let icon = NSImageView()
    private let spinner = NSProgressIndicator()
    private let label = NSTextField(labelWithString: "")
    private let button = NSButton(title: "Retry", target: nil, action: nil)
    private(set) var state: State = .idle

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        label.font = .systemFont(ofSize: 12)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.target = self
        button.action = #selector(retry)
        let line = HairlineView()
        for v in [icon, spinner, label, button, line] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: ShellTheme.Spacing.m),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            spinner.centerXAnchor.constraint(equalTo: icon.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.leadingAnchor, constant: 22),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            button.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: ShellTheme.Spacing.s),
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -ShellTheme.Spacing.m),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
            line.leadingAnchor.constraint(equalTo: leadingAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
            line.heightAnchor.constraint(equalToConstant: 1),
        ])
        setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { fatalError() }

    var text: String { label.stringValue }

    func show(_ state: State, text: String) {
        self.state = state
        isHidden = false
        label.stringValue = text
        setAccessibilityLabel(text)
        switch state {
        case .connecting:
            icon.image = nil
            spinner.startAnimation(nil)
            button.isHidden = true
        case .failed:
            spinner.stopAnimation(nil)
            icon.image = ShellTheme.symbol("exclamationmark.triangle.fill", size: 13, description: "Not connected")
            icon.contentTintColor = .systemOrange
            button.title = "Retry"
            button.isHidden = false
        case .idle:
            spinner.stopAnimation(nil)
            icon.image = ShellTheme.symbol("bolt.horizontal.circle", size: 13, description: "Not connected")
            icon.contentTintColor = .secondaryLabelColor
            button.title = "Connect"
            button.isHidden = false
        }
        needsDisplay = true
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (state == .failed ? ShellTheme.Colors.bannerBackground : ShellTheme.Colors.backdrop).cgColor
        }
    }

    @objc private func retry() { onRetry?() }
}
