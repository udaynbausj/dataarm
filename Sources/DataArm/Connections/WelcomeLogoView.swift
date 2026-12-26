import AppKit
import QuartzCore

/// The database mark built from layers: a rounded tile and a cylinder of three stacked discs.
/// `play()` assembles it (tile fades and settles, discs drop in with a soft spring, a light sweep
/// crosses the tile). It rests afterwards. Clicking it plays again.
@MainActor
final class WelcomeLogoView: NSView {
    private let side: CGFloat
    private let stage = CALayer()
    private let tileHost = CALayer()
    private let tileClip = CALayer()
    private let gradient = CAGradientLayer()
    private let sweep = CAGradientLayer()
    private let discsHost = CALayer()
    private var discs: [CALayer] = []
    private var tops: [CALayer] = []

    init(side: CGFloat = 112) {
        self.side = side
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        wantsLayer = true
        layer?.masksToBounds = false
        build()
        setAccessibilityRole(.image)
        setAccessibilityLabel("DataArm")
        toolTip = "Click to replay"
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: side, height: side) }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// A layer that shows `gradient` through the shape of `path` (gradient fill, then an outline on top).
    private func shaded(_ path: CGPath, size: CGSize, top: IconArt.RGBA, bottom: IconArt.RGBA,
                        outline: CGFloat) -> CALayer {
        let host = CALayer()
        host.bounds = CGRect(origin: .zero, size: size)
        let g = CAGradientLayer()
        g.frame = host.bounds
        g.colors = [top.cg, bottom.cg]
        g.startPoint = CGPoint(x: 0.5, y: 1)
        g.endPoint = CGPoint(x: 0.5, y: 0)
        let mask = CAShapeLayer()
        mask.path = path
        g.mask = mask
        host.addSublayer(g)
        let line = CAShapeLayer()
        line.path = path
        line.fillColor = nil
        line.strokeColor = IconArt.ink.with(alpha: 0.55).cg
        line.lineWidth = outline
        line.lineJoin = .round
        host.addSublayer(line)
        return host
    }

    private func gradientLayer(_ stops: [(CGFloat, IconArt.RGBA)], radial: Bool, frame: CGRect,
                               center: CGPoint = CGPoint(x: 0.5, y: 0.5), radius: CGFloat = 1) -> CAGradientLayer {
        let g = CAGradientLayer()
        g.frame = frame
        g.colors = stops.map { $0.1.cg }
        g.locations = stops.map { NSNumber(value: Double($0.0)) }
        if radial {
            g.type = .radial
            g.startPoint = center
            g.endPoint = CGPoint(x: center.x + radius, y: center.y + radius)
        }
        return g
    }

    private func build() {
        guard let root = layer else { return }
        let inset = side * 0.06
        let tile = CGRect(x: inset, y: inset, width: side - 2 * inset, height: side - 2 * inset)
        let t = tile.width
        let local = CGRect(origin: .zero, size: tile.size)
        let outline = IconArt.tilePath(in: local)

        stage.frame = bounds
        root.addSublayer(stage)

        tileHost.frame = tile
        tileHost.shadowColor = NSColor.black.cgColor
        tileHost.shadowOpacity = 0.30
        tileHost.shadowRadius = side * 0.035
        tileHost.shadowOffset = CGSize(width: 0, height: -side * 0.015)
        tileHost.shadowPath = outline
        stage.addSublayer(tileHost)

        tileClip.frame = local
        tileClip.masksToBounds = true
        let clipMask = CAShapeLayer()
        clipMask.path = outline
        tileClip.mask = clipMask
        tileHost.addSublayer(tileClip)

        // Same layers as `IconArt.drawTile`: gradient, two blooms, light on top, shade at the bottom.
        gradient.frame = local
        gradient.colors = IconArt.tileStops.map { $0.color.cg }
        gradient.locations = IconArt.tileStops.map { NSNumber(value: Double($0.location)) }
        gradient.startPoint = CGPoint(x: 0, y: 1)
        gradient.endPoint = CGPoint(x: 1, y: 0)
        tileClip.addSublayer(gradient)
        tileClip.addSublayer(gradientLayer([(0, IconArt.bloomWarm), (1, IconArt.bloomWarm.with(alpha: 0))], radial: true,
                                           frame: local, center: CGPoint(x: 0.10, y: 0.04), radius: 0.90))
        tileClip.addSublayer(gradientLayer([(0, IconArt.bloomCool), (1, IconArt.bloomCool.with(alpha: 0))], radial: true,
                                           frame: local, center: CGPoint(x: 0.90, y: 0.96), radius: 0.60))
        let light = gradientLayer([(0, .init(1, 1, 1, 0.16)), (1, .init(1, 1, 1, 0))], radial: false, frame: local)
        light.startPoint = CGPoint(x: 0.5, y: 1)
        light.endPoint = CGPoint(x: 0.5, y: 0.55)
        tileClip.addSublayer(light)
        let shade = gradientLayer([(0, .init(0, 0, 0.1, 0.14)), (1, .init(0, 0, 0.1, 0))], radial: false, frame: local)
        shade.startPoint = CGPoint(x: 0.5, y: 0)
        shade.endPoint = CGPoint(x: 0.5, y: 0.30)
        tileClip.addSublayer(shade)

        let sweepWidth = t * 0.55
        sweep.bounds = CGRect(x: 0, y: 0, width: sweepWidth, height: t * 1.6)
        sweep.position = CGPoint(x: -sweepWidth, y: t / 2)
        sweep.colors = [NSColor.white.withAlphaComponent(0).cgColor,
                        NSColor.white.withAlphaComponent(0.22).cgColor,
                        NSColor.white.withAlphaComponent(0).cgColor]
        sweep.locations = [0, 0.5, 1]
        sweep.startPoint = CGPoint(x: 0, y: 0.5)
        sweep.endPoint = CGPoint(x: 1, y: 0.5)
        sweep.setAffineTransform(CGAffineTransform(rotationAngle: -.pi / 9))
        tileClip.addSublayer(sweep)

        let hairline = CAShapeLayer()
        hairline.path = IconArt.tilePath(in: local.insetBy(dx: 0.004 * t, dy: 0.004 * t))
        hairline.fillColor = nil
        hairline.strokeColor = NSColor.white.withAlphaComponent(0.16).cgColor
        hairline.lineWidth = 0.6
        tileHost.addSublayer(hairline)

        discsHost.frame = tileHost.frame
        stage.addSublayer(discsHost)

        let dw = IconArt.discWidth * t, lid = IconArt.lidHeight * t, body = IconArt.bodyHeight * t
        let h = lid + body
        let slab = IconArt.discPath(w: dw, lid: lid, body: body)
        let lidShape = IconArt.lidPath(w: dw, lid: lid, body: body)
        let line = IconArt.separation * t

        for i in 0..<3 {   // 0 is the top disc
            let p = IconArt.discPlacement(i)
            let d = shaded(slab, size: CGSize(width: dw, height: h), top: IconArt.discTop, bottom: IconArt.discBottom, outline: line)
            d.position = CGPoint(x: p.x * t + dw / 2, y: p.y * t + h / 2)
            d.setAffineTransform(CGAffineTransform(rotationAngle: p.tilt))
            d.zPosition = CGFloat(3 - i)
            d.shadowColor = IconArt.ink.cg
            d.shadowOpacity = 0.45
            d.shadowRadius = 0.022 * t
            d.shadowOffset = CGSize(width: 0, height: -0.018 * t)
            d.shadowPath = slab
            discsHost.addSublayer(d)
            discs.append(d)
            if i == 0 {
                let top = shaded(lidShape, size: CGSize(width: dw, height: h), top: IconArt.lidTop, bottom: IconArt.lidBottom, outline: line)
                top.position = CGPoint(x: dw / 2, y: h / 2)
                d.addSublayer(top)
                tops.append(top)
            }
        }
    }

    // MARK: Motion

    /// Plays the assembly. With reduced motion nothing moves and the finished mark is shown.
    func play() {
        finish()
        guard ShellTheme.Motion.enabled else { return }
        let start = CACurrentMediaTime()

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.92
        scale.toValue = 1
        scale.duration = 0.34
        scale.timingFunction = CAMediaTimingFunction(name: .easeOut)
        scale.fillMode = .backwards
        stage.add(scale, forKey: "assemble.scale")

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.24
        fade.fillMode = .backwards
        tileHost.add(fade, forKey: "assemble.fade")

        // Bottom disc lands first, so the stack builds up.
        for (n, i) in [2, 1, 0].enumerated() {
            let begin = start + 0.12 + Double(n) * 0.07
            let drop = CASpringAnimation(keyPath: "transform.translation.y")
            drop.fromValue = side * 0.14
            drop.toValue = 0
            drop.mass = 1
            drop.stiffness = 260
            drop.damping = 21
            drop.initialVelocity = 0
            drop.duration = min(drop.settlingDuration, 0.46)
            drop.beginTime = begin
            drop.fillMode = .backwards
            discs[i].add(drop, forKey: "assemble.drop")

            let appear = CABasicAnimation(keyPath: "opacity")
            appear.fromValue = 0
            appear.toValue = 1
            appear.duration = 0.14
            appear.beginTime = begin
            appear.fillMode = .backwards
            discs[i].add(appear, forKey: "assemble.appear")
        }

        let width = tileHost.bounds.width
        let move = CABasicAnimation(keyPath: "position.x")
        move.fromValue = -sweep.bounds.width
        move.toValue = width + sweep.bounds.width
        move.duration = 0.75
        move.beginTime = start + 0.62
        move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        sweep.add(move, forKey: "assemble.sweep")
    }

    /// Stops any running assembly; the layers already hold their finished values.
    func finish() {
        for l in [stage, tileHost, sweep] + discs { l.removeAllAnimations() }
    }

    override func mouseDown(with event: NSEvent) { play() }

    override func accessibilityPerformPress() -> Bool {
        play()
        return true
    }
}
