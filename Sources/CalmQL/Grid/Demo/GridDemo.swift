import AppKit
import CalmQLCore

/// `CalmQL --grid-demo`: a window with the grid over synthetic data, for trying it by hand and measuring it.
///
/// Flags (all optional):
///   --dark / --light          force the appearance
///   --dataset wide|tall|columns|empty
///   --states                  tint some cells and rows as edited / inserted / deleted
///   --stream                  append 1,000 rows every 100 ms
///   --select r1,c1,r2,c2      select a rectangle (display columns)
///   --focus r,c               select a cell and scroll to it
///   --column-popover c        open the column popover of column c
///   --hover-header c          show column c's header button as if the mouse were over it
///   --demo-filter c:op:value  pretend column c is filtered (header indicator)
///   --edit r,c                start editing a cell
///   --viewer r,c              open the value viewer on a cell
///   --snapshot path.png       draw the window (and any popover) to PNG files, then quit
///   --bench                   run every scroll benchmark, print the numbers, then quit
///   --bench-only wide-h       repeat one benchmark (shape-v or shape-h), for profiling
///   --selftest                drive keys, editing, copy and appends; print pass/fail; exit 1 on failure
@MainActor
final class GridDemo: NSObject, NSApplicationDelegate, GridViewDelegate {
    static func run() -> Never {
        let app = NSApplication.shared
        // Capture, benchmark and self-test runs are accessory apps: they can never become active,
        // so they can never take the keyboard from the person using this Mac.
        app.setActivationPolicy(isScriptedRun(CommandLine.arguments) ? .accessory : .regular)
        let demo = GridDemo()
        app.delegate = demo
        retained = demo
        app.run()
        exit(0)
    }

    private static var retained: GridDemo?

    private let arguments = CommandLine.arguments
    private var window: NSWindow!
    private let grid = GridView()
    private let source: DemoSource
    private let status = NSTextField(labelWithString: "")
    private var streamTimer: Timer?
    /// Column filters the demo was given. It does not filter its synthetic rows; it only shows them.
    private(set) var demoFilters: [Int: GridColumnFilter] = [:]
    private(set) var lastSortRequest: (ascending: Bool?, column: Int)?
    private var benchmark: ScrollBenchmark?
    private var benchResults: [String] = []

    override init() {
        let shape = DemoSource.Shape(rawValue: Self.value(after: "--dataset", in: CommandLine.arguments) ?? "") ?? .wide
        source = DemoSource(shape: shape)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if arguments.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if arguments.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
        buildMenu()
        buildWindow()
        source.showsSampleStates = arguments.contains("--states")
        grid.dataSource = source
        grid.delegate = self
        grid.emptyMessage = "No rows"
        grid.reloadData()
        grid.selectCell(row: 0, column: 0)
        updateStatus()
        window.makeFirstResponder(grid.table)
        if isScripted {
            // Behind everything and never activated. The window still renders, so captures and
            // benchmarks work, and a watchdog makes sure the run ends by itself.
            window.orderBack(nil)
            grid.drawsAsActive = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 180) { exit(2) }
        } else {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        print("grid-demo window \(window.windowNumber)")

        if arguments.contains("--stream") { toggleStreaming() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in applyScriptFlags() }
    }

    private var isScripted: Bool { Self.isScriptedRun(arguments) }

    private static func isScriptedRun(_ arguments: [String]) -> Bool {
        ["--snapshot", "--bench", "--bench-only", "--selftest"].contains { arguments.contains($0) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // MARK: Window and menu

    private func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 780),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "CalmQL — Grid Demo"
        window.center()

        let content = NSView()
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        let separator = NSBox()
        separator.boxType = .separator
        for view in [grid, status, separator] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            grid.topAnchor.constraint(equalTo: content.topAnchor),
            separator.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            separator.topAnchor.constraint(equalTo: grid.bottomAnchor),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            status.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -10),
            status.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 4),
            status.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -5),
        ])
        window.contentView = content
    }

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Grid Demo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Copy", action: #selector(GridTableView.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        let demoItem = NSMenuItem()
        let demo = NSMenu(title: "Demo")
        for (index, shape) in DemoSource.Shape.allCases.enumerated() {
            let item = demo.addItem(withTitle: shape.title, action: #selector(switchShape(_:)), keyEquivalent: "\(index + 1)")
            item.representedObject = shape.rawValue
            item.target = self
        }
        demo.addItem(.separator())
        demo.addItem(withTitle: "Toggle Cell States", action: #selector(toggleStates), keyEquivalent: "e").target = self
        demo.addItem(withTitle: "Start / Stop Streaming", action: #selector(toggleStreaming), keyEquivalent: "k").target = self
        demo.addItem(withTitle: "Toggle Dark Mode", action: #selector(toggleDark), keyEquivalent: "d").target = self
        demo.addItem(.separator())
        demo.addItem(withTitle: "Scroll Test (Vertical)", action: #selector(benchVertical), keyEquivalent: "b").target = self
        let horizontal = demo.addItem(withTitle: "Scroll Test (Horizontal)", action: #selector(benchHorizontal), keyEquivalent: "B")
        horizontal.target = self
        demoItem.submenu = demo
        main.addItem(demoItem)
        NSApp.mainMenu = main
    }

    private func updateStatus(_ extra: String? = nil) {
        var text = "\(source.gridRowCount.formatted()) rows × \(source.gridColumns.count) columns"
        if let range = grid.selectedRange {
            text += "  ·  selected \(range.rows.count.formatted()) × \(range.columns.count)"
        }
        if streamTimer != nil { text += "  ·  streaming" }
        if let extra { text += "  ·  " + extra }
        status.stringValue = text
    }

    // MARK: Menu actions

    @objc private func switchShape(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let shape = DemoSource.Shape(rawValue: raw) else { return }
        stopStreaming()
        source.load(shape)
        grid.setSort(column: nil, ascending: true)
        grid.reloadData()
        grid.selectCell(row: 0, column: 0)
        updateStatus()
    }

    @objc private func toggleStates() {
        source.showsSampleStates.toggle()
        grid.reloadCells(rows: IndexSet(integersIn: 0..<source.gridRowCount))
    }

    @objc private func toggleStreaming() {
        if streamTimer != nil { stopStreaming(); updateStatus(); return }
        streamTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.appendBatch() }
        }
        updateStatus()
    }

    private func stopStreaming() {
        streamTimer?.invalidate()
        streamTimer = nil
    }

    private var appendTimes: [Double] = []

    private func appendBatch() {
        let start = CACurrentMediaTime()
        source.appendRows(1_000)
        grid.rowsAppended(count: 1_000)
        appendTimes.append((CACurrentMediaTime() - start) * 1000)
        updateStatus()
    }

    @objc private func toggleDark() {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        NSApp.appearance = NSAppearance(named: dark ? .aqua : .darkAqua)
    }

    @objc private func benchVertical() { runBench(.vertical) { [weak self] in self?.updateStatus($0.summary) } }
    @objc private func benchHorizontal() { runBench(.horizontal) { [weak self] in self?.updateStatus($0.summary) } }

    private func runBench(_ axis: ScrollBenchmark.Axis, label: String? = nil, onFrame: (() -> Void)? = nil,
                          completion: @escaping (ScrollBenchmark.Result) -> Void) {
        let name = label ?? "\(source.shape.title) \(axis.rawValue)"
        let bench = ScrollBenchmark(grid: grid, axis: axis, label: name, onFrame: onFrame)
        benchmark = bench
        bench.run { [weak self] result in
            print(result.summary)
            self?.benchmark = nil
            completion(result)
        }
    }

    // MARK: Scripted runs (screenshots, benchmarks)

    private static func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    private func numbers(after flag: String) -> [Int]? {
        Self.value(after: flag, in: arguments)?.split(separator: ",").compactMap { Int($0) }
    }

    private func applyScriptFlags() {
        if let cell = numbers(after: "--select"), cell.count == 4 {
            grid.setSelection(GridSelection(focusRow: cell[2], focusColumn: cell[3], anchorRow: cell[0],
                                            anchorColumn: cell[1], isWholeRows: false), scrollToFocus: false)
            updateStatus()
        }
        if arguments.contains("--selftest") {
            Task {
                let passed = await GridSelfTest(grid: grid, source: source).run()
                exit(passed ? 0 : 1)
            }
            return
        }
        if let column = numbers(after: "--hover-header")?.first {
            grid.simulateHeaderHover(column: column)
        }
        if let spec = Self.value(after: "--demo-filter", in: arguments) {
            // column:op:value, e.g. 8:equal:paid
            let parts = spec.split(separator: ":", maxSplits: 2).map(String.init)
            if parts.count >= 2, let column = Int(parts[0]), let op = GridFilterOperator(rawValue: parts[1]) {
                demoFilters[column] = GridColumnFilter(op: op, value: parts.count > 2 ? parts[2] : "")
                grid.columnFiltersDidChange()
            }
        }
        if let column = numbers(after: "--column-popover")?.first {
            grid.showColumnPopover(column: column)
        }
        if let cell = numbers(after: "--focus"), cell.count == 2 {
            grid.setSelection(.cell(cell[0], cell[1]), scrollToFocus: true)
        }
        if let cell = numbers(after: "--edit"), cell.count == 2 {
            grid.setSelection(.cell(cell[0], cell[1]), scrollToFocus: true)
            grid.beginEditing(initialText: nil)
        }
        if let cell = numbers(after: "--viewer"), cell.count == 2 {
            grid.setSelection(.cell(cell[0], cell[1]), scrollToFocus: true)
            let start = CACurrentMediaTime()
            grid.showValueViewer()
            print(String(format: "value viewer opened in %.1f ms", (CACurrentMediaTime() - start) * 1000))
        }
        if let path = Self.value(after: "--snapshot", in: arguments) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in
                snapshot(to: path)
                NSApp.terminate(nil)
            }
        }
        if arguments.contains("--bench") || arguments.contains("--bench-only") { runAllBenchmarks() }
    }

    private func snapshot(to path: String) {
        let url = URL(fileURLWithPath: path)
        write(window, to: url)
        if let popoverWindow = grid.columnPopover?.contentView?.window {
            write(popoverWindow, to: url.deletingPathExtension().appendingPathExtension("column.png"))
        }
        if let popoverWindow = grid.valueViewer?.contentView?.window {
            write(popoverWindow, to: url.deletingPathExtension().appendingPathExtension("viewer.png"))
        }
    }

    /// Captures our own window the way it is on screen. `CGWindowListCreateImage` needs no screen-recording
    /// permission for the app's own windows; it is gone from the Swift SDK, so it is looked up at run time.
    private func write(_ window: NSWindow, to url: URL) {
        typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else {
            print("snapshot: CGWindowListCreateImage not found")
            return
        }
        let capture = unsafeBitCast(symbol, to: Capture.self)
        // .null rect = the window's own bounds; option 8 = just this window; 1 | 8 = no shadow, best resolution.
        guard let image = capture(.null, 8, UInt32(window.windowNumber), 1 | 8)?.takeRetainedValue() else {
            print("snapshot: capture failed for window \(window.windowNumber)")
            return
        }
        let rep = NSBitmapImageRep(cgImage: image)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: url)
            print("snapshot \(url.path)")
        }
    }

    private func runAllBenchmarks() {
        var steps: [(@escaping () -> Void) -> Void] = []
        func load(_ shape: DemoSource.Shape) {
            source.load(shape)
            grid.reloadData()
            grid.selectCell(row: 0, column: 0)
        }
        func bench(_ axis: ScrollBenchmark.Axis, label: String? = nil, onFrame: (() -> Void)? = nil) {
            steps.append { next in
                self.runBench(axis, label: label, onFrame: onFrame) { _ in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { next() }
                }
            }
        }
        func step(_ work: @escaping () -> Void) {
            steps.append { next in
                work()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { next() }
            }
        }

        // `--bench-only wide-v|wide-h|tall-v|columns-h` repeats one case, for profiling with `sample`.
        if let only = Self.value(after: "--bench-only", in: arguments) {
            let parts = only.split(separator: "-")
            if parts.count == 2, let shape = DemoSource.Shape(rawValue: String(parts[0])) {
                step { load(shape) }
                for _ in 0..<4 { bench(parts[1] == "h" ? .horizontal : .vertical) }
            }
            func runOnly(_ index: Int) {
                guard index < steps.count else { return NSApp.terminate(nil) }
                steps[index]({ runOnly(index + 1) })
            }
            runOnly(0)
            return
        }

        step { load(.wide) }
        bench(.vertical)
        bench(.horizontal)
        step {
            load(.tall)
            // reloadData on a million rows must be instant.
            let start = CACurrentMediaTime()
            self.grid.reloadData()
            print(String(format: "reloadData, 1,000,000 rows: %.2f ms", (CACurrentMediaTime() - start) * 1000))
        }
        bench(.vertical)
        step { load(.columns) }
        bench(.horizontal)
        step {
            load(.wide)
            self.appendTimes = []
        }
        // Streaming: 1,000 rows every 100 ms while scrolling. The append runs inside the frame being timed
        // every sixth frame at 60 Hz (every twelfth at 120 Hz), so its cost shows up in the frame times.
        var frame = 0
        bench(.vertical, label: "200,000 × 30 vertical while appending") {
            frame += 1
            if frame % 12 == 0 { self.appendBatch() }
        }
        step {
            let avg = self.appendTimes.reduce(0, +) / Double(max(self.appendTimes.count, 1))
            print(String(format: "rowsAppended(1,000): %d appends, avg %.3f ms, max %.3f ms, rows now %d",
                         self.appendTimes.count, avg, self.appendTimes.max() ?? 0, self.source.gridRowCount))
            print(String(format: "memory at end: %.0f MB", ScrollBenchmark.memoryMB()))
        }

        func runStep(_ index: Int) {
            guard index < steps.count else {
                NSApp.terminate(nil)
                return
            }
            steps[index]({ runStep(index + 1) })
        }
        runStep(0)
    }

    // MARK: GridViewDelegate

    func gridSelectionDidChange(_ grid: GridView) {
        updateStatus()
    }

    func grid(_ grid: GridView, didClickHeaderOf column: Int) {
        // The demo "sorts" only by the first column, by flipping the row order.
        let ascending = grid.sortColumn == column ? !grid.sortAscending : true
        grid.setSort(column: column, ascending: ascending)
        source.reversed = !ascending
        grid.reloadData()
    }

    func gridColumnFeatures(_ grid: GridView) -> GridColumnFeatures { [.sort, .filter, .topValues] }

    func grid(_ grid: GridView, filterFor column: Int) -> GridColumnFilter? { demoFilters[column] }

    func grid(_ grid: GridView, applyFilter filter: GridColumnFilter, forColumn column: Int) {
        demoFilters[column] = filter
        updateStatus("filter: " + filter.summary(column: source.gridColumns[column].name))
    }

    func grid(_ grid: GridView, clearFilterForColumn column: Int) {
        demoFilters[column] = nil
        updateStatus()
    }

    func grid(_ grid: GridView, requestSort ascending: Bool?, column: Int, additive: Bool) {
        lastSortRequest = (ascending, column)
        grid.setSort(column: ascending == nil ? nil : column, ascending: ascending ?? true)
    }

    /// Counts over the first 5,000 rows, on a background task, like a real owner would.
    func grid(_ grid: GridView, topValuesFor column: Int) async -> [GridTopValue]? {
        let sample = (0..<min(5_000, source.gridRowCount)).map { source.gridCell(row: $0, column: column) }
        return await Task.detached {
            var counts: [CellValue: Int] = [:]
            for value in sample { counts[value, default: 0] += 1 }
            return counts.sorted { $0.value > $1.value }.prefix(12).map { GridTopValue(value: $0.key, count: $0.value) }
        }.value
    }

    func grid(_ grid: GridView, commitEdit value: CellValue, row: Int, column: Int) {
        source.setValue(value, row: row, column: column)
        grid.reloadCells(rows: IndexSet(integer: row), columns: IndexSet(integer: column))
    }

    func grid(_ grid: GridView, setNullIn range: GridRange) {
        guard range.cellCount <= 100_000 else { return NSSound.beep() }
        for row in range.rows {
            for column in range.columns where source.gridCanEdit(row: row, column: column) {
                source.setValue(.null, row: row, column: column)
            }
        }
        grid.reloadCells(rows: range.rowIndexes, columns: IndexSet(range.columns))
    }

    func grid(_ grid: GridView, deleteRows rows: IndexSet) {
        source.markDeleted(rows)
        grid.reloadCells(rows: rows)
    }

    func grid(_ grid: GridView, filterByValueAt row: Int, column: Int) {
        updateStatus("filter: \(source.gridColumns[column].name) = \(GridCopy.field(source.gridCell(row: row, column: column)).prefix(40))")
    }

    func gridCopyFormats(_ grid: GridView) -> [String] { ["CSV", "Markdown"] }

    func grid(_ grid: GridView, copy range: GridRange, as format: String) {
        let separator = format == "CSV" ? "," : " | "
        var lines: [String] = [range.columns.map { source.gridColumns[$0].name }.joined(separator: separator)]
        for row in range.rows.prefix(10_000) {
            lines.append(range.columns.map { GridCopy.field(source.gridCell(row: row, column: $0)) }.joined(separator: separator))
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }
}
