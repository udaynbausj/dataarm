import AppKit
import DataArmCore

/// A view that draws its own small controls and registers `addToolTip` rectangles for them.
@MainActor
protocol TooltipRectOwner: AnyObject { var tooltipRectCount: Int { get } }

/// `--selftest-tooltips`: walks the views of each screen and lists icon-only controls that have no tooltip,
/// and controls whose tooltip can never show because another view sits on top of them.
@MainActor
enum TooltipAudit {
    struct Finding { let screen: String, kind: String, cls: String, label: String, detail: String }
    private(set) static var missing: [Finding] = []
    private(set) static var covered: [Finding] = []
    private(set) static var withTip = 0

    static func isOurs(_ v: NSView) -> Bool {
        let name = String(describing: type(of: v))
        return !name.hasPrefix("NS") && !name.hasPrefix("_") && !name.contains("Platform") && !name.contains("PagerPill") && !name.contains("Swift")
    }

    private static func label(_ v: NSView) -> String {
        if let l = v.accessibilityLabel(), !l.isEmpty { return l }
        if let b = v as? NSButton, !b.title.isEmpty { return "title:" + b.title }
        return "(no label)"
    }

    /// Whether this view is an icon-only or icon-led control we expect to carry a tooltip.
    private static func isCandidate(_ v: NSView) -> Bool {
        if let seg = v as? NSSegmentedControl {
            return (0..<seg.segmentCount).contains { seg.image(forSegment: $0) != nil }
        }
        var anc = v.superview
        while let a = anc { if a is NSSearchField { return false }; anc = a.superview }
        if v is NSTableView || v is NSOutlineView { return false }
        if v.superview is NSSearchField || v.superview?.superview is NSSearchField { return false }
        if let b = v as? NSButton {
            if b.bezelStyle == .disclosure || b.bezelStyle == .roundedDisclosure || b.identifier?.rawValue == "NSOutlineViewDisclosureButtonKey" { return false }
            if b.bezelStyle == .regularSquare && b.isBordered == false && b.title.isEmpty && b.image == nil { return false }
            if b.image != nil { return b.title.count <= 2 || b.imagePosition == .imageOnly || (b is NSPopUpButton && b.title.isEmpty) }
            if b.title.count == 1 { return true }
            return isOurs(b) && b.title.isEmpty
        }
        if v is NSTextField || v is NSScroller || v is NSSlider || v is NSTextView { return false }
        if v is NSControl { return isOurs(v) && !(v is NSSearchField) }
        let n = String(describing: type(of: v))
        guard isOurs(v) else { return false }
        return ["Button", "Pill", "Badge", "Chip", "Glyph", "Toggle", "Mark"].contains { n.contains($0) }
    }

    private static func hasTip(_ v: NSView) -> Bool {
        if let t = v.toolTip, !t.isEmpty { return true }
        if let o = v as? TooltipRectOwner, o.tooltipRectCount > 0 { return true }
        return false
    }

    static func audit(_ root: NSView, screen: String, hitRoot: NSView? = nil) {
        guard let window = root.window else { return }
        root.layoutSubtreeIfNeeded()
        let frameView = hitRoot ?? window.contentView?.superview ?? window.contentView
        func walk(_ v: NSView) {
            if v.isHiddenOrHasHiddenAncestor || v.bounds.width < 1 || v.bounds.height < 1 { return }
            if isCandidate(v) {
                let cls = String(describing: type(of: v))
                if let seg = v as? NSSegmentedControl {
                    for i in 0..<seg.segmentCount where seg.image(forSegment: i) != nil && seg.label(forSegment: i)?.isEmpty != false {
                        if (v.toolTip ?? "").isEmpty && (seg.toolTip(forSegment: i) ?? "").isEmpty {
                            missing.append(Finding(screen: screen, kind: "segment \(i)", cls: cls, label: label(v), detail: ""))
                        } else { withTip += 1 }
                    }
                } else if hasTip(v) {
                    withTip += 1
                    if let fv = frameView {
                        let p = v.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil)
                        let hit = fv.hitTest(fv.convert(p, from: nil))
                        if !(hit === v || hit?.isDescendant(of: v) == true) {
                            covered.append(Finding(screen: screen, kind: "covered", cls: cls, label: label(v),
                                                   detail: "tip \"\(v.toolTip ?? "rects")\" hit=\(hit.map { String(describing: type(of: $0)) } ?? "nil")"))
                        }
                    }
                } else {
                    missing.append(Finding(screen: screen, kind: "no tooltip", cls: cls, label: label(v), detail: "frame=\(v.frame.integral)"))
                }
            }
            for s in v.subviews { walk(s) }
        }
        walk(root)
    }

    static func report() -> Bool {
        var seen = Set<String>()
        for f in missing {
            let key = "\(f.screen)|\(f.cls)|\(f.label)|\(f.kind)"
            if seen.insert(key).inserted { print("MISSING [\(f.screen)] \(f.cls) \(f.kind) label=\(f.label) \(f.detail)") }
        }
        for f in covered { print("COVERED [\(f.screen)] \(f.cls) label=\(f.label) \(f.detail)") }
        print("tooltip audit: \(withTip) with tooltip, \(missing.count) missing, \(covered.count) covered")
        fflush(stdout)
        return missing.isEmpty && covered.isEmpty
    }

    // MARK: Scenes

    private static func wait(_ seconds: Double = 5, until condition: () -> Bool) async -> Bool {
        let start = ContinuousClock.now
        while !condition() {
            if ContinuousClock.now - start > .seconds(seconds) { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        DispatchQueue.main.asyncAfter(deadline: .now() + 100) { print("timed out"); exit(report() ? 0 : 2) }
        Task { @MainActor in
            await scenes()
            exit(report() ? 0 : 1)
        }
        app.run()
    }

    private static func scenes() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-tooltip-selftest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let services = AppServices(options: LaunchOptions(arguments: ["dataarm", "--store-dir", dir.path]))
        AppServices.shared = services
        QueryStores.directoryOverride = dir
        QueryStores.preferencesOverride = services.preferences
        QueryStores.reset()

        // Welcome window and the connection form.
        let welcome = services.makeWelcome()
        if let w = welcome.window {
            w.setFrameOrigin(NSPoint(x: -6000, y: -6000))
            _ = w.contentView
            audit(w.contentView!, screen: "welcome")
        }

        let profile = ConnectionProfile(name: "Local Docker", group: nil, environment: .production, color: .red,
                                        host: "127.0.0.1", port: 33306, user: "root", database: "dataarm_shop",
                                        tls: .preferred, readOnly: true)
        guard let live = try? await LiveConnection.open(profile, secrets: InMemorySecretStore(), password: "dataarm") else {
            print("could not open the Docker database"); exit(1)
        }
        let wc = WorkspaceWindowController()
        guard let window = wc.window else { print("no window"); exit(1) }
        window.setFrame(NSRect(x: -6000, y: -6000, width: 1500, height: 950), display: false)
        wc.adopt(live)
        _ = await wait(5) { live.schema.state == .loaded }
        _ = wc.window?.contentView
        func scene(_ name: String, settle: Double = 1.2) async {
            try? await Task.sleep(for: .seconds(settle))
            print("scene \(name)"); fflush(stdout)
            if let cv = window.contentView { audit(cv, screen: name) }
        }
        await scene("main window (empty)", settle: 0.3)
        guard let orders = live.schema.tables.first(where: { $0.name == "orders" }) else { print("no orders"); exit(1) }
        wc.debugOpenTable(orders, connection: live.id)
        await scene("table tab")
        wc.showStructure(of: orders, connection: live.id)
        await scene("structure tab")
        wc.debugOpenQueryTab("SELECT * FROM orders LIMIT 20")
        try? await Task.sleep(for: .milliseconds(500))
        _ = wc.tabContents.last.map { wc.debugSelectTab($0) }
        print("running query"); fflush(stdout)
        (wc.tabContents.last as? QueryTab)?.run(.current)
        await scene("console with result", settle: 2.5)
        _ = wc.showProcessList()
        await scene("process list")
        _ = wc.showMetrics()
        await scene("metrics")
        _ = wc.showDiagram()
        await scene("diagram", settle: 2.5)
        ModifyTableSheet.present(table: orders, connection: live, in: wc)
        _ = await wait(5) { window.attachedSheet != nil }
        if let s = window.attachedSheet, let cv = s.contentView { try? await Task.sleep(for: .seconds(1)); audit(cv, screen: "modify table sheet", hitRoot: cv.superview ?? cv) }
        if let s = window.attachedSheet { window.endSheet(s) }
        wc.presentExport(orders, connection: live.id)
        _ = await wait(5) { window.attachedSheet != nil }
        if let s = window.attachedSheet, let cv = s.contentView { try? await Task.sleep(for: .seconds(1)); audit(cv, screen: "export sheet", hitRoot: cv.superview ?? cv) }
        if let s = window.attachedSheet { window.endSheet(s) }
        if let w = welcome.window {
            welcome.beginNewConnection()
            _ = await wait(3) { w.attachedSheet != nil }
            if let s = w.attachedSheet, let cv = s.contentView { audit(cv, screen: "connection form", hitRoot: cv.superview ?? cv) }
        }
    }
}
