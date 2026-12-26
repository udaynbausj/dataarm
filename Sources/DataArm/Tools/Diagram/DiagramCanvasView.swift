import AppKit
import DataArmCore

@MainActor
protocol DiagramCanvasDelegate: AnyObject {
    func canvas(_ canvas: DiagramCanvasView, openTable name: String)
    /// Menu for a right-click: `tables` is empty on the empty canvas.
    func canvas(_ canvas: DiagramCanvasView, menuFor tables: [String], column: String?) -> NSMenu?
    /// Menu for a right-click on a line; `index` is into the scene's relations.
    func canvas(_ canvas: DiagramCanvasView, menuForRelation index: Int) -> NSMenu?
    /// The user dragged a link by hand. Returns a reason when it was refused.
    func canvas(_ canvas: DiagramCanvasView, createLinkFrom: (table: String, column: String), to: (table: String, column: String)) -> String?
    func canvasDidMoveBoxes(_ canvas: DiagramCanvasView)
    func canvasViewChanged(_ canvas: DiagramCanvasView)
}

/// The infinite grid with the boxes on it. World coordinates are the layout's; a world point `p` sits at
/// `p * scale + offset` in this view. Only what is on screen is drawn.
@MainActor
final class DiagramCanvasView: NSView {
    static let minScale: CGFloat = 0.10
    static let maxScale: CGFloat = 4.0

    weak var delegate: DiagramCanvasDelegate?

    /// Since macOS 14 a view may draw outside its own frame unless it says otherwise.
    /// Without this the grid painted over the tab strip above the diagram.
    override var clipsToBounds: Bool {
        get { true }
        set {}
    }

    var scene: DiagramScene? { didSet { cache.purge(); needsDisplay = true } }
    private(set) var scale: CGFloat = 1
    private(set) var offset: CGPoint = .zero
    var showsMinimap = true { didSet { needsDisplay = true } }

    private let cache = DiagramBoxCache()
    private let tooltip = NSTextField(labelWithString: "")
    private var spaceDown = false
    private var zooming = false
    private var zoomIdle: Timer?
    private var animTimer: Timer?
    private var anim: (from: (CGPoint, CGFloat), to: (CGPoint, CGFloat), start: CFTimeInterval, duration: Double)?
    private(set) var lastFrameMS: Double = 0

    private enum Drag {
        case none
        case pan(start: CGPoint, offset: CGPoint)
        case move(last: CGPoint, moved: Bool)
        case band(start: CGPoint, additive: Bool, base: Set<String>)
        case minimap
        case link(from: (table: String, column: String), to: CGPoint)
    }
    private var drag = Drag.none
    private var bandRect: CGRect?
    private var mouseInside: CGPoint?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        tooltip.font = .systemFont(ofSize: 12)
        tooltip.textColor = .labelColor
        tooltip.backgroundColor = .windowBackgroundColor
        tooltip.drawsBackground = true
        tooltip.isBordered = false
        tooltip.wantsLayer = true
        tooltip.layer?.cornerRadius = 5
        tooltip.layer?.borderWidth = 1
        tooltip.isHidden = true
        addSubview(tooltip)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Entity relationship diagram")
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for a in trackingAreas { removeTrackingArea(a) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func viewDidChangeEffectiveAppearance() { cache.purge(); needsDisplay = true }

    // MARK: Coordinates

    func world(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - offset.x) / scale, y: (p.y - offset.y) / scale) }
    func viewPoint(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * scale + offset.x, y: p.y * scale + offset.y) }
    var visibleWorld: CGRect { CGRect(x: -offset.x / scale, y: -offset.y / scale, width: bounds.width / scale, height: bounds.height / scale) }

    func setView(scale s: CGFloat, offset o: CGPoint, notify: Bool = true) {
        let newScale = min(max(s, Self.minScale), Self.maxScale)
        if abs(newScale - scale) > 1e-4 {
            // Boxes are stretched while the zoom moves and redrawn sharp once it rests.
            zooming = true
            zoomIdle?.invalidate()
            zoomIdle = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.zooming = false; self?.needsDisplay = true }
            }
        }
        scale = newScale
        offset = o
        needsDisplay = true
        if notify { delegate?.canvasViewChanged(self) }
    }

    func zoom(by factor: CGFloat, around p: CGPoint? = nil) {
        let anchor = p ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let s = min(max(scale * factor, Self.minScale), Self.maxScale)
        let k = s / scale
        setView(scale: s, offset: CGPoint(x: anchor.x - (anchor.x - offset.x) * k, y: anchor.y - (anchor.y - offset.y) * k))
    }

    func zoomTo(_ s: CGFloat, animated: Bool = true) {
        let anchor = CGPoint(x: bounds.midX, y: bounds.midY)
        let c = min(max(s, Self.minScale), Self.maxScale)
        let k = c / scale
        go(scale: c, offset: CGPoint(x: anchor.x - (anchor.x - offset.x) * k, y: anchor.y - (anchor.y - offset.y) * k), animated: animated)
    }

    func fit(animated: Bool = true) {
        guard let scene, !scene.tables.isEmpty else { return }
        let r = scene.contentBounds.insetBy(dx: -40, dy: -40)
        guard bounds.width > 20, bounds.height > 20, r.width > 0, r.height > 0 else { return }
        let s = min(min(bounds.width / r.width, bounds.height / r.height), 1)
        let c = max(s, Self.minScale)
        go(scale: c, offset: CGPoint(x: bounds.midX - r.midX * c, y: bounds.midY - r.midY * c), animated: animated)
    }

    func center(on rect: CGRect, scale target: CGFloat? = nil, animated: Bool = true) {
        let s = min(max(target ?? max(scale, 0.8), Self.minScale), Self.maxScale)
        go(scale: s, offset: CGPoint(x: bounds.midX - rect.midX * s, y: bounds.midY - rect.midY * s), animated: animated)
    }

    private func go(scale s: CGFloat, offset o: CGPoint, animated: Bool) {
        animTimer?.invalidate()
        guard animated, ShellTheme.Motion.enabled else { anim = nil; setView(scale: s, offset: o); return }
        anim = ((offset, scale), (o, s), CACurrentMediaTime(), 0.32)
        startTimer()
    }

    func flash(_ table: String) {
        scene?.flash = (table, CACurrentMediaTime())
        startTimer()
        needsDisplay = true
    }

    private func startTimer() {
        guard animTimer == nil || animTimer?.isValid == false else { return }
        animTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { t.invalidate(); return }
                let now = CACurrentMediaTime()
                var busy = false
                if let a = self.anim {
                    let p = min((now - a.start) / a.duration, 1)
                    let e = CGFloat(1 - pow(1 - p, 3))
                    // Zoom is interpolated in log space so it feels even.
                    let s = a.from.1 * pow(a.to.1 / a.from.1, e)
                    self.setView(scale: s, offset: CGPoint(x: a.from.0.x + (a.to.0.x - a.from.0.x) * e,
                                                           y: a.from.0.y + (a.to.0.y - a.from.0.y) * e), notify: p >= 1)
                    if p >= 1 { self.anim = nil } else { busy = true }
                }
                if let f = self.scene?.flash {
                    if now - f.start < 1.4 { busy = true; self.needsDisplay = true } else { self.scene?.flash = nil; self.needsDisplay = true }
                }
                if !busy { t.invalidate(); self.animTimer = nil }
            }
        }
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let started = CACurrentMediaTime()
        if let scene {
            DiagramRenderer.draw(scene: scene, ctx: ctx, area: dirtyRect, scale: scale, offset: offset,
                                 backing: window?.backingScaleFactor ?? 2, cache: cache,
                                 dark: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua,
                                 time: CACurrentMediaTime(), zooming: zooming)
        } else {
            DiagramTheme.canvas.setFill()
            ctx.fill(dirtyRect)
        }
        if let b = bandRect {
            DiagramTheme.selection.withAlphaComponent(0.12).setFill()
            ctx.fill(b)
            DiagramTheme.selection.withAlphaComponent(0.8).setStroke()
            ctx.setLineWidth(1)
            ctx.stroke(b.insetBy(dx: 0.5, dy: 0.5))
        }
        drawRubberLine(ctx)
        drawMinimap(ctx)
        lastFrameMS = (CACurrentMediaTime() - started) * 1000
    }

    // MARK: Minimap

    private var minimapRect: CGRect {
        let w: CGFloat = 190, h: CGFloat = 124
        return CGRect(x: bounds.maxX - w - 14, y: bounds.maxY - h - 14, width: w, height: h)
    }

    private var minimapVisible: Bool { showsMinimap && (scene?.tables.count ?? 0) >= 10 && bounds.width > 400 }

    private func minimapTransform() -> (scale: CGFloat, origin: CGPoint)? {
        guard let scene, !scene.contentBounds.isNull else { return nil }
        let m = minimapRect.insetBy(dx: 6, dy: 6)
        let world = scene.contentBounds.union(visibleWorld)
        let s = min(m.width / world.width, m.height / world.height)
        return (s, CGPoint(x: m.midX - world.midX * s, y: m.midY - world.midY * s))
    }

    private func drawMinimap(_ ctx: CGContext) {
        guard minimapVisible, let scene, let t = minimapTransform() else { return }
        let r = minimapRect
        let panel = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
        DiagramTheme.minimapBackground.withAlphaComponent(0.92).setFill()
        panel.fill()
        ctx.saveGState()
        panel.addClip()
        DiagramTheme.glyph.withAlphaComponent(0.55).setFill()
        for tbl in scene.tables {
            guard let b = scene.rect(of: tbl.name) else { continue }
            ctx.fill(CGRect(x: b.minX * t.scale + t.origin.x, y: b.minY * t.scale + t.origin.y,
                            width: max(b.width * t.scale, 1.5), height: max(b.height * t.scale, 1.5)))
        }
        let v = visibleWorld
        let vr = CGRect(x: v.minX * t.scale + t.origin.x, y: v.minY * t.scale + t.origin.y, width: v.width * t.scale, height: v.height * t.scale)
        DiagramTheme.selection.withAlphaComponent(0.15).setFill()
        ctx.fill(vr)
        DiagramTheme.selection.setStroke()
        ctx.setLineWidth(1.2)
        ctx.stroke(vr)
        ctx.restoreGState()
        DiagramTheme.boxBorder.setStroke()
        panel.lineWidth = 1
        panel.stroke()
    }

    private func minimapNavigate(_ p: CGPoint) {
        guard let t = minimapTransform() else { return }
        let w = CGPoint(x: (p.x - t.origin.x) / t.scale, y: (p.y - t.origin.y) / t.scale)
        setView(scale: scale, offset: CGPoint(x: bounds.midX - w.x * scale, y: bounds.midY - w.y * scale))
    }

    // MARK: Mouse

    private func localPoint(_ e: NSEvent) -> CGPoint { convert(e.locationInWindow, from: nil) }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        guard let scene else { return }
        let p = localPoint(e)
        anim = nil
        if minimapVisible, minimapRect.contains(p) { drag = .minimap; minimapNavigate(p); return }
        if spaceDown || e.modifierFlags.contains(.option) { drag = .pan(start: p, offset: offset); NSCursor.closedHand.set(); return }
        let w = world(p)
        let additive = e.modifierFlags.contains(.shift) || e.modifierFlags.contains(.command)
        if let name = scene.topTable(at: w) {
            // The icon strip at the left of a row starts a link; the rest of the box moves it.
            if scale >= 0.35, e.clickCount == 1, !additive, let r = scene.rect(of: name), w.x - r.minX < 26,
               let c = scene.column(at: w, in: name) {
                drag = .link(from: (name, c.name), to: p)
                needsDisplay = true
                return
            }
            if e.clickCount == 2 { delegate?.canvas(self, openTable: name); return }
            if additive {
                if scene.selection.contains(name) { scene.selection.remove(name) } else { scene.selection.insert(name) }
            } else if !scene.selection.contains(name) {
                scene.selection = [name]
            }
            drag = scene.selection.contains(name) ? .move(last: w, moved: false) : .none
        } else {
            let base = additive ? scene.selection : []
            if !additive { scene.selection = [] }
            drag = .band(start: p, additive: additive, base: base)
        }
        needsDisplay = true
    }

    override func mouseDragged(with e: NSEvent) {
        guard let scene else { return }
        let p = localPoint(e)
        switch drag {
        case .pan(let start, let off):
            setView(scale: scale, offset: CGPoint(x: off.x + p.x - start.x, y: off.y + p.y - start.y))
        case .move(let last, _):
            let w = world(p)
            scene.move(scene.selection, by: CGSize(width: w.x - last.x, height: w.y - last.y))
            drag = .move(last: w, moved: true)
            needsDisplay = true
        case .band(let start, _, let base):
            let r = CGRect(x: min(start.x, p.x), y: min(start.y, p.y), width: abs(p.x - start.x), height: abs(p.y - start.y))
            bandRect = r
            let wr = CGRect(x: (r.minX - offset.x) / scale, y: (r.minY - offset.y) / scale, width: r.width / scale, height: r.height / scale)
            scene.selection = base.union(scene.tables.map(\.name).filter { scene.rect(of: $0)?.intersects(wr) == true })
            needsDisplay = true
        case .minimap:
            minimapNavigate(p)
        case .link(let from, _):
            drag = .link(from: from, to: p)
            needsDisplay = true
        case .none: break
        }
    }

    override func mouseUp(with e: NSEvent) {
        if case .move(_, true) = drag {
            scene?.saveOrigins()
            delegate?.canvasDidMoveBoxes(self)
        }
        if case .pan = drag { NSCursor.arrow.set() }
        if case .link(let from, _) = drag { finishLink(from: from, at: localPoint(e)) }
        drag = .none
        bandRect = nil
        needsDisplay = true
    }

    /// What a link dropped at view point `p` would point at: a row, or the title (= the table's primary key).
    private func linkTarget(at p: CGPoint) -> (table: String, column: String)? {
        guard let scene else { return nil }
        let w = world(p)
        guard let name = scene.topTable(at: w), let r = scene.rect(of: name), let t = scene.tableByName[name] else { return nil }
        if w.y - r.minY < DiagramBox.titleHeight {
            let keys = t.columns.filter(\.isPrimaryKey)
            return keys.count == 1 ? (name, keys[0].name) : nil
        }
        return scene.column(at: w, in: name).map { (name, $0.name) }
    }

    private func finishLink(from: (table: String, column: String), at p: CGPoint) {
        guard let scene else { return }
        guard let to = linkTarget(at: p) else {
            if scene.topTable(at: world(p)) != nil { flashHint("That table has no single-column primary key; drop on a column row", at: p) }
            return
        }
        if to.table == from.table && to.column == from.column { return }
        if let why = delegate?.canvas(self, createLinkFrom: from, to: to) { flashHint(why, at: p) }
    }

    private var hintTimer: Timer?
    func flashHint(_ text: String, at p: CGPoint) {
        showTooltip(text, at: p)
        hintTimer?.invalidate()
        hintTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.tooltip.isHidden = true }
        }
    }

    private func drawRubberLine(_ ctx: CGContext) {
        guard case .link(let from, let to) = drag, let scene, let r = scene.rect(of: from.table), let t = scene.tableByName[from.table] else { return }
        let y = r.minY + DiagramBox.rowCenterY(of: from.column, in: t, mode: scene.state.columnMode)
        let start = viewPoint(CGPoint(x: world(to).x >= r.midX ? r.maxX : r.minX, y: y))
        ctx.saveGState()
        ctx.setStrokeColor(DiagramVirtualStyle.color.cgColor)
        ctx.setLineWidth(2)
        ctx.setLineDash(phase: 0, lengths: [8, 4])
        ctx.move(to: start); ctx.addLine(to: to); ctx.strokePath()
        ctx.restoreGState()
        if let target = linkTarget(at: to), let tr = scene.rect(of: target.table), let tt = scene.tableByName[target.table] {
            let ty = tr.minY + DiagramBox.rowCenterY(of: target.column, in: tt, mode: scene.state.columnMode)
            let v = CGRect(x: tr.minX * scale + offset.x, y: (ty - DiagramBox.rowHeight / 2) * scale + offset.y, width: tr.width * scale, height: DiagramBox.rowHeight * scale)
            DiagramVirtualStyle.color.withAlphaComponent(0.25).setFill()
            ctx.fill(v)
        }
    }

    override func mouseMoved(with e: NSEvent) {
        let p = localPoint(e)
        mouseInside = p
        updateHover(p)
    }

    override func mouseExited(with e: NSEvent) {
        mouseInside = nil
        guard let scene else { return }
        scene.hoverTable = nil; scene.hoverRelation = nil; scene.hoverRow = nil
        tooltip.isHidden = true
        needsDisplay = true
    }

    /// Public so a screenshot run can place the pointer without a mouse.
    func updateHover(_ p: CGPoint) {
        guard let scene else { return }
        if minimapVisible, minimapRect.contains(p) { clearHover(); return }
        let w = world(p)
        var table: String?, relation: Int?
        var row: (String, String)?
        var text: String?
        if let t = scene.topTable(at: w) {
            table = t
            if scale >= 0.35, let c = scene.column(at: w, in: t) { row = (t, c.name) }
        } else if let i = scene.relation(near: w, tolerance: 6 / scale) {
            relation = i
            text = DiagramVirtualStyle.tooltip(scene.relations[i])
        }
        let changed = scene.hoverTable != table || scene.hoverRelation != relation || scene.hoverRow?.table != row?.0 || scene.hoverRow?.column != row?.1
        scene.hoverTable = table
        scene.hoverRelation = relation
        scene.hoverRow = row.map { (table: $0.0, column: $0.1) }
        if let text { showTooltip(text, at: p) } else { tooltip.isHidden = true }
        if changed || text != nil { needsDisplay = true }
        NSCursor.arrow.set()
    }

    private func clearHover() {
        guard let scene else { return }
        scene.hoverTable = nil; scene.hoverRelation = nil; scene.hoverRow = nil
        tooltip.isHidden = true
        needsDisplay = true
    }

    private func showTooltip(_ text: String, at p: CGPoint) {
        tooltip.maximumNumberOfLines = 0
        tooltip.stringValue = text.split(separator: "\n", omittingEmptySubsequences: false).map { " \($0) " }.joined(separator: "\n")
        tooltip.sizeToFit()
        var f = tooltip.frame
        f.size.width += 6; f.size.height += 6
        f.origin = CGPoint(x: min(p.x + 14, bounds.maxX - f.width - 6), y: min(p.y + 18, bounds.maxY - f.height - 6))
        tooltip.frame = f
        tooltip.layer?.borderColor = NSColor.separatorColor.cgColor
        tooltip.isHidden = false
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let scene else { return nil }
        let w = world(localPoint(event))
        if let name = scene.topTable(at: w) {
            if !scene.selection.contains(name) { scene.selection = [name]; needsDisplay = true }
            return delegate?.canvas(self, menuFor: scene.selection.sorted(), column: scale >= 0.35 ? scene.column(at: w, in: name)?.name : nil)
        }
        if let i = scene.relation(near: w, tolerance: 6 / scale) { return delegate?.canvas(self, menuForRelation: i) }
        return delegate?.canvas(self, menuFor: [], column: nil)
    }

    // MARK: Scroll, pinch, keys

    override func scrollWheel(with e: NSEvent) {
        let p = localPoint(e)
        let unit: CGFloat = e.hasPreciseScrollingDeltas ? 1 : 10
        if e.modifierFlags.contains(.command) {
            zoom(by: exp(e.scrollingDeltaY * unit * 0.012), around: p)
        } else {
            anim = nil
            setView(scale: scale, offset: CGPoint(x: offset.x + e.scrollingDeltaX * unit, y: offset.y + e.scrollingDeltaY * unit))
        }
    }

    override func magnify(with e: NSEvent) { zoom(by: 1 + e.magnification, around: localPoint(e)) }

    override func smartMagnify(with e: NSEvent) {
        if abs(scale - 1) < 0.01 { fit() } else { zoomTo(1) }
    }

    override func keyDown(with e: NSEvent) {
        if e.keyCode == 49 { spaceDown = true; NSCursor.openHand.set(); return }
        if e.keyCode == 53 { scene?.selection = []; needsDisplay = true; return }
        super.keyDown(with: e)
    }

    override func keyUp(with e: NSEvent) {
        if e.keyCode == 49 { spaceDown = false; NSCursor.arrow.set(); return }
        super.keyUp(with: e)
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        delegate?.canvasViewChanged(self)
    }

    // MARK: Rendering for tests and export

    var boxesMadeSoFar: Int { cache.made }
}
