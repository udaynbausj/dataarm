import Foundation

/// What one step of a query plan does.
public enum PlanNodeKind: String, Sendable, Equatable {
    case result
    case tableAccess
    case nestedLoop
    case hashJoin
    case sort
    case group
    case distinct
    case union
    case materialize
    case subquery
    case window
    case filter
    case message
    case other
}

/// MySQL's `access_type`, in plain words.
public enum AccessType: String, Sendable, Equatable {
    case all = "ALL", index, range, ref, eq_ref, const, system, index_merge, fulltext, ref_or_null, unique_subquery, index_subquery
    case unknown

    public init(mysql text: String?) {
        guard let t = text else { self = .unknown; return }
        self = AccessType(rawValue: t) ?? AccessType(rawValue: t.lowercased()) ?? .unknown
    }

    public var title: String {
        switch self {
        case .all: return "Full table scan"
        case .index: return "Full index scan"
        case .range: return "Index range scan"
        case .ref: return "Index lookup"
        case .eq_ref: return "Index lookup (eq_ref)"
        case .const: return "Constant lookup"
        case .system: return "Single-row table"
        case .index_merge: return "Index merge"
        case .fulltext: return "Full-text search"
        case .ref_or_null: return "Index lookup (ref_or_null)"
        case .unique_subquery, .index_subquery: return "Index subquery lookup"
        case .unknown: return "Table access"
        }
    }

    /// One line for the detail panel.
    public var explanation: String {
        switch self {
        case .all: return "ALL: reads every row of the table."
        case .index: return "index: reads every entry of an index, in index order."
        case .range: return "range: reads one or more slices of an index."
        case .ref: return "ref: finds rows by matching an index value; may return many rows."
        case .eq_ref: return "eq_ref: finds exactly one row per row from the previous table, using a unique index."
        case .const: return "const: at most one row, read once before the query starts."
        case .system: return "system: the table has one row."
        case .index_merge: return "index_merge: combines the results of several indexes."
        case .fulltext: return "fulltext: uses a FULLTEXT index."
        case .ref_or_null: return "ref_or_null: like ref, and also looks for NULL."
        case .unique_subquery, .index_subquery: return "Replaces an IN subquery with an index lookup."
        case .unknown: return "Access type not reported."
        }
    }
}

/// Real numbers from `EXPLAIN ANALYZE`.
public struct PlanActual: Sendable, Equatable {
    public var firstRowMs: Double?
    public var allRowsMs: Double?
    public var rows: Double?
    public var loops: Double?
}

/// One step. `children` run before this step and feed it.
public struct PlanNode: Sendable, Equatable, Identifiable {
    public var id = 0
    public var kind: PlanNodeKind
    public var children: [PlanNode] = []
    /// The line `EXPLAIN ANALYZE` printed, or a short note.
    public var label: String?

    public var table: String?
    /// The name the statement gave the table (`o` in `FROM orders o`), when the plan names it differently. `table` is then the real table.
    public var alias: String?
    public var accessType: AccessType?
    public var possibleKeys: [String] = []
    public var key: String?
    public var keyParts: [String] = []
    public var keyLength: String?
    public var ref: [String] = []
    public var rowsExamined: Double?
    public var rowsProduced: Double?
    public var filtered: Double?
    public var readCost: Double?
    public var evalCost: Double?
    public var prefixCost: Double?
    public var queryCost: Double?
    public var sortCost: Double?
    public var usedColumns: [String] = []
    public var condition: String?
    public var indexCondition: String?
    public var usingIndex = false
    public var usingMRR = false
    public var backwardScan = false
    public var usingFilesort = false
    public var usingTemporary = false
    public var joinBuffer: String?
    public var dependent = false
    public var cacheable = true
    /// "SELECT", "INSERT", "UPDATE" or "DELETE" when this table is the target of a write.
    public var writeTarget: String?
    public var messages: [String] = []
    public var actual: PlanActual?

    public init(kind: PlanNodeKind, children: [PlanNode] = []) {
        self.kind = kind
        self.children = children
    }

    /// A short name for the box: "Full table scan", "Hash join", "Sort (filesort)" ...
    public var title: String {
        switch kind {
        case .result: return "Result"
        case .tableAccess: return accessType?.title ?? "Table access"
        case .nestedLoop: return "Nested loop join"
        case .hashJoin: return "Hash join"
        case .sort: return usingFilesort ? "Sort (filesort)" : "Sort"
        case .group: return usingTemporary ? "Group (temporary table)" : "Group"
        case .distinct: return usingTemporary ? "Remove duplicates (temporary table)" : "Remove duplicates"
        case .union: return "Union"
        case .materialize: return "Materialise"
        case .subquery: return dependent ? "Dependent subquery" : "Subquery"
        case .window: return "Window"
        case .filter: return "Filter"
        case .message: return messages.first ?? "Note"
        case .other: return label.map { String($0.prefix(40)) } ?? "Step"
        }
    }

    /// Rows leaving this step, best guess.
    public var rowsOut: Double? { actual?.rows ?? rowsProduced ?? rowsExamined }

    /// This node and everything below it, parents first.
    public var flattened: [PlanNode] { [self] + children.flatMap(\.flattened) }

    public func find(_ id: Int) -> PlanNode? { flattened.first { $0.id == id } }
}

public enum PlanFlavour: Sendable, Equatable {
    case mysql
    case mysql57
    /// MariaDB and anything else we cannot read.
    case unsupported(String)
}

/// A whole plan.
public struct QueryPlan: Sendable, Equatable {
    public var root: PlanNode
    public var queryCost: Double?
    public var flavour: PlanFlavour
    public var hasActuals: Bool

    public var nodes: [PlanNode] { root.flattened }
    public func node(_ id: Int) -> PlanNode? { root.find(id) }

    /// The biggest rows-examined across table accesses.
    public var totalRowsExamined: Double {
        nodes.filter { $0.kind == .tableAccess }.compactMap { $0.rowsExamined }.reduce(0, +)
    }
}

extension QueryPlan {
    /// Numbers boxes get in the same order a reader follows: children first, then the node itself.
    static func number(_ root: inout PlanNode) {
        var next = 0
        func walk(_ n: inout PlanNode) {
            n.id = next; next += 1
            for i in n.children.indices { walk(&n.children[i]) }
        }
        walk(&root)
    }
}
