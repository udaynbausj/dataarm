import AppKit
import QuartzCore

/// Scrolls the grid from one end to the other in a fixed time, one step per display refresh, and records how
/// long each frame's main-thread work took. Every frame shows brand-new rows (200k rows in 3 s is ~1,000 rows
/// per frame), so nothing comes from the cache: this is the worst case for scrolling.
@MainActor
final class ScrollBenchmark: NSObject {
    enum Axis: String { case vertical, horizontal }

    struct Result {
        var label: String
        var frames: Int
        var refreshMs: Double
        /// Main-thread time from setting the scroll position until the run loop sleeps again
        /// (layout, Core Animation commit and all drawing included).
        var avgWorkMs: Double
        var maxWorkMs: Double
        var p99WorkMs: Double
        /// Time spent inside the grid's own row drawing.
        var avgDrawMs: Double
        var maxDrawMs: Double
        /// Frames where the display link fired late (a frame was skipped).
        var missedFrames: Int
        var maxIntervalMs: Double
        var cellsDrawnPerFrame: Double
        var memoryMB: Double
        var rowViewsCreated: Int

        var summary: String {
            String(format: "%@: %d frames @ %.1f ms refresh | work avg %.2f ms, p99 %.2f ms, max %.2f ms | grid draw avg %.2f ms, max %.2f ms | %.0f cells drawn per frame | missed %d (longest gap %.1f ms) | memory %.0f MB",
                   label, frames, refreshMs, avgWorkMs, p99WorkMs, maxWorkMs, avgDrawMs, maxDrawMs,
                   cellsDrawnPerFrame, missedFrames, maxIntervalMs, memoryMB)
                + " | row views made \(rowViewsCreated)"
        }
    }

    private let grid: GridView
    private let axis: Axis
    private let duration: CFTimeInterval
    private let label: String
    private let onFrame: (() -> Void)?
    private var completion: ((Result) -> Void)?
    private var link: CADisplayLink?
    private var startTime: CFTimeInterval = 0
    private var lastTimestamp: CFTimeInterval = 0
    private var work: [Double] = []
    private var draws: [Double] = []
    private var intervals: [Double] = []
    private var cells = 0
    private var refresh: Double = 0
    private var frameStart: CFTimeInterval = 0
    private var rowViewsAtStart = 0
    private var finishing = false
    private var observer: CFRunLoopObserver?

    init(grid: GridView, axis: Axis, duration: CFTimeInterval = 3, label: String, onFrame: (() -> Void)? = nil) {
        self.grid = grid
        self.axis = axis
        self.duration = duration
        self.label = label
        self.onFrame = onFrame
    }

    func run(completion: @escaping (Result) -> Void) {
        self.completion = completion
        rowViewsAtStart = GridRowView.created
        let clip = grid.scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.origin.y < 0 ? clip.bounds.origin.y : 0))
        grid.scrollView.reflectScrolledClipView(clip)
        grid.window?.displayIfNeeded()
        // Order after Core Animation's commit observer (2,000,000), so drawing is inside the measurement.
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_100_000) {
            [weak self] _, _ in
            MainActor.assumeIsolated { self?.runLoopWillSleep() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
        let link = grid.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        if startTime == 0 {
            startTime = now
            lastTimestamp = link.timestamp
            refresh = (link.targetTimestamp - link.timestamp) * 1000
            return
        }
        intervals.append((link.timestamp - lastTimestamp) * 1000)
        lastTimestamp = link.timestamp

        let progress = min(1, (now - startTime) / duration)
        let clip = grid.scrollView.contentView
        let document = grid.table.frame
        var origin = clip.bounds.origin
        switch axis {
        case .vertical:
            let top = -grid.scrollView.contentInsets.top
            let bottom = max(top, document.height - clip.bounds.height)
            origin.y = (top + (bottom - top) * progress).rounded()
        case .horizontal:
            let right = max(0, document.width - clip.bounds.width)
            origin.x = (right * progress).rounded()
        }

        // The frame's work is everything the main thread does from here until the run loop goes back
        // to sleep: our scroll, the table's layout, and drawing the canvas when Core Animation commits.
        grid.drawStats = GridView.DrawStats()
        frameStart = CACurrentMediaTime()
        onFrame?()
        clip.scroll(to: origin)
        grid.scrollView.reflectScrolledClipView(clip)
        finishing = progress >= 1
    }

    /// Runs when the main run loop is about to sleep, after Core Animation has committed (and drawn) the frame.
    private func runLoopWillSleep() {
        guard frameStart > 0 else { return }
        work.append((CACurrentMediaTime() - frameStart) * 1000)
        draws.append(grid.drawStats.seconds * 1000)
        cells += grid.drawStats.cells
        frameStart = 0
        if finishing { finish() }
    }

    private func finish() {
        link?.invalidate()
        link = nil
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
        finishing = false
        let frames = max(work.count, 1)
        let sorted = work.sorted()
        let p99 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.99))]
        let missed = intervals.filter { $0 > refresh * 1.5 }.count
        let result = Result(
            label: label,
            frames: work.count,
            refreshMs: refresh,
            avgWorkMs: work.reduce(0, +) / Double(frames),
            maxWorkMs: work.max() ?? 0,
            p99WorkMs: p99,
            avgDrawMs: draws.reduce(0, +) / Double(frames),
            maxDrawMs: draws.max() ?? 0,
            missedFrames: missed,
            maxIntervalMs: intervals.max() ?? 0,
            cellsDrawnPerFrame: Double(cells) / Double(frames),
            memoryMB: Self.memoryMB(),
            rowViewsCreated: GridRowView.created - rowViewsAtStart
        )
        completion?(result)
        completion = nil
    }

    /// The same number Activity Monitor shows as "Memory".
    static func memoryMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / 1_048_576
    }
}
