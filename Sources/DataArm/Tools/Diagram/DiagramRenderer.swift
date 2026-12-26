import AppKit
import DataArmCore

/// Tinted SF Symbols, made once per colour.
@MainActor
private enum DiagramGlyphs {
    private static var cache: [String: NSImage] = [:]

    static func image(_ name: String, size: CGFloat, color: NSColor, weight: NSFont.Weight = .regular) -> NSImage? {
        let resolved = NSColor(cgColor: color.cgColor) ?? color
        let key = "\(name)|\(size)|\(weight.rawValue)|\(resolved.hashValue)|\(resolved.cgColor.components ?? [])"
        if let hit = cache[key] { return hit }
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
            .applying(.init(paletteColors: [resolved]))
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return nil }
        if cache.count > 400 { cache = [:] }
        cache[key] = img
        return img
    }

    static func draw(_ name: String, in rect: CGRect, color: NSColor, weight: NSFont.Weight = .regular) {
        guard let img = image(name, size: rect.height, color: color, weight: weight) else { return }
        let s = img.size
        let r = CGRect(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2, width: s.width, height: s.height)
        img.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

/// Pictures of table boxes, so panning only copies bitmaps. Keyed by a zoom step (10% apart) so pinching
/// does not remake every box on every frame.
@MainActor
final class DiagramBoxCache {
    private struct Key: Hashable { var name: String; var step: Int; var backing: Int; var style: Int; var dark: Bool }
    private var images: [Key: (image: NSImage, used: Int)] = [:]
    private var frame = 0
    private var latest: [String: (step: Int, image: NSImage)] = [:]
    private(set) var made = 0

    func beginFrame() {
        frame += 1
        if images.count > 260 { images = images.filter { $0.value.used >= frame - 2 } }
    }

    func image(for table: DiagramTable, size: CGSize, scale: CGFloat, backing: CGFloat, scene: DiagramScene,
               dark: Bool, stale: Bool = false) -> NSImage? {
        let step = Int((log(Double(scale)) / log(1.1)).rounded())
        let key = Key(name: table.name, step: step, backing: Int(backing), style: scene.styleToken, dark: dark)
        if var hit = images[key] { hit.used = frame; images[key] = hit; latest[table.name] = (step, hit.image); return hit.image }
        // While zooming, stretch the last picture (up to about 2x) instead of redrawing text every frame.
        if stale, let old = latest[table.name], abs(old.step - step) <= 8 { return old.image }
        let s = CGFloat(pow(1.1, Double(step))) * backing
        let w = max(Int((size.width * s).rounded(.up)), 1), h = max(Int((size.height * s).rounded(.up)), 1)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: s, y: -s)
        let saved = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        DiagramRenderer.drawBox(table, size: size, scene: scene)
        NSGraphicsContext.current = saved
        guard let cg = ctx.makeImage() else { return nil }
        let img = NSImage(cgImage: cg, size: size)
        images[key] = (img, frame)
        latest[table.name] = (step, img)
        made += 1
        return img
    }

    func purge() { images = [:]; latest = [:] }
}

@MainActor
enum DiagramRenderer {
    // MARK: Whole scene

    /// Draws the scene into `ctx` (flipped, view coordinates): world point `p` lands at `p * scale + offset`.
    /// `cache == nil` draws everything directly, as the PDF export does.
    static func draw(scene: DiagramScene, ctx: CGContext, area: CGRect, scale: CGFloat, offset: CGPoint,
                     backing: CGFloat, cache: DiagramBoxCache?, dark: Bool, time: CFTimeInterval, zooming: Bool = false) {
        cache?.beginFrame()
        DiagramTheme.canvas.setFill()
        ctx.fill(area)
        drawGrid(ctx: ctx, area: area, scale: scale, offset: offset, backing: backing)

        let world = CGRect(x: (area.minX - offset.x) / scale, y: (area.minY - offset.y) / scale,
                           width: area.width / scale, height: area.height / scale)
        let focus = scene.focus
        let toView = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: offset.x, ty: offset.y)

        // Lines under the boxes.
        for (i, route) in scene.routes.sorted(by: { $0.key < $1.key }) where route.bounds.insetBy(dx: -30, dy: -30).intersects(world) {
            let lit = focus?.relations.contains(i) ?? false
            let hovered = scene.hoverRelation == i
            let dimmed = focus != nil && !lit
            let source = scene.relations[i].source
            let virtual = source != .declared
            var color = (lit || hovered) ? DiagramTheme.edgeHighlight : (virtual ? DiagramVirtualStyle.color : DiagramTheme.edge)
            if virtual && !(lit || hovered) { color = color.withAlphaComponent(DiagramVirtualStyle.alpha(for: source)) }
            if dimmed { color = color.withAlphaComponent(0.22) }
            let u = min(max(scale, 0.6), 1.5)
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth((hovered ? 2.4 : lit ? 1.8 : 1.2) * u)
            ctx.setLineJoin(.round)
            ctx.setLineCap(virtual ? .butt : .round)
            if virtual { ctx.setLineDash(phase: 0, lengths: DiagramVirtualStyle.dash(for: source, unit: u)) }
            var t = toView
            if let p = route.path(cornerRadius: 8).copy(using: &t) { ctx.addPath(p); ctx.strokePath() }
            ctx.setLineDash(phase: 0, lengths: [])
            drawEnds(route, ctx: ctx, transform: toView, u: u, scale: scale, color: color)
        }

        // Boxes.
        let detail = scale >= 0.35 ? 2 : scale >= 0.15 ? 1 : 0
        for t in scene.tables {
            guard let r = scene.rect(of: t.name), r.intersects(world) else { continue }
            let v = CGRect(x: r.minX * scale + offset.x, y: r.minY * scale + offset.y, width: r.width * scale, height: r.height * scale)
            switch detail {
            case 2:
                if let cache, let img = cache.image(for: t, size: r.size, scale: scale, backing: backing, scene: scene, dark: dark, stale: zooming) {
                    ctx.interpolationQuality = .high
                    img.draw(in: v, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                } else {
                    ctx.saveGState()
                    ctx.translateBy(x: v.minX, y: v.minY)
                    ctx.scaleBy(x: scale, y: scale)
                    drawBox(t, size: r.size, scene: scene)
                    ctx.restoreGState()
                }
            case 1: drawSimpleBox(t, in: v, titled: true, scale: scale)
            default: drawSimpleBox(t, in: v, titled: false, scale: scale)
            }
            if let f = focus, !f.tables.contains(t.name) {
                DiagramTheme.canvas.withAlphaComponent(0.62).setFill()
                NSBezierPath(roundedRect: v, xRadius: 4 * scale, yRadius: 4 * scale).fill()
            }
        }

        // Row highlights, selection and the flash.
        func highlight(_ table: String, _ column: String) {
            guard detail == 2, let t = scene.tableByName[table], let r = scene.rect(of: table) else { return }
            let y = r.minY + DiagramBox.rowCenterY(of: column, in: t, mode: scene.state.columnMode) - DiagramBox.rowHeight / 2
            DiagramTheme.rowHighlight.setFill()
            ctx.fill(CGRect(x: r.minX * scale + offset.x + 1, y: y * scale + offset.y,
                            width: r.width * scale - 2, height: DiagramBox.rowHeight * scale))
        }
        if let i = scene.hoverRelation, i < scene.relations.count {
            let rel = scene.relations[i]
            for c in rel.fromColumns { highlight(rel.fromTable, c) }
            for c in rel.toColumns { highlight(rel.toTable, c) }
        } else if let h = scene.hoverRow {
            highlight(h.table, h.column)
        }
        for n in scene.selection {
            guard let r = scene.rect(of: n) else { continue }
            let v = CGRect(x: r.minX * scale + offset.x, y: r.minY * scale + offset.y, width: r.width * scale, height: r.height * scale)
            DiagramTheme.selection.setStroke()
            let p = NSBezierPath(roundedRect: v.insetBy(dx: -1, dy: -1), xRadius: 5 * scale, yRadius: 5 * scale)
            p.lineWidth = 2
            p.stroke()
        }
        if let f = scene.flash, let r = scene.rect(of: f.table) {
            let age = time - f.start
            if age >= 0 && age < 1.4 {
                let alpha = CGFloat(max(0, 1 - age / 1.4)) * CGFloat(0.5 + 0.5 * cos(age * 9))
                let v = CGRect(x: r.minX * scale + offset.x, y: r.minY * scale + offset.y, width: r.width * scale, height: r.height * scale)
                DiagramTheme.selection.withAlphaComponent(0.35 * alpha).setFill()
                NSBezierPath(roundedRect: v, xRadius: 4 * scale, yRadius: 4 * scale).fill()
                DiagramTheme.selection.withAlphaComponent(alpha).setStroke()
                let p = NSBezierPath(roundedRect: v.insetBy(dx: -3, dy: -3), xRadius: 6 * scale, yRadius: 6 * scale)
                p.lineWidth = 3
                p.stroke()
            }
        }
    }

    private static func drawGrid(ctx: CGContext, area: CGRect, scale: CGFloat, offset: CGPoint, backing: CGFloat) {
        let minor: CGFloat = 20, majorEvery = 5
        func lines(step: CGFloat, skipMajor: Bool, color: NSColor) {
            let px = step * scale
            guard px >= 4 else { return }
            let path = CGMutablePath()
            let hair = 1 / backing
            var i = Int(((area.minX - offset.x) / px).rounded(.down))
            while true {
                let x = CGFloat(i) * px + offset.x
                if x > area.maxX { break }
                if !(skipMajor && i % majorEvery == 0) {
                    let sx = (x * backing).rounded() / backing + hair / 2
                    path.move(to: CGPoint(x: sx, y: area.minY)); path.addLine(to: CGPoint(x: sx, y: area.maxY))
                }
                i += 1
            }
            i = Int(((area.minY - offset.y) / px).rounded(.down))
            while true {
                let y = CGFloat(i) * px + offset.y
                if y > area.maxY { break }
                if !(skipMajor && i % majorEvery == 0) {
                    let sy = (y * backing).rounded() / backing + hair / 2
                    path.move(to: CGPoint(x: area.minX, y: sy)); path.addLine(to: CGPoint(x: area.maxX, y: sy))
                }
                i += 1
            }
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(hair)
            ctx.addPath(path)
            ctx.strokePath()
        }
        // Fine lines every 20, a stronger one every fifth; when zoomed out only the stronger ones remain.
        if minor * scale >= 4 {
            lines(step: minor, skipMajor: true, color: DiagramTheme.gridMinor)
            lines(step: minor * CGFloat(majorEvery), skipMajor: false, color: DiagramTheme.gridMajor)
        } else {
            lines(step: minor * CGFloat(majorEvery), skipMajor: false, color: DiagramTheme.gridMinor)
        }
    }

    private static func drawEnds(_ route: DiagramRoute, ctx: CGContext, transform t: CGAffineTransform, u: CGFloat,
                                 scale: CGFloat, color: NSColor) {
        guard let a = route.points.first, let b = route.points.last else { return }
        func v(_ p: CGPoint) -> CGPoint { p.applying(t) }
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineCap(.round)
        // Referencing end: crow's foot (many).
        let da: CGFloat = route.fromSide == .left ? -1 : 1
        let apex = v(CGPoint(x: a.x + da * 11, y: a.y))
        for dy: CGFloat in [-5, 0, 5] {
            ctx.move(to: apex)
            ctx.addLine(to: v(CGPoint(x: a.x, y: a.y + dy)))
        }
        // Referenced end: a bar (exactly one).
        let db: CGFloat = route.toSide == .left ? -1 : 1
        let barX = b.x + db * 7
        ctx.move(to: v(CGPoint(x: barX, y: b.y - 5)))
        ctx.addLine(to: v(CGPoint(x: barX, y: b.y + 5)))
        ctx.strokePath()
        // Key marker beside the referenced row.
        if scale >= 0.6 {
            let c = v(CGPoint(x: b.x + db * 15, y: b.y - 7))
            let size = 9 * u
            DiagramGlyphs.draw("key.fill", in: CGRect(x: c.x - size / 2, y: c.y - size / 2, width: size, height: size),
                               color: color)
        }
    }

    private static func drawSimpleBox(_ t: DiagramTable, in v: CGRect, titled: Bool, scale: CGFloat) {
        let path = NSBezierPath(roundedRect: v.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
        DiagramTheme.boxFill.setFill()
        path.fill()
        let strip = CGRect(x: v.minX, y: v.minY, width: v.width, height: min(DiagramBox.titleHeight * scale, v.height))
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        DiagramTheme.titleFill.setFill()
        strip.fill()
        NSGraphicsContext.restoreGraphicsState()
        DiagramTheme.boxBorder.setStroke()
        path.lineWidth = 1
        if t.kind == .view { path.setLineDash([3, 2], count: 2, phase: 0) }
        path.stroke()
        if titled {
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            style.lineBreakMode = .byTruncatingTail
            let font = NSFont(name: "Inter-SemiBold", size: 10.5) ?? .systemFont(ofSize: 10.5, weight: .semibold)
            let h = ("A" as NSString).size(withAttributes: [.font: font]).height
            (t.name as NSString).draw(in: CGRect(x: v.minX + 3, y: v.minY + (max(strip.height, h) - h) / 2, width: v.width - 6, height: h),
                                      withAttributes: [.font: font, .foregroundColor: DiagramTheme.text, .paragraphStyle: style])
        }
    }

    // MARK: One box, in its own coordinates (origin top-left, unit = one point at 100%)

    static func drawBox(_ t: DiagramTable, size: CGSize, scene: DiagramScene) {
        let bounds = CGRect(origin: .zero, size: size)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        DiagramTheme.boxFill.setFill()
        path.fill()
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        DiagramTheme.titleFill.setFill()
        CGRect(x: 0, y: 0, width: size.width, height: DiagramBox.titleHeight).fill()
        NSGraphicsContext.restoreGraphicsState()

        let hair: CGFloat = 1
        DiagramTheme.divider.setFill()
        let rows = DiagramBox.rows(of: t, mode: scene.state.columnMode)
        if !rows.all.isEmpty { CGRect(x: 1, y: DiagramBox.titleHeight - hair, width: size.width - 2, height: hair).fill() }

        // Title: table or eye glyph, then the bold name, centred as one group.
        let glyphW: CGFloat = 15, gap: CGFloat = 6
        let nameW = (t.name as NSString).size(withAttributes: [.font: DiagramTheme.title]).width
        let group = min(glyphW + gap + nameW, size.width - 16)
        let x0 = (size.width - group) / 2
        DiagramGlyphs.draw(t.kind == .view ? "eye" : "tablecells",
                           in: CGRect(x: x0, y: (DiagramBox.titleHeight - 13) / 2, width: 13, height: 13), color: DiagramTheme.glyph)
        let lineH = ceil(DiagramTheme.title.ascender - DiagramTheme.title.descender)
        let ts = NSMutableParagraphStyle()
        ts.lineBreakMode = .byTruncatingTail
        (t.name as NSString).draw(in: CGRect(x: x0 + glyphW + gap, y: (DiagramBox.titleHeight - lineH) / 2, width: group - glyphW - gap, height: lineH),
                                  withAttributes: [.font: DiagramTheme.title, .foregroundColor: DiagramTheme.text, .paragraphStyle: ts])

        // Columns.
        var y = DiagramBox.titleHeight
        for c in rows.data { drawRow(c, y: y, width: size.width, scene: scene); y += DiagramBox.rowHeight }
        if !rows.keys.isEmpty {
            DiagramTheme.divider.setFill()
            CGRect(x: 1, y: y + DiagramBox.sectionGap / 2 - 0.5, width: size.width - 2, height: hair).fill()
            y += DiagramBox.sectionGap
            for c in rows.keys { drawRow(c, y: y, width: size.width, scene: scene); y += DiagramBox.rowHeight }
        }

        DiagramTheme.boxBorder.setStroke()
        path.lineWidth = 1
        if t.kind == .view { path.setLineDash([4, 3], count: 2, phase: 0) }
        path.stroke()
    }

    private static func drawRow(_ c: DiagramColumn, y: CGFloat, width: CGFloat, scene: DiagramScene) {
        let rowH = DiagramBox.rowHeight
        // Glyph: a column icon; blue when indexed or a foreign key; a gold key badge for the primary key.
        let gx: CGFloat = 7, gy = y + (rowH - 13) / 2
        let lit = c.isPrimaryKey || c.isForeignKey || c.isIndexed
        DiagramGlyphs.draw("sidebar.left", in: CGRect(x: gx, y: gy, width: 13, height: 13),
                           color: lit ? DiagramTheme.indexGlyph : DiagramTheme.glyph)
        if c.isPrimaryKey {
            DiagramGlyphs.draw("key.fill", in: CGRect(x: gx + 8, y: gy + 7, width: 8, height: 8), color: DiagramTheme.keyBadge, weight: .bold)
        } else if c.isForeignKey {
            DiagramGlyphs.draw("link", in: CGRect(x: gx + 8, y: gy + 7, width: 8, height: 8), color: DiagramTheme.indexGlyph, weight: .bold)
        } else if c.isIndexed {
            DiagramGlyphs.draw("circle.fill", in: CGRect(x: gx + 9, y: gy + 9, width: 5, height: 5), color: DiagramTheme.indexGlyph)
        }

        func lineHeight(_ f: NSFont) -> CGFloat { ceil(f.ascender - f.descender) }
        let right = width - 8
        let typeW = ceil((c.type as NSString).size(withAttributes: [.font: DiagramTheme.type]).width)
        let tStyle = NSMutableParagraphStyle()
        tStyle.lineBreakMode = .byTruncatingTail
        tStyle.alignment = .right
        let th = lineHeight(DiagramTheme.type)
        let typeMax = min(typeW, (width - 30) * 0.6)
        (c.type as NSString).draw(in: CGRect(x: right - typeMax, y: y + (rowH - th) / 2, width: typeMax, height: th),
                                  withAttributes: [.font: DiagramTheme.type, .foregroundColor: DiagramTheme.dimText, .paragraphStyle: tStyle])

        let nameX: CGFloat = 26
        let nameW = ceil((c.name as NSString).size(withAttributes: [.font: DiagramTheme.name]).width)
        let nh = lineHeight(DiagramTheme.name)
        let lStyle = NSMutableParagraphStyle()
        lStyle.lineBreakMode = .byTruncatingTail
        let nameMax = max(right - typeMax - 8 - nameX, 20)
        (c.name as NSString).draw(in: CGRect(x: nameX, y: y + (rowH - nh) / 2, width: min(nameW, nameMax), height: nh),
                                  withAttributes: [.font: DiagramTheme.name, .foregroundColor: DiagramTheme.text, .paragraphStyle: lStyle])
        if scene.state.showComments, !c.comment.isEmpty {
            let cx = nameX + min(nameW, nameMax) + 8
            let room = right - typeMax - 10 - cx
            if room >= 40 {
                let ch = lineHeight(DiagramTheme.comment)
                ("/* \(c.comment) */" as NSString).draw(in: CGRect(x: cx, y: y + (rowH - ch) / 2, width: room, height: ch),
                                                        withAttributes: [.font: DiagramTheme.comment, .foregroundColor: DiagramTheme.dimText, .paragraphStyle: lStyle])
            }
        }
    }
}
