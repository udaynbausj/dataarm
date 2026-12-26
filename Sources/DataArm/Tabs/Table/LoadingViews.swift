import AppKit

/// When the loading cues appear. One place, so the table, the tab strip and the tests agree.
enum LoadingTimeline {
    /// Nothing is shown for a load faster than this.
    static let threshold: TimeInterval = 0.15
    static func barVisible(elapsed: TimeInterval) -> Bool { elapsed >= threshold }
    static func pillVisible(elapsed: TimeInterval) -> Bool { elapsed >= threshold }
    static let dimmedAlpha: CGFloat = 0.55
}

/// A 2 pt indeterminate bar in the accent colour. `setActive(true)` shows it after the threshold;
/// `setActive(false)` fades it out. With Reduce Motion it is a still, softer bar.
@MainActor
final class LoadingBarView: NSView {
    static let height: CGFloat = 2
    private let segment = CALayer()
    private var task: Task<Void, Never>?
    private(set) var active = false
    private(set) var shown = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(segment)
        alphaValue = 0
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError("built in code") }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }

    func setActive(_ on: Bool) {
        guard on != active else { return }
        active = on
        task?.cancel()
        if on {
            task = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(LoadingTimeline.threshold * 1000)))
                guard let self, !Task.isCancelled, self.active else { return }
                self.appear()
            }
        } else {
            guard shown else { return }
            NSAnimationContext.runAnimationGroup({ c in c.duration = 0.2; self.animator().alphaValue = 0 }, completionHandler: { [weak self] in
                guard let self, !self.active else { return }
                self.shown = false; self.isHidden = true; self.segment.removeAllAnimations()
            })
        }
    }

    private func appear() {
        shown = true
        isHidden = false
        alphaValue = 1
        segment.backgroundColor = NSColor.controlAccentColor.cgColor
        layoutSegment()
        segment.removeAllAnimations()
        guard ShellTheme.Motion.enabled else { return }
        let w = max(bounds.width, 1)
        let slide = CABasicAnimation(keyPath: "position.x")
        slide.fromValue = -w * 0.15; slide.toValue = w * 1.15
        slide.duration = 1.1; slide.repeatCount = .infinity
        slide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        segment.add(slide, forKey: "slide")
    }

    private func layoutSegment() {
        let w = bounds.width
        if ShellTheme.Motion.enabled {
            segment.bounds = CGRect(x: 0, y: 0, width: w * 0.3, height: Self.height)
            segment.position = CGPoint(x: -w * 0.15, y: Self.height / 2)
        } else {
            segment.bounds = CGRect(x: 0, y: 0, width: w, height: Self.height)
            segment.position = CGPoint(x: w / 2, y: Self.height / 2)
            segment.opacity = 0.45
        }
    }

    override func layout() { super.layout(); if shown { layoutSegment() } }
}

/// Soft grey bars that stand in for rows on the first open, before any rows exist.
@MainActor
final class SkeletonRowsView: NSView {
    var rowHeight: CGFloat = 22
    var topInset: CGFloat = 0
    var gutter: CGFloat = 52

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirty: NSRect) {
        NSColor.textBackgroundColor.setFill(); bounds.fill()
        let fills: [CGFloat] = [0.62, 0.8, 0.5, 0.7, 0.9, 0.58, 0.74, 0.46]
        NSColor.labelColor.withAlphaComponent(0.07).setFill()
        var y = topInset, i = 0
        while y < bounds.height {
            let colWidth = (bounds.width - gutter - 16) / 4
            for c in 0..<4 {
                let w = colWidth * 0.78 * fills[(i + c * 3) % fills.count]
                NSBezierPath(roundedRect: NSRect(x: gutter + CGFloat(c) * colWidth + 10, y: y + 6, width: w, height: rowHeight - 12),
                             xRadius: 3, yRadius: 3).fill()
            }
            y += rowHeight; i += 1
        }
    }
}
