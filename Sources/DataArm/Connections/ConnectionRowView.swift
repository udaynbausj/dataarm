import AppKit
import DataArmCore

/// What a row in the connection list shows besides the profile itself.
struct ConnectionRowState: Equatable {
    enum Phase: Equatable {
        case idle
        case connecting(spinner: Bool)
        case failed(String)
    }
    var phase = Phase.idle
}

final class ConnectionRowCellView: NSTableCellView {
    static let reuse = NSUserInterfaceItemIdentifier("connection.row")

    private let bar = NSView()
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let badges = NSStackView()
    private let spinner = NSProgressIndicator()

    override init(frame: NSRect) {
        super.init(frame: frame)
        bar.wantsLayer = true
        bar.layer?.cornerRadius = 2
        name.font = .systemFont(ofSize: 13, weight: .semibold)
        name.lineBreakMode = .byTruncatingTail
        detail.font = .systemFont(ofSize: 11)
        detail.maximumNumberOfLines = 2
        detail.lineBreakMode = .byTruncatingTail
        detail.isSelectable = false
        badges.orientation = .horizontal
        badges.spacing = 6
        badges.alignment = .centerY
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        for v in [bar, name, detail, badges, spinner] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        badges.setContentCompressionResistancePriority(.required, for: .horizontal)
        badges.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 22),
            bar.centerYAnchor.constraint(equalTo: centerYAnchor),
            bar.widthAnchor.constraint(equalToConstant: 4),
            bar.heightAnchor.constraint(equalToConstant: 30),
            name.leadingAnchor.constraint(equalTo: bar.trailingAnchor, constant: 10),
            name.bottomAnchor.constraint(equalTo: centerYAnchor, constant: -0.5),
            detail.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            detail.topAnchor.constraint(equalTo: centerYAnchor, constant: 1),
            badges.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -22),
            badges.centerYAnchor.constraint(equalTo: centerYAnchor),
            spinner.trailingAnchor.constraint(equalTo: badges.leadingAnchor, constant: -8),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            name.trailingAnchor.constraint(lessThanOrEqualTo: spinner.leadingAnchor, constant: -8),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: spinner.leadingAnchor, constant: -8),
            spinner.widthAnchor.constraint(equalToConstant: 16),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The marks at the right of the row as words, for the self-test.
    var debugBadgeNames: [String] {
        badges.arrangedSubviews.map { v in
            switch v {
            case is WriteMark: return "RW"
            case let i as NSImageView: return i.toolTip ?? "icon"
            default: return v.accessibilityLabel() ?? "?"
            }
        }
    }

    @MainActor
    func configure(profile: ConnectionProfile, state: ConnectionRowState) {
        name.stringValue = profile.name
        bar.layer?.backgroundColor = Theme.Colors.connection(profile.color).cgColor
        var text = "\(profile.user)@\(profile.host):\(profile.port)"
        if let db = profile.database, !db.isEmpty { text += " · \(db)" }
        detail.stringValue = text
        detail.textColor = .secondaryLabelColor
        let story = profile.storyText
        toolTip = story
        spinner.stopAnimation(nil)
        bar.layer?.removeAnimation(forKey: "pulse")

        switch state.phase {
        case .idle: break
        case .connecting(let showSpinner):
            detail.stringValue = "Connecting…"
            if ShellTheme.Motion.enabled {
                let pulse = CABasicAnimation(keyPath: "opacity")
                pulse.fromValue = 1
                pulse.toValue = 0.3
                pulse.duration = 0.7
                pulse.autoreverses = true
                pulse.repeatCount = .infinity
                pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                bar.layer?.add(pulse, forKey: "pulse")
            }
            if showSpinner { spinner.startAnimation(nil) }
        case .failed(let message):
            detail.stringValue = message
            detail.textColor = .systemRed
            toolTip = story + "\n" + message
        }

        for v in badges.arrangedSubviews {
            badges.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        if profile.ssh != nil {
            let g = NSImageView(image: ShellTheme.symbol("terminal", size: 11, description: "SSH tunnel") ?? NSImage())
            g.contentTintColor = .tertiaryLabelColor
            g.toolTip = "Through an SSH tunnel"
            badges.addArrangedSubview(g)
        }
        // The bar at the left already says which environment; only the exception is marked here, as in the tree.
        if profile.writesProduction { badges.addArrangedSubview(WriteMark()) }
        setAccessibilityLabel("\(profile.name), \(text)" + (profile.readOnly ? ", read-only" : ""))
    }
}

final class ConnectionGroupCellView: NSTableCellView {
    static let reuse = NSUserInterfaceItemIdentifier("connection.group")
    private let label = NSTextField(labelWithString: "")
    private let count = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .secondaryLabelColor
        count.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        count.textColor = .tertiaryLabelColor
        for v in [label, count] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            count.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 6),
            count.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(name: String, count n: Int) {
        label.stringValue = name
        count.stringValue = "\(n)"
        setAccessibilityLabel("\(name) group, \(n) connections")
    }
}


/// Row background: a rounded inset pill when selected. No hover shade: it could only be mistaken for a selection.
/// Text keeps its normal colour (no white-on-accent), so the pill stays calm in light and dark.
final class ConnectionRowBackground: NSTableRowView {
    private var pillRect: NSRect { bounds.insetBy(dx: 12, dy: 1) }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override func drawSelection(in dirtyRect: NSRect) {
        guard isSelected else { return }
        let color: NSColor = isEmphasized
            ? Theme.Colors.dynamic(light: NSColor.controlAccentColor.withAlphaComponent(0.16),
                                   dark: NSColor.controlAccentColor.withAlphaComponent(0.28))
            : Theme.Colors.dynamic(light: NSColor(white: 0, alpha: 0.07), dark: NSColor(white: 1, alpha: 0.10))
        color.setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: 9, yRadius: 9).fill()
    }

    override var isEmphasized: Bool { didSet { needsDisplay = true } }
}
