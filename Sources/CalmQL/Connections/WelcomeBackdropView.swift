import AppKit
import QuartzCore

/// Soft coloured blobs that drift slowly behind the logo. Pure Core Animation: radial gradient layers with
/// looping position and opacity animations, so nothing is drawn or timed on the main thread.
/// The colours come from the system accent colour. Animation pauses when the window is hidden or the
/// app is in the background, and never starts under reduced motion.
@MainActor
final class WelcomeBackdropView: NSView {
    private struct Spec {
        let size: CGFloat
        let hueShift: CGFloat
        let anchor: CGPoint      // base centre, as a fraction of the view
        let reach: CGPoint       // radius of the loop, as a fraction of the view
        let period: Double       // seconds per loop; no two are a multiple of each other
        let breathe: Double      // seconds per opacity cycle
        let swell: Double        // seconds per scale cycle
        let lightAlpha: CGFloat
        let darkAlpha: CGFloat
    }

    private let specs = [
        Spec(size: 440, hueShift: 0, anchor: CGPoint(x: 0.30, y: 0.72), reach: CGPoint(x: 0.28, y: 0.20), period: 11, breathe: 7, swell: 10, lightAlpha: 0.42, darkAlpha: 0.55),
        Spec(size: 390, hueShift: 0.07, anchor: CGPoint(x: 0.72, y: 0.42), reach: CGPoint(x: 0.26, y: 0.24), period: 13, breathe: 9, swell: 12, lightAlpha: 0.36, darkAlpha: 0.50),
        Spec(size: 350, hueShift: -0.05, anchor: CGPoint(x: 0.40, y: 0.18), reach: CGPoint(x: 0.27, y: 0.18), period: 9, breathe: 6, swell: 8, lightAlpha: 0.30, darkAlpha: 0.44),
        // A smaller, brighter blob on a wider path: the visible highlight.
        Spec(size: 230, hueShift: 0.03, anchor: CGPoint(x: 0.55, y: 0.55), reach: CGPoint(x: 0.34, y: 0.30), period: 14, breathe: 8, swell: 11, lightAlpha: 0.46, darkAlpha: 0.62),
    ]
    private var blobs: [CAGradientLayer] = []
    private var laidOutSize: CGSize = .zero
    private var paused = false
    private var observers: [NSObjectProtocol] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        for _ in specs {
            let g = CAGradientLayer()
            g.type = .radial
            g.locations = [0, 1]
            g.startPoint = CGPoint(x: 0.5, y: 0.5)
            g.endPoint = CGPoint(x: 1, y: 1)
            layer?.addSublayer(g)
            blobs.append(g)
        }
        setAccessibilityElement(false)
        NotificationCenter.default.addObserver(self, selector: #selector(accentChanged),
                                               name: NSColor.systemColorsDidChangeNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
        NotificationCenter.default.removeObserver(self)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // MARK: Colours

    @objc private func accentChanged() { updateColors() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let accent = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? .systemBlue
            var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            accent.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
            for (i, spec) in specs.enumerated() {
                var hue = h + (s < 0.15 ? 0 : spec.hueShift)   // graphite accent stays grey
                hue -= floor(hue)
                let c = NSColor(hue: hue, saturation: s < 0.15 ? s : max(s, 0.6), brightness: dark ? max(b, 0.85) : b, alpha: 1)
                let alpha = dark ? spec.darkAlpha : spec.lightAlpha
                blobs[i].colors = [c.withAlphaComponent(alpha).cgColor, c.withAlphaComponent(0).cgColor]
            }
        }
    }

    // MARK: Layout and animation

    override func layout() {
        super.layout()
        guard bounds.size != laidOutSize, bounds.width > 0 else { return }
        laidOutSize = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, spec) in specs.enumerated() {
            let g = blobs[i]
            g.bounds = CGRect(x: 0, y: 0, width: spec.size, height: spec.size)
            g.position = CGPoint(x: bounds.width * spec.anchor.x, y: bounds.height * spec.anchor.y)
            g.removeAllAnimations()
        }
        CATransaction.commit()
        updateColors()
        if ShellTheme.Motion.enabled { addAnimations() }
        applyPause()
    }

    private func addAnimations() {
        for (i, spec) in specs.enumerated() {
            let g = blobs[i]
            let rx = bounds.width * spec.reach.x, ry = bounds.height * spec.reach.y
            // A closed, lopsided loop that curves (cubic through 7 points) and moves faster and slower
            // along the way (uneven key times). Drawn relative to the base position (additive).
            let phase = CGFloat(i) * 1.9
            let n = 7
            var points: [NSValue] = []
            for k in 0...n {
                let t = CGFloat(k % n) / CGFloat(n) * 2 * .pi + phase
                let wobble = 1 + 0.3 * sin(2 * t + CGFloat(i))
                points.append(NSValue(point: CGPoint(x: rx * cos(t) * wobble, y: ry * sin(t) * (1.1 - 0.2 * cos(t)))))
            }
            let drift = CAKeyframeAnimation(keyPath: "position")
            drift.values = points
            drift.keyTimes = (0...n).map { k -> NSNumber in
                let u = Double(k) / Double(n)
                return NSNumber(value: u - 0.04 * sin(2 * .pi * u))   // eases in and out around the loop
            }
            drift.calculationMode = .cubic
            drift.isAdditive = true
            drift.duration = spec.period
            drift.repeatCount = .infinity
            g.add(drift, forKey: "drift")

            let swell = CABasicAnimation(keyPath: "transform.scale")
            swell.fromValue = 0.85
            swell.toValue = 1.2
            swell.duration = spec.swell
            swell.autoreverses = true
            swell.repeatCount = .infinity
            swell.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            g.add(swell, forKey: "swell")

            let breathe = CABasicAnimation(keyPath: "opacity")
            breathe.fromValue = 0.55
            breathe.toValue = 1
            breathe.duration = spec.breathe
            breathe.autoreverses = true
            breathe.repeatCount = .infinity
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            g.add(breathe, forKey: "breathe")
        }
    }

    // MARK: Pausing

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        guard let window else { return }
        let nc = NotificationCenter.default
        let refresh: (Notification) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.applyPause() } }
        observers.append(nc.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main, using: refresh))
        observers.append(nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main, using: refresh))
        observers.append(nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main, using: refresh))
        observers.append(nc.addObserver(forName: NSWindow.didMiniaturizeNotification, object: window, queue: .main, using: refresh))
        observers.append(nc.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: window, queue: .main, using: refresh))
        applyPause()
    }

    /// Screenshot runs never activate the app, so they ignore the "app is in the background" rule.
    private var appCounts: Bool { AppServices.shared?.options.screenshotMode == true || NSApp.isActive }

    private func applyPause() {
        guard let layer, let window else { return }
        let visible = window.occlusionState.contains(.visible) && !window.isMiniaturized
        let shouldRun = visible && appCounts
        if shouldRun == !paused { return }
        if shouldRun {
            let offset = layer.timeOffset
            layer.speed = 1
            layer.timeOffset = 0
            layer.beginTime = 0
            layer.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) - offset
            paused = false
        } else {
            layer.timeOffset = layer.convertTime(CACurrentMediaTime(), from: nil)
            layer.speed = 0
            paused = true
        }
    }
}
