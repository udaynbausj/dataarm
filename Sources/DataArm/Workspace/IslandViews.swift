import AppKit

/// A rounded panel on the window's backdrop: the Database Explorer, the tabs, the consoles.
/// It clips what it holds to its rounded corners.
@MainActor
final class IslandView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerCurve = .continuous
    }
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.cornerRadius = Theme.Colors.islandCornerRadius
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = ShellTheme.Colors.island.cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true; updateLayer() }
}

/// Wraps a view controller's view in an island, so a split item shows a rounded panel.
@MainActor
final class IslandController: NSViewController {
    let child: NSViewController

    init(_ child: NSViewController) {
        self.child = child
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let island = IslandView()
        view = island
        addChild(child)
        child.view.translatesAutoresizingMaskIntoConstraints = false
        island.addSubview(child.view)
        NSLayoutConstraint.activate([
            child.view.topAnchor.constraint(equalTo: island.topAnchor),
            child.view.bottomAnchor.constraint(equalTo: island.bottomAnchor),
            child.view.leadingAnchor.constraint(equalTo: island.leadingAnchor),
            child.view.trailingAnchor.constraint(equalTo: island.trailingAnchor),
        ])
    }
}

/// A split view whose dividers are the gaps between islands: nothing is drawn there, so the backdrop shows.
/// Dragging a gap resizes; double-clicking one puts the panels back to their default widths.
@MainActor
final class IslandSplitView: NSSplitView {
    var onResetWidths: (() -> Void)?

    override var dividerThickness: CGFloat { Theme.Colors.islandGap }
    override func drawDivider(in rect: NSRect) {}
    override var isOpaque: Bool { false }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, dividerIndex(at: convert(event.locationInWindow, from: nil)) != nil {
            onResetWidths?()
            return
        }
        super.mouseDown(with: event)
    }

    /// The divider under `point`, with a little slack, since the gap is only a few points wide.
    private func dividerIndex(at point: NSPoint) -> Int? {
        let panes = arrangedSubviews.filter { !isSubviewCollapsed($0) }
        for (i, v) in panes.dropLast().enumerated() {
            let edge = v.frame.maxX
            if point.x >= edge - 2, point.x <= edge + dividerThickness + 2 { return i }
        }
        return nil
    }
}
