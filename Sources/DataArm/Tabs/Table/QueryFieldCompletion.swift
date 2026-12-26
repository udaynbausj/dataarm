import AppKit
import DataArmCore

/// Suggestions in the WHERE and ORDER BY fields, with the console editor's popup and matching rules.
/// The fields stay plain NSTextFields; this drives the shared popup from their field editor.
@MainActor
final class QueryFieldCompletion {
    /// The table's columns, in table order.
    var columns: () -> [FragmentColumn] = { [] }
    /// Frequent values of a column, already written as SQL; nil when they would be slow or make no sense.
    var topValues: ((String) async -> [String]?)?
    /// Earlier filters on this table, newest first.
    var history: FilterHistoryStore?

    let popup = CompletionPopup()
    /// False in the headless self-test: the list is worked out but never put on screen.
    var showsPopup = true
    private weak var field: QueryTextField?
    private var clause = FragmentClause.whereCondition
    private var accepting = false
    /// Values per column for this tab; an empty list means "asked, nothing useful".
    private var valueCache: [String: [String]] = [:]
    private var valueTask: Task<Void, Never>?
    private var pendingValueColumn: String?
    /// Position in `history` while ↑/↓ walk it; nil when the person is typing.
    private var historyIndex: [ObjectIdentifier: Int] = [:]
    /// How long a top-values query may take before the list shows without it.
    static let valueTimeout: Duration = .seconds(1)

    init() {
        popup.onAccept = { [weak self] item in
            guard let self, let field = self.field else { return }
            self.accept(item, in: field)
        }
    }

    // MARK: What to suggest

    /// The list for `text` with the caret at `caret`. Values not known yet are asked for in the background
    /// when `fetchValues` is set; the list is shown again when they arrive.
    func suggestions(for text: String, caret: Int, clause: FragmentClause,
                     fetchValues: Bool = false) -> (analysis: FragmentAnalysis, items: [CompletionItem]) {
        let cols = columns()
        let analysis = SQLCompletionEngine.analyzeFragment(text, caret: caret, clause: clause, columns: cols)
        var values: [String]?
        if case .value(let name) = analysis.position, let column = cols.first(where: { $0.name == name }) {
            values = knownValues(of: column)
            if values == nil, fetchValues { fetchTopValues(of: column) }
        }
        let items = SQLCompletionEngine.suggestFragment(analysis, clause: clause, columns: cols, values: values)
        return (analysis, items)
    }

    private func knownValues(of column: FragmentColumn) -> [String]? {
        if !column.allowedValues.isEmpty { return column.allowedValues.map(SQLQuote.string) }
        if column.isBooleanLike { return ["0", "1"] }
        switch column.kind {
        case .binary, .json, .geometry: return []
        default: return valueCache[column.name]
        }
    }

    private func fetchTopValues(of column: FragmentColumn) {
        guard let topValues, pendingValueColumn != column.name else { return }
        valueTask?.cancel()
        pendingValueColumn = column.name
        let name = column.name
        let work = Task { [weak self] in
            let values = await topValues(name)
            guard let self, !Task.isCancelled else { return }
            self.valueCache[name] = values ?? []
            self.pendingValueColumn = nil
            if let field = self.field, self.popup.isVisible || self.wantsValues(in: field, column: name) {
                self.refresh(field, forced: true)
            }
        }
        valueTask = work
        // Show nothing rather than wait: after a second the query is stopped and the column gets no values.
        Task { [weak self] in
            try? await Task.sleep(for: Self.valueTimeout)
            guard let self, self.pendingValueColumn == name, !work.isCancelled else { return }
            work.cancel()
            self.valueCache[name] = []
            self.pendingValueColumn = nil
        }
    }

    private func wantsValues(in field: QueryTextField, column: String) -> Bool {
        guard let editor = field.currentEditor() else { return false }
        let a = SQLCompletionEngine.analyzeFragment(field.stringValue, caret: editor.selectedRange.location,
                                                    clause: clause(of: field), columns: columns())
        return a.position == .value(column: column)
    }

    var clauseFor: (QueryTextField) -> FragmentClause = { _ in .whereCondition }
    private func clause(of field: QueryTextField) -> FragmentClause { clauseFor(field) }

    // MARK: Showing the list

    /// Called after every edit in a field.
    func textDidChange(in field: QueryTextField) {
        historyIndex[ObjectIdentifier(field)] = nil
        guard !accepting, let editor = field.currentEditor() else { return }
        let ns = field.stringValue as NSString
        let caret = editor.selectedRange.location
        let typed = caret > 0 && caret <= ns.length ? ns.character(at: caret - 1) : 0
        if Self.isWordChar(typed) {
            refresh(field, forced: false)
        } else if [0x20, 0x3D, 0x28, 0x2C, 0x3E, 0x3C].contains(typed) { // space = ( , > <
            // Right after a comparison, offer the column's values without being asked.
            let a = SQLCompletionEngine.analyzeFragment(ns as String, caret: caret, clause: clause(of: field), columns: columns())
            if case .value = a.position { refresh(field, forced: true, onlyIfValues: true) } else { popup.hide() }
        } else if popup.isVisible {
            refresh(field, forced: false)
        }
    }

    /// Show, update or hide the list for the caret in `field`.
    func refresh(_ field: QueryTextField, forced: Bool, onlyIfValues: Bool = false) {
        guard let editor = field.currentEditor() as? NSTextView, let window = field.window else { return }
        let sel = editor.selectedRange()
        guard sel.length == 0 else { popup.hide(); return }
        self.field = field
        clause = clause(of: field)
        let (analysis, items) = suggestions(for: field.stringValue, caret: sel.location, clause: clause, fetchValues: true)
        if analysis.inLiteral || (!forced && analysis.prefix.isEmpty) || items.isEmpty
            || (onlyIfValues && !items.contains { $0.kind == .value })
            || (!forced && items.count == 1 && items[0].insertText == analysis.prefix) {
            popup.hide()
            return
        }
        guard showsPopup else { return }
        let anchor = sel.location - analysis.replaceLength
        let rect = editor.firstRect(forCharacterRange: NSRange(location: anchor, length: 0), actualRange: nil)
        popup.show(items: items, prefix: analysis.prefix, anchorLocation: anchor, caretRect: rect, in: window)
    }

    func hide() { popup.hide() }

    // MARK: Keys

    /// Keys from the field editor. True when the list (or history) used the key.
    func handle(_ selector: Selector, in field: QueryTextField) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
            let delta = selector == #selector(NSResponder.moveUp(_:)) ? -1 : 1
            if popup.isVisible { popup.move(delta); return true }
            return recallHistory(older: delta < 0, in: field)
        case #selector(NSResponder.insertTab(_:)):
            guard popup.isVisible, let item = popup.selected else { return false }
            accept(item, in: field)
            return true
        case #selector(NSResponder.insertNewline(_:)):
            guard popup.isVisible, let item = popup.selected, let editor = field.currentEditor() else { return false }
            let caret = editor.selectedRange.location
            let anchor = popup.anchorLocation
            let ns = field.stringValue as NSString
            if anchor <= caret, caret <= ns.length,
               ns.substring(with: NSRange(location: anchor, length: caret - anchor)) == item.insertText {
                popup.hide() // typed in full already: Return applies
                return false
            }
            accept(item, in: field)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            guard popup.isVisible else { return false }
            popup.hide()
            return true
        case #selector(NSResponder.complete(_:)):
            refresh(field, forced: true)
            return true
        default:
            return false
        }
    }

    /// Put `item` in place of the word being typed, which starts at `anchor` (the open list's, by default).
    func accept(_ item: CompletionItem, in field: QueryTextField, anchor: Int? = nil) {
        guard let editor = field.currentEditor() as? NSTextView else { return }
        let ns = field.stringValue as NSString
        let caret = editor.selectedRange().location
        let start = anchor ?? popup.anchorLocation
        popup.hide()
        guard start <= caret, caret <= ns.length else { return }
        var end = caret
        // A backtick that was closed for the person: take the closing one too.
        if start < ns.length, ns.character(at: start) == 0x60, end < ns.length, ns.character(at: end) == 0x60 { end += 1 }
        var insert = item.insertText
        var back = item.caretBack
        var reopen = false
        let clause = clause(of: field)
        switch item.kind {
        case .column, .key:
            insert += " "
            reopen = true
        case .keyword where item.title == ",":
            insert = ", "
            reopen = true
        case .keyword where item.title == "(":
            reopen = true
        case .keyword where ["AND", "OR", "NOT"].contains(item.title):
            insert += " "
            reopen = true
        case .keyword where SQLCompletionEngine.comparisonOperators.contains(item.title) && !item.title.hasPrefix("IS"):
            insert += item.title == "IN" || item.title == "NOT IN" ? " (" : " "
            reopen = clause == .whereCondition
        case .function where end < ns.length && ns.character(at: end) == 0x28:
            insert = String(insert.dropLast(2))
            back = 0
        default:
            break
        }
        accepting = true
        editor.insertText(insert, replacementRange: NSRange(location: start, length: end - start))
        accepting = false
        if back > 0 {
            let at = editor.selectedRange().location
            editor.setSelectedRange(NSRange(location: max(0, at - back), length: 0))
        }
        field.textChanged()
        if reopen { refresh(field, forced: true) }
    }

    // MARK: History

    private func recallHistory(older: Bool, in field: QueryTextField) -> Bool {
        guard let history else { return false }
        let key = ObjectIdentifier(field)
        let list = history.entries(clause(of: field))
        let current = historyIndex[key]
        // Only an empty field, or one showing an entry ↑/↓ put there, walks the history.
        guard !list.isEmpty, current != nil || field.stringValue.isEmpty else { return false }
        var next: Int?
        if older {
            next = min((current ?? -1) + 1, list.count - 1)
        } else if let current, current > 0 {
            next = current - 1
        }
        accepting = true
        field.stringValue = next.map { list[$0] } ?? ""
        field.currentEditor()?.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
        accepting = false
        field.textChanged()
        historyIndex[key] = next
        return true
    }

    func record(_ text: String, in field: QueryTextField) {
        history?.add(text, clause(of: field))
    }

    private static func isWordChar(_ c: UInt16) -> Bool {
        (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c == 0x24
            || c >= 0x80 || c == 0x60 || c == 0x27
    }
}

/// The last 20 WHERE and ORDER BY texts applied on one table of one connection, newest first.
@MainActor
struct FilterHistoryStore {
    let key: String
    static let limit = 20

    init(profileID: UUID, table: TableSummary) {
        key = "dataarm.filterHistory.\(profileID.uuidString).\(table.database).\(table.name)"
    }

    /// Without app preferences (the headless self-test) the history lives in memory.
    private static var memory: [String: String] = [:]

    /// Drops the in-memory copies of a deleted connection (the saved ones go with its preferences).
    static func forget(profileID: UUID) {
        let id = profileID.uuidString
        for key in memory.keys where key.contains(id) { memory[key] = nil }
    }

    private func load() -> [String: [String]] {
        guard let text = AppServices.shared?.preferences.string(key) ?? Self.memory[key],
              let data = text.data(using: .utf8) else { return [:] }
        return (try? JSONDecoder().decode([String: [String]].self, from: data)) ?? [:]
    }

    func entries(_ clause: FragmentClause) -> [String] { load()[Self.name(clause)] ?? [] }

    func add(_ text: String, _ clause: FragmentClause) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var all = load()
        var list = all[Self.name(clause)] ?? []
        list.removeAll { $0 == trimmed }
        list.insert(trimmed, at: 0)
        all[Self.name(clause)] = Array(list.prefix(Self.limit))
        guard let data = try? JSONEncoder().encode(all), let json = String(data: data, encoding: .utf8) else { return }
        if let services = AppServices.shared { services.preferences.set(json, for: key) } else { Self.memory[key] = json }
    }

    private static func name(_ clause: FragmentClause) -> String { clause == .orderBy ? "orderBy" : "where" }
}
