import Foundation
import DataArmCore

/// Filter, search and sort of a loaded query result, in memory. Pure functions over rows, safe to run off the
/// main thread. The result's rows never move: the output is a list of row indices in display order.
///
/// Matching mirrors MySQL's defaults where it matters: text compares ignore case (like the default collation),
/// numbers compare as numbers in numeric columns, and NULL matches only "is NULL".
enum ResultFiltering {
    struct Spec: Sendable, Equatable {
        var filters: [Int: GridColumnFilter] = [:]
        var search = ""
        /// Columns the search looks in (the shown ones).
        var searchColumns: [Int] = []
        var sortColumn: Int?
        var sortAscending = true

        var isFiltering: Bool { !filters.isEmpty || !search.trimmingCharacters(in: .whitespaces).isEmpty }
        var isIdentity: Bool { !isFiltering && sortColumn == nil }
    }

    /// Display order for `spec`, or nil when nothing is filtered or sorted (show the server's order).
    static func order(rows: [Row], kinds: [ColumnKind], spec: Spec) -> [Int]? {
        if spec.isIdentity { return nil }
        let test = rowTest(kinds: kinds, filters: spec.filters, search: spec.search, searchColumns: spec.searchColumns)
        var kept: [Int]
        if let test {
            kept = []
            kept.reserveCapacity(rows.count / 2)
            for i in rows.indices where test(rows[i]) { kept.append(i) }
        } else {
            kept = Array(rows.indices)
        }
        if let column = spec.sortColumn, column < kinds.count {
            kept = sorted(kept, rows: rows, column: column, ascending: spec.sortAscending,
                          numeric: GridFilterOperator.isNumeric(kinds[column]))
        }
        return kept
    }

    /// The most frequent values of `column` among rows that pass every other filter and the search.
    static func topValues(rows: [Row], kinds: [ColumnKind], spec: Spec, column: Int, limit: Int = 12) -> [GridTopValue] {
        var others = spec.filters
        others[column] = nil
        let test = rowTest(kinds: kinds, filters: others, search: spec.search, searchColumns: spec.searchColumns)
        var counts: [CellValue: Int] = [:]
        var firstSeen: [CellValue: Int] = [:]
        for (i, row) in rows.enumerated() where test?(row) ?? true {
            let value = column < row.count ? row[column] : .null
            counts[value, default: 0] += 1
            if firstSeen[value] == nil { firstSeen[value] = i }
        }
        return counts.sorted { a, b in
            a.value != b.value ? a.value > b.value : (firstSeen[a.key] ?? 0) < (firstSeen[b.key] ?? 0)
        }.prefix(limit).map { GridTopValue(value: $0.key, count: $0.value) }
    }

    // MARK: Matching

    typealias RowTest = (Row) -> Bool

    /// One closure that says whether a row passes all filters and the search. Nil when nothing filters.
    static func rowTest(kinds: [ColumnKind], filters: [Int: GridColumnFilter], search: String, searchColumns: [Int]) -> RowTest? {
        var tests: [RowTest] = []
        for (column, filter) in filters.sorted(by: { $0.key < $1.key }) where filter.isComplete && column < kinds.count {
            let cell = cellTest(filter, kind: kinds[column])
            tests.append { row in cell(column < row.count ? row[column] : .null) }
        }
        let needle = search.trimmingCharacters(in: .whitespaces)
        if !needle.isEmpty {
            let columns = searchColumns
            tests.append { row in
                for c in columns where c < row.count {
                    if let text = Self.text(row[c]), text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                        return true
                    }
                }
                return false
            }
        }
        if tests.isEmpty { return nil }
        if tests.count == 1 { return tests[0] }
        return { row in tests.allSatisfy { $0(row) } }
    }

    /// Whether one value passes `filter` in a column of `kind`.
    static func cellTest(_ filter: GridColumnFilter, kind: ColumnKind) -> (CellValue) -> Bool {
        let numeric = GridFilterOperator.isNumeric(kind)
        let ordered = GridFilterOperator.isOrdered(kind)
        switch filter.op {
        case .isNull: return { $0 == .null }
        case .isNotNull: return { $0 != .null }
        case .contains, .startsWith, .endsWith:
            let needle = filter.value
            let op = filter.op
            return { value in
                guard let text = Self.text(value) else { return false }
                switch op {
                case .startsWith: return text.range(of: needle, options: [.caseInsensitive, .anchored]) != nil
                case .endsWith: return text.range(of: needle, options: [.caseInsensitive, .anchored, .backwards]) != nil
                default: return text.range(of: needle, options: .caseInsensitive) != nil
                }
            }
        case .like:
            guard let regex = likeRegex(filter.value) else { return { _ in false } }
            return { value in
                guard let text = Self.text(value) else { return false }
                return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
            }
        case .equal, .notEqual:
            let target = Key(filter.value, numeric: numeric)
            let wantEqual = filter.op == .equal
            return { value in
                guard let text = Self.text(value) else { return false }
                return (Key(text, numeric: numeric) == target) == wantEqual
            }
        case .oneOf:
            let targets = Set(filter.values.map { Key($0, numeric: numeric) })
            return { value in
                guard let text = Self.text(value) else { return false }
                return targets.contains(Key(text, numeric: numeric))
            }
        case .less, .lessOrEqual, .greater, .greaterOrEqual, .between:
            let low = Key(filter.value, numeric: numeric)
            let high = Key(filter.secondValue, numeric: numeric)
            let op = filter.op
            return { value in
                guard let text = Self.text(value) else { return false }
                let key = Key(text, numeric: numeric)
                switch op {
                case .less: return compare(key, low, ordered: ordered) == .orderedAscending
                case .lessOrEqual: return compare(key, low, ordered: ordered) != .orderedDescending
                case .greater: return compare(key, low, ordered: ordered) == .orderedDescending
                case .greaterOrEqual: return compare(key, low, ordered: ordered) != .orderedAscending
                default:
                    return compare(key, low, ordered: ordered) != .orderedAscending
                        && compare(key, high, ordered: ordered) != .orderedDescending
                }
            }
        }
    }

    /// How a value compares: as a number when the column is numeric and the text parses, else as folded text.
    struct Key: Hashable {
        let number: Double?
        let text: String

        init(_ raw: String, numeric: Bool) {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            number = numeric ? Double(trimmed) : nil
            text = number == nil ? raw.lowercased() : ""
        }
    }

    static func compare(_ a: Key, _ b: Key, ordered: Bool) -> ComparisonResult {
        if let x = a.number, let y = b.number { return x == y ? .orderedSame : (x < y ? .orderedAscending : .orderedDescending) }
        if a.number != nil { return .orderedAscending }
        if b.number != nil { return .orderedDescending }
        // Dates and times are ISO text, so plain order is time order.
        return a.text == b.text ? .orderedSame : (a.text < b.text ? .orderedAscending : .orderedDescending)
    }

    static func text(_ value: CellValue) -> String? {
        switch value {
        case .null: return nil
        case .text(let t): return t
        case .bytes(let d): return GridCopy.field(.bytes(d))
        }
    }

    /// SQL LIKE as a regular expression: `%` any run, `_` one character, `\` escapes. Case-insensitive.
    static func likeRegex(_ pattern: String) -> NSRegularExpression? {
        var out = "^"
        var escaped = false
        for ch in pattern {
            if escaped {
                out += NSRegularExpression.escapedPattern(for: String(ch))
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "%" {
                out += ".*"
            } else if ch == "_" {
                out += "."
            } else {
                out += NSRegularExpression.escapedPattern(for: String(ch))
            }
        }
        out += "$"
        return try? NSRegularExpression(pattern: out, options: [.caseInsensitive, .dotMatchesLineSeparators])
    }

    // MARK: Sorting

    /// Numbers sort as numbers in numeric columns; NULL is always last; ties keep the server's order.
    static func sorted(_ indices: [Int], rows: [Row], column: Int, ascending: Bool, numeric: Bool) -> [Int] {
        enum SortKey { case null, number(Double), text(String) }
        var keys: [Int: SortKey] = [:]
        keys.reserveCapacity(indices.count)
        for i in indices {
            let value = column < rows[i].count ? rows[i][column] : .null
            switch value {
            case .null: keys[i] = .null
            case .text(let s): keys[i] = numeric ? (Double(s).map { .number($0) } ?? .text(s.lowercased())) : .text(s.lowercased())
            case .bytes(let d): keys[i] = .text(GridCopy.field(.bytes(d)))
            }
        }
        return indices.sorted { i, j in
            switch (keys[i]!, keys[j]!) {
            case (.null, .null): return i < j
            case (.null, _): return false
            case (_, .null): return true
            case (.number(let x), .number(let y)): return x == y ? i < j : (ascending ? x < y : x > y)
            case (.text(let x), .text(let y)): return x == y ? i < j : (ascending ? x < y : x > y)
            case (.number, .text): return ascending
            case (.text, .number): return !ascending
            }
        }
    }
}
