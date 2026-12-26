import AppKit
import Observation
import DataArmCore

/// What the Modify dialog edits and shows: the design, the selected node, undo/redo and the live Preview.
/// The tree, the form and the self-test all change the design through these calls only.
@MainActor
@Observable
final class ModifyTableModel {
    enum Folder: String, CaseIterable { case columns, keys, foreignKeys = "foreign keys", indexes, checks }

    enum Node: Hashable {
        case table
        case folder(Folder)
        case column(UUID)
        /// An index, listed under "keys" (`inKeys`) or "indexes"; both edit the same index.
        case index(UUID, inKeys: Bool)
        case foreignKey(UUID)
        case check(UUID)
    }

    enum Mark { case none, added, changed }

    enum AddKind: String, CaseIterable { case column = "Column", key = "Key", index = "Index", foreignKey = "Foreign Key", check = "Check" }

    let original: TableDesign
    private(set) var design: TableDesign
    private(set) var selection: Node = .table
    /// The connection's name, shown after the table in the tree's first row.
    let connectionName: String
    /// Opened on a read-only connection: the form is disabled, the Preview still works.
    let readOnly: Bool

    var engines: [String] = ["InnoDB", "MyISAM", "MEMORY", "CSV", "ARCHIVE"]
    var collations: [(collation: String, charset: String)] = []
    /// Tables of this database, for a foreign key's target.
    var tables: [String] = []
    /// Column names of other tables, read when a foreign key points at them.
    var targetColumns: [String: [(name: String, type: String)]] = [:]

    private(set) var statements: [String] = []
    private(set) var failure: String?
    private(set) var issues: [TableAlter.Issue] = []
    private(set) var risks: [TableAlter.Risk] = []

    @ObservationIgnored private var undoStack: [(TableDesign, Node)] = []
    @ObservationIgnored private var redoStack: [(TableDesign, Node)] = []
    @ObservationIgnored private var lastEditKey: String?
    @ObservationIgnored private var lastEditTime = Date.distantPast
    @ObservationIgnored private var back: [Node] = []
    @ObservationIgnored private var forward: [Node] = []
    /// Called after every change (the tree and the Preview are AppKit and redraw from here).
    @ObservationIgnored var onChange: (() -> Void)?

    init(original: TableDesign, connectionName: String, readOnly: Bool) {
        self.original = original
        design = original
        self.connectionName = connectionName
        self.readOnly = readOnly
        recompute()
    }

    var isNew: Bool { original.isNew }
    var hasChanges: Bool { isNew || !statements.isEmpty || failure != nil }
    var canApply: Bool { !readOnly && failure == nil && !statements.isEmpty }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var canGoBack: Bool { !back.isEmpty }
    var canGoForward: Bool { !forward.isEmpty }

    // MARK: Editing

    /// Applies one change. Typing into one field (`key`) within a second counts as one undo step.
    func edit(_ key: String? = nil, _ change: (inout TableDesign) -> Void) {
        guard !readOnly else { return }
        var next = design
        change(&next)
        guard next != design else { return }
        let now = Date()
        if key == nil || key != lastEditKey || now.timeIntervalSince(lastEditTime) > 1 {
            undoStack.append((design, selection))
        }
        lastEditKey = key
        lastEditTime = now
        redoStack.removeAll()
        design = next
        recompute()
    }

    func undo() {
        guard let (d, s) = undoStack.popLast() else { return }
        redoStack.append((design, selection))
        design = d
        lastEditKey = nil
        if exists(s) { selection = s } else if !exists(selection) { selection = .table }
        recompute()
    }

    func redo() {
        guard let (d, s) = redoStack.popLast() else { return }
        undoStack.append((design, selection))
        design = d
        lastEditKey = nil
        if exists(s) { selection = s } else if !exists(selection) { selection = .table }
        recompute()
    }

    private func recompute() {
        issues = TableAlter.validate(design)
        do {
            statements = try TableAlter.statements(from: original, to: design)
            failure = nil
        } catch let e as TableAlter.Failure {
            statements = []
            failure = e.message
        } catch {
            statements = []
            failure = "\(error)"
        }
        risks = TableAlter.risks(from: original, to: design)
        onChange?()
    }

    // MARK: Selection

    func select(_ node: Node, remember: Bool = true) {
        guard node != selection else { return }
        if remember { back.append(selection); forward.removeAll() }
        selection = node
        lastEditKey = nil
        onChange?()
    }

    func goBack() {
        while let n = back.popLast() { if exists(n) { forward.append(selection); selection = n; onChange?(); return } }
    }

    func goForward() {
        while let n = forward.popLast() { if exists(n) { back.append(selection); selection = n; onChange?(); return } }
    }

    func exists(_ n: Node) -> Bool {
        switch n {
        case .table, .folder: return true
        case .column(let id): return design.columns.contains { $0.id == id }
        case .index(let id, _): return design.indexes.contains { $0.id == id }
        case .foreignKey(let id): return design.foreignKeys.contains { $0.id == id }
        case .check(let id): return design.checks.contains { $0.id == id }
        }
    }

    // MARK: Toolbar actions

    /// The kind ＋ adds without asking, from the selection; `nil` means "ask" (a menu).
    var defaultAddKind: AddKind? {
        switch selection {
        case .folder(.columns), .column: return .column
        case .folder(.keys), .index(_, true): return .key
        case .folder(.indexes), .index(_, false): return .index
        case .folder(.foreignKeys), .foreignKey: return .foreignKey
        case .folder(.checks), .check: return .check
        case .table: return nil
        }
    }

    func add(_ kind: AddKind) {
        var newNode: Node = .table
        let selectedColumn: UUID? = { if case .column(let id) = selection { return id }; return nil }()
        edit { d in
            switch kind {
            case .column:
                let name = d.uniqueName("column", taken: Set(d.columns.map { $0.name.lowercased() }))
                let c = TableDesign.Column(name: name, type: "varchar(255)")
                if let s = selectedColumn, let i = d.columns.firstIndex(where: { $0.id == s }) { d.columns.insert(c, at: i + 1) } else { d.columns.append(c) }
                newNode = .column(c.id)
            case .key, .index:
                let cols = selectedColumn.flatMap { s in d.columns.first { $0.id == s }?.name }.map { [$0] } ?? []
                let k: TableDesign.IndexKind = kind == .key ? (d.primaryKey == nil ? .primary : .unique) : .normal
                let i = TableDesign.Index(name: k == .primary ? "PRIMARY" : d.suggestedIndexName(kind: k, columns: cols), kind: k,
                                          parts: cols.map { TableDesign.IndexPart(column: $0) })
                d.indexes.append(i)
                newNode = .index(i.id, inKeys: kind == .key)
            case .foreignKey:
                let cols = selectedColumn.flatMap { s in d.columns.first { $0.id == s }?.name }.map { [$0] } ?? []
                let f = TableDesign.ForeignKey(name: d.suggestedForeignKeyName(columns: cols, target: "target"), columns: cols,
                                               referencedDatabase: d.database, referencedTable: "", referencedColumns: [])
                d.foreignKeys.append(f)
                newNode = .foreignKey(f.id)
            case .check:
                let c = TableDesign.Check(name: d.suggestedCheckName(), expression: "")
                d.checks.append(c)
                newNode = .check(c.id)
            }
        }
        select(newNode)
    }

    var canRemove: Bool {
        switch selection { case .column, .index, .foreignKey, .check: return !readOnly; default: return false }
    }

    func removeSelected() {
        let node = selection
        edit { d in
            switch node {
            case .column(let id): d.removeColumn(id)
            case .index(let id, _): d.indexes.removeAll { $0.id == id }
            case .foreignKey(let id): d.foreignKeys.removeAll { $0.id == id }
            case .check(let id): d.checks.removeAll { $0.id == id }
            default: break
            }
        }
        selection = node.folder.map { .folder($0) } ?? .table
        onChange?()
    }

    var canDuplicate: Bool { if case .column = selection { return !readOnly }; return false }

    func duplicateSelected() {
        guard case .column(let id) = selection else { return }
        var made: UUID?
        edit { made = $0.duplicateColumn(id) }
        if let made { select(.column(made)) }
    }

    var canMove: Bool { if case .column = selection { return !readOnly }; return false }

    func moveSelected(by delta: Int) {
        guard case .column(let id) = selection else { return }
        edit { $0.moveColumn(id, by: delta) }
    }

    // MARK: Field edits the form uses

    func column(_ id: UUID) -> TableDesign.Column? { design.columns.first { $0.id == id } }
    func index(_ id: UUID) -> TableDesign.Index? { design.indexes.first { $0.id == id } }
    func foreignKey(_ id: UUID) -> TableDesign.ForeignKey? { design.foreignKeys.first { $0.id == id } }
    func check(_ id: UUID) -> TableDesign.Check? { design.checks.first { $0.id == id } }

    func updateColumn(_ id: UUID, field: String, _ change: (inout TableDesign.Column) -> Void) {
        edit("column.\(id).\(field)") { d in if let i = d.columns.firstIndex(where: { $0.id == id }) { change(&d.columns[i]) } }
    }

    func renameColumn(_ id: UUID, to name: String) {
        edit("column.\(id).name") { $0.renameColumn(id, to: name) }
    }

    func updateIndex(_ id: UUID, field: String, _ change: (inout TableDesign.Index) -> Void) {
        edit("index.\(id).\(field)") { d in if let i = d.indexes.firstIndex(where: { $0.id == id }) { change(&d.indexes[i]) } }
    }

    func setIndexKind(_ id: UUID, _ kind: TableDesign.IndexKind) {
        edit { d in
            guard let i = d.indexes.firstIndex(where: { $0.id == id }) else { return }
            let was = d.indexes[i].kind
            d.indexes[i].kind = kind
            if kind == .primary { d.indexes[i].name = "PRIMARY"; d.indexes[i].visible = true }
            if was == .primary && kind != .primary {
                d.indexes[i].name = d.suggestedIndexName(kind: kind, columns: d.indexes[i].parts.map(\.column))
            }
            if kind == .fulltext || kind == .spatial { d.indexes[i].algorithm = nil }
        }
    }

    func updateForeignKey(_ id: UUID, field: String, _ change: (inout TableDesign.ForeignKey) -> Void) {
        edit("fk.\(id).\(field)") { d in if let i = d.foreignKeys.firstIndex(where: { $0.id == id }) { change(&d.foreignKeys[i]) } }
    }

    func updateCheck(_ id: UUID, field: String, _ change: (inout TableDesign.Check) -> Void) {
        edit("check.\(id).\(field)") { d in if let i = d.checks.firstIndex(where: { $0.id == id }) { change(&d.checks[i]) } }
    }

    func updateTable(field: String, _ change: (inout TableDesign) -> Void) { edit("table.\(field)", change) }

    func setTableCollation(_ c: String?) { edit { $0.setTableCollation(c) } }

    /// Problems for one field of one element, for the inline messages.
    func issue(_ element: UUID?, _ field: String) -> String? {
        issues.first { $0.element == element && $0.field == field }?.message
    }

    // MARK: Tree marks

    func mark(column c: TableDesign.Column) -> Mark {
        guard let from = c.originalName, let o = original.columns.first(where: { $0.name == from }) else { return isNew ? .none : .added }
        let oldIndex = original.columns.firstIndex(of: o), newIndex = design.columns.firstIndex(of: c)
        let survivorsBefore = original.columns.prefix(oldIndex ?? 0).filter { oc in design.columns.contains { $0.originalName == oc.name } }.count
        let keptBefore = design.columns.prefix(newIndex ?? 0).filter { $0.originalName != nil }.count
        return o.name != c.name || !c.sameDefinition(as: o) || survivorsBefore != keptBefore ? .changed : .none
    }

    func mark(index i: TableDesign.Index) -> Mark {
        guard let from = i.originalName, let o = original.indexes.first(where: { $0.name == from }) else { return isNew ? .none : .added }
        var a = o, b = i
        a.id = b.id; a.originalName = b.originalName
        let gone = Set(removedColumns)
        a.parts = a.parts.filter { !gone.contains($0.column) }.map { p in var q = p; q.column = renamedColumn(p.column); return q }
        b.parts = b.parts.map { $0 }
        return a == b ? .none : .changed
    }

    func mark(foreignKey f: TableDesign.ForeignKey) -> Mark {
        guard let from = f.originalName, let o = original.foreignKeys.first(where: { $0.name == from }) else { return isNew ? .none : .added }
        var a = o
        a.id = f.id; a.originalName = f.originalName
        a.columns = a.columns.map(renamedColumn)
        return a == f ? .none : .changed
    }

    func mark(check c: TableDesign.Check) -> Mark {
        guard let from = c.originalName, let o = original.checks.first(where: { $0.name == from }) else { return isNew ? .none : .added }
        return o.name == c.name && o.expression == c.expression && o.enforced == c.enforced ? .none : .changed
    }

    var tableMark: Mark {
        let o = original, d = design
        return o.name != d.name || o.comment != d.comment || o.engine != d.engine || o.collation != d.collation
            || o.options != d.options || o.autoIncrement != d.autoIncrement ? .changed : .none
    }

    private func renamedColumn(_ old: String) -> String {
        design.columns.first { $0.originalName == old }?.name ?? old
    }

    /// Parts on the server that this edit drops, shown struck through in red.
    var removedColumns: [String] { original.columns.map(\.name).filter { n in !design.columns.contains { $0.originalName == n } } }
    var removedIndexes: [TableDesign.Index] { original.indexes.filter { o in !design.indexes.contains { $0.originalName == o.name } } }
    var removedForeignKeys: [String] { original.foreignKeys.map(\.name).filter { n in !design.foreignKeys.contains { $0.originalName == n } } }
    var removedChecks: [String] { original.checks.map(\.name).filter { n in !design.checks.contains { $0.originalName == n } } }

    // MARK: Text for the tree and the Preview

    static func summary(of c: TableDesign.Column) -> String {
        var s = c.type
        if c.autoIncrement { s += " (auto increment)" }
        switch c.defaultValue {
        case .literal(let v): s += " = " + v
        case .expression(let e): s += " = " + e
        default: break
        }
        if let g = c.generated { s += " = " + g.expression }
        return s
    }

    static func summary(of i: TableDesign.Index) -> String {
        "(" + i.columnNames.joined(separator: ", ") + ")" + (i.kind == .unique || i.kind == .primary ? " UNIQUE" : "")
            + (i.kind == .fulltext ? " FULLTEXT" : "") + (i.kind == .spatial ? " SPATIAL" : "") + (i.visible ? "" : " INVISIBLE")
    }

    var previewSQL: String {
        if statements.isEmpty { return failure.map { "-- \($0)" } ?? "" }
        return statements.map { $0 + ";" }.joined(separator: "\n\n")
    }
}

extension ModifyTableModel.Node {
    var folder: ModifyTableModel.Folder? {
        switch self {
        case .column: return .columns
        case .index(_, let keys): return keys ? .keys : .indexes
        case .foreignKey: return .foreignKeys
        case .check: return .checks
        case .folder(let f): return f
        case .table: return nil
        }
    }
}
