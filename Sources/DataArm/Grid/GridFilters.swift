import Foundation
import DataArmCore

/// How a column filter compares. The grid only shows and edits filters; what one means
/// (a WHERE clause, an in-memory match) is up to the owner.
enum GridFilterOperator: String, CaseIterable, Sendable {
    case contains, equal, notEqual, startsWith, endsWith, like
    case less, lessOrEqual, greater, greaterOrEqual, between
    /// One of `values`. Made by ticking top values; can also be typed as a comma list.
    case oneOf
    case isNull, isNotNull

    var title: String {
        switch self {
        case .contains: return "contains"
        case .equal: return "="
        case .notEqual: return "≠"
        case .startsWith: return "starts with"
        case .endsWith: return "ends with"
        case .like: return "LIKE"
        case .less: return "<"
        case .lessOrEqual: return "≤"
        case .greater: return ">"
        case .greaterOrEqual: return "≥"
        case .between: return "between"
        case .oneOf: return "is one of"
        case .isNull: return "is NULL"
        case .isNotNull: return "is not NULL"
        }
    }

    var needsValue: Bool { self != .isNull && self != .isNotNull }
    var needsSecondValue: Bool { self == .between }

    /// The choices offered for a kind of column, in menu order.
    static func choices(for kind: ColumnKind) -> [GridFilterOperator] {
        if isOrdered(kind) {
            return [.equal, .notEqual, .less, .lessOrEqual, .greater, .greaterOrEqual, .between, .oneOf, .isNull, .isNotNull]
        }
        return [.contains, .equal, .notEqual, .startsWith, .endsWith, .like, .oneOf, .isNull, .isNotNull]
    }

    static func defaultChoice(for kind: ColumnKind) -> GridFilterOperator {
        isOrdered(kind) ? .equal : .contains
    }

    /// Numbers, dates and times compare by order; everything else by text.
    static func isOrdered(_ kind: ColumnKind) -> Bool {
        switch kind {
        case .integer, .decimal, .float, .bit, .boolean, .year, .date, .time, .datetime: return true
        default: return false
        }
    }

    static func isNumeric(_ kind: ColumnKind) -> Bool {
        switch kind {
        case .integer, .decimal, .float, .bit, .boolean, .year: return true
        default: return false
        }
    }
}

/// One column's filter, as the header popover edits it.
struct GridColumnFilter: Equatable, Sendable {
    var op: GridFilterOperator
    var value: String = ""
    /// Upper bound for `between`.
    var secondValue: String = ""
    /// The items for `oneOf`.
    var values: [String] = []

    /// A filter that needs a value but has none filters nothing.
    var isComplete: Bool {
        switch op {
        case .isNull, .isNotNull: return true
        case .between: return !value.isEmpty && !secondValue.isEmpty
        case .oneOf: return !values.isEmpty
        default: return !value.isEmpty
        }
    }

    /// Short words for a chip: "status = PAID", "quantity between 1 and 5", "note is NULL".
    func summary(column: String) -> String {
        func clip(_ s: String) -> String { s.count > 24 ? String(s.prefix(23)) + "…" : s }
        switch op {
        case .isNull, .isNotNull: return "\(column) \(op.title)"
        case .between: return "\(column) between \(clip(value)) and \(clip(secondValue))"
        case .oneOf:
            let shown = values.prefix(3).map(clip).joined(separator: ", ")
            return "\(column) in (\(shown)\(values.count > 3 ? ", +\(values.count - 3)" : ""))"
        default: return "\(column) \(op.title) \(clip(value))"
        }
    }
}

/// A value and how often it occurs, for the "Top values" list.
struct GridTopValue: Equatable, Sendable {
    var value: CellValue
    var count: Int
}
