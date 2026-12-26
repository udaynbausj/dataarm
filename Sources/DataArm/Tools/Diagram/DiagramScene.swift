import AppKit
import DataArmCore

/// Everything the diagram shows right now, without any drawing: which tables are visible, where their boxes are,
/// how the lines run, and what is selected or under the mouse. The canvas draws it; the tab changes it.
@MainActor
final class DiagramScene {
    private(set) var model: DiagramModel
    /// Positions, hidden tables and display options. The tab saves it.
    var state: DiagramSavedState

    private(set) var tables: [DiagramTable] = []
    private(set) var tableByName: [String: DiagramTable] = [:]
    private(set) var sizes: [String: CGSize] = [:]
    private(set) var origins: [String: CGPoint] = [:]
    /// Relations whose two tables are both visible.
    private(set) var relations: [DiagramRelation] = []
    private(set) var routes: [Int: DiagramRoute] = [:]
    /// Columns that fit more than one table; nothing is drawn for them.
    private(set) var ambiguous: [AmbiguousLink] = []
    private(set) var contentBounds: CGRect = .zero
    /// Changes whenever box contents would look different (columns shown, comments), so cached images are dropped.
    private(set) var styleToken = 0

    var selection = Set<String>()
    var hoverTable: String?
    var hoverRelation: Int?
    var hoverRow: (table: String, column: String)?
    var flash: (table: String, start: CFTimeInterval)?

    private var measured: [String: CGSize] = [:]
    private var relatedNames: Set<String> = []

    init(model: DiagramModel, state: DiagramSavedState) {
        self.model = model
        self.state = state
        rebuild(relayout: false)
    }

    // MARK: Building

    /// Replaces the data (a reload). Tables that still exist keep their place.
    func replace(model: DiagramModel) {
        self.model = model
        measured = [:]
        selection = selection.filter { name in model.tables.contains { $0.name == name } }
        rebuild(relayout: false, keeping: origins)
    }

    /// Everything that may be drawn: declared keys, then the virtual links the settings allow.
    private func shownRelations() -> [DiagramRelation] {
        let composed = VirtualKeys.compose(model: model, state: state)
        model.virtualRelations = composed.relations
        ambiguous = composed.ambiguous
        var out = state.showDeclared ? model.relations : []
        for r in composed.relations {
            switch r.source {
            case .guessed(let c, _): if state.guessLevel.allows(c) { out.append(r) }
            case .confirmed, .manual: if state.showManual { out.append(r) }
            case .declared: out.append(r)
            }
        }
        return out
    }

    /// Low-confidence guesses are drawn but never move boxes around.
    private func isLow(_ r: DiagramRelation) -> Bool {
        if case .guessed(.low, _) = r.source { return true }
        return false
    }

    func rebuild(relayout: Bool, keeping current: [String: CGPoint]? = nil) {
        let shown = shownRelations()
        relatedNames = Set(shown.flatMap { [$0.fromTable, $0.toTable] })
        tables = model.tables.filter { t in
            if state.hidden.contains(t.name) { return false }
            if t.kind == .view && !state.showViews { return false }
            if !state.showUnrelated && !relatedNames.contains(t.name) { return false }
            return true
        }
        tableByName = Dictionary(uniqueKeysWithValues: tables.map { ($0.name, $0) })
        relations = shown.filter { tableByName[$0.fromTable] != nil && tableByName[$0.toTable] != nil }
        let forLayout = relations.filter { !isLow($0) }
        sizes = Dictionary(uniqueKeysWithValues: tables.map { ($0.name, size(of: $0)) })
        var fixed: [String: CGPoint] = [:]
        if !relayout {
            for t in tables {
                if let p = current?[t.name] { fixed[t.name] = p }
                else if let p = state.positions[t.name] { fixed[t.name] = CGPoint(x: p.x, y: p.y) }
            }
        }
        let result = fixed.isEmpty
            ? DiagramLayout.layout(sizes: sizes, relations: forLayout)
            : DiagramLayout.place(sizes: sizes, relations: forLayout, fixed: fixed)
        origins = result.positions
        saveOrigins()
        reroute()
    }

    func saveOrigins() {
        state.positions = Dictionary(uniqueKeysWithValues: origins.map { ($0.key, .init(x: Double($0.value.x), y: Double($0.value.y))) })
    }

    func changeStyle() {
        measured = [:]
        styleToken += 1
    }

    // MARK: Geometry

    func rect(of name: String) -> CGRect? {
        guard let o = origins[name], let s = sizes[name] else { return nil }
        return CGRect(origin: o, size: s)
    }

    func reroute() {
        var boxes: [String: CGRect] = [:]
        for t in tables { if let r = rect(of: t.name) { boxes[t.name] = r } }
        routes = DiagramRouter.route(relations: relations, boxes: boxes, tables: tableByName, mode: state.columnMode)
        contentBounds = boxes.values.reduce(CGRect.null) { $0.union($1) }
        for r in routes.values { contentBounds = contentBounds.union(r.bounds) }
    }

    /// Moves boxes; only lines that touch them are laid out again.
    func move(_ names: Set<String>, by d: CGSize) {
        for n in names { if let o = origins[n] { origins[n] = CGPoint(x: o.x + d.width, y: o.y + d.height) } }
        reroute()
    }

    func topTable(at p: CGPoint) -> String? {
        for t in tables.reversed() where rect(of: t.name)?.contains(p) == true { return t.name }
        return nil
    }

    func column(at p: CGPoint, in name: String) -> DiagramColumn? {
        guard let r = rect(of: name), let t = tableByName[name] else { return nil }
        let y = p.y - r.minY - DiagramBox.titleHeight
        if y < 0 { return nil }
        let rows = DiagramBox.rows(of: t, mode: state.columnMode)
        let i = Int(y / DiagramBox.rowHeight)
        if i < rows.data.count { return rows.data[i] }
        let k = Int((y - CGFloat(rows.data.count) * DiagramBox.rowHeight - DiagramBox.sectionGap) / DiagramBox.rowHeight)
        return k >= 0 && k < rows.keys.count ? rows.keys[k] : nil
    }

    func relation(near p: CGPoint, tolerance: CGFloat) -> Int? {
        var best: (Int, CGFloat)?
        for (i, r) in routes {
            guard r.bounds.insetBy(dx: -tolerance, dy: -tolerance).contains(p) else { continue }
            let d = r.distance(to: p)
            if d <= tolerance, d < (best?.1 ?? .greatestFiniteMagnitude) { best = (i, d) }
        }
        return best?.0
    }

    func neighbours(of name: String) -> Set<String> {
        var out: Set<String> = [name]
        for r in relations {
            if r.fromTable == name { out.insert(r.toTable) }
            if r.toTable == name { out.insert(r.fromTable) }
        }
        return out
    }

    /// What stays bright while the rest is dimmed; `nil` when nothing is focused.
    var focus: (tables: Set<String>, relations: Set<Int>)? {
        if let i = hoverRelation, routes[i] != nil {
            return ([relations[i].fromTable, relations[i].toTable], [i])
        }
        let names = hoverTable.map { Set([$0]) } ?? selection
        guard !names.isEmpty else { return nil }
        var tables = Set<String>()
        for n in names { tables.formUnion(neighbours(of: n)) }
        let rels = Set(relations.indices.filter { names.contains(relations[$0].fromTable) || names.contains(relations[$0].toTable) })
        return (tables, rels)
    }

    // MARK: Virtual links (kept in DataArm only)

    func linkChanged() { rebuild(relayout: false, keeping: origins) }

    func confirm(_ r: DiagramRelation) {
        guard case .guessed(_, let why) = r.source else { return }
        let l = VirtualLink(fromTable: r.fromTable, fromColumns: r.fromColumns, toTable: r.toTable, toColumns: r.toColumns, reason: why)
        state.confirmedLinks.removeAll { $0.key == l.key }
        state.confirmedLinks.append(l)
        linkChanged()
    }

    func reject(_ r: DiagramRelation) {
        state.rejectedLinks.insert(VirtualKeys.key(r.fromTable, r.fromColumns, r.toTable, r.toColumns))
        linkChanged()
    }

    func addManual(from: (table: String, column: String), to: (table: String, column: String)) {
        let l = VirtualLink(fromTable: from.table, fromColumns: [from.column], toTable: to.table, toColumns: [to.column])
        guard !state.manualLinks.contains(where: { $0.key == l.key }) else { return }
        state.manualLinks.append(l)
        linkChanged()
    }

    /// Removes a manual or confirmed link. A confirmed one goes back to being rejected, so it does not return as a guess.
    func remove(_ r: DiagramRelation) {
        let k = VirtualKeys.key(r.fromTable, r.fromColumns, r.toTable, r.toColumns)
        state.manualLinks.removeAll { $0.key == k }
        if state.confirmedLinks.contains(where: { $0.key == k }) {
            state.confirmedLinks.removeAll { $0.key == k }
            state.rejectedLinks.insert(k)
        }
        linkChanged()
    }

    var guessedCount: Int { relations.filter { if case .guessed = $0.source { return true }; return false }.count }
    var virtualCount: Int { relations.filter(\.isVirtual).count }

    func hide(_ names: Set<String>) {
        state.hidden.formUnion(names)
        selection.subtract(names)
        rebuild(relayout: false, keeping: origins)
    }

    // MARK: Sizing

    private func size(of t: DiagramTable) -> CGSize {
        let key = t.name
        let height = DiagramBox.height(of: t, mode: state.columnMode)
        if let m = measured[key] { return CGSize(width: m.width, height: height) }
        func w(_ s: String, _ f: NSFont) -> CGFloat { (s as NSString).size(withAttributes: [.font: f]).width.rounded(.up) }
        var width = w(t.name, DiagramTheme.title) + 64
        let rows = DiagramBox.rows(of: t, mode: state.columnMode).all
        for c in rows {
            var need = 30 + w(c.name, DiagramTheme.name) + 16 + w(c.type, DiagramTheme.type) + 10
            if state.showComments, !c.comment.isEmpty { need += min(w("/* \(c.comment) */", DiagramTheme.comment) + 8, 150) }
            width = max(width, need)
        }
        width = min(max(width, 170), 360)
        measured[key] = CGSize(width: width, height: 0)
        return CGSize(width: width, height: height)
    }
}
