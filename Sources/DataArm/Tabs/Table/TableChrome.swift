import AppKit
import DataArmCore

/// A flat colour that follows light and dark mode (layer colours do not follow it by themselves).
final class ColorView: NSView {
    var fill: NSColor { didSet { needsDisplay = true } }

    init(_ fill: NSColor) {
        self.fill = fill
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("built in code") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = fill.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// A push button filled with the accent colour, so the main action reads as the main action even when the
/// window is not key (the system default button only turns blue in the active window).
final class AccentButton: NSButton {
    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        wantsLayer = true
        setButtonType(.momentaryPushIn)
        font = .systemFont(ofSize: 12, weight: .medium)
        focusRingType = .default
    }

    convenience init(title: String, target: AnyObject?, action: Selector?) {
        self.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
    }

    required init?(coder: NSCoder) { fatalError("built in code") }

    override var title: String {
        didSet { attributedTitle = NSAttributedString(string: title, attributes: [.font: font ?? .systemFont(ofSize: 12), .foregroundColor: NSColor.white]) }
    }
    override var isHighlighted: Bool { didSet { needsDisplay = true } }
    override var isEnabled: Bool { didSet { needsDisplay = true } }
    override var wantsUpdateLayer: Bool { true }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: max(base.width + 20, 64), height: 22)
    }

    override func updateLayer() {
        layer?.cornerRadius = 5
        effectiveAppearance.performAsCurrentDrawingAppearance {
            var color = NSColor.controlAccentColor
            if isHighlighted { color = color.blended(withFraction: 0.25, of: .black) ?? color }
            layer?.backgroundColor = color.withAlphaComponent(isEnabled ? 1 : 0.4).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// A button whose title keeps the chrome font and colour whenever it is set.
final class MenuTitleButton: NSButton {
    override var title: String {
        didSet {
            attributedTitle = NSAttributedString(string: title, attributes: [
                .font: Theme.Fonts.chrome.withSize(12), .foregroundColor: Theme.Colors.gridText,
            ])
        }
    }
}

@MainActor
enum TableChrome {
    static func hairline() -> ColorView {
        let v = ColorView(.separatorColor)
        v.translatesAutoresizingMaskIntoConstraints = false
        v.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return v
    }

    /// A flat icon button that shows a pill only under the pointer.
    static func iconButton(_ symbol: String, tip: String, target: AnyObject? = nil, action: Selector? = nil,
                           toggle: Bool = false, size: CGFloat = 13) -> NSButton {
        let b = NSButton()
        b.image = ShellTheme.symbol(symbol, size: size, weight: .regular, description: tip)
        b.imagePosition = .imageOnly
        b.bezelStyle = .recessed
        b.showsBorderOnlyWhileMouseInside = true
        b.setButtonType(toggle ? .pushOnPushOff : .momentaryPushIn)
        b.isBordered = true
        b.target = target
        b.action = action
        b.toolTip = tip
        b.setAccessibilityLabel(tip)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 28).isActive = true
        b.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return b
    }

    /// A toolbar icon in DataGrip's manner: small, grey, a soft square under the pointer.
    static func toolButton(_ symbol: String, tip: String, size: CGFloat = 12) -> NSButton {
        let b = iconButton(symbol, tip: tip, size: size)
        b.contentTintColor = Theme.Colors.toolbarIcon
        b.constraints.filter { $0.firstAttribute == .width || $0.firstAttribute == .height }.forEach { $0.isActive = false }
        b.widthAnchor.constraint(equalToConstant: 26).isActive = true
        b.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return b
    }

    /// A word button in the toolbar, e.g. "DDL".
    static func textButton(_ title: String, tip: String) -> NSButton {
        let b = NSButton(title: title, target: nil, action: nil)
        b.bezelStyle = .recessed
        b.showsBorderOnlyWhileMouseInside = true
        b.setButtonType(.momentaryPushIn)
        b.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: Theme.Fonts.chrome.withSize(12), .foregroundColor: Theme.Colors.toolbarText,
        ])
        b.toolTip = tip
        b.setAccessibilityLabel(tip)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return b
    }

    /// A word with a small chevron that opens a menu, e.g. "TSV ⌄" or "1-500 ⌄".
    static func menuButton(_ title: String, tip: String) -> NSButton {
        let b = MenuTitleButton(title: title, target: nil, action: nil)
        b.bezelStyle = .recessed
        b.showsBorderOnlyWhileMouseInside = true
        b.setButtonType(.momentaryPushIn)
        b.image = ShellTheme.symbol("chevron.down", size: 8, weight: .semibold, description: nil)
        b.imagePosition = .imageTrailing
        b.imageHugsTitle = true
        b.contentTintColor = Theme.Colors.toolbarIcon
        b.toolTip = tip
        b.setAccessibilityLabel(tip)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.heightAnchor.constraint(equalToConstant: 22).isActive = true
        b.title = title
        return b
    }

    /// A thin upright line between toolbar groups.
    static func separator() -> ColorView {
        let v = ColorView(Theme.Colors.headerLine)
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: 1).isActive = true
        v.heightAnchor.constraint(equalToConstant: 16).isActive = true
        return v
    }

    static func label(_ text: String = "", size: CGFloat = 11, color: NSColor = .secondaryLabelColor) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: size)
        l.textColor = color
        l.lineBreakMode = .byTruncatingTail
        return l
    }

    static func spacer() -> NSView {
        let v = NSView()
        v.setContentHuggingPriority(.init(1), for: .horizontal)
        v.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return v
    }

    static func formatDuration(_ d: Duration) -> String {
        let ms = Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
        if ms < 1 { return "<1 ms" }
        if ms < 1000 { return "\(Int(ms.rounded())) ms" }
        return String(format: "%.1f s", ms / 1000)
    }
}

// MARK: - Toolbar

/// The grid toolbar, as in DataGrip: small grey icons in groups, the copy format and view options on the right.
@MainActor
final class TableToolbarView: NSView {
    var onRefresh: (() -> Void)?
    var onStop: (() -> Void)?
    var onAddRow: (() -> Void)?
    var onDeleteRow: (() -> Void)?
    var onRevert: (() -> Void)?
    var onSubmit: (() -> Void)?
    var onPreview: (() -> Void)?
    var onDDL: (() -> Void)?
    var onExport: (() -> Void)?
    var onCopyFormat: ((TableCopyFormat) -> Void)?
    /// Items added under the formats in the dropdown (header options, Configure…), made each time it opens.
    var makeFormatExtras: (() -> [NSMenuItem])?
    /// Builds the view-options menu each time it opens, so its ticks are current.
    var makeViewMenu: (() -> NSMenu)?

    private let refreshButton = TableChrome.toolButton("arrow.clockwise", tip: "Reload Page (⌘R)")
    private let stopButton = TableChrome.toolButton("stop", tip: "Stop (⌘.)")
    private let addButton = TableChrome.toolButton("plus", tip: "Add Row (⌥⌘N)")
    private let deleteButton = TableChrome.toolButton("minus", tip: "Delete Rows (⌘⌫)")
    private let revertButton = TableChrome.toolButton("arrow.uturn.backward", tip: "Revert Changes")
    private let submitButton = TableChrome.toolButton("arrow.up.circle", tip: "Submit Changes (⌘S, ⌘↩)")
    private let previewButton = TableChrome.toolButton("eye.circle", tip: "Preview Pending Changes")
    private let ddlButton = TableChrome.textButton("DDL", tip: "Show the table's DDL")
    private let formatButton = TableChrome.menuButton("TSV", tip: "What ⌘C copies from this grid")
    let exportButton = TableChrome.toolButton("square.and.arrow.up", tip: "Export Data… (⇧⌘E)")
    private let viewButton = TableChrome.toolButton("eye", tip: "View Options")

    override init(frame: NSRect) {
        super.init(frame: frame)
        let fill = ColorView(Theme.Colors.islandBackground)
        fill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(fill)

        for (button, action) in [(refreshButton, #selector(refreshTapped)), (stopButton, #selector(stopTapped)),
                                 (addButton, #selector(addTapped)), (deleteButton, #selector(deleteTapped)),
                                 (revertButton, #selector(revertTapped)), (submitButton, #selector(submitTapped)),
                                 (previewButton, #selector(previewTapped)),
                                 (ddlButton, #selector(ddlTapped)), (formatButton, #selector(formatTapped)),
                                 (exportButton, #selector(exportTapped)), (viewButton, #selector(viewTapped))] {
            button.target = self
            button.action = action
        }
        submitButton.imagePosition = .imageLeading
        submitButton.font = Theme.Fonts.chrome.withSize(12)
        // Wide enough for a count beside the icon; the fixed width from toolButton would clip it.
        submitButton.constraints.first { $0.firstAttribute == .width }?.isActive = false
        submitButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 26).isActive = true

        let row = NSStackView(views: [refreshButton, stopButton, TableChrome.separator(),
                                      addButton, deleteButton, revertButton, submitButton, previewButton, TableChrome.separator(),
                                      ddlButton, TableChrome.spacer(), formatButton, TableChrome.separator(),
                                      exportButton, viewButton])
        row.orientation = .horizontal
        row.spacing = 2
        row.alignment = .centerY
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
    }

    required init?(coder: NSCoder) { fatalError("built in code") }

    @objc private func refreshTapped() { onRefresh?() }
    @objc private func stopTapped() { onStop?() }
    @objc private func addTapped() { onAddRow?() }
    @objc private func deleteTapped() { onDeleteRow?() }
    @objc private func revertTapped() { onRevert?() }
    @objc private func submitTapped() { onSubmit?() }
    @objc private func previewTapped() { onPreview?() }
    @objc private func ddlTapped() { onDDL?() }
    @objc private func exportTapped() { onExport?() }

    @objc private func formatTapped() {
        let menu = NSMenu(title: "Copy Format")
        let header = NSMenuItem(title: "⌘C copies as", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for format in TableCopyFormat.allCases {
            let item = NSMenuItem(title: format.menuTitle, action: #selector(formatChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = format.rawValue
            item.state = format.rawValue == formatButton.title ? .on : .off
            menu.addItem(item)
        }
        if let extras = makeFormatExtras?(), !extras.isEmpty {
            menu.addItem(.separator())
            extras.forEach(menu.addItem)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: formatButton.bounds.maxY + 4), in: formatButton)
    }

    @objc private func formatChosen(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let format = TableCopyFormat(rawValue: raw) else { return }
        setFormat(format)
        onCopyFormat?(format)
    }

    @objc private func viewTapped() {
        guard let menu = makeViewMenu?() else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: viewButton.bounds.maxY + 4), in: viewButton)
    }

    func setFormat(_ format: TableCopyFormat) {
        formatButton.title = format.rawValue
    }

    struct State {
        var loading: Bool
        var canEdit: Bool
        var readOnlyDetail: String?
        var hasSelection: Bool
        var changeCount: Int
    }

    func update(_ s: State) {
        stopButton.isEnabled = s.loading
        addButton.isEnabled = s.canEdit
        deleteButton.isEnabled = s.canEdit && s.hasSelection
        let why = s.readOnlyDetail.map { "\n" + $0 } ?? ""
        addButton.toolTip = s.canEdit ? "Add Row" : "Add Row (not available)" + why
        deleteButton.toolTip = s.canEdit ? "Delete Row (⌫)" : "Delete Row (not available)" + why
        let pending = s.changeCount > 0
        revertButton.isEnabled = pending
        submitButton.isEnabled = pending
        previewButton.isEnabled = pending
        submitButton.contentTintColor = pending ? Theme.Colors.accent : Theme.Colors.toolbarIcon
        submitButton.attributedTitle = NSAttributedString(string: pending ? "\(s.changeCount)" : "", attributes: [
            .font: Theme.Fonts.chromeMedium.withSize(12), .foregroundColor: Theme.Colors.accent,
        ])
        submitButton.toolTip = pending
            ? "Submit \(s.changeCount == 1 ? "1 change" : "\(s.changeCount) changes") (⌘S)" : "Submit Changes (⌘S)"
    }
}

/// What ⌘C puts on the clipboard in a table grid. Remembered across launches.
enum TableCopyFormat: String, CaseIterable {
    case tsv = "TSV"
    case csv = "CSV"
    case pipe = "Pipe"
    case json = "JSON"
    case sqlInsert = "SQL INSERT"
    case markdown = "Markdown"

    var menuTitle: String {
        switch self {
        case .tsv: return "Tab-separated (TSV)"
        case .csv: return "Comma-separated (CSV)"
        case .pipe: return "Pipe-separated ( | )"
        case .json: return "JSON"
        case .sqlInsert: return "SQL INSERT statements"
        case .markdown: return "Markdown table"
        }
    }

    private static let key = "dataarm.table.copyFormat"

    static var saved: TableCopyFormat {
        get { UserDefaults.standard.string(forKey: key).flatMap(TableCopyFormat.init(rawValue:)) ?? .tsv }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    /// Delimited formats carry a header row only when asked; the structural ones (Markdown, JSON, SQL) always do.
    var isDelimited: Bool { self == .tsv || self == .csv || self == .pipe }

    /// The text for these cells. `rowNumbers` (1-based, as shown) are put first when "Add Row Header" is on.
    nonisolated func render(columns: [ResultColumn], rows: [Row], table: String, options: TableCopyOptions,
                            rowNumbers: [Int] = []) -> String {
        var columns = columns
        var rows = rows
        if options.addRowHeader, rowNumbers.count == rows.count {
            columns.insert(ResultColumn(name: "#", typeName: "INT", kind: .integer), at: 0)
            rows = zip(rowNumbers, rows).map { [.text(String($0))] + $1 }
        }
        let header = options.addColumnHeader
        switch self {
        case .tsv: return ClipboardFormat.tsv.render(columns: columns, rows: rows, includeHeader: header)
        case .csv: return ClipboardFormat.csv.render(columns: columns, rows: rows, includeHeader: header)
        case .json: return ClipboardFormat.json.render(columns: columns, rows: rows, includeHeader: true)
        case .sqlInsert: return ClipboardFormat.sql(table: table).render(columns: columns, rows: rows, includeHeader: true)
        case .markdown: return ClipboardFormat.markdown.render(columns: columns, rows: rows, includeHeader: true)
        case .pipe:
            let sink = MemorySink()
            let writer = DelimitedWriter(sink: sink, options: DelimitedOptions(delimiter: "|", includeHeader: header))
            try? writer.begin(columns: columns)
            try? writer.write(rows: rows)
            try? writer.finish()
            var text = sink.string
            if text.hasSuffix("\n") { text.removeLast() }
            return text
        }
    }
}

/// The extractor options under the format dropdown, as in DataGrip. Kept across launches.
struct TableCopyOptions: Equatable, Sendable {
    /// Column names as the first line of TSV / CSV / Pipe. The other formats always name their columns.
    var addColumnHeader = false
    /// Row numbers as the first column.
    var addRowHeader = false

    private static let columnKey = "dataarm.copy.addColumnHeader"
    private static let rowKey = "dataarm.copy.addRowHeader"

    static var saved: TableCopyOptions {
        get {
            TableCopyOptions(addColumnHeader: UserDefaults.standard.bool(forKey: columnKey),
                             addRowHeader: UserDefaults.standard.bool(forKey: rowKey))
        }
        set {
            UserDefaults.standard.set(newValue.addColumnHeader, forKey: columnKey)
            UserDefaults.standard.set(newValue.addRowHeader, forKey: rowKey)
        }
    }
}

// MARK: - Pager pill

/// The floating pager at the bottom centre of the grid: |<  <  1-500 ⌄  of 501+  >  >|  ⋮
/// The range opens the page sizes; the total counts the rows exactly when clicked; ⋮ holds the rest.
@MainActor
final class PagerPillView: NSView {
    var onFirst: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onNext: (() -> Void)?
    var onLast: (() -> Void)?
    var onCountTotal: (() -> Void)?
    var onPageSize: ((Int) -> Void)?

    static let height: CGFloat = 28

    private let firstButton = TableChrome.toolButton("backward.end", tip: "First Page", size: 11)
    private let previousButton = TableChrome.toolButton("chevron.left", tip: "Previous Page", size: 11)
    private let nextButton = TableChrome.toolButton("chevron.right", tip: "Next Page", size: 11)
    private let lastButton = TableChrome.toolButton("forward.end", tip: "Last Page", size: 11)
    private let rangeButton = TableChrome.menuButton("0", tip: "Rows per page")
    private let totalButton = NSButton()
    private let countSpinner = NSProgressIndicator()
    private let moreButton = TableChrome.toolButton("ellipsis", tip: "More", size: 11)

    private var paging = TablePaging()
    private var counting = false
    private var loadTime: Duration?
    private var readOnlyReason: String?
    private var readOnlyDetail: String?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        shadow = {
            let s = NSShadow()
            s.shadowBlurRadius = 6
            s.shadowOffset = NSSize(width: 0, height: -1)
            s.shadowColor = NSColor.black.withAlphaComponent(0.22)
            return s
        }()
        moreButton.image = Self.verticalEllipsis()

        for (b, a) in [(firstButton, #selector(firstTapped)), (previousButton, #selector(previousTapped)),
                       (nextButton, #selector(nextTapped)), (lastButton, #selector(lastTapped)),
                       (rangeButton, #selector(rangeTapped)), (moreButton, #selector(moreTapped))] {
            b.target = self
            b.action = a
        }
        totalButton.isBordered = false
        totalButton.setButtonType(.momentaryChange)
        totalButton.target = self
        totalButton.action = #selector(totalTapped)
        totalButton.translatesAutoresizingMaskIntoConstraints = false

        countSpinner.style = .spinning
        countSpinner.controlSize = .small
        countSpinner.isDisplayedWhenStopped = false
        countSpinner.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([countSpinner.widthAnchor.constraint(equalToConstant: 11),
                                     countSpinner.heightAnchor.constraint(equalToConstant: 11)])

        let row = NSStackView(views: [firstButton, previousButton, rangeButton, totalButton, countSpinner,
                                      nextButton, lastButton, TableChrome.separator(), moreButton])
        row.orientation = .horizontal
        row.spacing = 0
        row.setCustomSpacing(4, after: previousButton)
        row.setCustomSpacing(6, after: rangeButton)
        row.setCustomSpacing(4, after: totalButton)
        row.setCustomSpacing(4, after: countSpinner)
        row.setCustomSpacing(4, after: lastButton)
        row.setCustomSpacing(2, after: row.views[7])
        row.alignment = .centerY
        row.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: Self.height),
        ])
    }

    required init?(coder: NSCoder) { fatalError("built in code") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.Colors.pagerBackground.withAlphaComponent(0.96).cgColor
            layer?.borderColor = Theme.Colors.pagerBorder.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        update(paging: paging, counting: counting, loadTime: loadTime, readOnlyReason: readOnlyReason, readOnlyDetail: readOnlyDetail)
    }

    /// The SF Symbols set here has no upright ellipsis, so turn the flat one.
    private static func verticalEllipsis() -> NSImage? {
        guard let flat = ShellTheme.symbol("ellipsis", size: 11, description: "More") else { return nil }
        let size = NSSize(width: flat.size.height, height: flat.size.width)
        let image = NSImage(size: size, flipped: false) { rect in
            let t = NSAffineTransform()
            t.translateX(by: rect.midX, yBy: rect.midY)
            t.rotate(byDegrees: 90)
            t.concat()
            flat.draw(in: NSRect(x: -flat.size.width / 2, y: -flat.size.height / 2, width: flat.size.width, height: flat.size.height))
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "More"
        return image
    }

    @objc private func firstTapped() { onFirst?() }
    @objc private func previousTapped() { onPrevious?() }
    @objc private func nextTapped() { onNext?() }
    @objc private func lastTapped() { onLast?() }
    @objc private func totalTapped() { if canCount { onCountTotal?() } }

    private var canCount: Bool { paging.exactTotal == nil && !counting && paging.rowsOnPage > 0 }

    @objc private func rangeTapped() {
        let menu = NSMenu(title: "Page Size")
        let header = NSMenuItem(title: "Rows per page", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for n in TablePaging.pageSizes {
            let item = NSMenuItem(title: TablePaging.number(n), action: #selector(sizeChosen(_:)), keyEquivalent: "")
            item.target = self
            item.tag = n
            item.state = n == paging.pageSize ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: rangeButton.bounds.maxY + 4), in: rangeButton)
    }

    @objc private func sizeChosen(_ sender: NSMenuItem) { onPageSize?(sender.tag) }

    @objc private func moreTapped() {
        moreMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.maxY + 4), in: moreButton)
    }

    /// Count Rows, load time and the read-only reason.
    func moreMenu() -> NSMenu {
        let menu = NSMenu(title: "More")
        menu.autoenablesItems = false
        let count = NSMenuItem(title: counting ? "Counting Rows…" : "Count Rows", action: #selector(totalTapped), keyEquivalent: "")
        count.target = self
        count.isEnabled = canCount
        menu.addItem(count)
        if let n = paging.exactTotal {
            let info = NSMenuItem(title: "\(TablePaging.number(Int(n))) rows in all", action: nil, keyEquivalent: "")
            info.isEnabled = false
            menu.addItem(info)
        }
        if let loadTime {
            let info = NSMenuItem(title: "Page loaded in \(TableChrome.formatDuration(loadTime))", action: nil, keyEquivalent: "")
            info.isEnabled = false
            menu.addItem(info)
        }
        if let readOnlyReason {
            menu.addItem(.separator())
            let info = NSMenuItem(title: readOnlyReason, action: nil, keyEquivalent: "")
            info.image = ShellTheme.symbol("lock.fill", size: 11, description: "Read-only")
            info.toolTip = readOnlyDetail
            info.isEnabled = false
            menu.addItem(info)
        }
        return menu
    }

    func update(paging: TablePaging, counting: Bool, loadTime: Duration?, readOnlyReason: String?, readOnlyDetail: String?) {
        self.paging = paging
        self.counting = counting
        self.loadTime = loadTime
        self.readOnlyReason = readOnlyReason
        self.readOnlyDetail = readOnlyDetail
        firstButton.isEnabled = paging.canGoBack
        previousButton.isEnabled = paging.canGoBack
        nextButton.isEnabled = paging.canGoForward
        lastButton.isEnabled = paging.canGoForward
        rangeButton.title = paging.rangeLabel
        rangeButton.toolTip = "Rows per page: \(TablePaging.number(paging.pageSize))"
        totalButton.attributedTitle = NSAttributedString(string: paging.totalLabel, attributes: [
            .font: Theme.Fonts.chrome.withSize(12),
            // Plain text like the rest of the pill; the tooltip says a click counts.
            .foregroundColor: Theme.Colors.toolbarText,
        ])
        totalButton.toolTip = canCount ? "Count the rows exactly" : nil
        if counting { countSpinner.startAnimation(nil) } else { countSpinner.stopAnimation(nil) }
        moreButton.toolTip = readOnlyReason.map { "More · \($0)" } ?? "More"
    }

    /// During the first load nothing is known yet: show "…" instead of "0 of 0".
    func setFirstLoad(_ on: Bool) {
        guard on else { return }
        rangeButton.title = "…"
        totalButton.attributedTitle = NSAttributedString(string: "")
    }

    var rangeText: String { rangeButton.title }
    var totalText: String { totalButton.attributedTitle.string }
}

// MARK: - Error banner

@MainActor
final class TableErrorBanner: NSView {
    var onRetry: (() -> Void)?
    var onDismiss: (() -> Void)?

    private let fill = ColorView(Theme.Colors.dynamic(light: NSColor.systemRed.withAlphaComponent(0.12),
                                                      dark: NSColor.systemRed.withAlphaComponent(0.20)))
    private let message = NSTextField(wrappingLabelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        let icon = NSImageView(image: ShellTheme.symbol("exclamationmark.triangle.fill", size: 13, description: "Error") ?? NSImage())
        icon.contentTintColor = .systemRed
        icon.setContentHuggingPriority(.required, for: .horizontal)

        message.font = .systemFont(ofSize: 12)
        message.textColor = .labelColor
        message.isSelectable = true
        message.maximumNumberOfLines = 4
        message.lineBreakMode = .byTruncatingTail
        message.setContentCompressionResistancePriority(.init(250), for: .horizontal)

        let retry = NSButton(title: "Retry", target: self, action: #selector(retryTapped))
        retry.bezelStyle = .rounded
        retry.controlSize = .small
        let dismiss = TableChrome.iconButton("xmark", tip: "Dismiss", target: self, action: #selector(dismissTapped), size: 10)

        let row = NSStackView(views: [icon, message, retry, dismiss])
        row.orientation = .horizontal
        row.spacing = ShellTheme.Spacing.s
        row.alignment = .centerY
        row.edgeInsets = NSEdgeInsets(top: 8, left: ShellTheme.Spacing.m, bottom: 8, right: ShellTheme.Spacing.s)
        row.translatesAutoresizingMaskIntoConstraints = false
        fill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(fill)
        addSubview(row)
        let line = TableChrome.hairline()
        addSubview(line)
        NSLayoutConstraint.activate([
            fill.leadingAnchor.constraint(equalTo: leadingAnchor), fill.trailingAnchor.constraint(equalTo: trailingAnchor),
            fill.topAnchor.constraint(equalTo: topAnchor), fill.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
            line.leadingAnchor.constraint(equalTo: leadingAnchor), line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("built in code") }

    func show(_ text: String) {
        message.stringValue = text
        isHidden = false
    }

    @objc private func retryTapped() { onRetry?() }
    @objc private func dismissTapped() { onDismiss?() }
}

// MARK: - Loading pill

/// "Loading… 1.2 s", shown over the grid only when a load is slow.
@MainActor
final class LoadingPill: NSView {
    private let spinner = NSProgressIndicator()
    private let label = TableChrome.label("Loading…", size: 12, color: .labelColor)
    private let hint = TableChrome.label("⌘. to cancel", size: 11, color: .tertiaryLabelColor)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = false
        layer?.borderWidth = 0.5
        // Soft shadow so the pill lifts off the island in dark mode too.
        let s = NSShadow()
        s.shadowBlurRadius = 8
        s.shadowOffset = NSSize(width: 0, height: -2)
        s.shadowColor = NSColor.black.withAlphaComponent(0.35)
        shadow = s
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([spinner.widthAnchor.constraint(equalToConstant: 14),
                                     spinner.heightAnchor.constraint(equalToConstant: 14)])
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let row = NSStackView(views: [spinner, label, hint])
        row.orientation = .horizontal
        row.spacing = 8
        row.alignment = .centerY
        row.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("built in code") }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        // One step lighter than the island, with a hairline border.
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.Colors.pagerBackground.cgColor
            layer?.borderColor = Theme.Colors.pagerBorder.cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    func show(elapsed: TimeInterval) {
        label.stringValue = String(format: "Loading… %.1f s", elapsed)
        if isHidden {
            isHidden = false
            spinner.startAnimation(nil)
        }
    }

    func hide() {
        guard !isHidden else { return }
        isHidden = true
        spinner.stopAnimation(nil)
    }
}
