import AppKit
import DataArmCore

/// The row over a console result, as in DataGrip, for results that cannot be edited: view toggle, reload,
/// history, stop | DDL, pin, find | copy format, export, copy, view options, settings.
/// Sizes, spacing and separators are the table toolbar's (`TableChrome`); it has no edit buttons.
@MainActor
final class ResultToolbarView: NSView {
    var onShowChart: ((Bool) -> Void)?
    var onReload: (() -> Void)?
    var onHistory: (() -> Void)?
    var onStop: (() -> Void)?
    var onDDL: (() -> Void)?
    var onPin: (() -> Void)?
    var onFind: (() -> Void)?
    var onAddToMetrics: ((NSView) -> Void)?
    var onExport: ((NSView) -> Void)?
    var onCopy: (() -> Void)?
    var onFormatChosen: ((TableCopyFormat) -> Void)?
    /// Items added under the formats in the dropdown (header options, Configure…), made each time it opens.
    var makeFormatExtras: (() -> [NSMenuItem])?
    /// The view-options and settings menus are built each time they open, so their ticks are current.
    var makeViewMenu: (() -> NSMenu)?
    var makeSettingsMenu: (() -> NSMenu)?

    let tableButton = ResultToggleButton("tablecells", tip: "Show as Table")
    let chartButton = ResultToggleButton("chart.xyaxis.line", tip: "Show as Chart")
    let reloadButton = TableChrome.toolButton("arrow.clockwise", tip: "Reload Result (⌘R)")
    let historyButton = TableChrome.toolButton("clock", tip: "History (⌃⌘H)")
    let stopButton = TableChrome.toolButton("stop", tip: "Stop (⌘.)")
    let ddlButton = TableChrome.textButton("DDL", tip: "Show the table's DDL")
    let pinButton = ResultToggleButton("pin", tip: "Pin Tab")
    let findButton = TableChrome.toolButton("magnifyingglass", tip: "Find in Result (⌘F)")
    let metricsButton = TableChrome.toolButton("plus.rectangle.on.rectangle", tip: "Add to Metrics Board…")
    let formatButton = TableChrome.menuButton("TSV", tip: "What ⌘C copies from this result")
    let exportButton = TableChrome.toolButton("arrow.down.to.line", tip: "Export to File… (⇧⌘E)")
    let copyButton = TableChrome.toolButton("doc.on.clipboard", tip: "Copy All Rows to Clipboard")
    let viewButton = TableChrome.toolButton("eye", tip: "View Options")
    let settingsButton = TableChrome.toolButton("gearshape", tip: "Result Settings")

    /// Every control, left to right, for tests and the "no edit buttons" check.
    var controls: [NSView] {
        [tableButton, chartButton, reloadButton, historyButton, stopButton, ddlButton, pinButton, findButton,
         metricsButton, formatButton, exportButton, copyButton, viewButton, settingsButton]
    }

    /// The tooltips of every control, for the "no edit buttons" check.
    var toolTips: [String] { controls.compactMap(\.toolTip) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let fill = ColorView(Theme.Colors.islandBackground)
        fill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(fill)

        for (button, action) in [(tableButton, #selector(tableTapped)), (chartButton, #selector(chartTapped)),
                                 (reloadButton, #selector(reloadTapped)), (historyButton, #selector(historyTapped)),
                                 (stopButton, #selector(stopTapped)), (ddlButton, #selector(ddlTapped)),
                                 (pinButton, #selector(pinTapped)), (findButton, #selector(findTapped)),
                                 (metricsButton, #selector(metricsTapped)), (formatButton, #selector(formatTapped)),
                                 (exportButton, #selector(exportTapped)), (copyButton, #selector(copyTapped)),
                                 (viewButton, #selector(viewTapped)), (settingsButton, #selector(settingsTapped))] as [(NSButton, Selector)] {
            button.target = self
            button.action = action
        }
        tableButton.isOn = true
        metricsButton.isHidden = true
        formatButton.title = TableCopyFormat.saved.rawValue

        let row = NSStackView(views: [tableButton, chartButton, TableChrome.separator(),
                                      reloadButton, historyButton, stopButton, TableChrome.separator(),
                                      ddlButton, pinButton, findButton, metricsButton, TableChrome.spacer(),
                                      formatButton, TableChrome.separator(),
                                      exportButton, copyButton, TableChrome.separator(),
                                      viewButton, settingsButton])
        row.orientation = .horizontal
        row.spacing = 2
        row.alignment = .centerY
        row.detachesHiddenViews = true
        row.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        let line = ColorView(Theme.Colors.headerLine)
        line.translatesAutoresizingMaskIntoConstraints = false
        addSubview(line)
        NSLayoutConstraint.activate([
            fill.leadingAnchor.constraint(equalTo: leadingAnchor), fill.trailingAnchor.constraint(equalTo: trailingAnchor),
            fill.topAnchor.constraint(equalTo: topAnchor), fill.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: line.topAnchor),
            line.leadingAnchor.constraint(equalTo: leadingAnchor), line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor), line.heightAnchor.constraint(equalToConstant: 1),
            heightAnchor.constraint(equalToConstant: 29),
        ])
        setAccessibilityRole(.toolbar)
        setAccessibilityLabel("Result")
    }
    required init?(coder: NSCoder) { fatalError("built in code") }

    // MARK: State

    struct State {
        var chartMode = false
        /// Reload is possible; `reloadWhy` says why not.
        var canReload = false
        var reloadWhy: String?
        /// This result's statement is running now.
        var running = false
        var canShowDDL = false
        var ddlWhy: String?
        var pinned = false
        var canFind = true
        var hasRows = false
        var canExport = false
        var exportTip = "Export to File… (⇧⌘E)"
        var findOn = false
    }

    func update(_ s: State) {
        tableButton.isOn = !s.chartMode
        chartButton.isOn = s.chartMode
        metricsButton.isHidden = !s.chartMode
        reloadButton.isEnabled = s.canReload
        reloadButton.toolTip = s.canReload ? "Reload Result (⌘R)" : "Reload Result (not available)\n" + (s.reloadWhy ?? "")
        stopButton.isEnabled = s.running
        stopButton.toolTip = s.running ? "Stop (⌘.)" : "Stop (nothing is running for this result)"
        ddlButton.isEnabled = s.canShowDDL
        ddlButton.toolTip = s.canShowDDL ? "Show the table's DDL" : "DDL (not available)\n" + (s.ddlWhy ?? "")
        ddlButton.attributedTitle = NSAttributedString(string: "DDL", attributes: [
            .font: Theme.Fonts.chrome.withSize(12),
            .foregroundColor: s.canShowDDL ? Theme.Colors.toolbarText : NSColor.tertiaryLabelColor,
        ])
        pinButton.isOn = s.pinned
        pinButton.image = ShellTheme.symbol(s.pinned ? "pin.fill" : "pin", size: 12, description: "Pin Tab")
        pinButton.toolTip = s.pinned ? "Unpin Tab" : "Pin Tab (the next run keeps it)"
        findButton.isEnabled = s.canFind && !s.chartMode
        findButton.toolTip = s.chartMode ? "Find (not available while the chart shows)" : "Find in Result (⌘F)"
        exportButton.isEnabled = s.canExport
        exportButton.toolTip = s.canExport ? s.exportTip : "Export to File (not available)\nThere are no rows to export."
        copyButton.isEnabled = s.hasRows
        copyButton.toolTip = s.hasRows ? "Copy All Rows to Clipboard" : "Copy All Rows (not available)\nThere are no rows."
        formatButton.title = TableCopyFormat.saved.rawValue
    }

    // MARK: Format dropdown

    /// The titles of the format dropdown as it opens now: the heading, every format, then the extras.
    func formatMenu() -> NSMenu {
        let menu = NSMenu(title: "Copy Format")
        let header = NSMenuItem(title: "⌘C copies as", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for format in TableCopyFormat.allCases {
            let item = NSMenuItem(title: format.menuTitle, action: #selector(formatPicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = format.rawValue
            item.state = format == TableCopyFormat.saved ? .on : .off
            menu.addItem(item)
        }
        if let extras = makeFormatExtras?(), !extras.isEmpty {
            menu.addItem(.separator())
            extras.forEach(menu.addItem)
        }
        return menu
    }

    /// What picking `format` in the dropdown does. The stored setting is the one the table view and the export
    /// sheet read.
    func choose(_ format: TableCopyFormat) {
        TableCopyFormat.saved = format
        formatButton.title = format.rawValue
        onFormatChosen?(format)
    }

    @objc private func formatPicked(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let format = TableCopyFormat(rawValue: raw) else { return }
        choose(format)
    }

    // MARK: Actions

    @objc private func tableTapped() { onShowChart?(false) }
    @objc private func chartTapped() { onShowChart?(true) }
    @objc private func reloadTapped() { onReload?() }
    @objc private func historyTapped() { onHistory?() }
    @objc private func stopTapped() { onStop?() }
    @objc private func ddlTapped() { onDDL?() }
    @objc private func pinTapped() { onPin?() }
    @objc private func findTapped() { onFind?() }
    @objc private func metricsTapped() { onAddToMetrics?(metricsButton) }
    @objc private func exportTapped() { onExport?(exportButton) }
    @objc private func copyTapped() { onCopy?() }

    @objc private func formatTapped() {
        formatMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: formatButton.bounds.maxY + 4), in: formatButton)
    }

    @objc private func viewTapped() {
        guard let menu = makeViewMenu?() else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: viewButton.bounds.maxY + 4), in: viewButton)
    }

    @objc private func settingsTapped() {
        guard let menu = makeSettingsMenu?() else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: settingsButton.bounds.maxY + 4), in: settingsButton)
    }
}

/// A toolbar icon that can be on: a soft rounded square stays behind it, as the table icon has in DataGrip.
final class ResultToggleButton: NSButton {
    var isOn = false { didSet { needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }

    init(_ symbol: String, tip: String) {
        super.init(frame: .zero)
        image = ShellTheme.symbol(symbol, size: 12, description: tip)
        imagePosition = .imageOnly
        isBordered = false
        setButtonType(.momentaryChange)
        contentTintColor = Theme.Colors.toolbarIcon
        toolTip = tip
        setAccessibilityLabel(tip)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 26).isActive = true
        heightAnchor.constraint(equalToConstant: 22).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("built in code") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = isEnabled }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        if isOn || hovering {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                (isOn ? ShellTheme.Colors.buttonOn : ShellTheme.Colors.buttonHover).setFill()
                NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5).fill()
            }
        }
        super.draw(dirtyRect)
    }
}
