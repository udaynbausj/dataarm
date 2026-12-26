import AppKit
import DataArmCore

/// The Services tool window: sessions on the left, the Output log on the right, an icon column at the far right.
@MainActor
final class ServicesPanelView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextViewDelegate {
    private enum Node: Hashable { case connection(UUID), session(UUID, UUID) }

    let model: ServicesModel
    /// Double-click on a session: focus its tab. (connection, source)
    var onFocus: ((UUID, UUID) -> Void)?
    var onHide: (() -> Void)?
    /// Called when the selection changes by the user; lets the window stop following the active tab.
    var onUserSelect: (() -> Void)?
    /// ＋ New console for a connection.
    var onNewConsole: ((UUID) -> Void)?
    /// Open a new console of this connection holding the SQL. Does not run it.
    var onOpenInConsole: ((UUID, String) -> Void)?

    /// The selected connection and, when a session is selected, its source id.
    var selectedSession: (connection: UUID, source: UUID?)? {
        switch selection {
        case .connection(let c)?: return (c, nil)
        case .session(let c, let s)?: return (c, s)
        case nil: return nil
        }
    }

    private var selection: Node?
    var showInternal = false { didSet { rebuild() } }
    var followActiveTab = true
    var filterText = "" { didSet { renderLog() } }
    private var softWrap = true
    private var autoScroll = true
    private var expanded: Set<UUID> = []

    private let title = NSTextField(labelWithString: "Services")
    private let outline = NSOutlineView()
    private let textView = NSTextView()
    private let logScroll = NSScrollView()
    private let stopButton = HeaderIconButton(symbol: "stop.fill", tip: "Stop the running statement (⌘.)", size: 11)
    private let newConsoleButton = HeaderIconButton(symbol: "plus", tip: "New console (⌘T)", size: 13)
    private let expandAllButton = HeaderIconButton(symbol: "arrow.up.and.down.text.horizontal", tip: "Expand all", size: 13)
    private let collapseAllButton = HeaderIconButton(symbol: "arrow.down.and.line.horizontal.and.arrow.up", tip: "Collapse all", size: 13)
    private var entryRanges: [(range: NSRange, id: UUID)] = []
    private var resultLines: [UUID: String] = [:]
    private let eyeButton = HeaderIconButton(symbol: "eye", tip: "View options", size: 13)
    private let hideButton = HeaderIconButton(symbol: "minus", tip: "Hide Services (⌘8)", size: 13)
    private let wrapButton = HeaderIconButton(symbol: "text.append", tip: "Soft-wrap long lines", size: 13)
    private let endButton = HeaderIconButton(symbol: "arrow.down.to.line", tip: "Scroll to the end", size: 13)
    private let saveButton = HeaderIconButton(symbol: "square.and.arrow.up", tip: "Export the log…", size: 13)
    private let clearButton = HeaderIconButton(symbol: "trash", tip: "Clear the log", size: 13)
    private var timer: Timer?
    private var folded: Set<UUID> = []

    var debugText: String { textView.string }
    var debugOutline: NSOutlineView { outline }

    init(model: ServicesModel) {
        self.model = model
        super.init(frame: .zero)
        build()
        model.onChange = { [weak self] in self?.rebuild() }
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Layout

    private func build() {
        title.font = Theme.Fonts.chromeMedium
        title.textColor = ShellTheme.Colors.textPrimary
        let left = NSView(), right = NSView()
        for b in [stopButton, newConsoleButton, expandAllButton, collapseAllButton, eyeButton, hideButton, wrapButton, endButton, saveButton, clearButton] { b.side = 24 }
        stopButton.target = self; stopButton.action = #selector(stop)
        newConsoleButton.target = self; newConsoleButton.action = #selector(newConsole)
        expandAllButton.target = self; expandAllButton.action = #selector(expandAll)
        collapseAllButton.target = self; collapseAllButton.action = #selector(collapseAll)
        eyeButton.target = self; eyeButton.action = #selector(viewOptions(_:))
        hideButton.target = self; hideButton.action = #selector(hide)
        wrapButton.target = self; wrapButton.action = #selector(toggleWrap)
        endButton.target = self; endButton.action = #selector(toggleScroll)
        saveButton.target = self; saveButton.action = #selector(exportLog)
        clearButton.target = self; clearButton.action = #selector(clearLog)
        wrapButton.isOn = true; endButton.isOn = true

        outline.headerView = nil
        outline.rowHeight = ShellTheme.Metrics.sidebarRowHeight
        outline.indentationPerLevel = 14
        outline.backgroundColor = .clear
        outline.style = .plain
        let col = NSTableColumn(identifier: .init("s")); col.resizingMask = .autoresizingMask
        outline.addTableColumn(col); outline.outlineTableColumn = col
        outline.dataSource = self; outline.delegate = self
        outline.target = self; outline.doubleAction = #selector(doubleClicked)
        let outlineScroll = NSScrollView()
        outlineScroll.documentView = outline
        outlineScroll.drawsBackground = false; outlineScroll.hasVerticalScroller = true; outlineScroll.autohidesScrollers = true

        textView.isEditable = false; textView.isSelectable = true
        textView.drawsBackground = false
        textView.delegate = self
        textView.textContainerInset = NSSize(width: 2, height: 4)
        textView.isVerticallyResizable = true; textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        logScroll.documentView = textView
        logScroll.drawsBackground = false; logScroll.hasVerticalScroller = true; logScroll.autohidesScrollers = true
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: logScroll.contentView,
                                               queue: .main) { [weak self] _ in self?.userScrolled() }
        logScroll.contentView.postsBoundsChangedNotifications = true

        let toolbar = NSStackView(views: [stopButton, newConsoleButton, expandAllButton, collapseAllButton, eyeButton])
        toolbar.spacing = 6
        let rightColumn = NSStackView(views: [wrapButton, endButton, saveButton, clearButton])
        rightColumn.orientation = .vertical; rightColumn.spacing = 2

        let sep1 = NSBox(); sep1.boxType = .separator
        let sep2 = NSBox(); sep2.boxType = .separator; sep2.boxType = .separator
        for v in [title, hideButton, toolbar, outlineScroll, logScroll, rightColumn, sep1, sep2, left, right] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
        }
        left.removeFromSuperview(); right.removeFromSuperview()
        for v in [title, hideButton, toolbar, outlineScroll, logScroll, rightColumn, sep1, sep2] as [NSView] { addSubview(v) }
        let leftWidth = widthAnchor.constraint(equalTo: outlineScroll.widthAnchor, multiplier: 5)
        leftWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            hideButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            hideButton.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            toolbar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            toolbar.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 12),
            sep1.leadingAnchor.constraint(equalTo: leadingAnchor), sep1.trailingAnchor.constraint(equalTo: trailingAnchor),
            sep1.topAnchor.constraint(equalTo: topAnchor, constant: 36),
            outlineScroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            outlineScroll.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 6),
            outlineScroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            leftWidth,
            sep2.leadingAnchor.constraint(equalTo: outlineScroll.trailingAnchor),
            sep2.widthAnchor.constraint(equalToConstant: 1),
            sep2.topAnchor.constraint(equalTo: sep1.bottomAnchor), sep2.bottomAnchor.constraint(equalTo: bottomAnchor),
            logScroll.leadingAnchor.constraint(equalTo: sep2.trailingAnchor),
            logScroll.topAnchor.constraint(equalTo: sep1.bottomAnchor),
            logScroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            logScroll.trailingAnchor.constraint(equalTo: rightColumn.leadingAnchor, constant: -2),
            rightColumn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            rightColumn.topAnchor.constraint(equalTo: sep1.bottomAnchor, constant: 6),
            rightColumn.widthAnchor.constraint(equalToConstant: 24),
        ])
        stopButton.isEnabled = false
        applyWrap()
    }

    // MARK: Data

    func rebuild() {
        let keep = selection
        outline.reloadData()
        for id in model.connectionOrder { outline.expandItem(Node.connection(id)) }
        if let keep, let row = rowFor(keep) { outline.selectRowIndexes([row], byExtendingSelection: false) }
        else if selection == nil, let first = model.connectionOrder.first { select(.connection(first)) }
        renderLog()
        updateStop()
        let busy = !model.busySources.isEmpty
        if busy, timer == nil {
            timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.renderLog(); self?.outline.reloadData() }
            RunLoop.main.add(timer!, forMode: .common)
        } else if !busy { timer?.invalidate(); timer = nil }
    }

    private func rowFor(_ n: Node) -> Int? { let r = outline.row(forItem: n); return r >= 0 ? r : nil }

    private func select(_ n: Node) {
        selection = n
        if let r = rowFor(n) { outline.selectRowIndexes([r], byExtendingSelection: false) }
    }

    /// Follow the active tab: select its session (or the connection when it has none).
    func follow(connection: UUID, source: UUID?) {
        guard followActiveTab else { return }
        if let source, model.logs[connection]?.sessions[source] != nil { select(.session(connection, source)) }
        else if model.logs[connection] != nil { select(.connection(connection)) }
        renderLog()
    }

    private func visibleSessions(_ log: ServicesModel.Log) -> [UUID] {
        log.order.filter { id in
            guard let s = log.sessions[id] else { return false }
            return showInternal || (s.kind != .schema && s.kind != .check)
        }
    }

    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let item else { return model.connectionOrder.count }
        if case .connection(let c) = item as! Node, let log = model.logs[c] { return visibleSessions(log).count }
        return 0
    }
    func outlineView(_ o: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let item else { return Node.connection(model.connectionOrder[index]) }
        if case .connection(let c) = item as! Node, let log = model.logs[c] { return Node.session(c, visibleSessions(log)[index]) }
        fatalError()
    }
    func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool {
        if case .connection = item as! Node { return true }; return false
    }

    func outlineView(_ o: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        let cell = NSTableCellView()
        let icon = NSImageView(), name = NSTextField(labelWithString: ""), time = NSTextField(labelWithString: "")
        name.font = Theme.Fonts.chrome; name.lineBreakMode = .byTruncatingTail
        time.font = NSFont.systemFont(ofSize: 11); time.textColor = ShellTheme.Colors.textSecondary
        icon.contentTintColor = ShellTheme.Colors.iconTint
        var symbol = "server.rack", dim = false
        switch item as! Node {
        case .connection(let c): name.stringValue = model.logs[c]?.name ?? ""
            if model.logs[c]?.unreadError == true { name.textColor = .systemRed }
        case .session(let c, let s):
            guard let se = model.logs[c]?.sessions[s] else { return nil }
            name.stringValue = se.label
            symbol = se.kind == .table ? "tablecells" : se.kind == .console ? "terminal" : se.kind == .schema ? "gearshape" : "wrench"
            dim = !se.alive
            if let since = se.runningSince { time.stringValue = String(format: "%.1f s", Date().timeIntervalSince(since)) }
            else if let d = se.last { time.stringValue = Self.format(d) }
            if se.runningSince != nil { symbol = "arrow.triangle.2.circlepath" }
        }
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        cell.alphaValue = dim ? 0.5 : 1
        for v in [icon, name, time] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(v) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2), icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 14),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5), name.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            time.leadingAnchor.constraint(equalTo: name.trailingAnchor, constant: 6), time.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            time.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
        ])
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return cell
    }

    func outlineViewSelectionDidChange(_ n: Notification) {
        guard outline.selectedRow >= 0, let node = outline.item(atRow: outline.selectedRow) as? Node, node != selection else { return }
        selection = node
        if case .connection(let c) = node { model.markRead(connection: c) }
        if case .session(let c, _) = node { model.markRead(connection: c) }
        onUserSelect?()
        renderLog(); updateStop()
    }

    @objc private func doubleClicked() {
        if outline.clickedRow >= 0, case .session(let c, let s)? = outline.item(atRow: outline.clickedRow) as? Node { onFocus?(c, s) }
    }

    static func format(_ d: Duration) -> String {
        let ms = Int(ServicesModel.seconds(d) * 1000)
        return ms >= 1000 ? "\(ms / 1000) s \(ms % 1000) ms" : "\(ms) ms"
    }

    // MARK: Log

    private static let stampFormat: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss:SSS"; return f
    }()

    private func entries() -> [ServicesEntry] {
        guard let selection else { return [] }
        let connection: UUID, source: UUID?
        switch selection { case .connection(let c): (connection, source) = (c, nil); case .session(let c, let s): (connection, source) = (c, s) }
        guard let log = model.logs[connection] else { return [] }
        let needle = filterText.lowercased()
        return log.entries.filter { e in
            if let source, e.source != source { return false }
            if !showInternal, e.isInternal { return false }
            if !needle.isEmpty, !e.sql.lowercased().contains(needle) { return false }
            return true
        }
    }

    func renderLog() {
        let mono = Theme.Fonts.gridCell
        let text = NSColor.labelColor, dim = ShellTheme.Colors.textSecondary
        let out = NSMutableAttributedString()
        func add(_ s: String, _ color: NSColor, _ extra: [NSAttributedString.Key: Any] = [:]) {
            var a: [NSAttributedString.Key: Any] = [.font: mono, .foregroundColor: color]
            a.merge(extra) { $1 }
            out.append(NSAttributedString(string: s, attributes: a))
        }
        entryRanges = []; resultLines = [:]
        for e in entries() {
            let startLoc = out.length
            defer { if case .note = e.state {} else { entryRanges.append((NSRange(location: startLoc, length: out.length - startLoc), e.id)) } }
            let stamp = "[" + Self.stampFormat.string(from: e.startedAt) + "] "
            if case .note = e.state { add(stamp + e.sql + "\n", text); continue }
            let prompt = (e.database ?? "") + "> "
            add(stamp, text); add(prompt, text)
            let indent = String(repeating: " ", count: stamp.count + prompt.count)
            var lines = Self.format(sql: e.sql)
            let isFolded = lines.count > 12 && !folded.contains(e.id)
            if isFolded { lines = Array(lines.prefix(12)) }
            for (i, line) in lines.enumerated() {
                if i > 0 { add(indent, text) }
                Self.highlight(line, into: out, font: mono, base: text)
                add("\n", text)
            }
            if isFolded { add(indent + "… show all\n", .linkColor, [.link: "fold:" + e.id.uuidString]) }
            let end = Self.stampFormat.string(from: e.finishedAt ?? Date())
            switch e.state {
            case .running:
                let secs = Date().timeIntervalSince(e.startedAt)
                add("[\(end)] running… " + String(format: "%.1f s", secs) + "\n", dim)
            case .done(let f):
                let line: String
                switch f.outcome {
                case .rows(let n):
                    var l = "\(n) row\(n == 1 ? "" : "s") retrieved starting from 1 in \(Self.ms(f.duration))"
                    if let x = f.executionTime, let t = f.fetchTime { l += " (execution: \(Self.ms(x)), fetching: \(Self.ms(t)))" }
                    line = l
                case .affected(let n):
                    line = e.sql.lowercased().hasPrefix("select") || n == 0 && e.kind != .table
                        ? "completed in \(Self.ms(f.duration))" : "\(n) row\(n == 1 ? "" : "s") affected in \(Self.ms(f.duration))"
                case .cancelled: line = "cancelled after \(Self.ms(f.duration))"
                case .error(let code, let message): line = "[\(code)] \(message)"
                }
                let color: NSColor = f.outcome == .cancelled ? .systemOrange : e.isError ? .systemRed : text
                resultLines[e.id] = line
                add("[\(end)] \(line)\n", color)
            case .note: break
            }
        }
        let wasAtEnd = autoScroll
        out.addAttributes(EditorTheme.logLineAttributes(for: mono), range: NSRange(location: 0, length: out.length))
        textView.textStorage?.setAttributedString(out)
        if wasAtEnd { textView.scrollToEndOfDocument(nil) }
    }

    static func ms(_ d: Duration) -> String { "\(Int((ServicesModel.seconds(d) * 1000).rounded())) ms" }

    /// One clause per line, like the editor's formatter; very short statements stay as they are.
    static func format(sql: String) -> [String] {
        let formatted = sql.count < 20_000 ? SQLFormatter.format(sql) : sql
        return formatted.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    static func highlight(_ line: String, into out: NSMutableAttributedString, font: NSFont, base: NSColor) {
        let ns = line as NSString
        var pos = 0
        for t in SQLTokenizer.tokenize(line) where t.range.location >= pos && NSMaxRange(t.range) <= ns.length {
            if t.range.location > pos {
                out.append(NSAttributedString(string: ns.substring(with: NSRange(location: pos, length: t.range.location - pos)),
                                              attributes: [.font: font, .foregroundColor: base]))
            }
            out.append(NSAttributedString(string: ns.substring(with: t.range),
                                          attributes: [.font: font, .foregroundColor: EditorTheme.Colors.syntax(for: t.kind) ?? base]))
            pos = NSMaxRange(t.range)
        }
        if pos < ns.length {
            out.append(NSAttributedString(string: ns.substring(from: pos), attributes: [.font: font, .foregroundColor: base]))
        }
    }

    func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
        guard let hit = entryRanges.first(where: { NSLocationInRange(charIndex, $0.range) }),
              let entry = entries().first(where: { $0.id == hit.id }) else { return menu }
        let m = NSMenu()
        for (title, action) in [("Copy", #selector(copyStatement(_:))), ("Copy with Result Line", #selector(copyWithResult(_:))),
                                ("Open in Console", #selector(openInConsole(_:)))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = entry.id
            m.addItem(item)
        }
        return m
    }

    private func entry(for item: NSMenuItem) -> ServicesEntry? {
        guard let id = item.representedObject as? UUID else { return nil }
        return entries().first { $0.id == id }
    }
    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    @objc private func copyStatement(_ item: NSMenuItem) { if let e = entry(for: item) { copyToPasteboard(e.sql) } }
    @objc private func copyWithResult(_ item: NSMenuItem) {
        guard let e = entry(for: item) else { return }
        copyToPasteboard(resultLines[e.id].map { e.sql + "\n" + $0 } ?? e.sql)
    }
    @objc private func openInConsole(_ item: NSMenuItem) {
        guard let e = entry(for: item), let c = selectedSession?.connection else { return }
        onOpenInConsole?(c, e.sql)
    }

    func textView(_ tv: NSTextView, clickedOnLink link: Any, at index: Int) -> Bool {
        if let s = link as? String, s.hasPrefix("fold:"), let id = UUID(uuidString: String(s.dropFirst(5))) {
            folded.insert(id); renderLog(); return true
        }
        return false
    }

    private func userScrolled() {
        let v = logScroll.contentView.bounds, h = textView.frame.height
        let atEnd = v.maxY >= h - 24
        if atEnd != autoScroll, NSApp.currentEvent?.type == .scrollWheel { autoScroll = atEnd; endButton.isOn = atEnd }
    }

    // MARK: Actions

    private func applyWrap() {
        textView.textContainer?.widthTracksTextView = softWrap
        textView.isHorizontallyResizable = !softWrap
        logScroll.hasHorizontalScroller = !softWrap
        textView.textContainer?.containerSize = NSSize(width: softWrap ? logScroll.contentSize.width : 1e7, height: 1e7)
    }
    @objc private func toggleWrap() { softWrap.toggle(); wrapButton.isOn = softWrap; applyWrap() }
    @objc private func toggleScroll() { autoScroll.toggle(); endButton.isOn = autoScroll; if autoScroll { textView.scrollToEndOfDocument(nil) } }
    @objc private func hide() { onHide?() }
    @objc private func clearLog() {
        switch selection {
        case .connection(let c)?: model.clear(connection: c, source: nil)
        case .session(let c, let s)?: model.clear(connection: c, source: s)
        case nil: break
        }
        rebuild()
    }
    @objc private func newConsole() { if let c = selectedSession?.connection { onNewConsole?(c) } }
    @objc private func expandAll() { outline.expandItem(nil, expandChildren: true) }
    @objc private func collapseAll() { outline.collapseItem(nil, collapseChildren: true) }
    @objc private func stop() { onStop?() }
    var onStop: (() -> Void)?
    private func updateStop() { stopButton.isEnabled = !model.busySources.isEmpty }

    @objc private func exportLog() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "dataarm-log.txt"
        guard let w = window else { return }
        let text = textView.string
        panel.beginSheetModal(for: w) { r in
            if r == .OK, let url = panel.url { try? text.write(to: url, atomically: true, encoding: .utf8) }
        }
    }

    @objc private func viewOptions(_ sender: NSView) {
        let menu = NSMenu()
        let internalItem = menu.addItem(withTitle: "Show Internal Statements", action: #selector(toggleInternal), keyEquivalent: "")
        internalItem.state = showInternal ? .on : .off
        let follow = menu.addItem(withTitle: "Follow Active Tab", action: #selector(toggleFollow), keyEquivalent: "")
        follow.state = followActiveTab ? .on : .off
        let errors = menu.addItem(withTitle: "Filter: Errors Only", action: #selector(filterErrors), keyEquivalent: "")
        errors.state = filterText == "error" ? .on : .off
        menu.addItem(.separator())
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        field.placeholderString = "Filter statements"
        field.stringValue = filterText
        field.target = self; field.action = #selector(filterChanged(_:))
        let holder = NSMenuItem(); holder.view = field
        menu.addItem(holder)
        for i in menu.items where i.action != nil { i.target = self }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 2), in: sender)
    }
    @objc private func toggleInternal() { showInternal.toggle() }
    @objc private func toggleFollow() { followActiveTab.toggle() }
    @objc private func filterErrors() { filterText = filterText == "error" ? "" : "error" }
    @objc private func filterChanged(_ f: NSTextField) { filterText = f.stringValue }

    var selectedConnection: UUID? {
        switch selection { case .connection(let c)?, .session(let c, _)?: return c; case nil: return nil }
    }
    var selectedSource: UUID? { if case .session(_, let s)? = selection { return s }; return nil }

    override func layout() { super.layout(); if softWrap { applyWrap() } }
}
