import AppKit
import DataArmCore

/// A small rounded label: "PRODUCTION", "STAGING", "READ-ONLY".
final class PillView: NSView {
    enum Style { case tinted, solid }

    private let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let color: NSColor
    private let style: Style

    init(text: String, color: NSColor, style: Style = .tinted, symbol: String? = nil) {
        self.color = color
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        label.stringValue = text
        label.font = .systemFont(ofSize: 10, weight: .bold)
        label.textColor = style == .solid ? .white : color
        label.setContentHuggingPriority(.required, for: .horizontal)
        var views: [NSView] = []
        if let symbol {
            icon.image = ShellTheme.symbol(symbol, size: 9, weight: .bold, description: text)
            icon.contentTintColor = style == .solid ? .white : color
            views.append(icon)
        }
        views.append(label)
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: 2, left: 7, bottom: 2, right: 7)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityLabel(text.capitalized)
        setAccessibilityRole(.staticText)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.cornerRadius = 4
        layer?.cornerCurve = .continuous
        effectiveAppearance.performAsCurrentDrawingAppearance {
            switch style {
            case .solid:
                layer?.backgroundColor = color.cgColor
                layer?.borderWidth = 0
            case .tinted:
                layer?.backgroundColor = color.withAlphaComponent(0.16).cgColor
                layer?.borderColor = color.withAlphaComponent(0.35).cgColor
                layer?.borderWidth = 0.5
            }
        }
    }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true; updateLayer() }
}

extension ConnectionProfile {
    /// Pills describing the profile: environment (not for local) and read-only. `solid` is for the toolbar.
    @MainActor
    func badges(solid: Bool) -> [PillView] {
        var out: [PillView] = []
        if environment != .local {
            let c = ShellTheme.Colors.environment(environment)
            let pill = PillView(text: ShellTheme.environmentLabel(environment), color: c,
                                style: solid && environment == .production ? .solid : .tinted)
            pill.toolTip = environment == .production ? "Production connection: real data, take care" : "\(ShellTheme.environmentLabel(environment).capitalized) connection"
            out.append(pill)
        }
        if readOnly {
            let pill = PillView(text: "READ-ONLY", color: .secondaryLabelColor, style: .tinted, symbol: "lock.fill")
            pill.toolTip = "Read-only: this connection cannot change data"
            out.append(pill)
        }
        return out
    }
}

/// The quiet mark on a production connection that can write: a pencil and `RW` in the warning colour, no fill.
final class WriteMark: NSView {
    static let tip = "Production with write access"
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "RW")

    init() {
        super.init(frame: .zero)
        let tint = NSColor.systemOrange
        icon.image = ShellTheme.symbol("pencil", size: 9, weight: .semibold, description: Self.tip)
        icon.contentTintColor = tint
        label.font = .systemFont(ofSize: 9, weight: .bold)
        label.textColor = tint
        let stack = NSStackView(views: [icon, label])
        stack.orientation = .horizontal
        stack.spacing = 1
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        toolTip = Self.tip
        setAccessibilityLabel("Write access")
        setAccessibilityRole(.staticText)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }
}

extension ConnectionProfile {
    /// The environment and the access in words, for tooltips: `Production · read-only`, `Production · write access`, `Staging`.
    var storyText: String {
        var text = ShellTheme.environmentLabel(environment).capitalized
        if environment == .development { text = "Development" }
        if readOnly { text += " · read-only" } else if environment == .production { text += " · write access" }
        return text
    }

    /// Production with write access: the one thing worth marking on a connection row.
    var writesProduction: Bool { environment == .production && !readOnly }
}
