import AppKit
import QuartzCore
import DataArmCore

/// "All 12 | Local 3 | Dev 2 | Staging 2 | Production 5". A segmented row where the counts are dimmed,
/// which `NSSegmentedControl` cannot do. Segments with no connections are left out (All stays).
/// The selected pill slides to the new segment.
@MainActor
final class EnvironmentFilterBar: NSView {
    struct Segment {
        let environment: ConnectionEnvironment?
        let title: String
        let count: Int
    }

    private(set) var segments: [Segment] = []
    private(set) var selected: ConnectionEnvironment?
    var onChange: ((ConnectionEnvironment?) -> Void)?

    private let pill = CALayer()
    private var labels: [NSTextField] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        pill.cornerRadius = 5
        pill.cornerCurve = .continuous
        pill.borderWidth = 0.5
        layer?.addSublayer(pill)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel("Environment")
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 26).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    static func title(for env: ConnectionEnvironment) -> String {
        switch env {
        case .local: return "Local"
        case .development: return "Dev"
        case .staging: return "Staging"
        case .production: return "Production"
        }
    }

    func update(counts: [ConnectionEnvironment: Int], total: Int) {
        var list = [Segment(environment: nil, title: "All", count: total)]
        for env in ConnectionEnvironment.allCases {
            if let n = counts[env], n > 0 { list.append(Segment(environment: env, title: Self.title(for: env), count: n)) }
        }
        segments = list
        rebuildLabels()
        layoutSegments(animated: false)
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }

    func setSelected(_ env: ConnectionEnvironment?, animated: Bool) {
        selected = env
        styleLabels()
        layoutSegments(animated: animated)
    }

    private func rebuildLabels() {
        for l in labels { l.removeFromSuperview() }
        labels = segments.map { _ in
            let l = NSTextField(labelWithString: "")
            l.alignment = .center
            l.isSelectable = false
            l.lineBreakMode = .byClipping
            addSubview(l)
            return l
        }
        styleLabels()
    }

    private func styleLabels() {
        for (seg, label) in zip(segments, labels) {
            let isSelected = seg.environment == selected
            let centered = NSMutableParagraphStyle()
            centered.alignment = .center
            let text = NSMutableAttributedString(string: seg.title, attributes: [
                .paragraphStyle: centered,
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: isSelected ? NSColor.labelColor : NSColor.secondaryLabelColor,
            ])
            text.append(NSAttributedString(string: "  \(seg.count)", attributes: [
                .paragraphStyle: centered,
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.tertiaryLabelColor,
            ]))
            label.attributedStringValue = text
        }
    }

    private func pillFrame(at i: Int) -> CGRect {
        let w = bounds.width / CGFloat(max(segments.count, 1))
        return CGRect(x: CGFloat(i) * w + 2, y: 2, width: w - 4, height: bounds.height - 4)
    }

    private func layoutSegments(animated: Bool) {
        guard !segments.isEmpty else { return }
        let w = bounds.width / CGFloat(segments.count)
        for (i, label) in labels.enumerated() {
            let h = ceil(label.intrinsicContentSize.height)
            label.frame = CGRect(x: CGFloat(i) * w, y: (bounds.height - h) / 2, width: w, height: h)
        }
        let index = segments.firstIndex { $0.environment == selected } ?? 0
        let frame = pillFrame(at: index)
        CATransaction.begin()
        if animated && ShellTheme.Motion.enabled {
            CATransaction.setAnimationDuration(0.22)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        pill.frame = frame
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        layoutSegments(animated: false)
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.Colors.dynamic(light: NSColor(white: 0, alpha: 0.06),
                                                          dark: NSColor(white: 1, alpha: 0.08)).cgColor
            pill.backgroundColor = Theme.Colors.dynamic(light: NSColor.white, dark: NSColor(white: 1, alpha: 0.16)).cgColor
            pill.borderColor = NSColor.separatorColor.withAlphaComponent(0.5).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        needsDisplay = true
        updateLayer()
        styleLabels()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let w = bounds.width / CGFloat(max(segments.count, 1))
        let i = Int(p.x / w)
        guard i >= 0, i < segments.count else { return }
        choose(segments[i].environment)
    }

    func choose(_ env: ConnectionEnvironment?) {
        guard segments.contains(where: { $0.environment == env }), env != selected else { return }
        setSelected(env, animated: true)
        onChange?(env)
    }

    /// ⌘0 is All, ⌘1…⌘4 are the environments in order. Skips environments that are not shown.
    func chooseByShortcut(_ n: Int) -> Bool {
        if n == 0 { choose(nil); return true }
        let envs = ConnectionEnvironment.allCases
        guard n >= 1, n <= envs.count, segments.contains(where: { $0.environment == envs[n - 1] }) else { return false }
        choose(envs[n - 1])
        return true
    }

    override func accessibilityChildren() -> [Any]? {
        segments.enumerated().map { i, seg in
            let e = SegmentElement()
            e.setAccessibilityRole(.radioButton)
            e.setAccessibilityLabel("\(seg.title), \(seg.count) connections")
            e.setAccessibilityValue(seg.environment == selected ? 1 : 0)
            e.setAccessibilityParent(self)
            e.setAccessibilityFrameInParentSpace(pillFrame(at: i))
            e.press = { [weak self] in self?.choose(seg.environment) }
            return e
        }
    }
}

private final class SegmentElement: NSAccessibilityElement {
    var press: (() -> Void)?
    override func accessibilityPerformPress() -> Bool {
        press?()
        return true
    }
}
