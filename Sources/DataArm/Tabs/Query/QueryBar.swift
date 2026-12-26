import AppKit
import DataArmCore

/// The console's toolbar above the editor, like DataGrip's: small buttons with thin separators. Left: Run, Run All,
/// Explain Plan | History, Reformat, Settings | results layout | Tx: Auto ⌄, Commit, Rollback | Stop, elapsed and
/// status. Right: the connection name on production, the schema chooser, the star, Export.
@MainActor
final class QueryBar: NSView {
    var onRun: (() -> Void)?
    var onRunAll: (() -> Void)?
    var onStop: (() -> Void)?
    var onHistory: (() -> Void)?
    var onExplain: (() -> Void)?
    var onExplainAnalyze: (() -> Void)?
    /// true: Manual, false: Auto.
    var onTxMode: ((Bool) -> Void)?
    var onCommit: (() -> Void)?
    var onRollback: (() -> Void)?
    var onDatabase: ((String) -> Void)?
    var onStar: (() -> Void)?
    var onExport: ((NSView) -> Void)?
    var onServerCheckToggle: (() -> Void)?
    var onWrapToggle: (() -> Void)?
    var onRowLimit: ((Int) -> Void)?
    var onReformat: (() -> Void)?
    var onResultsToggle: ((Bool) -> Void)?

    let runButton = BarButton()
    let stopButton = BarButton()
    let reformatButton = BarButton()
    let layoutButton = BarButton()
    let runAllButton = BarButton()
    let historyButton = BarButton()
    let explainButton = BarButton()
    let txButton = NSPopUpButton(frame: .zero, pullsDown: true)
    let commitButton = BarButton()
    let rollbackButton = BarButton()
    private let txLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let elapsed = NSTextField(labelWithString: "")
    private let info = NSTextField(labelWithString: "")
    private let connectionLabel = NSTextField(labelWithString: "")
    let databaseButton = NSPopUpButton(frame: .zero, pullsDown: false)
    let starButton = BarButton()
    let exportButton = BarButton()
    let moreButton = BarButton()
    private(set) var resultsShown = true
    private var txGroup: [NSView] = []
    private var txSeparator: NSView!
    private(set) var isRunning = false
    private(set) var isStarred = false
    private(set) var isManual = false
    private(set) var isProduction = false
    private var waiting: String?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true

        configure(runButton, "play.fill", "Run statement (⌘↩)", #selector(runClicked))
        runButton.tint = .systemGreen
        configure(stopButton, "stop.fill", "Stop (⌘.): nothing is running", #selector(stopClicked))
        configure(reformatButton, "text.justify.left", "Reformat SQL (⌥⌘L)", #selector(reformatClicked))
        configure(layoutButton, "rectangle.bottomhalf.inset.filled", "Hide results (editor full height)", #selector(layoutClicked))
        configure(runAllButton, "forward.fill", "Run all statements, or the selection (⇧⌘↩)", #selector(runAllClicked))
        configure(historyButton, "clock", "Show history (⌃⌘H)", #selector(historyClicked))
        configure(explainButton, "gauge.with.needle", "Explain plan (⌥⌘↩). Right-click for Explain Analyze…", #selector(explainClicked))
        let explainMenu = NSMenu()
        let analyze = NSMenuItem(title: "Explain Analyze…", action: #selector(explainAnalyzeClicked), keyEquivalent: "")
        analyze.target = self
        explainMenu.addItem(analyze)
        explainButton.menu = explainMenu
        configure(commitButton, "checkmark", "Commit", #selector(commitClicked))
        commitButton.tint = .systemGreen
        configure(rollbackButton, "arrow.uturn.backward", "Rollback", #selector(rollbackClicked))
        rollbackButton.tint = .systemRed
        configure(starButton, "star", "Add to Favourites (⌘D)", #selector(starClicked))
        configure(exportButton, "square.and.arrow.up", "Export… (⇧⌘E)", #selector(exportClicked))
        configure(moreButton, "gearshape", "Settings: row limit, syntax checking, wrap lines", #selector(moreClicked))

        txButton.isBordered = false
        txButton.refusesFirstResponder = true
        txButton.controlSize = .small
        txButton.font = ConsoleTheme.barFont
        (txButton.cell as? NSPopUpButtonCell)?.arrowPosition = .arrowAtBottom
        txButton.toolTip = "Transaction mode. Auto commits each statement; Manual waits for Commit."
        txButton.setAccessibilityLabel("Transaction mode")
        rebuildTxMenu()

        txLabel.font = .systemFont(ofSize: 11.5)
        txLabel.textColor = ConsoleTheme.uncommitted
        txLabel.stringValue = ""
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        elapsed.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        elapsed.textColor = .secondaryLabelColor
        info.font = .systemFont(ofSize: 11.5)
        info.textColor = .secondaryLabelColor
        info.lineBreakMode = .byTruncatingTail
        info.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        connectionLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        connectionLabel.textColor = .systemRed
        connectionLabel.isHidden = true
        connectionLabel.lineBreakMode = .byTruncatingTail
        connectionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        databaseButton.isBordered = false
        databaseButton.refusesFirstResponder = true
        databaseButton.controlSize = .small
        databaseButton.font = ConsoleTheme.barFont
        databaseButton.target = self
        databaseButton.action = #selector(databaseChosen)
        databaseButton.toolTip = "The schema this console runs in. Choosing one runs USE; a typed USE changes it."
        databaseButton.setAccessibilityLabel("Schema")
        databaseButton.setContentCompressionResistancePriority(.init(760), for: .horizontal)

        let s1 = separator(), s2 = separator(), s3 = separator(), s4 = separator(), s5 = separator()
        txSeparator = s4
        txGroup = [txButton, commitButton, rollbackButton, txLabel, s4]
        let left = NSStackView(views: [runButton, runAllButton, explainButton, s1, historyButton, reformatButton, moreButton, s2,
                                       layoutButton, s3, txButton, commitButton, rollbackButton, txLabel, s4,
                                       stopButton, spinner, elapsed, info])
        left.orientation = .horizontal
        left.spacing = 2
        left.alignment = .centerY
        left.setCustomSpacing(6, after: txLabel)
        left.setCustomSpacing(4, after: stopButton)
        left.setCustomSpacing(4, after: elapsed)
        left.detachesHiddenViews = true
        let right = NSStackView(views: [connectionLabel, databaseButton, s5, starButton, exportButton])
        right.orientation = .horizontal
        right.spacing = 2
        right.alignment = .centerY
        right.detachesHiddenViews = true

        let bottom = HairlineView()
        for v in [left, right, bottom] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        left.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: ConsoleTheme.barHeight),
            bottom.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottom.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottom.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottom.heightAnchor.constraint(equalToConstant: 1),
            left.leadingAnchor.constraint(equalTo: leadingAnchor, constant: ShellTheme.Spacing.xs),
            left.centerYAnchor.constraint(equalTo: centerYAnchor),
            right.leadingAnchor.constraint(greaterThanOrEqualTo: left.trailingAnchor, constant: ShellTheme.Spacing.s),
            right.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -ShellTheme.Spacing.xs),
            right.centerYAnchor.constraint(equalTo: centerYAnchor),
            elapsed.widthAnchor.constraint(greaterThanOrEqualToConstant: 38),
            databaseButton.widthAnchor.constraint(lessThanOrEqualToConstant: 200),
            databaseButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 96),
        ])
        setRunning(false)
        setStarred(false)
        setTransaction(manual: false, open: false, changes: false, visible: true)
        setAccessibilityRole(.toolbar)
        setAccessibilityLabel("Console")
    }
    required init?(coder: NSCoder) { fatalError() }

    private func configure(_ b: BarButton, _ symbol: String, _ tip: String, _ action: Selector) {
        b.symbol = symbol
        b.toolTip = tip
        b.target = self
        b.action = action
        b.setAccessibilityLabel(tip.components(separatedBy: " (").first ?? tip)
    }

    private func separator() -> NSView {
        let v = HairlineView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: 1).isActive = true
        v.heightAnchor.constraint(equalToConstant: 16).isActive = true
        let wrap = NSView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(v)
        NSLayoutConstraint.activate([
            wrap.widthAnchor.constraint(equalToConstant: 9),
            wrap.heightAnchor.constraint(equalToConstant: 16),
            v.centerXAnchor.constraint(equalTo: wrap.centerXAnchor),
            v.centerYAnchor.constraint(equalTo: wrap.centerYAnchor),
        ])
        return wrap
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (isProduction ? ConsoleTheme.productionWash : Theme.Colors.islandBackground).cgColor
        }
    }

    // MARK: State

    func setRunning(_ running: Bool) {
        isRunning = running
        runButton.isEnabled = !running && waiting == nil
        runButton.toolTip = running ? "Run statement (⌘↩): wait for the running statement, or stop it first"
            : (waiting ?? "Run statement at the caret, or the selection (⌘↩)")
        stopButton.isEnabled = running
        stopButton.tint = running ? .systemRed : nil
        stopButton.toolTip = running ? "Stop the running statement (⌘.)" : "Stop (⌘.): nothing is running"
        runAllButton.isEnabled = !running && waiting == nil
        explainButton.isEnabled = !running && waiting == nil
        if !running { spinner.stopAnimation(nil) }
    }

    /// Shown only once a run has taken longer than 150 ms.
    func showSpinner() { spinner.startAnimation(nil) }

    var elapsedText: String { elapsed.stringValue }
    var elapsedFrameMinX: CGFloat { elapsed.convert(elapsed.bounds, to: self).minX }
    var stopFrameMaxX: CGFloat { stopButton.convert(stopButton.bounds, to: self).maxX }
    func setElapsed(_ text: String) { elapsed.stringValue = text }

    var infoText: String { info.stringValue }
    func setInfo(_ text: String) { info.stringValue = text }

    /// The console waits for its connection: Run is off and says why. Nil: ready.
    func setWaiting(_ text: String?) {
        waiting = text
        runButton.isEnabled = text == nil && !isRunning
        if let text { runButton.toolTip = text } else { runButton.toolTip = "Run statement at the caret, or the selection (⌘↩)" }
        runAllButton.isEnabled = text == nil && !isRunning
        explainButton.isEnabled = text == nil && !isRunning
        databaseButton.isEnabled = text == nil
        if let text { setInfo(text) } else if info.stringValue == "Connecting…" || info.stringValue == "Not connected" { setInfo("") }
    }

    /// The connection's name on production, with a faint red wash over the bar.
    func setConnection(name: String, production: Bool) {
        isProduction = production
        connectionLabel.stringValue = name
        connectionLabel.isHidden = !production
        connectionLabel.toolTip = production ? "Production connection" : nil
        needsDisplay = true
    }

    private(set) var databases: [String] = []
    private(set) var database: String?

    func setDatabases(_ names: [String], selected: String?) {
        databases = names
        setDatabase(selected)
    }

    func setDatabase(_ name: String?) {
        database = name
        let menu = NSMenu()
        if name == nil {
            let none = NSMenuItem(title: "No schema", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        var names = databases
        if let name, !names.contains(name) { names.insert(name, at: 0) }
        for n in names {
            let i = NSMenuItem(title: n, action: nil, keyEquivalent: "")
            i.image = ShellTheme.symbol("cylinder", size: 11, description: "Schema")
            menu.addItem(i)
        }
        databaseButton.menu = menu
        if let name { databaseButton.selectItem(withTitle: name) } else { databaseButton.selectItem(at: 0) }
        setAccessibilityValue(name)
    }

    @objc private func databaseChosen() {
        guard let name = databaseButton.titleOfSelectedItem, name != database else { return }
        onDatabase?(name)
    }

    func setStarred(_ starred: Bool) {
        isStarred = starred
        starButton.symbol = starred ? "star.fill" : "star"
        starButton.tint = starred ? .systemYellow : nil
        starButton.toolTip = starred ? "In Favourites. Click to remove (⌘D)" : "Add to Favourites (⌘D)"
    }

    /// Tx control: hidden on read-only connections; Commit and Rollback only in Manual with an open transaction.
    func setTransaction(manual: Bool, open: Bool, changes: Bool, visible: Bool) {
        isManual = manual
        for v in txGroup { v.isHidden = !visible }
        commitButton.isHidden = !visible || !manual
        rollbackButton.isHidden = !visible || !manual
        commitButton.isEnabled = manual && open && !isRunning
        rollbackButton.isEnabled = manual && open && !isRunning
        txLabel.stringValue = manual && changes ? "Uncommitted changes" : ""
        txLabel.isHidden = !visible || !(manual && changes)
        txButton.title = manual ? "Tx: Manual" : "Tx: Auto"
        rebuildTxMenu()
    }

    var uncommittedText: String { txLabel.isHidden ? "" : txLabel.stringValue }

    private func rebuildTxMenu() {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: isManual ? "Tx: Manual" : "Tx: Auto", action: nil, keyEquivalent: ""))
        for (title, manual) in [("Auto", false), ("Manual", true)] {
            let i = NSMenuItem(title: title, action: #selector(txChosen(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = manual
            i.state = manual == isManual ? .on : .off
            i.toolTip = manual ? "Statements wait for Commit or Rollback" : "Each statement commits on its own"
            menu.addItem(i)
        }
        txButton.menu = menu
    }

    @objc private func txChosen(_ sender: NSMenuItem) {
        guard let manual = sender.representedObject as? Bool, manual != isManual else { return }
        onTxMode?(manual)
    }

    // MARK: ⋯ menu

    @objc private func moreClicked() {
        let menu = NSMenu()
        let limitHead = NSMenuItem(title: "Row Limit", action: nil, keyEquivalent: "")
        limitHead.isEnabled = false
        menu.addItem(limitHead)
        for n in [500, 1_000, 10_000, 50_000, 100_000] {
            let i = NSMenuItem(title: "\(QueryFormat.count(n)) rows", action: #selector(limitChosen(_:)), keyEquivalent: "")
            i.target = self
            i.tag = n
            i.state = QuerySettings.rowLimit == n ? .on : .off
            i.indentationLevel = 1
            menu.addItem(i)
        }
        menu.addItem(.separator())
        let server = NSMenuItem(title: "Check Syntax on the Server While Typing", action: #selector(toggleServer), keyEquivalent: "")
        server.target = self
        server.state = QuerySettings.serverSyntaxCheck ? .on : .off
        menu.addItem(server)
        let wrap = NSMenuItem(title: "Wrap Long Lines", action: #selector(toggleWrap), keyEquivalent: "")
        wrap.target = self
        wrap.state = QuerySettings.wrapLines ? .on : .off
        menu.addItem(wrap)
        for i in menu.items where i.action != nil { i.toolTip = i.toolTip ?? i.title }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.maxY + 4), in: moreButton)
    }

    @objc private func limitChosen(_ sender: NSMenuItem) { onRowLimit?(sender.tag) }

    @objc private func toggleServer() {
        QuerySettings.serverSyntaxCheck.toggle()
        onServerCheckToggle?()
    }

    @objc private func toggleWrap() {
        QuerySettings.wrapLines.toggle()
        onWrapToggle?()
    }

    @objc private func runClicked() { onRun?() }
    @objc private func stopClicked() { onStop?() }
    @objc private func reformatClicked() { onReformat?() }
    @objc private func layoutClicked() { setResultsShown(!resultsShown); onResultsToggle?(resultsShown) }

    func setResultsShown(_ shown: Bool) {
        resultsShown = shown
        layoutButton.symbol = shown ? "rectangle.bottomhalf.inset.filled" : "rectangle"
        layoutButton.toolTip = shown ? "Hide results (editor full height)" : "Show results below the editor"
    }
    @objc private func runAllClicked() { onRunAll?() }
    @objc private func historyClicked() { onHistory?() }
    @objc private func explainClicked() { onExplain?() }
    @objc private func explainAnalyzeClicked() { onExplainAnalyze?() }
    @objc private func commitClicked() { onCommit?() }
    @objc private func rollbackClicked() { onRollback?() }
    @objc private func starClicked() { onStar?() }
    @objc private func exportClicked() { onExport?(exportButton) }
}

/// A small borderless icon button with a hover pill, like DataGrip's toolbar buttons.
final class BarButton: NSButton {
    var symbol = "circle" { didSet { refresh() } }
    var tint: NSColor? { didSet { refresh() } }
    private var hovering = false { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        bezelStyle = .regularSquare
        imageScaling = .scaleNone
        setButtonType(.momentaryChange)
        refusesFirstResponder = true
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: ConsoleTheme.barButtonWidth).isActive = true
        heightAnchor.constraint(equalToConstant: 22).isActive = true
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isEnabled: Bool { didSet { refresh() } }

    private func refresh() {
        image = ShellTheme.symbol(symbol, size: ConsoleTheme.barIconSize, description: toolTip ?? symbol)
        contentTintColor = isEnabled ? (tint ?? .secondaryLabelColor) : .tertiaryLabelColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = isEnabled }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        if hovering {
            ShellTheme.Colors.tabHover.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 4, yRadius: 4).fill()
        }
        super.draw(dirtyRect)
    }
}
