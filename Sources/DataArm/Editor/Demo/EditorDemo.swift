import AppKit
import DataArmCore

/// `DataArm --editor-demo`: the SQL editor in a window, with a fake schema, for trying it by hand.
///
/// Flags (all optional):
///   --dark / --light          force the appearance
///   --big                     start with the generated 1 MB script
///   --scenario NAME           completion | tables | database | error | wrap  (sets up a state for screenshots)
///   --bench                   measure open, typing and scrolling on the 1 MB script, print, quit
///   --selftest                check the completion logic, print, quit
@MainActor
final class EditorDemo: NSObject, NSApplicationDelegate {
    static func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(QuietRun.isOn ? .accessory : .regular)
        let demo = EditorDemo()
        app.delegate = demo
        retained = demo
        app.run()
        exit(0)
    }

    private static var retained: EditorDemo?
    private let arguments = CommandLine.arguments
    private var window: NSWindow!
    private let editor = SQLEditorView()
    private let source = FakeSchema()
    private let status = NSTextField(labelWithString: "")
    private var line = 1, column = 1
    private var lastRun = ""

    func applicationDidFinishLaunching(_ notification: Notification) {
        if arguments.contains("--selftest") { exit(EditorSelfTest.run() ? 0 : 1) }
        if arguments.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if arguments.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
        buildMenu()
        buildWindow()
        editor.completionSource = source
        editor.onCursorMove = { [weak self] l, c in self?.line = l; self?.column = c; self?.updateStatus() }
        editor.onTextChange = { [weak self] in self?.updateStatus() }
        editor.onRunCurrentStatement = { [weak self] s in self?.lastRun = "ran statement: " + Self.clip(s.text); self?.updateStatus() }
        editor.onRunSelectionOrAll = { [weak self] t, sel in
            self?.lastRun = (sel ? "ran selection: " : "ran all: ") + Self.clip(t)
            self?.updateStatus()
        }
        editor.text = arguments.contains("--big") ? ScriptFactory.big() : ScriptFactory.sample
        window.present()
        if !QuietRun.isOn { NSApp.activate(ignoringOtherApps: true) }
        editor.focus()
        print("editor-demo window \(window.windowNumber)")
        fflush(stdout)
        updateStatus()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [self] in
            if arguments.contains("--bench") { Task { @MainActor in await EditorBench(editor: editor, window: window).run() } }
            if let name = Self.value(after: "--scenario", in: arguments) { runScenario(name) }
            if let path = Self.value(after: "--snapshot", in: arguments) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in snapshot(to: path) }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    static func value(after flag: String, in args: [String]) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    private static func clip(_ s: String) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.count > 70 ? String(one.prefix(70)) + "…" : one
    }

    // MARK: Window

    private func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "DataArm — Editor Demo"
        window.setFrameOrigin(NSPoint(x: 80, y: 120))

        let content = NSView()
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        let separator = NSBox()
        separator.boxType = .separator
        let buttons = NSStackView(views: [
            button("Sample", #selector(loadSample)), button("Load 1 MB", #selector(loadBig)),
            button("Dark", #selector(toggleDark)), button("Wrap", #selector(toggleWrap)),
        ])
        buttons.spacing = 6
        for v in [editor, status, separator, buttons] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            editor.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            editor.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            editor.topAnchor.constraint(equalTo: content.topAnchor),
            separator.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            separator.topAnchor.constraint(equalTo: editor.bottomAnchor),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            status.trailingAnchor.constraint(lessThanOrEqualTo: buttons.leadingAnchor, constant: -10),
            status.centerYAnchor.constraint(equalTo: buttons.centerYAnchor),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8),
            buttons.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 5),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -5),
        ])
        window.contentView = content
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.controlSize = .small
        b.bezelStyle = .rounded
        b.focusRingType = .none
        return b
    }

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Editor Demo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        let find = edit.addItem(withTitle: "Find…", action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "f")
        find.tag = NSTextFinder.Action.showFindInterface.rawValue
        let next = edit.addItem(withTitle: "Find Next", action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "g")
        next.tag = NSTextFinder.Action.nextMatch.rawValue
        let prev = edit.addItem(withTitle: "Find Previous", action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "G")
        prev.tag = NSTextFinder.Action.previousMatch.rawValue
        editItem.submenu = edit
        main.addItem(editItem)

        let demoItem = NSMenuItem()
        let demo = NSMenu(title: "Demo")
        demo.addItem(withTitle: "Load Sample Script", action: #selector(loadSample), keyEquivalent: "1").target = self
        demo.addItem(withTitle: "Load 1 MB Script", action: #selector(loadBig), keyEquivalent: "2").target = self
        demo.addItem(withTitle: "Toggle Dark Mode", action: #selector(toggleDark), keyEquivalent: "d").target = self
        demo.addItem(withTitle: "Toggle Soft Wrap", action: #selector(toggleWrap), keyEquivalent: "w").target = self
        demoItem.submenu = demo
        main.addItem(demoItem)
        NSApp.mainMenu = main
    }

    private func updateStatus() {
        var text = "Ln \(line), Col \(column)"
        if let r = editor.textView.statementRange, let s = editor.textView.textStorage?.mutableString, NSMaxRange(r) <= s.length {
            let head = s.substring(with: NSRange(location: r.location, length: min(r.length, 70)))
            text += "   ·   ⌘↩ runs: " + Self.clip(head)
        }
        if !lastRun.isEmpty { text += "   ·   " + lastRun }
        status.stringValue = text
    }

    @objc private func loadSample() { editor.text = ScriptFactory.sample; editor.focus() }
    @objc private func loadBig() {
        let t0 = CFAbsoluteTimeGetCurrent()
        let script = ScriptFactory.big()
        let made = CFAbsoluteTimeGetCurrent()
        editor.text = script
        let done = CFAbsoluteTimeGetCurrent()
        print(String(format: "load 1 MB: generate %.0f ms, setText %.0f ms", (made - t0) * 1000, (done - made) * 1000))
        editor.focus()
    }
    @objc private func toggleDark() {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        NSApp.appearance = NSAppearance(named: dark ? .aqua : .darkAqua)
    }
    @objc private func toggleWrap() { editor.wrapsLines.toggle() }

    /// Draws the window (and the completion list, if open) to a PNG, then quits.
    private func snapshot(to path: String) {
        guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
        view.cacheDisplay(in: view.bounds, to: rep)
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(rep)
        var final = image
        if let popup = editor.completionSnapshot() {
            let inWindow = window.convertFromScreen(popup.screenFrame)
            let target = view.convert(inWindow, from: nil)
            final = NSImage(size: view.bounds.size)
            final.lockFocus()
            image.draw(in: view.bounds)
            popup.image.draw(in: target)
            final.unlockFocus()
        }
        if let tiff = final.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
            print("snapshot \(path)")
        }
        exit(0)
    }

    // MARK: Scenarios (for screenshots)

    private func type(_ s: String) {
        for u in s { editor.textView.insertText(String(u), replacementRange: NSRange(location: NSNotFound, length: 0)) }
    }

    private func runScenario(_ name: String) {
        switch name {
        case "completion":
            editor.text = "SELECT  FROM orders o\nJOIN customers c ON c.id = o.customer_id\nWHERE o.status = 'paid';\n"
            editor.selectedRange = NSRange(location: 7, length: 0)
            type("c.na")
        case "tables":
            editor.text = ScriptFactory.sample + "\nSELECT * FROM or"
            editor.selectedRange = NSRange(location: (editor.text as NSString).length, length: 0)
            type("d")
        case "database":
            editor.text = "SELECT * FROM "
            editor.selectedRange = NSRange(location: 14, length: 0)
            editor.showCompletion()
        case "error":
            editor.text = ScriptFactory.sample
            let ns = editor.text as NSString
            let r = ns.range(of: "custmers")
            editor.markError(in: r, message: "Table 'shop.custmers' doesn't exist")
            editor.selectedRange = NSRange(location: r.location + 3, length: 0)
        case "wrap":
            editor.wrapsLines = true
        default: break
        }
    }
}

// MARK: - Fake schema

@MainActor
final class FakeSchema: SQLCompletionSource {
    var databases: [String] { ["shop", "analytics", "information_schema", "mysql"] }

    private let tables: [String: [(String, [(String, String)])]] = [
        "shop": [
            ("customers", [("id", "bigint"), ("name", "varchar(120)"), ("email", "varchar(255)"), ("country", "char(2)"), ("created_at", "datetime")]),
            ("orders", [("id", "bigint"), ("customer_id", "bigint"), ("status", "enum"), ("total", "decimal(10,2)"), ("created_at", "datetime")]),
            ("order_items", [("order_id", "bigint"), ("product_id", "bigint"), ("quantity", "int"), ("unit_price", "decimal(10,2)")]),
            ("products", [("id", "bigint"), ("sku", "varchar(40)"), ("title", "varchar(200)"), ("price", "decimal(10,2)"), ("category_id", "int")]),
            ("categories", [("id", "int"), ("name", "varchar(80)"), ("parent_id", "int")]),
            ("payments", [("id", "bigint"), ("order_id", "bigint"), ("amount", "decimal(10,2)"), ("method", "varchar(20)")]),
            ("shipments", [("id", "bigint"), ("order_id", "bigint"), ("carrier", "varchar(40)"), ("shipped_at", "datetime")]),
            ("reviews", [("id", "bigint"), ("product_id", "bigint"), ("rating", "tinyint"), ("body", "text")]),
            ("audit_log", [("at", "datetime"), ("actor", "varchar(80)"), ("action", "varchar(80)")]),
            ("order_tags", [("order_id", "bigint"), ("tag", "varchar(40)")]),
            ("order details", [("order_id", "bigint"), ("note", "text")]),
            ("v_daily_sales", [("day", "date"), ("revenue", "decimal(12,2)")]),
        ],
        "analytics": [("events", [("id", "bigint"), ("name", "varchar(80)"), ("at", "datetime")])],
    ]

    func tables(in database: String?) -> [CompletionTable] {
        (tables[database ?? "shop"] ?? []).map { CompletionTable(name: $0.0, isView: $0.0.hasPrefix("v_")) }
    }

    func columns(of table: String, in database: String?) -> [CompletionColumn] {
        let match = (tables[database ?? "shop"] ?? []).first { $0.0.lowercased() == table.lowercased() }
        return (match?.1 ?? []).map { CompletionColumn(name: $0.0, type: $0.1) }
    }
}

// MARK: - Scripts

enum ScriptFactory {
    static let sample = """
    -- Top customers by spend, last 90 days
    SELECT c.id, c.name, COUNT(*) AS orders, SUM(o.total) AS spend
    FROM customers c
    JOIN orders o ON o.customer_id = c.id
    WHERE o.status IN ('paid', 'shipped')
      AND o.created_at >= NOW() - INTERVAL 90 DAY
    GROUP BY c.id, c.name
    ORDER BY spend DESC
    LIMIT 20;

    /* Slow ones, for the ops review */
    SELECT `order details`.note, p.title, 3.14 AS pi, 0xFF AS mask
    FROM order_items oi
    JOIN products p ON p.id = oi.product_id
    JOIN custmers c2 ON c2.id = 1
    WHERE p.title LIKE '%it''s%'  # trailing note
    ORDER BY oi.quantity DESC;

    SET @cutoff = '2024-01-01';
    UPDATE orders SET status = 'archived' WHERE created_at < @cutoff AND total > 0;

    SHOW TABLES;
    """

    /// About 1 MB and 20,000+ lines of ordinary-looking SQL.
    static func big() -> String {
        var out = ""
        out.reserveCapacity(1_100_000)
        var i = 0
        while out.utf8.count < 1_000_000 {
            out += "SELECT o.id, o.total, c.name FROM orders o\n"
            out += "JOIN customers c ON c.id = o.customer_id\n"
            out += "WHERE o.status IN ('paid', 'x\(i % 7)') AND o.total > \(i % 997).5\n"
            out += "ORDER BY o.created_at DESC LIMIT 100; -- block \(i)\n"
            i += 1
        }
        return out
    }
}
