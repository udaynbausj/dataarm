import AppKit

/// Drags a column edge in the header with real mouse events, the way a person does, and checks after every
/// step that the cells moved in the same frame as the header.
///
/// The drag runs inside NSTableHeaderView's own tracking loop. A timer in the common run loop modes (so it
/// also fires while that loop runs) checks the frame the last step produced, then posts the next drag event.
/// Each step is one display pass: the run loop draws, sleeps, and the timer wakes it.
///
/// Two checks per step:
/// - What was drawn: the header and the canvas each report the edge x they drew (`GridView.drawProbe`).
///   After the pass both must show the edge where the table has it now. A step where the canvas still shows
///   an older x is a frame of lag.
/// - A bitmap of the grid (`cacheDisplay`): the separator pixel in the header strip and in the first row must
///   sit at the same x, within half a point.
@MainActor
final class ResizeSyncTest {
    struct Outcome {
        var steps = 0
        var lagFrames = 0
        var maxPixelGap: CGFloat = 0
        var widthChanged = false
        var order: [Int] = []
        /// Different edge positions the header drew: proof the drag really ran frame by frame.
        var headerFrames = 0
        var failures: [String] = []
    }

    private let grid: GridView
    private var log: [(header: Bool, x: CGFloat)] = []

    init(grid: GridView) {
        self.grid = grid
    }

    /// Drag the right edge of display column `display` by each of `deltas` in turn, `burst` events per step.
    /// With `moveColumn`, grab the middle of the header instead and drag the column to a new place; the
    /// probe then watches display slot `display`, whose edge jumps when columns swap.
    func drag(column display: Int, deltas: [CGFloat], burst: Int, moveColumn: Bool = false) async -> Outcome {
        var outcome = Outcome()
        guard let window = grid.window, let header = grid.table.headerView as? GridHeaderView,
              display < grid.displayColumns.count else {
            outcome.failures.append("no header or column")
            return outcome
        }
        let startWidth = grid.displayColumns[display].width
        window.displayIfNeeded()
        let edge = header.headerRect(ofColumn: display).maxX
        let grab = moveColumn ? header.headerRect(ofColumn: display).midX - 20 : edge - 1
        var x = grab
        let y = header.bounds.midY

        log = []
        grid.probeColumn = display
        grid.drawProbe = { [weak self] fromHeader, edgeX in self?.log.append((fromHeader, edgeX)) }
        defer { grid.drawProbe = nil }
        // Start from a frame both views drew, so "nothing drawn yet" never counts as lag.
        grid.redrawRows()
        header.needsDisplay = true
        window.displayIfNeeded()

        // Edge x in window coordinates as the table has it right now.
        func tableEdge() -> CGFloat {
            grid.table.convert(NSPoint(x: grid.table.rect(ofColumn: display).maxX, y: 0), to: nil).x
        }
        var pendingSince: Int?  // first step whose frame showed the canvas behind the header
        var step = 0

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let timer = Timer(timeInterval: 0.03, repeats: true) { [self] timer in
                MainActor.assumeIsolated {
                    if step > 0 {
                        let want = tableEdge()
                        let headerX = log.last { $0.header }?.x
                        let canvasX = log.last { !$0.header }?.x
                        // Both views drew the same edge in the last pass. (Both may still be one event behind the
                        // table when the timer wakes before the event is handled; that is not lag between them.)
                        let inSync = canvasX != nil && headerX != nil && abs(canvasX! - headerX!) <= 0.5
                        if inSync {
                            if let since = pendingSince { outcome.lagFrames = max(outcome.lagFrames, step - since) }
                            pendingSince = nil
                        } else if pendingSince == nil {
                            pendingSince = step
                            outcome.failures.append(String(format: "step %d: header drew %@, canvas drew %@, table edge %.1f",
                                                           step, headerX.map { String(format: "%.1f", $0) } ?? "nothing",
                                                           canvasX.map { String(format: "%.1f", $0) } ?? "nothing", want))
                        }
                        if let gap = pixelGap(header: header, display: display) {
                            outcome.maxPixelGap = max(outcome.maxPixelGap, gap)
                        } else {
                            outcome.failures.append("step \(step): separator not found in the bitmap")
                        }
                        outcome.steps = step
                    }
                    if step < deltas.count {
                        for k in 1...burst {
                            post(.leftMouseDragged, x: x + deltas[step] * CGFloat(k) / CGFloat(burst), y: y, in: header)
                        }
                        x += deltas[step]
                        step += 1
                    } else {
                        timer.invalidate()
                        if let since = pendingSince { outcome.lagFrames = max(outcome.lagFrames, step - since + 1) }
                        post(.leftMouseUp, x: x, y: y, in: header)
                        // Resume after the tracking loop has had the mouse-up.
                        DispatchQueue.main.async { done.resume() }
                    }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            header.mouseDown(with: event(.leftMouseDown, x: grab, y: y, in: header))
        }
        outcome.widthChanged = grid.displayColumns[display].width != startWidth
        outcome.order = grid.columnOrder
        outcome.headerFrames = Set(log.filter(\.header).map(\.x)).count
        return outcome
    }

    /// Distance in points between the column separator in the header strip and in the first row of a bitmap
    /// of the grid, or nil if either is missing.
    private func pixelGap(header: GridHeaderView, display: Int) -> CGFloat? {
        let probe = grid.drawProbe
        grid.drawProbe = nil
        defer { grid.drawProbe = probe }
        guard let rep = grid.bitmapImageRepForCachingDisplay(in: grid.bounds) else { return nil }
        grid.cacheDisplay(in: grid.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / grid.bounds.width
        // The edge the header shows: a dragged column's own, moved with the mouse.
        let column = header.draggedColumn >= 0 ? header.draggedColumn : display
        let shift = header.draggedColumn >= 0 ? header.draggedDistance : 0
        let edge = grid.convert(NSPoint(x: header.headerRect(ofColumn: column).maxX + shift, y: 0), from: header).x
        // 3 pt below the top of the header and of row 0: clear of names, sort chevrons and cell text.
        let headerTop = grid.convert(header.bounds, from: header)
        let rowTop = grid.convert(grid.table.rect(ofRow: 0), from: grid.table)
        func top(_ rect: NSRect) -> CGFloat { grid.isFlipped ? rect.minY : grid.bounds.height - rect.maxY }
        guard let inHeader = separator(in: rep, near: edge, pixelRow: Int((top(headerTop) + 3) * scale), scale: scale),
              let inRows = separator(in: rep, near: edge, pixelRow: Int((top(rowTop) + 3) * scale), scale: scale)
        else { return nil }
        return abs(inHeader - inRows)
    }

    /// The x (points) of the pixel column most unlike the ground 3 pt to the left of `edge`, within 2 pt of it.
    private func separator(in rep: NSBitmapImageRep, near edge: CGFloat, pixelRow: Int, scale: CGFloat) -> CGFloat? {
        guard pixelRow >= 0, pixelRow < rep.pixelsHigh else { return nil }
        func luminance(_ px: Int) -> CGFloat? {
            guard px >= 0, px < rep.pixelsWide, let c = rep.colorAt(x: px, y: pixelRow)?.usingColorSpace(.sRGB) else { return nil }
            return 0.3 * c.redComponent + 0.59 * c.greenComponent + 0.11 * c.blueComponent
        }
        guard let ground = luminance(Int((edge - 3) * scale)) else { return nil }
        var best: (px: Int, diff: CGFloat)?
        for px in Int((edge - 2) * scale)...Int((edge + 2) * scale) {
            guard let l = luminance(px) else { continue }
            let diff = abs(l - ground)
            if diff > (best?.diff ?? 0.01) { best = (px, diff) }
        }
        return best.map { CGFloat($0.px) / scale }
    }

    private func event(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat, in view: NSView) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: view.convert(NSPoint(x: x, y: y), to: nil), modifierFlags: [],
                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: grid.window?.windowNumber ?? 0,
                           context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
    }

    private func post(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat, in view: NSView) {
        NSApp.postEvent(event(type, x: x, y: y, in: view), atStart: false)
    }
}
