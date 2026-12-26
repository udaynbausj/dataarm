import AppKit
import DataArmCore

/// What the "Plan" result tab shows: the plan as a diagram, an outline or the raw text.
@MainActor
final class PlanView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    enum Mode: Int { case diagram, tree, raw }

    private final class Item { let node: PlanNode; let children: [Item]
        init(_ n: PlanNode) { node = n; children = n.children.map(Item.init) } }

    private(set) var plan: QueryPlan?
    private(set) var findings: [PlanFinding] = []
    private(set) var rawText = ""
    private(set) var statementText = ""
    private(set) var mode: Mode = .diagram
    private(set) var selectedNodeID: Int?
    private var isAnalyzePlan = false
    private var headerHeight: NSLayoutConstraint!

    var onRefresh: (() -> Void)?
    var onAnalyze: (() -> Void)?
    var onSelectStatement: (() -> Void)?
    var onShowIndexes: ((String) -> Void)?
    var onOpenTable: ((String) -> Void)?
    /// The name (alias or table) to mark in the editor, or nil to clear the mark.
    var onHighlight: ((String?) -> Void)?
    /// Told when the Plan tab shows or goes away, so the console can make room for it.
    var onVisibility: ((Bool) -> Void)?

    override var isHidden: Bool {
        didSet {
            guard isHidden != oldValue else { return }
            if isHidden { onHighlight?(nil) }
            onVisibility?(!isHidden)
        }
    }

    enum RawKind: Int { case table, json, tree }
    private(set) var rawKind: RawKind = .table
    private var rawKindChosen = false
    private let rawMode = NSSegmentedControl(labels: ["Table", "JSON", "Tree"], trackingMode: .selectOne, target: nil, action: nil)
    private let rawCopy = NSButton(title: "Copy", target: nil, action: nil)
    private let rawContainer = NSView()
    private let classicGrid = GridView()
    private var classicSource: ResultGridSource?
    private(set) var classicTSV = ""
    private let openTableButton = NSButton(title: "Open table", target: nil, action: nil)
    private let indexesButton = NSButton(title: "Show indexes", target: nil, action: nil)
    private let copyDetailButton = NSButton(title: "Copy", target: nil, action: nil)
    private var aliasMap: [String: String] = [:]

    let modeControl = NSSegmentedControl(labels: ["Diagram", "Tree", "Raw"], trackingMode: .selectOne, target: nil, action: nil)
    let diagram = PlanDiagramView()
    private let outline = NSOutlineView()
    private let treeScroll = NSScrollView()
    private let rawScroll = NSScrollView()
    var classicIsShown: Bool { !classicGrid.isHidden && rawKind == .table && !rawContainer.isHidden }
    private let rawView = NSTextView()
    private let detail = NSTextView()
    private let detailScroll = NSScrollView()
    private let findingsStack = NSStackView()
    private let headline = NSTextField(labelWithString: "")
    private let forLabel = NSButton()
    private let notice = NSTextField(labelWithString: "")
    private var root: Item?
    let buttons: [NSButton]
    private let zoomOut = PlanView.iconButton("minus.magnifyingglass", "Zoom out")
    private let zoomIn = PlanView.iconButton("plus.magnifyingglass", "Zoom in")
    private let fitButton = PlanView.iconButton("arrow.up.left.and.down.right.magnifyingglass", "Fit the plan in the view")
    private let analyzeButton = PlanView.iconButton("stopwatch", "Explain Analyze… runs the query for real (SELECT only)")
    private let refreshButton = PlanView.iconButton("arrow.clockwise", "Explain again")
    private let copyText = PlanView.iconButton("doc.on.doc", "Copy the plan as text")
    private let copyImage = PlanView.iconButton("photo.on.rectangle", "Copy the diagram as an image")
    private let exportButton = PlanView.iconButton("square.and.arrow.up", "Export the diagram as PNG")

    private static func iconButton(_ symbol: String, _ tip: String) -> NSButton {
        let b = NSButton()
        b.image = ShellTheme.symbol(symbol, size: 13, description: tip)
        b.isBordered = false
        b.bezelStyle = .regularSquare
        b.toolTip = tip
        b.refusesFirstResponder = true
        b.widthAnchor.constraint(equalToConstant: 26).isActive = true
        b.heightAnchor.constraint(equalToConstant: 22).isActive = true
        b.contentTintColor = .secondaryLabelColor
        return b
    }

    override init(frame: NSRect) {
        buttons = []
        super.init(frame: frame)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        wantsLayer = true
        modeControl.selectedSegment = 0
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.controlSize = .small
        for (i, tip) in ["Boxes and arrows, like the ER diagram", "An outline with one row per step", "The server's JSON or tree text"].enumerated() {
            modeControl.setToolTip(tip, forSegment: i)
        }
        modeControl.toolTip = "Plan view"
        for (b, sel) in [(zoomOut, #selector(zoomOutClicked)), (zoomIn, #selector(zoomInClicked)), (fitButton, #selector(fitClicked)),
                         (analyzeButton, #selector(analyzeClicked)), (refreshButton, #selector(refreshClicked)), (copyText, #selector(copyTextClicked)),
                         (copyImage, #selector(copyImageClicked)), (exportButton, #selector(exportClicked))] as [(NSButton, Selector)] {
            b.target = self; b.action = sel
        }
        forLabel.isBordered = false
        forLabel.font = .systemFont(ofSize: 11)
        forLabel.alignment = .left
        forLabel.contentTintColor = .secondaryLabelColor
        forLabel.lineBreakMode = .byTruncatingTail
        forLabel.toolTip = "Select this statement in the editor"
        forLabel.target = self
        forLabel.action = #selector(statementClicked)
        forLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let bar = NSStackView(views: [modeControl, zoomOut, zoomIn, fitButton, analyzeButton, refreshButton, copyText, copyImage, exportButton, forLabel])
        bar.spacing = 4
        bar.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        bar.setCustomSpacing(10, after: modeControl)
        bar.setCustomSpacing(10, after: fitButton)
        bar.setCustomSpacing(12, after: exportButton)

        headline.font = .systemFont(ofSize: 12, weight: .semibold)
        headline.textColor = .labelColor
        findingsStack.orientation = .vertical
        findingsStack.alignment = .leading
        findingsStack.spacing = 2
        notice.font = .systemFont(ofSize: 12)
        notice.textColor = .secondaryLabelColor
        notice.isHidden = true
        let header = NSStackView(views: [headline, findingsStack, notice])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 4
        header.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)

        // Views do not clip by default: without this the grid is painted over the header and the details.
        diagram.clipsToBounds = true
        diagram.onSelect = { [weak self] id in self?.nodeSelected(id) }

        let cols: [(String, String, CGFloat)] = [("op", "Operation", 230), ("table", "Table", 90), ("access", "Access", 100), ("key", "Key", 130),
                                                 ("rows", "Rows", 70), ("filtered", "Filtered", 64), ("cost", "Cost", 76),
                                                 ("arows", "Actual rows", 82), ("atime", "Actual time", 82), ("loops", "Loops", 56)]
        for (id, title, w) in cols {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title; c.width = w; c.minWidth = 40
            outline.addTableColumn(c)
            if id == "op" { outline.outlineTableColumn = c }
        }
        outline.dataSource = self
        outline.delegate = self
        outline.rowHeight = 22
        outline.usesAlternatingRowBackgroundColors = true
        outline.style = .fullWidth
        treeScroll.documentView = outline
        treeScroll.hasVerticalScroller = true
        treeScroll.hasHorizontalScroller = true

        rawView.isEditable = false
        rawView.isSelectable = true
        rawView.font = Theme.Fonts.gridCell
        rawView.textContainerInset = NSSize(width: 8, height: 8)
        rawView.isHorizontallyResizable = true
        rawView.autoresizingMask = [.width]
        rawScroll.documentView = rawView
        rawScroll.hasVerticalScroller = true
        rawScroll.hasHorizontalScroller = true

        detail.isEditable = false
        detail.drawsBackground = false
        detail.textContainerInset = NSSize(width: 10, height: 6)
        detailScroll.documentView = detail
        detailScroll.hasVerticalScroller = true
        detailScroll.drawsBackground = false

        for b in [openTableButton, indexesButton, copyDetailButton, rawCopy] {
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            b.target = self
            b.refusesFirstResponder = true
        }
        openTableButton.action = #selector(openTableClicked)
        indexesButton.action = #selector(showIndexesClicked)
        copyDetailButton.action = #selector(copyDetailClicked)
        copyDetailButton.toolTip = "Copy this step's details"
        rawCopy.action = #selector(copyRawClicked)
        rawCopy.toolTip = "Copy what is shown"
        rawMode.controlSize = .small
        rawMode.target = self
        rawMode.action = #selector(rawModeChanged)
        for (i, tip) in ["The classic EXPLAIN table", "The server's JSON plan", "The plan as an indented outline"].enumerated() { rawMode.setToolTip(tip, forSegment: i) }
        rawMode.toolTip = "Raw view"
        let rawSpacer = NSView()
        rawSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let rawBar = NSStackView(views: [rawMode, rawSpacer, rawCopy])
        rawBar.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
        let rawBody = NSView()
        for v in [classicGrid, rawScroll] {
            v.translatesAutoresizingMaskIntoConstraints = false
            rawBody.addSubview(v)
            NSLayoutConstraint.activate([v.topAnchor.constraint(equalTo: rawBody.topAnchor), v.bottomAnchor.constraint(equalTo: rawBody.bottomAnchor),
                                         v.leadingAnchor.constraint(equalTo: rawBody.leadingAnchor), v.trailingAnchor.constraint(equalTo: rawBody.trailingAnchor)])
        }
        let rawStack = NSStackView(views: [rawBar, rawBody])
        rawStack.orientation = .vertical
        rawStack.alignment = .width
        rawStack.spacing = 0
        rawStack.translatesAutoresizingMaskIntoConstraints = false
        rawContainer.addSubview(rawStack)
        NSLayoutConstraint.activate([rawStack.topAnchor.constraint(equalTo: rawContainer.topAnchor), rawStack.bottomAnchor.constraint(equalTo: rawContainer.bottomAnchor),
                                     rawStack.leadingAnchor.constraint(equalTo: rawContainer.leadingAnchor), rawStack.trailingAnchor.constraint(equalTo: rawContainer.trailingAnchor)])
        rawBar.widthAnchor.constraint(equalTo: rawStack.widthAnchor).isActive = true
        outline.target = self
        outline.doubleAction = #selector(rowDoubleClicked)
        diagram.onActivate = { [weak self] id in self?.nodeSelected(id) }

        let content = NSView()
        for v in [diagram, treeScroll, rawContainer] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
            NSLayoutConstraint.activate([v.topAnchor.constraint(equalTo: content.topAnchor), v.bottomAnchor.constraint(equalTo: content.bottomAnchor),
                                         v.leadingAnchor.constraint(equalTo: content.leadingAnchor), v.trailingAnchor.constraint(equalTo: content.trailingAnchor)])
        }
        let sep1 = NSBox(); sep1.boxType = .separator
        let sep2 = NSBox(); sep2.boxType = .separator
        let actionSpacer = NSView()
        actionSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let actions = NSStackView(views: [openTableButton, indexesButton, actionSpacer, copyDetailButton])
        actions.spacing = 6
        actions.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 8, right: 10)
        let main = NSStackView(views: [bar, header, sep1, content, sep2, detailScroll, actions])
        main.orientation = .vertical
        main.alignment = .width
        main.spacing = 0
        main.translatesAutoresizingMaskIntoConstraints = false
        addSubview(main)
        NSLayoutConstraint.activate([main.topAnchor.constraint(equalTo: topAnchor), main.bottomAnchor.constraint(equalTo: bottomAnchor),
                                     main.leadingAnchor.constraint(equalTo: leadingAnchor), main.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     detailScroll.heightAnchor.constraint(equalToConstant: 84)])
        header.widthAnchor.constraint(equalTo: main.widthAnchor).isActive = true
        headerHeight = header.heightAnchor.constraint(equalToConstant: 60)
        headerHeight.isActive = true
        bar.setContentCompressionResistancePriority(.required, for: .vertical)
        actions.widthAnchor.constraint(equalTo: main.widthAnchor).isActive = true
        updateActions(for: nil)
        bar.widthAnchor.constraint(equalTo: main.widthAnchor).isActive = true
        content.setContentHuggingPriority(.init(1), for: .vertical)
        content.setContentCompressionResistancePriority(.init(1), for: .vertical)
        apply(.diagram)
    }

    // MARK: Loading

    /// `text` is what the server sent: JSON for plain explain, tree text for analyze.
    func load(text: String, statement: String) {
        statementText = statement
        rawText = text
        forLabel.title = "Plan for: " + statement.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        let isAnalyze = text.contains("-> ") && !text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{")
        let parsed = (isAnalyze ? QueryPlan.parse(analyze: text) : QueryPlan.parse(json: text))?.resolvingAliases(statement: statement)
        aliasMap = PlanAliases.map(in: statement)
        isAnalyzePlan = isAnalyze
        rawKindChosen = false
        selectedNodeID = nil
        plan = parsed
        notice.isHidden = true
        guard let parsed else {
            show(notice: "Plan not available for this statement.")
            findings = []; headline.stringValue = ""; render(); return
        }
        if case .unsupported(let why) = parsed.flavour {
            show(notice: why)
            findings = []; headline.stringValue = ""; plan = nil; apply(.raw); render(); return
        }
        findings = PlanAdvisor.findings(for: parsed)
        headline.stringValue = PlanAdvisor.headline(for: parsed, findings: findings)
        if !isAnalyze, let pretty = Self.pretty(text) { rawText = pretty }
        render()
    }

    /// The classic EXPLAIN table, run on the same connection. Nil when it could not be read.
    func setClassic(_ r: StatementResult?) {
        if let r, !r.columns.isEmpty {
            let src = ResultGridSource(result: r)
            classicSource = src
            classicGrid.dataSource = src
            classicGrid.reloadData()
            func text(_ c: CellValue) -> String { if case .text(let t) = c { return t }; return "" }
            classicTSV = ([r.columns.map(\.name).joined(separator: "\t")] + r.rows.map { $0.map(text).joined(separator: "\t") }).joined(separator: "\n")
        } else {
            classicSource = nil
            classicGrid.dataSource = nil
            classicTSV = ""
        }
        if !rawKindChosen { rawKind = classicSource == nil ? (isAnalyzePlan ? .tree : .json) : .table }
        applyRaw()
    }

    private func show(notice text: String) { notice.stringValue = text; notice.isHidden = false }

    private static func pretty(_ json: String) -> String? {
        guard let d = json.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d),
              let p = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]) else { return nil }
        return String(decoding: p, as: UTF8.self)
    }

    private func render() {
        analyzeButton.isEnabled = true
        if let plan { diagram.load(plan, findings: findings); root = Item(plan.root) } else { root = nil }
        outline.reloadData()
        if let root { outline.expandItem(root, expandChildren: true) }
        let hasActual = plan?.hasActuals ?? false
        for id in ["arows", "atime", "loops"] { outline.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(id))?.isHidden = !hasActual }
        findingsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let shown = findings.filter { $0.severity >= .info }
        for f in shown.prefix(2) {
            let b = NSButton(title: "\(f.title) — \(f.hint)", target: self, action: #selector(findingClicked(_:)))
            b.isBordered = false
            b.alignment = .left
            b.font = .systemFont(ofSize: 12)
            b.lineBreakMode = .byTruncatingTail
            b.image = ShellTheme.symbol(f.severity == .critical ? "xmark.octagon.fill" : f.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle", size: 12, description: "\(f.severity)")
            b.contentTintColor = f.severity == .critical ? .systemRed : f.severity == .warning ? .systemOrange : .secondaryLabelColor
            b.imagePosition = .imageLeading
            b.tag = f.nodeID
            b.toolTip = "\(f.title)\n\(f.hint)\nClick to select the step"
            b.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            findingsStack.addArrangedSubview(b)
        }
        if shown.count > 2 {
            let more = NSTextField(labelWithString: "+\(shown.count - 2) more in the Tree view")
            more.font = .systemFont(ofSize: 11); more.textColor = .tertiaryLabelColor
            findingsStack.addArrangedSubview(more)
        }
        let positives = findings.filter { $0.severity == .good }
        if !positives.isEmpty && shown.count <= 1 {
            let good = NSTextField(labelWithString: "Good: " + positives.map(\.title).joined(separator: " · "))
            good.font = .systemFont(ofSize: 11); good.textColor = .secondaryLabelColor; good.lineBreakMode = .byTruncatingTail
            findingsStack.addArrangedSubview(good)
        }
        detail.string = "Click a step to see its details."
        detail.textColor = .secondaryLabelColor
        updateActions(for: nil)
        onHighlight?(nil)
        let rows = findingsStack.arrangedSubviews.count + (notice.isHidden ? 0 : 1)
        headerHeight.constant = 16 + 18 + CGFloat(rows) * 24
        if !rawKindChosen { rawKind = classicSource == nil ? (isAnalyzePlan ? .tree : .json) : .table }
        applyRaw()
        apply(mode)
    }

    // MARK: Modes and selection

    func apply(_ m: Mode) {
        mode = m
        modeControl.selectedSegment = m.rawValue
        diagram.isHidden = m != .diagram
        treeScroll.isHidden = m != .tree
        rawContainer.isHidden = m != .raw
        for b in [zoomOut, zoomIn, fitButton, copyImage, exportButton] { b.isEnabled = m == .diagram && plan != nil }
    }

    func select(nodeID id: Int?) {
        diagram.select(id, reveal: true)
    }

    /// What each raw sub-view shows. The JSON exists only for a plain explain; Analyze gives the server's tree text.
    func rawContent(_ k: RawKind) -> String {
        switch k {
        case .table: return classicTSV
        case .json: return isAnalyzePlan ? "" : rawText
        case .tree: return isAnalyzePlan ? rawText : planAsText()
        }
    }

    private func applyRaw() {
        rawMode.selectedSegment = rawKind.rawValue
        rawMode.setEnabled(!isAnalyzePlan, forSegment: RawKind.json.rawValue)
        rawMode.setEnabled(classicSource != nil, forSegment: RawKind.table.rawValue)
        let showGrid = rawKind == .table && classicSource != nil
        classicGrid.isHidden = !showGrid
        rawScroll.isHidden = showGrid
        rawView.string = rawContent(rawKind)
        rawCopy.isEnabled = !rawContent(rawKind).isEmpty
    }

    /// The table a step reads, when it is a real table of the statement. Otherwise nil and the reason.
    func resolvedTable(for n: PlanNode) -> (name: String?, why: String?) {
        guard let t = n.table else { return (nil, "This step does not read a table.") }
        if t.hasPrefix("<") { return (nil, "This step reads a temporary result (\(t)), not a table.") }
        if aliasMap[t] == t { return (t, nil) }
        if aliasMap[t] == nil { return (nil, "The statement does not say which table “\(t)” is.") }
        return (aliasMap[t], nil)
    }

    private func updateActions(for n: PlanNode?) {
        guard let n else {
            for b in [openTableButton, indexesButton, copyDetailButton] { b.isEnabled = false }
            openTableButton.toolTip = "Select a step first"
            indexesButton.toolTip = "Select a step first"
            return
        }
        copyDetailButton.isEnabled = true
        let r = resolvedTable(for: n)
        openTableButton.isEnabled = r.name != nil
        indexesButton.isEnabled = r.name != nil
        openTableButton.toolTip = r.name.map { "Open the data of `\($0)`" } ?? r.why
        indexesButton.toolTip = r.name.map { "Open the Structure of `\($0)` to see its indexes" } ?? r.why
    }

    private func nodeSelected(_ id: Int?) {
        selectedNodeID = id
        guard let id, let n = plan?.node(id) else {
            detail.string = "Click a step to see its details."
            detail.textColor = .secondaryLabelColor
            updateActions(for: nil)
            onHighlight?(nil)
            return
        }
        updateActions(for: n)
        onHighlight?(resolvedTable(for: n).name == nil ? nil : (n.alias ?? n.table))
        detail.textStorage?.setAttributedString(Self.describe(n, plan: plan, findings: findings.filter { $0.nodeID == id }))
        if let item = root.flatMap({ Self.find(id, in: $0) }) {
            let row = outline.row(forItem: item)
            if row >= 0 { outline.selectRowIndexes([row], byExtendingSelection: false) }
        }
    }

    private static func find(_ id: Int, in item: Item) -> Item? {
        if item.node.id == id { return item }
        for c in item.children { if let f = find(id, in: c) { return f } }
        return nil
    }

    static func describe(_ n: PlanNode, plan: QueryPlan?, findings: [PlanFinding]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let label: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor]
        let value: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor]
        out.append(NSAttributedString(string: n.title + (n.table.map { "  ·  \($0)" + (n.alias.map { " (\($0))" } ?? "") } ?? "") + "\n", attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor]))
        func row(_ l: String, _ v: String?) {
            guard let v, !v.isEmpty else { return }
            out.append(NSAttributedString(string: l + ": ", attributes: label))
            out.append(NSAttributedString(string: v + "\n", attributes: value))
        }
        if let a = n.accessType { row("Access type", a.explanation) }
        row("Possible keys", n.possibleKeys.joined(separator: ", "))
        row("Key used", n.key)
        row("Key parts used", n.keyParts.joined(separator: ", "))
        row("Key length", n.keyLength.map { "\($0) bytes" })
        row("Compared with", n.ref.joined(separator: ", "))
        row("Rows examined per scan", n.rowsExamined.map(PlanAdvisor.compact))
        row("Rows produced", n.rowsProduced.map(PlanAdvisor.compact))
        row("Filtered", n.filtered.map { String(format: "%.1f%% of rows kept", $0) })
        let costs = [n.readCost.map { "read \(PlanAdvisor.compact($0))" }, n.evalCost.map { "evaluate \(PlanAdvisor.compact($0))" },
                     n.prefixCost.map { "running total \(PlanAdvisor.compact($0))" }, n.sortCost.map { "sort \(PlanAdvisor.compact($0))" }].compactMap { $0 }
        row("Cost", costs.joined(separator: ", "))
        row("Condition", n.condition)
        row("Index condition", n.indexCondition)
        row("Columns read", n.usedColumns.joined(separator: ", "))
        var notes: [String] = []
        if n.usingIndex { notes.append("covering index (table rows not read)") }
        if n.usingMRR { notes.append("multi-range read") }
        if n.backwardScan { notes.append("index read backwards") }
        if let j = n.joinBuffer { notes.append("join buffer: \(j)") }
        row("Notes", (notes + n.messages).joined(separator: "; "))
        if let a = n.actual {
            row("Actual", "\(a.rows.map(PlanAdvisor.compact) ?? "?") rows × \(a.loops.map(PlanAdvisor.compact) ?? "?") loops, first row \(a.firstRowMs.map { String(format: "%.3f", $0) } ?? "?") ms, all rows \(a.allRowsMs.map { String(format: "%.3f", $0) } ?? "?") ms")
        }
        for f in findings { row(f.severity >= .warning ? "Warning" : "Note", "\(f.title). \(f.hint)") }
        return out
    }

    // MARK: Outline

    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { item == nil ? (root == nil ? 0 : 1) : (item as! Item).children.count }
    func outlineView(_ o: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { item == nil ? root! : (item as! Item).children[index] }
    func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool { !(item as! Item).children.isEmpty }

    func outlineView(_ o: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
        guard let column, let it = item as? Item else { return nil }
        let n = it.node
        let id = column.identifier.rawValue
        let text: String
        switch id {
        case "op": text = n.title
        case "table": text = n.table ?? ""
        case "access": text = n.accessType.map { $0.rawValue } ?? ""
        case "key": text = n.key ?? ""
        case "rows": text = (n.rowsExamined ?? n.rowsProduced).map(PlanAdvisor.compact) ?? ""
        case "filtered": text = n.filtered.map { String(format: "%.0f%%", $0) } ?? ""
        case "cost": text = (n.prefixCost ?? n.sortCost ?? n.queryCost).map(PlanAdvisor.compact) ?? ""
        case "arows": text = n.actual?.rows.map(PlanAdvisor.compact) ?? ""
        case "atime": text = n.actual?.allRowsMs.map { String(format: "%.2f ms", $0) } ?? ""
        default: text = n.actual?.loops.map(PlanAdvisor.compact) ?? ""
        }
        let cell = NSTableCellView()
        let tf = NSTextField(labelWithString: text)
        tf.font = .systemFont(ofSize: 12)
        tf.lineBreakMode = .byTruncatingTail
        tf.alignment = ["rows", "filtered", "cost", "arows", "atime", "loops"].contains(id) ? .right : .left
        let sev = findings.filter { $0.nodeID == n.id }.map(\.severity).max()
        if id == "op", let sev, sev >= .warning { tf.textColor = sev == .critical ? .systemRed : .systemOrange }
        tf.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(tf)
        cell.textField = tf
        NSLayoutConstraint.activate([tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2), tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                                     tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard let it = outline.item(atRow: outline.selectedRow) as? Item, it.node.id != selectedNodeID else { return }
        diagram.select(it.node.id)
    }

    // MARK: Actions

    @objc private func modeChanged() { apply(Mode(rawValue: modeControl.selectedSegment) ?? .diagram) }
    @objc private func zoomOutClicked() { diagram.zoom(by: 0.8) }
    @objc private func zoomInClicked() { diagram.zoom(by: 1.25) }
    @objc private func fitClicked() { diagram.fit() }
    @objc private func analyzeClicked() { onAnalyze?() }
    @objc private func refreshClicked() { onRefresh?() }
    @objc private func statementClicked() { onSelectStatement?() }
    @objc private func findingClicked(_ sender: NSButton) {
        diagram.select(sender.tag, reveal: true)
        if mode == .raw { apply(.diagram) }
        if mode == .tree, let item = root.flatMap({ Self.find(sender.tag, in: $0) }) { outline.scrollRowToVisible(outline.row(forItem: item)) }
    }
    @objc private func rowDoubleClicked() {
        guard outline.clickedRow >= 0, let it = outline.item(atRow: outline.clickedRow) as? Item else { return }
        apply(.diagram)
        diagram.select(it.node.id, reveal: true)
    }
    @objc private func rawModeChanged() {
        rawKind = RawKind(rawValue: rawMode.selectedSegment) ?? .json
        rawKindChosen = true
        applyRaw()
    }
    @objc private func copyRawClicked() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(rawContent(rawKind), forType: .string)
    }
    @objc private func openTableClicked() {
        guard let n = selectedNodeID.flatMap({ plan?.node($0) }), let t = resolvedTable(for: n).name else { return }
        onOpenTable?(t)
    }
    @objc private func showIndexesClicked() {
        guard let n = selectedNodeID.flatMap({ plan?.node($0) }), let t = resolvedTable(for: n).name else { return }
        onShowIndexes?(t)
    }
    @objc private func copyDetailClicked() {
        guard let n = selectedNodeID.flatMap({ plan?.node($0) }) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.describe(n, plan: plan, findings: findings.filter { $0.nodeID == n.id }).string, forType: .string)
    }

    func planAsText() -> String {
        guard let plan else { return rawText }
        func line(_ n: PlanNode, _ depth: Int) -> [String] {
            var parts = [n.title]
            if let t = n.table { parts.append(t) }
            if let k = n.key { parts.append("key=\(k)") }
            if let r = n.rowsExamined ?? n.rowsProduced { parts.append("rows=\(PlanAdvisor.compact(r))") }
            if let c = n.prefixCost ?? n.queryCost { parts.append("cost=\(PlanAdvisor.compact(c))") }
            return [String(repeating: "  ", count: depth) + parts.joined(separator: "  ")] + n.children.flatMap { line($0, depth + 1) }
        }
        return line(plan.root, 0).joined(separator: "\n")
    }

    @objc func copyTextClicked() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(mode == .raw ? rawContent(rawKind) : planAsText(), forType: .string)
    }
    @objc func copyImageClicked() {
        guard let img = diagram.image() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([img])
    }
    @objc private func exportClicked() {
        guard let img = diagram.image(), let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]), let window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "query-plan.png"
        panel.allowedContentTypes = [.png]
        panel.beginSheetModal(for: window) { r in if r == .OK, let url = panel.url { try? png.write(to: url) } }
    }
}
