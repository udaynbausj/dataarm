import Foundation
import DataArmCore

/// Where we are in the table and how many rows there are. No UI, so it can be tested.
struct TablePaging: Equatable {
    enum Total: Equatable {
        /// Nothing known, and no count running.
        case unknown
        /// The server's guess from `information_schema`. Shown with a "~".
        case estimate(UInt64)
        /// `COUNT(*)` is running. `estimate` is what to show meanwhile.
        case counting(estimate: UInt64?)
        case exact(UInt64)
    }

    static let pageSizes = [100, 500, 1_000, 5_000]

    var pageSize = 500
    /// Zero based.
    var page = 0
    var rowsOnPage = 0
    var total: Total = .unknown

    var offset: Int { page * pageSize }
    var firstRow: Int { rowsOnPage == 0 ? 0 : offset + 1 }
    var lastRow: Int { offset + rowsOnPage }
    var canGoBack: Bool { page > 0 }

    var exactTotal: UInt64? {
        if case .exact(let n) = total { return n }
        return nil
    }

    var canGoForward: Bool {
        if let n = exactTotal { return UInt64(offset + pageSize) < n }
        // With a guess for a total we only know there is more when this page came back full.
        return rowsOnPage == pageSize
    }

    /// Index of the last page, when the exact total is known.
    var lastPage: Int? {
        guard let n = exactTotal else { return nil }
        return n == 0 ? 0 : Int((n - 1) / UInt64(pageSize))
    }

    /// "1–1,000 of ~299K", "1–42 of 42", "No rows".
    var label: String {
        if rowsOnPage == 0 { return exactTotal == 0 || total == .unknown ? "No rows" : "0 rows on this page" }
        let range = "\(Self.number(firstRow))–\(Self.number(lastRow))"
        switch total {
        case .exact(let n): return "\(range) of \(Self.number(Int(n)))"
        case .estimate(let n): return "\(range) of \(ShellTheme.estimatedRows(n) ?? "?")"
        case .counting(let estimate): return "\(range) of \(estimate.flatMap { ShellTheme.estimatedRows($0) } ?? "…")"
        case .unknown: return "\(range) of ?"
        }
    }

    /// The pager pill's range: "1-500". Empty pages read "0".
    var rangeLabel: String {
        rowsOnPage == 0 ? "0" : "\(Self.number(firstRow))-\(Self.number(lastRow))"
    }

    /// The pager pill's total: "of 300,000" when counted, "of ~299K" with the server's guess,
    /// "of 501+" when all we know is that more rows follow.
    var totalLabel: String {
        switch total {
        case .exact(let n): return "of \(Self.number(Int(n)))"
        case .estimate(let n): return "of \(ShellTheme.estimatedRows(n) ?? "?")"
        case .counting(let estimate):
            if let text = estimate.flatMap({ ShellTheme.estimatedRows($0) }) { return "of \(text)" }
            return canGoForward ? "of \(Self.number(lastRow + 1))+" : "of \(Self.number(lastRow))"
        case .unknown:
            return canGoForward ? "of \(Self.number(lastRow + 1))+" : "of \(Self.number(lastRow))"
        }
    }

    static func number(_ n: Int) -> String { n.formatted(.number.grouping(.automatic)) }
}

/// The header-click cycle: ascending, descending, none. Shift adds a second sort column.
struct SortCycle: Equatable {
    var sorts: [TableSort] = []

    mutating func click(_ column: String, additive: Bool) {
        if additive {
            if let i = sorts.firstIndex(where: { $0.column == column }) {
                if sorts[i].ascending { sorts[i].ascending = false } else { sorts.remove(at: i) }
            } else {
                sorts.append(TableSort(column: column, ascending: true))
            }
            return
        }
        if sorts.count == 1, sorts[0].column == column {
            if sorts[0].ascending { sorts[0].ascending = false } else { sorts = [] }
        } else {
            sorts = [TableSort(column: column, ascending: true)]
        }
    }

    func ascending(of column: String) -> Bool? { sorts.first { $0.column == column }?.ascending }

    /// From the column popover: sort `column` one way, or stop sorting on it (`ascending` nil).
    mutating func set(_ column: String, ascending: Bool?, additive: Bool) {
        guard let ascending else {
            sorts.removeAll { $0.column == column }
            return
        }
        if additive {
            if let i = sorts.firstIndex(where: { $0.column == column }) { sorts[i].ascending = ascending }
            else { sorts.append(TableSort(column: column, ascending: ascending)) }
        } else {
            sorts = [TableSort(column: column, ascending: ascending)]
        }
    }
}

struct FilterRow: Equatable, Identifiable {
    var id = UUID()
    var column: String
    var op: FilterOperator
    var value: String

    /// A row that needs a value but has none does not filter anything.
    var isActive: Bool { !column.isEmpty && (!op.needsValue || !value.isEmpty) }
}

/// What the filter bar holds.
struct FilterState: Equatable {
    var rows: [FilterRow] = []
    var rawMode = false
    var raw = ""
    /// "Search any column": LIKE '%text%' over the text-like columns, ANDed with the rest.
    var search = ""
    /// Header popover filters written into `raw` by hand-edited-text rules, by column: the filter and the
    /// exact SQL that was written, so it can be found again to replace or remove.
    var columnConditions: [String: ColumnCondition] = [:]

    struct ColumnCondition: Equatable {
        var filter: GridColumnFilter
        var sql: String
    }

    var isRawActive: Bool { rawMode && !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var isSearchActive: Bool { !search.trimmingCharacters(in: .whitespaces).isEmpty }

    var isActive: Bool {
        (rawMode ? isRawActive : rows.contains(where: \.isActive)) || isSearchActive
    }

    /// Columns the search looks in: text, JSON, ENUM and SET. Numbers and dates are left out on purpose,
    /// because LIKE on them cannot use an index and rarely means what was meant.
    static func searchColumns(names: [String], kinds: [String: ColumnKind]) -> [String] {
        names.filter { name in
            switch kinds[name] ?? .other {
            case .text, .json, .enumeration, .set: return true
            default: return false
            }
        }
    }

    /// Fills the filter part of `query`. `kinds` says which columns are numbers, so `id = 5` is not quoted.
    func apply(to query: inout TableQuery, kinds: [String: ColumnKind], columnNames: [String] = []) {
        let text = search.trimmingCharacters(in: .whitespaces)
        query.search = text.isEmpty ? nil
            : TableSearch(text: text, columns: Self.searchColumns(names: columnNames.isEmpty ? Array(kinds.keys).sorted() : columnNames, kinds: kinds))
        if rawMode {
            query.filters = []
            query.rawWhere = raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : raw
        } else {
            query.rawWhere = nil
            query.filters = rows.filter(\.isActive).map {
                TableFilter(column: $0.column, op: $0.op, value: $0.value, kind: kinds[$0.column] ?? .text)
            }
        }
    }
}

/// Wording for the operator pop-up.
extension FilterOperator {
    var title: String {
        switch self {
        case .contains: return "contains"
        case .startsWith: return "starts with"
        case .endsWith: return "ends with"
        default: return rawValue
        }
    }

    /// The order the pop-up lists them in.
    static let menuOrder: [FilterOperator] = [
        .equal, .notEqual, .contains, .startsWith, .endsWith, .less, .lessOrEqual, .greater, .greaterOrEqual,
        .like, .notLike, .in, .isNull, .isNotNull,
    ]

    static func defaultFor(_ kind: ColumnKind?) -> FilterOperator {
        switch kind {
        case .text, .json: return .contains
        default: return .equal
        }
    }
}

/// Filters handed from one table tab to another ("Open referenced row").
@MainActor
enum TableFilterHandoff {
    static let notification = Notification.Name("dataarm.tableFilterHandoff")
    private static var pending: [String: [TableFilter]] = [:]

    static func key(profileID: UUID, table: TableSummary) -> String { "\(profileID.uuidString)|\(table.id)" }

    /// Drops waiting filters of a deleted connection.
    static func forget(profileID: UUID) {
        let prefix = profileID.uuidString + "|"
        for key in pending.keys where key.hasPrefix(prefix) { pending[key] = nil }
    }

    /// Called by the new tab while it is made.
    static func take(_ key: String) -> [TableFilter]? { pending.removeValue(forKey: key) }

    /// Opens `target` and makes sure its tab, new or already open, shows `filters`.
    static func open(_ target: TableSummary, filters: [TableFilter], context: WorkspaceContext) {
        let key = key(profileID: context.profile.id, table: target)
        pending[key] = filters
        context.openTable(target)
        // A tab that was already open did not run its init, so it takes the filters from the notification.
        if pending[key] != nil {
            NotificationCenter.default.post(name: notification, object: nil, userInfo: ["key": key])
        }
        pending[key] = nil
    }

    static func peek(_ key: String) -> [TableFilter]? { pending[key] }
}

// MARK: - Column filters from the grid header

/// Two views of one filter list: the filter bar's rows and the grid's per-column filters.
/// These turn one into the other, so both always show the same thing.
enum ColumnFilterMapping {
    /// The grid's filter for `column`, read from the rows on that column. Nil when there are none.
    /// Rows the popover cannot show (NOT LIKE) still make the column count as filtered.
    static func gridFilter(for column: String, in state: FilterState) -> GridColumnFilter? {
        guard !state.rawMode else { return nil }
        let rows = state.rows.filter { $0.isActive && $0.column == column }
        guard let first = rows.first else { return nil }
        if rows.count == 2, let low = rows.first(where: { $0.op == .greaterOrEqual }),
           let high = rows.first(where: { $0.op == .lessOrEqual }) {
            return GridColumnFilter(op: .between, value: low.value, secondValue: high.value)
        }
        switch first.op {
        case .equal: return GridColumnFilter(op: .equal, value: first.value)
        case .notEqual: return GridColumnFilter(op: .notEqual, value: first.value)
        case .less: return GridColumnFilter(op: .less, value: first.value)
        case .lessOrEqual: return GridColumnFilter(op: .lessOrEqual, value: first.value)
        case .greater: return GridColumnFilter(op: .greater, value: first.value)
        case .greaterOrEqual: return GridColumnFilter(op: .greaterOrEqual, value: first.value)
        case .like, .notLike: return GridColumnFilter(op: .like, value: first.value)
        case .contains: return GridColumnFilter(op: .contains, value: first.value)
        case .startsWith: return GridColumnFilter(op: .startsWith, value: first.value)
        case .endsWith: return GridColumnFilter(op: .endsWith, value: first.value)
        case .in: return GridColumnFilter(op: .oneOf, values: GridColumnPopover.parseList(first.value))
        case .isNull: return GridColumnFilter(op: .isNull)
        case .isNotNull: return GridColumnFilter(op: .isNotNull)
        }
    }

    /// Filter-bar rows for a grid filter on `column`.
    static func rows(for filter: GridColumnFilter, column: String) -> [FilterRow] {
        func row(_ op: FilterOperator, _ value: String = "") -> FilterRow { FilterRow(column: column, op: op, value: value) }
        switch filter.op {
        case .contains: return [row(.contains, filter.value)]
        case .equal: return [row(.equal, filter.value)]
        case .notEqual: return [row(.notEqual, filter.value)]
        case .startsWith: return [row(.startsWith, filter.value)]
        case .endsWith: return [row(.endsWith, filter.value)]
        case .like: return [row(.like, filter.value)]
        case .less: return [row(.less, filter.value)]
        case .lessOrEqual: return [row(.lessOrEqual, filter.value)]
        case .greater: return [row(.greater, filter.value)]
        case .greaterOrEqual: return [row(.greaterOrEqual, filter.value)]
        case .between: return [row(.greaterOrEqual, filter.value), row(.lessOrEqual, filter.secondValue)]
        case .oneOf: return [row(.in, GridColumnPopover.listText(filter.values))]
        case .isNull: return [row(.isNull)]
        case .isNotNull: return [row(.isNotNull)]
        }
    }

    /// `state` with `column`'s rows replaced by `filter` (or removed when nil). A typed WHERE clause is
    /// switched off, because a column filter and a typed clause cannot both be in force; its text is kept.
    static func replacing(_ column: String, with filter: GridColumnFilter?, in state: FilterState) -> FilterState {
        var next = state
        next.rawMode = false
        next.rows.removeAll { $0.column == column || !$0.isActive }
        if let filter { next.rows += rows(for: filter, column: column) }
        return next
    }

    /// The chip words for one column's rows.
    static func chipTitle(column: String, in state: FilterState) -> String? {
        if let filter = gridFilter(for: column, in: state),
           !(state.rows.contains { $0.column == column && $0.op == .notLike }) {
            return filter.summary(column: column)
        }
        let rows = state.rows.filter { $0.isActive && $0.column == column }
        guard !rows.isEmpty else { return nil }
        return rows.map { "\($0.column) \($0.op.title)\($0.op.needsValue ? " " + $0.value : "")" }.joined(separator: " and ")
    }
}

// MARK: - The WHERE field

/// The WHERE field is the one place the table filter lives. The header popover and the row builder both write
/// SQL into it. These helpers do that, and find a column's condition again, without parsing SQL: a condition
/// we wrote is found by its exact text.
enum WhereText {
    /// What the WHERE field shows for `state`: the typed text, or the builder rows as SQL.
    static func text(of state: FilterState, kinds: [String: ColumnKind]) -> String {
        state.rawMode ? state.raw : sql(for: state.rows, kinds: kinds)
    }

    /// Builder rows as SQL, joined by AND.
    static func sql(for rows: [FilterRow], kinds: [String: ColumnKind]) -> String {
        rows.filter(\.isActive).compactMap {
            TableQuery.condition(TableFilter(column: $0.column, op: $0.op, value: $0.value, kind: kinds[$0.column] ?? .text))
        }.joined(separator: " AND ")
    }

    /// A header filter as SQL: between becomes `col >= a AND col <= b`, one-of becomes IN.
    static func sql(for filter: GridColumnFilter, column: String, kind: ColumnKind) -> String? {
        let s = sql(for: ColumnFilterMapping.rows(for: filter, column: column), kinds: [column: kind])
        return s.isEmpty ? nil : s
    }

    /// True when the text is exactly what the builder rows make, so the builder can show it.
    static func isBuilderText(_ state: FilterState, kinds: [String: ColumnKind]) -> Bool {
        text(of: state, kinds: kinds) == sql(for: state.rows, kinds: kinds)
    }

    /// The condition on `column` that is still word for word in the text, when we wrote it.
    static func knownCondition(column: String, in state: FilterState, kinds: [String: ColumnKind]) -> FilterState.ColumnCondition? {
        let current = text(of: state, kinds: kinds)
        if let c = state.columnConditions[column], find(c.sql, in: current) != nil { return c }
        let own = state.rows.filter { $0.isActive && $0.column == column }
        guard !own.isEmpty else { return nil }
        let s = sql(for: own, kinds: kinds)
        guard find(s, in: current) != nil, let f = ColumnFilterMapping.gridFilter(for: column, in: FilterState(rows: own)) else { return nil }
        return .init(filter: f, sql: s)
    }

    /// What the header shows for `column`: the filter we wrote, an empty filter when the typed text only
    /// mentions the column (so the funnel lights up and the popover opens blank), or nil.
    static func gridFilter(column: String, in state: FilterState, kinds: [String: ColumnKind]) -> GridColumnFilter? {
        let current = text(of: state, kinds: kinds)
        guard !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if let c = knownCondition(column: column, in: state, kinds: kinds) { return c.filter }
        if mentions(column, in: current) { return GridColumnFilter(op: GridFilterOperator.defaultChoice(for: kinds[column] ?? .text)) }
        return nil
    }

    /// `state` with the header filter on `column` set to `filter`, or cleared when nil. Text the builder made
    /// stays builder-made (its rows change instead), so the builder keeps up; typed text is edited in place;
    /// `preferRows` does that even when the text is still empty (the builder is open).
    /// Nil when the old condition cannot be taken out cleanly (it sits inside an OR the person typed).
    static func applying(_ filter: GridColumnFilter?, column: String, to state: FilterState,
                         kinds: [String: ColumnKind], preferRows: Bool = false) -> FilterState? {
        var next = state
        let current = text(of: state, kinds: kinds)
        if isBuilderText(state, kinds: kinds), preferRows || !current.isEmpty {
            // Rows mode: the WHERE text is the rows, drawn as SQL with the current column kinds.
            next.rows = ColumnFilterMapping.replacing(column, with: filter, in: FilterState(rows: state.rows)).rows
            next.rawMode = false
            next.columnConditions[column] = nil
            return next
        }
        let new = filter.flatMap { sql(for: $0, column: column, kind: kinds[column] ?? .text) }
        var out = current
        if let old = knownCondition(column: column, in: state, kinds: kinds) {
            if let new {
                if let r = find(old.sql, in: out) { out.replaceSubrange(r, with: new) }
            } else {
                guard let removed = remove(old.sql, from: out) else { return nil }
                out = removed
            }
        } else if let new {
            out = and(out, new)
        }
        next.rawMode = true
        next.raw = out
        if let filter, let new { next.columnConditions[column] = .init(filter: filter, sql: new) } else { next.columnConditions[column] = nil }
        return next
    }

    /// `text AND condition`, bracketing the text when it has an OR of its own.
    static func and(_ text: String, _ condition: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return condition }
        return hasOr(t) ? "(\(t)) AND \(condition)" : "\(t) AND \(condition)"
    }

    /// Takes `condition` and the AND that joins it out of `text`. Nil when it is not joined by a plain AND.
    static func remove(_ condition: String, from text: String) -> String? {
        guard let r = find(condition, in: text) else { return text }
        if text.trimmingCharacters(in: .whitespacesAndNewlines) == condition { return "" }
        let before = text[..<r.lowerBound]
        let after = text[r.upperBound...]
        if let range = before.range(of: #"\s+AND\s+$"#, options: [.regularExpression, .caseInsensitive]) {
            return String(text[..<range.lowerBound]) + String(after)
        }
        if let range = after.range(of: #"^\s+AND\s+"#, options: [.regularExpression, .caseInsensitive]) {
            return String(before) + String(after[range.upperBound...])
        }
        return nil
    }

    /// Where `condition` sits in `text` as a whole piece: not glued to more of a value or a name.
    /// So `` `a` = 1 `` is not found inside `` `a` = 10 ``.
    static func find(_ condition: String, in text: String) -> Range<String.Index>? {
        guard !condition.isEmpty else { return nil }
        var from = text.startIndex
        while let r = text.range(of: condition, range: from..<text.endIndex) {
            let okBefore = r.lowerBound == text.startIndex || " \t\n(".contains(text[text.index(before: r.lowerBound)])
            let okAfter = r.upperBound == text.endIndex || " \t\n);".contains(text[r.upperBound])
            if okBefore && okAfter { return r }
            from = text.index(after: r.lowerBound)
        }
        return nil
    }

    /// True when `text` names `column`, quoted or bare. Words inside string literals do not count.
    static func mentions(_ column: String, in text: String) -> Bool {
        identifiers(in: text).contains { $0.caseInsensitiveCompare(column) == .orderedSame }
    }

    static func identifiers(in text: String) -> [String] {
        var out: [String] = []
        let chars = Array(text)
        var i = 0
        func isWord(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" || c == "$" }
        while i < chars.count {
            let c = chars[i]
            if c == "'" || c == "\"" {
                i += 1
                while i < chars.count {
                    if chars[i] == "\\" { i += 2; continue }
                    if chars[i] == c {
                        if i + 1 < chars.count, chars[i + 1] == c { i += 2; continue }
                        break
                    }
                    i += 1
                }
                i += 1
            } else if c == "`" {
                var name = ""
                i += 1
                while i < chars.count {
                    if chars[i] == "`" {
                        if i + 1 < chars.count, chars[i + 1] == "`" { name.append("`"); i += 2; continue }
                        break
                    }
                    name.append(chars[i]); i += 1
                }
                out.append(name)
                i += 1
            } else if isWord(c) {
                var word = ""
                while i < chars.count, isWord(chars[i]) { word.append(chars[i]); i += 1 }
                out.append(word)
            } else {
                i += 1
            }
        }
        return out
    }

    private static func hasOr(_ text: String) -> Bool {
        identifiers(in: text).contains { $0.uppercased() == "OR" } || text.contains("||")
    }
}

// MARK: - The ORDER BY field

/// `col DESC, col2` in the ORDER BY field, both ways.
enum OrderByText {
    struct Problem: Error, Equatable {
        var message: String
    }

    /// The sorts for `text`. Names may be in backticks and match `columns` ignoring case. Unknown
    /// columns and anything that is not "name [ASC|DESC]" are refused, so nothing bad is sent.
    static func parse(_ text: String, columns: [String]) -> Result<[TableSort], Problem> {
        var sorts: [TableSort] = []
        for part in split(text) {
            let piece = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if piece.isEmpty { continue }
            var name = ""
            var rest = Substring(piece)
            if piece.hasPrefix("`") {
                var i = piece.index(after: piece.startIndex)
                var closed = false
                while i < piece.endIndex {
                    if piece[i] == "`" {
                        let next = piece.index(after: i)
                        if next < piece.endIndex, piece[next] == "`" { name.append("`"); i = piece.index(after: next); continue }
                        closed = true
                        i = next
                        break
                    }
                    name.append(piece[i]); i = piece.index(after: i)
                }
                guard closed else { return .failure(Problem(message: "A backtick is not closed in “\(piece)”")) }
                rest = piece[i...]
            } else {
                let end = piece.firstIndex(where: \.isWhitespace) ?? piece.endIndex
                name = String(piece[..<end])
                rest = piece[end...]
            }
            let direction = rest.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let ascending: Bool
            switch direction {
            case "", "ASC": ascending = true
            case "DESC": ascending = false
            default: return .failure(Problem(message: "Cannot read “\(piece)”: write a column name, then ASC or DESC"))
            }
            guard let column = columns.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
                return .failure(Problem(message: "Unknown column “\(name)”"))
            }
            if !sorts.contains(where: { $0.column == column }) { sorts.append(TableSort(column: column, ascending: ascending)) }
        }
        return .success(sorts)
    }

    /// `status, quantity DESC`. Names that are not plain words get backticks.
    static func text(for sorts: [TableSort]) -> String {
        sorts.map { name($0.column) + ($0.ascending ? "" : " DESC") }.joined(separator: ", ")
    }

    private static func name(_ column: String) -> String {
        let plain = column.range(of: #"^[A-Za-z_][A-Za-z0-9_$]*$"#, options: .regularExpression) != nil
            && !["ASC", "DESC"].contains(column.uppercased())
        return plain ? column : SQLQuote.identifier(column)
    }

    /// Splits on commas that are not inside backticks.
    private static func split(_ text: String) -> [String] {
        var parts: [String] = []
        var cur = ""
        var quoted = false
        for c in text {
            if c == "`" { quoted.toggle() }
            if c == ",", !quoted { parts.append(cur); cur = "" } else { cur.append(c) }
        }
        parts.append(cur)
        return parts
    }
}


// MARK: - Submit

/// Whether Submit on a production connection asks first: once per app session per connection, unless the
/// person ticked "Don't ask again for this connection" (kept across launches).
@MainActor
final class ProductionApplyGate {
    static let shared = ProductionApplyGate(defaults: .standard)

    private let defaults: UserDefaults
    private var confirmedThisSession = Set<UUID>()

    init(defaults: UserDefaults) { self.defaults = defaults }

    private func key(_ id: UUID) -> String { "dataarm.applyWithoutAsking.\(id.uuidString)" }

    func needsConfirm(profileID: UUID, environment: ConnectionEnvironment) -> Bool {
        environment == .production && !confirmedThisSession.contains(profileID) && !defaults.bool(forKey: key(profileID))
    }

    /// Forgets everything about a deleted connection, including the saved "don't ask again".
    func forget(profileID: UUID) {
        confirmedThisSession.remove(profileID)
        defaults.removeObject(forKey: key(profileID))
    }

    func confirmed(profileID: UUID, dontAskAgain: Bool) {
        confirmedThisSession.insert(profileID)
        if dontAskAgain { defaults.set(true, forKey: key(profileID)) }
    }
}

/// DataGrip's submit timing: off = changes wait for Submit; on = each cell edit is applied when it is committed.
enum TableSubmitSettings {
    private static let key = "dataarm.table.submitImmediately"
    static var immediately: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}
