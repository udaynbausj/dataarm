import Foundation

public enum FilterOperator: String, CaseIterable, Sendable {
    case equal = "="
    case notEqual = "!="
    case less = "<"
    case lessOrEqual = "<="
    case greater = ">"
    case greaterOrEqual = ">="
    case like = "LIKE"
    case notLike = "NOT LIKE"
    /// Value is a comma separated list; items may be in single quotes.
    case `in` = "IN"
    case isNull = "IS NULL"
    case isNotNull = "IS NOT NULL"
    /// Sugar for LIKE '%value%'. `%` and `_` in the value match themselves.
    case contains
    /// Sugar for LIKE 'value%'.
    case startsWith
    /// Sugar for LIKE '%value'.
    case endsWith

    public var needsValue: Bool { self != .isNull && self != .isNotNull }
}

public struct TableFilter: Hashable, Sendable {
    public var column: String
    public var op: FilterOperator
    public var value: String
    /// Decides whether a numeric looking value is written bare (`id = 5`) or quoted.
    public var kind: ColumnKind

    public init(column: String, op: FilterOperator, value: String = "", kind: ColumnKind = .text) {
        self.column = column
        self.op = op
        self.value = value
        self.kind = kind
    }
}

public struct TableSort: Hashable, Sendable {
    public var column: String
    public var ascending: Bool

    public init(column: String, ascending: Bool = true) {
        self.column = column
        self.ascending = ascending
    }
}

/// "Search any column": `text` must appear in at least one of `columns` (LIKE '%text%' joined with OR).
public struct TableSearch: Hashable, Sendable {
    public var text: String
    public var columns: [String]

    public init(text: String, columns: [String]) {
        self.text = text
        self.columns = columns
    }

    /// `(a LIKE '%x%' OR b LIKE '%x%')`, or nil when there is nothing to search.
    public var condition: String? {
        guard !text.isEmpty, !columns.isEmpty else { return nil }
        let pattern = SQLQuote.string("%" + TableQuery.escapeLike(text) + "%")
        return "(" + columns.map { SQLQuote.identifier($0) + " LIKE " + pattern }.joined(separator: " OR ") + ")"
    }
}

/// The browse query behind a table tab, and the matching row count.
public struct TableQuery: Hashable, Sendable {
    public var database: String
    public var table: String
    public var filters: [TableFilter]
    /// A WHERE clause the user typed (without the word WHERE). When it is not blank it replaces `filters`.
    public var rawWhere: String?
    /// ANDed with the filters or the typed WHERE clause.
    public var search: TableSearch?
    public var sorts: [TableSort]
    public var limit: Int?
    public var offset: Int

    public init(database: String, table: String, filters: [TableFilter] = [], rawWhere: String? = nil,
                search: TableSearch? = nil, sorts: [TableSort] = [], limit: Int? = 1000, offset: Int = 0) {
        self.database = database
        self.table = table
        self.filters = filters
        self.rawWhere = rawWhere
        self.search = search
        self.sorts = sorts
        self.limit = limit
        self.offset = offset
    }

    public func selectSQL() -> String {
        var sql = "SELECT * FROM " + from
        if let w = whereClause { sql += "\nWHERE " + w }
        if !sorts.isEmpty {
            sql += "\nORDER BY " + sorts.map {
                SQLQuote.identifier($0.column) + ($0.ascending ? " ASC" : " DESC")
            }.joined(separator: ", ")
        }
        if let limit {
            sql += "\nLIMIT \(max(limit, 0))"
            if offset > 0 { sql += " OFFSET \(offset)" }
        }
        return sql
    }

    public func countSQL() -> String {
        var sql = "SELECT COUNT(*) FROM " + from
        if let w = whereClause { sql += "\nWHERE " + w }
        return sql
    }

    private var from: String { SQLQuote.qualified(database: database, table: table) }

    /// The WHERE clause without the word WHERE: filters (or the typed clause) and the search, ANDed.
    public var whereClause: String? {
        let base = filterClause
        guard let searchCondition = search?.condition else { return base }
        guard let base else { return searchCondition }
        // The typed clause may contain OR, and a trailing `-- note`; bracket it on its own lines.
        return usesRawWhere ? "(\n" + base + "\n) AND " + searchCondition : base + " AND " + searchCondition
    }

    private var usesRawWhere: Bool {
        guard let raw = rawWhere else { return false }
        return !raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ";"))).isEmpty
    }

    private var filterClause: String? {
        if let raw = rawWhere {
            var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            while text.hasSuffix(";") {
                text.removeLast()
                text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            // A trailing `-- note` would swallow the clauses after it, so the caller puts them on a new line.
            if !text.isEmpty { return text }
        }
        let parts = filters.compactMap(Self.condition)
        return parts.isEmpty ? nil : parts.joined(separator: " AND ")
    }

    /// One filter as SQL, e.g. `` `qty` > 1 ``. Nil when it filters nothing.
    public static func condition(_ f: TableFilter) -> String? {
        if f.column.isEmpty { return nil }
        let col = SQLQuote.identifier(f.column)
        func lit(_ s: String) -> String { SQLQuote.literal(.text(s), kind: f.kind) }
        switch f.op {
        case .equal, .notEqual, .less, .lessOrEqual, .greater, .greaterOrEqual:
            return "\(col) \(f.op.rawValue) \(lit(f.value))"
        case .like, .notLike:
            return "\(col) \(f.op.rawValue) \(SQLQuote.string(f.value))"
        case .isNull: return "\(col) IS NULL"
        case .isNotNull: return "\(col) IS NOT NULL"
        case .contains: return "\(col) LIKE \(SQLQuote.string("%" + escapeLike(f.value) + "%"))"
        case .startsWith: return "\(col) LIKE \(SQLQuote.string(escapeLike(f.value) + "%"))"
        case .endsWith: return "\(col) LIKE \(SQLQuote.string("%" + escapeLike(f.value)))"
        case .in:
            let items = splitList(f.value)
            if items.isEmpty { return nil }
            return "\(col) IN (" + items.map(lit).joined(separator: ", ") + ")"
        }
    }

    /// Escapes `%`, `_` and `\` so they match themselves inside a LIKE pattern.
    public static func escapeLike(_ s: String) -> String {
        var out = ""
        for ch in s {
            if ch == "\\" || ch == "%" || ch == "_" { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    /// `1, 2, 'a,b', 'it''s'` -> ["1", "2", "a,b", "it's"]
    static func splitList(_ s: String) -> [String] {
        var items: [String] = []
        var cur = ""
        var inQuote = false
        var wasQuoted = false
        let chars = Array(s)
        var i = 0
        func flush() {
            let t = wasQuoted ? cur : cur.trimmingCharacters(in: .whitespaces)
            if wasQuoted || !t.isEmpty { items.append(t) }
            cur = ""
            wasQuoted = false
        }
        while i < chars.count {
            let c = chars[i]
            if inQuote {
                if c == "'" {
                    if i + 1 < chars.count && chars[i + 1] == "'" { cur.append("'"); i += 2; continue }
                    inQuote = false
                } else if c == "\\", i + 1 < chars.count {
                    cur.append(chars[i + 1]); i += 2; continue
                } else {
                    cur.append(c)
                }
            } else if c == "'" && cur.trimmingCharacters(in: .whitespaces).isEmpty {
                inQuote = true
                wasQuoted = true
                cur = ""
            } else if c == "," {
                flush()
            } else if wasQuoted {
                // text after the closing quote is ignored
            } else {
                cur.append(c)
            }
            i += 1
        }
        flush()
        return items
    }
}
