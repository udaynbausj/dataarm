import AppKit
import DataArmCore

/// "Review guessed links…": every guess with a check box, grouped by confidence, plus the columns that fit several tables.
/// Nothing here touches the database.
@MainActor
final class DiagramLinksSheet: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private struct Row { var relation: DiagramRelation; var confidence: VirtualConfidence; var reason: String; var checked = false }
    private enum Item { case header(String), link(Int) }

    private let scene: DiagramScene
    private let onChange: () -> Void
    private var rows: [Row] = []
    private var items: [Item] = []
    private var ambiguous: [AmbiguousLink] = []
    private var picks: [Int: Int] = [:]
    let panel: NSPanel
    private let links = NSTableView()
    private let pending = NSTableView()
    private let summary = NSTextField(labelWithString: "")

    init(scene: DiagramScene, onChange: @escaping () -> Void) {
        self.scene = scene
        self.onChange = onChange
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 760, height: 560), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init()
        panel.title = "Guessed Links"
        build()
        reload()
    }

    private func column(_ id: String, _ title: String, _ width: CGFloat, to t: NSTableView) {
        let c = NSTableColumn(identifier: .init(id))
        c.title = title; c.width = width; c.minWidth = 40
        t.addTableColumn(c)
    }

    private func build() {
        let note = NSTextField(wrappingLabelWithString: "Links are saved in DataArm only; your database is not changed.")
        note.textColor = .secondaryLabelColor
        func scroll(_ t: NSTableView) -> NSScrollView {
            t.dataSource = self; t.delegate = self; t.rowHeight = 24
            let sv = NSScrollView(); sv.documentView = t; sv.hasVerticalScroller = true; sv.borderType = .bezelBorder
            return sv
        }
        column("on", "", 28, to: links); column("link", "Link", 300, to: links); column("conf", "Confidence", 80, to: links); column("why", "Why", 330, to: links)
        column("col", "Column", 300, to: pending); column("pick", "Points at", 400, to: pending)
        let ambLabel = NSTextField(labelWithString: "Could be several tables. Pick one to draw it.")
        ambLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        func button(_ t: String, _ a: Selector) -> NSButton { let b = NSButton(title: t, target: self, action: a); b.bezelStyle = .rounded; return b }
        let bar = NSStackView(views: [button("Check High", #selector(checkHigh)), button("Check All", #selector(checkAll)), button("Uncheck All", #selector(uncheckAll)),
                                      NSView(), button("Reset Rejected", #selector(resetRejected)),
                                      button("Reject Checked", #selector(rejectChecked)), button("Confirm Checked", #selector(confirmChecked)), button("Done", #selector(done))])
        let stack = NSStackView(views: [note, scroll(links), summary, ambLabel, scroll(pending), bar])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        for v in stack.arrangedSubviews { v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28).isActive = true }
        panel.contentView = stack
        pending.rowHeight = 26
        links.allowsEmptySelection = true
        pending.heightAnchor.constraint(equalToConstant: 110).isActive = true
    }

    private func reload() {
        rows = scene.model.virtualRelations.compactMap { r in
            if case .guessed(let c, let why) = r.source { return Row(relation: r, confidence: c, reason: why) }
            return nil
        }.sorted { ($1.confidence, $0.relation.fromTable, $0.relation.fromColumns[0]) < ($0.confidence, $1.relation.fromTable, $1.relation.fromColumns[0]) }
        items = []
        for c in [VirtualConfidence.high, .medium, .low] {
            let idx = rows.indices.filter { rows[$0].confidence == c }
            if idx.isEmpty { continue }
            items.append(.header("\(c.label.capitalized) confidence · \(idx.count)"))
            items += idx.map { .link($0) }
        }
        ambiguous = scene.ambiguous
        links.reloadData(); pending.reloadData()
        let rejected = scene.state.rejectedLinks.count
        summary.stringValue = "\(rows.count) guessed · \(scene.state.confirmedLinks.count) confirmed · \(scene.state.manualLinks.count) manual · \(rejected) rejected · \(ambiguous.count) ambiguous"
    }

    func numberOfRows(in t: NSTableView) -> Int { t === links ? items.count : ambiguous.count }

    func tableView(_ t: NSTableView, isGroupRow row: Int) -> Bool {
        if t === links, case .header = items[row] { return true }
        return false
    }

    func tableView(_ t: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        let id = col?.identifier.rawValue ?? ""
        func label(_ s: String, secondary: Bool = false) -> NSTextField {
            let f = NSTextField(labelWithString: s); f.lineBreakMode = .byTruncatingTail
            if secondary { f.textColor = .secondaryLabelColor }
            f.toolTip = s
            return f
        }
        if t === links {
            switch items[row] {
            case .header(let s): let f = label(s); f.font = .systemFont(ofSize: 12, weight: .semibold); return f
            case .link(let i):
                let r = rows[i].relation
                switch id {
                case "on":
                    let b = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggle(_:)))
                    b.tag = i; b.state = rows[i].checked ? .on : .off
                    b.setAccessibilityLabel("Select \(r.fromTable).\(r.fromColumns[0])")
                    return b
                case "link": return label("\(r.fromTable).\(r.fromColumns[0])  →  \(r.toTable).\(r.toColumns[0])")
                case "conf": return label(rows[i].confidence.label.capitalized, secondary: true)
                default: return label(rows[i].reason, secondary: true)
                }
            }
        }
        let a = ambiguous[row]
        if id == "col" { return label("\(a.fromTable).\(a.fromColumn)") }
        let pop = NSPopUpButton(frame: .zero, pullsDown: false)
        pop.addItem(withTitle: "Not decided")
        pop.addItems(withTitles: a.candidates.map { "\($0.table).\($0.column)" })
        pop.selectItem(at: picks[row] ?? 0)
        pop.tag = row; pop.target = self; pop.action = #selector(pick(_:)); pop.controlSize = .small
        return pop
    }

    @objc private func toggle(_ b: NSButton) { rows[b.tag].checked = b.state == .on }

    @objc private func pick(_ p: NSPopUpButton) {
        picks[p.tag] = p.indexOfSelectedItem
        guard p.indexOfSelectedItem > 0 else { return }
        let a = ambiguous[p.tag], c = a.candidates[p.indexOfSelectedItem - 1]
        scene.addManual(from: (a.fromTable, a.fromColumn), to: (c.table, c.column))
        picks = [:]
        onChange(); reload()
    }

    private func setChecked(_ f: (Row) -> Bool) { for i in rows.indices { rows[i].checked = f(rows[i]) }; links.reloadData() }
    @objc private func checkHigh() { setChecked { $0.confidence == .high } }
    @objc private func checkAll() { setChecked { _ in true } }
    @objc private func uncheckAll() { setChecked { _ in false } }
    @objc private func confirmChecked() { for r in rows where r.checked { scene.confirm(r.relation) }; onChange(); reload() }
    @objc private func rejectChecked() { for r in rows where r.checked { scene.reject(r.relation) }; onChange(); reload() }
    @objc private func resetRejected() { scene.state.rejectedLinks = []; scene.linkChanged(); onChange(); reload() }
    @objc private func done() { panel.sheetParent?.endSheet(panel) ?? panel.close() }
}
