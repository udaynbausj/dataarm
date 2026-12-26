import AppKit
import DataArmCore

/// The plan as boxes on the same dark-grid canvas as the ER diagram. Leaves on the left, the result on the right.
/// Scroll pans, pinch or ⌘-scroll zooms, a click selects a box.
@MainActor
final class PlanDiagramView: NSView {
    static let boxWidth: CGFloat = 228
    static let boxHeight: CGFloat = 92
    private static let headerHeight: CGFloat = 30
    private static let gapX: CGFloat = 84
    private static let gapY: CGFloat = 18
    private static let margin: CGFloat = 28

    private(set) var plan: QueryPlan?
    private var findings: [PlanFinding] = []
    private var frames: [Int: CGRect] = [:]
    private(set) var selectedID: Int?
    private(set) var scale: CGFloat = 1
    private var offset = CGPoint(x: 24, y: 24)
    private var dragFrom: CGPoint?
    /// Until the person pans or zooms, a resize keeps the plan anchored at the result end.
    private var touched = false
    var onSelect: ((Int?) -> Void)?
    var onActivate: ((Int) -> Void)?
    /// Box rectangles in view coordinates, for the self-test.
    var boxFrames: [Int: CGRect] { frames.mapValues { r in CGRect(x: r.minX * scale + offset.x, y: r.minY * scale + offset.y, width: r.width * scale, height: r.height * scale) } }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    func load(_ plan: QueryPlan, findings: [PlanFinding]) {
        self.plan = plan
        self.findings = findings
        selectedID = nil
        touched = false
        layoutBoxes()
        home()
    }

    // MARK: Layout

    private func layoutBoxes() {
        frames = [:]
        guard let root = plan?.root else { return }
        var row: CGFloat = 0
        func depth(_ n: PlanNode) -> Int { 1 + (n.children.map(depth).max() ?? 0) }
        let maxDepth = depth(root)
        func place(_ n: PlanNode, level: Int) -> CGFloat {
            let x = CGFloat(maxDepth - 1 - level) * (Self.boxWidth + Self.gapX)
            let ys = n.children.map { place($0, level: level + 1) }
            let y: CGFloat
            if ys.isEmpty { y = row * (Self.boxHeight + Self.gapY); row += 1 } else { y = (ys.min()! + ys.max()!) / 2 }
            frames[n.id] = CGRect(x: x, y: y, width: Self.boxWidth, height: Self.boxHeight)
            return y
        }
        _ = place(root, level: 0)
    }

    private var contentBounds: CGRect { frames.values.reduce(CGRect.null) { $0.union($1) } }

    /// 100%, the result (right) end in view, a small plan centred. Never shrinks the text.
    func home() {
        let c = contentBounds
        guard !c.isNull, bounds.width > 10 else { return }
        scale = 1
        let w = c.width, h = c.height
        let x = w + 2 * Self.margin <= bounds.width ? (bounds.width - w) / 2 : bounds.width - Self.margin - w
        let y = h + 2 * Self.margin <= bounds.height ? (bounds.height - h) / 2 : Self.margin
        offset = CGPoint(x: x - c.minX, y: y - c.minY)
        needsDisplay = true
    }

    /// The whole plan in view. Only when asked for; it may go below 100%.
    func fit() {
        let c = contentBounds
        guard !c.isNull, bounds.width > 10 else { return }
        touched = true
        scale = min(1, max(0.25, min((bounds.width - 2 * Self.margin) / c.width, (bounds.height - 2 * Self.margin) / c.height)))
        offset = CGPoint(x: (bounds.width - c.width * scale) / 2 - c.minX * scale, y: (bounds.height - c.height * scale) / 2 - c.minY * scale)
        needsDisplay = true
    }

    func zoom(by factor: CGFloat, around p: CGPoint? = nil) {
        touched = true
        let anchor = p ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let new = min(2.5, max(0.25, scale * factor))
        let k = new / scale
        offset = CGPoint(x: anchor.x - (anchor.x - offset.x) * k, y: anchor.y - (anchor.y - offset.y) * k)
        scale = new
        needsDisplay = true
    }

    override func setFrameSize(_ s: NSSize) {
        let first = bounds.width < 10
        super.setFrameSize(s)
        if first || !touched { home() }
    }

    func select(_ id: Int?, reveal: Bool = false) {
        selectedID = id
        if reveal, let id, let f = frames[id] {
            let v = CGRect(x: f.minX * scale + offset.x, y: f.minY * scale + offset.y, width: f.width * scale, height: f.height * scale)
            if !bounds.insetBy(dx: 10, dy: 10).contains(v) {
                touched = true
                offset.x += bounds.midX - v.midX
                offset.y += bounds.midY - v.midY
            }
        }
        needsDisplay = true
        onSelect?(id)
    }

    // MARK: Colour

    /// Red marks the one dominant problem, amber the other notable ones; the rest stays neutral.
    private func accent(for id: Int) -> NSColor? {
        let here = findings.filter { $0.nodeID == id && $0.severity >= .warning }
        guard let worst = here.map(\.severity).max() else { return nil }
        if worst == .critical, findings.first(where: { $0.severity == .critical })?.nodeID == id { return .systemRed }
        return .systemOrange
    }
    private func positive(_ id: Int) -> Bool { findings.contains { $0.nodeID == id && $0.severity == .good } }
    private func misEstimated(_ id: Int) -> Bool { findings.contains { $0.nodeID == id && $0.title == "Estimate badly off" } }

    // MARK: Draw

    override func draw(_ dirtyRect: NSRect) {
        DiagramTheme.canvas.setFill()
        bounds.fill()
        drawGrid()
        guard let plan else { return }
        let maxRows = max(1, plan.nodes.compactMap { $0.rowsOut }.max() ?? 1)
        NSGraphicsContext.current?.saveGraphicsState()
        let t = NSAffineTransform()
        t.translateX(by: offset.x, yBy: offset.y)
        t.scale(by: scale)
        t.concat()
        for n in plan.nodes { for c in n.children { drawEdge(from: c, to: n, maxRows: maxRows) } }
        for n in plan.nodes { for c in n.children { drawEdgeLabel(from: c, to: n, maxRows: maxRows) } }
        for n in plan.nodes { drawBox(n) }
        NSGraphicsContext.current?.restoreGraphicsState()
    }

    /// Same grid as the ER diagram: 20pt cells, every fifth line darker.
    private func drawGrid() {
        let minor: CGFloat = 20
        func lines(step: CGFloat, skipMajor: Bool, color: NSColor) {
            let s = step * scale
            guard s > 3 else { return }
            let p = NSBezierPath()
            let first = Int(floor(-offset.x / s)), last = Int(ceil((bounds.width - offset.x) / s))
            for i in first...last where !(skipMajor && i % 5 == 0) {
                let x = (CGFloat(i) * s + offset.x).rounded() + 0.5
                p.move(to: CGPoint(x: x, y: 0)); p.line(to: CGPoint(x: x, y: bounds.height))
            }
            let fy = Int(floor(-offset.y / s)), ly = Int(ceil((bounds.height - offset.y) / s))
            for i in fy...ly where !(skipMajor && i % 5 == 0) {
                let y = (CGFloat(i) * s + offset.y).rounded() + 0.5
                p.move(to: CGPoint(x: 0, y: y)); p.line(to: CGPoint(x: bounds.width, y: y))
            }
            color.setStroke()
            p.lineWidth = 1
            p.stroke()
        }
        if minor * scale >= 4 {
            lines(step: minor, skipMajor: true, color: DiagramTheme.gridMinor)
            lines(step: minor * 5, skipMajor: false, color: DiagramTheme.gridMajor)
        } else {
            lines(step: minor * 5, skipMajor: false, color: DiagramTheme.gridMinor)
        }
    }

    private func edgeGeometry(from child: PlanNode, to parent: PlanNode, maxRows: Double) -> (path: NSBezierPath, mid: CGPoint, width: CGFloat, rows: Double)? {
        guard let a = frames[child.id], let b = frames[parent.id] else { return nil }
        let rows = child.rowsOut ?? 1
        // Log scale: 1 row is 1.5pt, the biggest flow is 8pt.
        let w = 1.5 + 6.5 * CGFloat(log10(max(rows, 1) + 1) / log10(maxRows + 1))
        let p0 = CGPoint(x: a.maxX, y: a.midY), p1 = CGPoint(x: b.minX, y: b.midY)
        let midX = (p0.x + p1.x) / 2
        let path = NSBezierPath()
        path.move(to: p0)
        path.curve(to: p1, controlPoint1: CGPoint(x: midX, y: p0.y), controlPoint2: CGPoint(x: midX, y: p1.y))
        path.lineWidth = w
        path.lineCapStyle = .round
        return (path, CGPoint(x: midX, y: (p0.y + p1.y) / 2), w, rows)
    }

    private func drawEdge(from child: PlanNode, to parent: PlanNode, maxRows: Double) {
        guard let e = edgeGeometry(from: child, to: parent, maxRows: maxRows) else { return }
        let hot = selectedID == child.id || selectedID == parent.id
        (hot ? DiagramTheme.edgeHighlight : DiagramTheme.edge).withAlphaComponent(hot ? 0.9 : 0.5).setStroke()
        e.path.stroke()
    }

    /// Drawn after all lines, so a label is never cut by another edge. It sits above the line with a faint backing.
    private func drawEdgeLabel(from child: PlanNode, to parent: PlanNode, maxRows: Double) {
        guard let e = edgeGeometry(from: child, to: parent, maxRows: maxRows) else { return }
        let label = (PlanAdvisor.compact(e.rows) + (e.rows == 1 ? " row" : " rows")) as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: DiagramTheme.comment, .foregroundColor: DiagramTheme.text]
        let size = label.size(withAttributes: attrs)
        let at = CGPoint(x: e.mid.x - size.width / 2, y: e.mid.y - size.height - e.width / 2 - 6)
        let pill = CGRect(x: at.x - 5, y: at.y - 1, width: size.width + 10, height: size.height + 2)
        DiagramTheme.canvas.withAlphaComponent(0.88).setFill()
        NSBezierPath(roundedRect: pill, xRadius: 4, yRadius: 4).fill()
        label.draw(at: at, withAttributes: attrs)
    }

    private func drawBox(_ n: PlanNode) {
        guard let f = frames[n.id] else { return }
        let color = accent(for: n.id)
        let selected = selectedID == n.id
        let path = NSBezierPath(roundedRect: f.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        DiagramTheme.boxFill.setFill()
        path.fill()
        NSGraphicsContext.current?.saveGraphicsState()
        path.addClip()
        DiagramTheme.titleFill.setFill()
        CGRect(x: f.minX, y: f.minY, width: f.width, height: Self.headerHeight).fill()
        if let color { color.withAlphaComponent(0.09).setFill(); f.fill() }
        DiagramTheme.divider.setFill()
        CGRect(x: f.minX, y: f.minY + Self.headerHeight, width: f.width, height: 1).fill()
        NSGraphicsContext.current?.restoreGraphicsState()
        (selected ? DiagramTheme.selection : (color ?? DiagramTheme.boxBorder)).setStroke()
        path.lineWidth = selected ? 2 : (color == nil ? 1 : 1.5)
        path.stroke()

        let good = positive(n.id) && color == nil
        let iconColor = color ?? (good ? NSColor.systemGreen.withAlphaComponent(0.85) : DiagramTheme.glyph)
        if let img = ShellTheme.symbol(Self.symbol(for: n), size: 14, description: n.title) {
            img.planTinted(iconColor).draw(in: CGRect(x: f.minX + 10, y: f.minY + 7, width: 16, height: 16), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        let titleAttrs: [NSAttributedString.Key: Any] = [.font: DiagramTheme.title, .foregroundColor: DiagramTheme.text, .paragraphStyle: Self.truncating]
        (n.title as NSString).draw(in: CGRect(x: f.minX + 34, y: f.minY + 6, width: f.width - 44, height: 18), withAttributes: titleAttrs)
        let dim: [NSAttributedString.Key: Any] = [.font: DiagramTheme.comment, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: Self.truncating]
        var lines: [(String, Bool)] = []
        if let t = n.table { lines.append((t + (n.alias.map { " " + $0 } ?? "") + (n.key.map { " · \($0)" } ?? ""), false)) }
        else if let m = n.messages.first, n.kind != .message { lines.append((m, false)) }
        if let r = n.rowsExamined ?? n.rowsProduced ?? (n.kind == .sort || n.kind == .group || n.kind == .distinct ? n.children.first?.rowsOut : nil) {
            var s = "~\(PlanAdvisor.compact(r)) rows"
            if let c = n.prefixCost ?? n.sortCost ?? n.queryCost { s += " · cost \(PlanAdvisor.compact(c))" }
            lines.append((s, false))
        } else if let c = n.queryCost { lines.append(("cost \(PlanAdvisor.compact(c))", false)) }
        if let a = n.actual, let rows = a.rows {
            let t = a.allRowsMs.map { String(format: " · %.2f ms", $0) } ?? ""
            let est = n.rowsProduced ?? n.rowsExamined
            lines.append(("actual \(PlanAdvisor.compact(rows)) × \(PlanAdvisor.compact(a.loops ?? 1))\(t)" + (est.map { " (est. \(PlanAdvisor.compact($0)))" } ?? ""), misEstimated(n.id)))
        }
        for (i, l) in lines.prefix(3).enumerated() {
            var attrs = dim
            if l.1 { attrs[.foregroundColor] = NSColor.systemOrange }
            (l.0 as NSString).draw(in: CGRect(x: f.minX + 12, y: f.minY + Self.headerHeight + 7 + CGFloat(i) * 17, width: f.width - 22, height: 16), withAttributes: attrs)
        }
    }

    private static let truncating: NSParagraphStyle = {
        let p = NSMutableParagraphStyle(); p.lineBreakMode = .byTruncatingTail; return p
    }()

    static func symbol(for n: PlanNode) -> String {
        switch n.kind {
        case .tableAccess: return n.accessType == .all ? "exclamationmark.triangle" : "tablecells"
        case .nestedLoop, .hashJoin: return "arrow.triangle.merge"
        case .sort: return "arrow.up.arrow.down"
        case .group: return "square.stack.3d.up"
        case .distinct: return "line.3.horizontal.decrease"
        case .union: return "plus.square.on.square"
        case .materialize: return "shippingbox"
        case .subquery: return "arrow.turn.down.right"
        case .window: return "rectangle.split.3x1"
        case .result: return "flag.checkered"
        case .filter: return "line.3.horizontal.decrease.circle"
        case .message: return "info.circle"
        case .other: return "circle"
        }
    }

    // MARK: Input

    private func box(at p: CGPoint) -> Int? {
        let q = CGPoint(x: (p.x - offset.x) / scale, y: (p.y - offset.y) / scale)
        return frames.first { $0.value.contains(q) }?.key
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let id = box(at: p) {
            select(id); dragFrom = nil
            if event.clickCount == 2 { onActivate?(id) }
        } else { select(nil); dragFrom = p }
    }
    override func mouseDragged(with event: NSEvent) {
        guard let from = dragFrom else { return }
        let p = convert(event.locationInWindow, from: nil)
        touched = true
        offset.x += p.x - from.x; offset.y += p.y - from.y
        dragFrom = p
        needsDisplay = true
    }
    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) { zoom(by: 1 + event.scrollingDeltaY * 0.01, around: convert(event.locationInWindow, from: nil)); return }
        touched = true
        offset.x += event.scrollingDeltaX; offset.y += event.scrollingDeltaY
        needsDisplay = true
    }
    override func magnify(with event: NSEvent) { zoom(by: 1 + event.magnification, around: convert(event.locationInWindow, from: nil)) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with event: NSEvent) {
        guard let plan, let id = box(at: convert(event.locationInWindow, from: nil)), let n = plan.node(id) else { toolTip = nil; return }
        toolTip = Self.hover(n)
    }

    static func hover(_ n: PlanNode) -> String {
        var s = n.title
        if let a = n.accessType { s += "\n" + a.explanation }
        if let t = n.table { s += "\nTable: \(t)" + (n.alias.map { " (\($0))" } ?? "") }
        if let k = n.key { s += "\nKey: \(k)" }
        if let c = n.condition { s += "\nCondition: \(c)" }
        return s
    }

    // MARK: Image

    func image() -> NSImage? {
        let c = contentBounds
        guard !c.isNull else { return nil }
        let size = CGSize(width: c.width + 48, height: c.height + 48)
        let host = PlanDiagramView(frame: CGRect(origin: .zero, size: size))
        host.plan = plan; host.findings = findings; host.frames = frames; host.selectedID = nil
        host.scale = 1; host.offset = CGPoint(x: 24 - c.minX, y: 24 - c.minY)
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        let img = NSImage(size: size); img.addRepresentation(rep)
        return img
    }
}

private extension NSImage {
    func planTinted(_ color: NSColor) -> NSImage {
        let img = copy() as! NSImage
        img.lockFocus()
        color.set()
        NSRect(origin: .zero, size: img.size).fill(using: .sourceAtop)
        img.unlockFocus()
        img.isTemplate = false
        return img
    }
}
