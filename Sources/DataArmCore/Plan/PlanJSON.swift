import Foundation

extension QueryPlan {
    /// Reads MySQL's `EXPLAIN FORMAT=JSON` text. Never crashes; returns nil only when the text is not a plan at all.
    public static func parse(json text: String) -> QueryPlan? {
        guard let data = text.data(using: .utf8),
              let any = try? JSONSerialization.jsonObject(with: data),
              let top = any as? [String: Any] else { return nil }
        guard let block = top["query_block"] as? [String: Any] else {
            // MariaDB prints a different shape (no query_block at the top, or "r_" fields).
            if top.keys.contains(where: { $0.hasPrefix("r_") || $0 == "table" }) {
                return unsupported("MariaDB prints its own plan format. Showing the raw output only.")
            }
            return nil
        }
        var reader = PlanJSONReader()
        var child = reader.block(block)
        // 5.7 has no hash join; its cost fields differ slightly but the names we read are the same.
        let hasHash = child.flattened.contains { $0.kind == .hashJoin }
        var root = PlanNode(kind: .result, children: [child])
        root.queryCost = reader.num((block["cost_info"] as? [String: Any])?["query_cost"])
        child = root.children[0]
        number(&root)
        let flavour: PlanFlavour = (hasHash || reader.sawMySQL8Field) ? .mysql : .mysql57
        return QueryPlan(root: root, queryCost: root.queryCost, flavour: flavour, hasActuals: false)
    }

    public static func unsupported(_ why: String) -> QueryPlan {
        QueryPlan(root: PlanNode(kind: .result), queryCost: nil, flavour: .unsupported(why), hasActuals: false)
    }
}

/// Walks the JSON. Unknown keys are skipped.
private struct PlanJSONReader {
    var sawMySQL8Field = false

    func num(_ v: Any?) -> Double? {
        if let d = v as? Double { return d }
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }

    func strings(_ v: Any?) -> [String] {
        if let a = v as? [Any] { return a.compactMap { $0 as? String } }
        if let s = v as? String { return [s] }
        return []
    }

    private static let subqueryKeys = ["attached_subqueries", "optimized_away_subqueries", "select_list_subqueries",
                                       "having_subqueries", "order_by_subqueries", "group_by_subqueries",
                                       "update_value_subquery", "insert_values_subquery"]

    /// One `query_block`-like dictionary becomes one subtree.
    mutating func block(_ d: [String: Any]) -> PlanNode {
        var node = core(d)
        // Subqueries hang off the block that owns them.
        var subs: [PlanNode] = []
        for k in Self.subqueryKeys {
            for item in (d[k] as? [Any]) ?? [] {
                guard let sd = item as? [String: Any], let qb = sd["query_block"] as? [String: Any] else { continue }
                var s = PlanNode(kind: .subquery, children: [block(qb)])
                s.dependent = (sd["dependent"] as? Bool) ?? false
                s.cacheable = (sd["cacheable"] as? Bool) ?? true
                s.messages = k == "optimized_away_subqueries" ? ["Evaluated once, before the query runs"] : []
                subs.append(s)
            }
        }
        if !subs.isEmpty { node.children.append(contentsOf: subs) }
        return node
    }

    /// The operation chain: ordering > grouping > duplicates_removal > windowing > buffer_result > joins/tables.
    private mutating func core(_ d: [String: Any]) -> PlanNode {
        if let m = d["message"] as? String {
            var n = PlanNode(kind: .message)
            n.messages = [m]
            return n
        }
        let wrappers: [(String, PlanNodeKind)] = [("ordering_operation", .sort), ("grouping_operation", .group),
                                                  ("duplicates_removal", .distinct), ("windowing", .window),
                                                  ("buffer_result", .materialize)]
        for (key, kind) in wrappers {
            guard let inner = d[key] as? [String: Any] else { continue }
            // ORDER BY served by an index is no step at all.
            if kind == .sort, (inner["using_filesort"] as? Bool) != true, (inner["using_temporary_table"] as? Bool) != true {
                return block(inner)
            }
            var n = PlanNode(kind: kind, children: [block(inner)])
            n.usingFilesort = (inner["using_filesort"] as? Bool) ?? false
            n.usingTemporary = (inner["using_temporary_table"] as? Bool) ?? false
            n.sortCost = num((inner["cost_info"] as? [String: Any])?["sort_cost"])
            if kind == .window {
                n.usingFilesort = ((inner["windows"] as? [Any])?.contains { ($0 as? [String: Any])?["using_filesort"] as? Bool == true }) ?? false
                n.messages = ((inner["windows"] as? [Any]) ?? []).compactMap { ($0 as? [String: Any])?["functions"] }.flatMap { strings($0) }
                n.messages = n.messages.isEmpty ? [] : ["Functions: " + n.messages.joined(separator: ", ")]
            }
            if kind == .sort || kind == .group {
                // The wrapper's own flags belong to this step, not to the one below.
                n.usingTemporary = (inner["using_temporary_table"] as? Bool) ?? false
            }
            return n
        }
        // INSERT ... SELECT: the target is one step on top, the SELECT's plan hangs under it.
        if let t = d["table"] as? [String: Any], (t["insert"] as? Bool) == true, let from = d["insert_from"] as? [String: Any] {
            var n = PlanNode(kind: .other, children: [core(from)])
            n.table = t["table_name"] as? String
            n.writeTarget = "INSERT"
            n.label = "Insert into " + (n.table ?? "table")
            return n
        }
        if let loop = d["nested_loop"] as? [Any] {
            let tables = loop.compactMap { ($0 as? [String: Any]).map { block($0) } }
            return fold(tables, loopItems: loop)
        }
        if let t = d["table"] as? [String: Any] { return table(t) }
        if let u = d["union_result"] as? [String: Any] { return union(u) }
        if let qb = d["query_block"] as? [String: Any] { return block(qb) }
        var n = PlanNode(kind: .message)
        n.messages = strings(d["message"])
        if d["table"] == nil { n.messages = n.messages.isEmpty ? ["No tables used"] : n.messages }
        return n
    }

    /// `a, b, c` in a nested loop becomes join(join(a, b), c).
    private mutating func fold(_ nodes: [PlanNode], loopItems: [Any]) -> PlanNode {
        guard var acc = nodes.first else { return PlanNode(kind: .message) }
        for (i, next) in nodes.enumerated().dropFirst() {
            let buffer = next.joinBuffer ?? ""
            var join = PlanNode(kind: buffer.lowercased().contains("hash join") ? .hashJoin : .nestedLoop, children: [acc, next])
            join.joinBuffer = next.joinBuffer
            if let r = next.prefixCost { join.prefixCost = r }
            if let produced = next.rowsProduced { join.rowsProduced = produced }
            _ = i
            acc = join
        }
        return acc
    }

    private mutating func union(_ u: [String: Any]) -> PlanNode {
        var n = PlanNode(kind: .union)
        n.table = u["table_name"] as? String
        n.usingTemporary = (u["using_temporary_table"] as? Bool) ?? false
        for spec in (u["query_specifications"] as? [Any]) ?? [] {
            guard let sd = spec as? [String: Any], let qb = sd["query_block"] as? [String: Any] else { continue }
            n.children.append(block(qb))
        }
        return n
    }

    private mutating func table(_ t: [String: Any]) -> PlanNode {
        var n = PlanNode(kind: .tableAccess)
        n.table = t["table_name"] as? String
        n.accessType = AccessType(mysql: t["access_type"] as? String)
        n.possibleKeys = strings(t["possible_keys"])
        n.key = t["key"] as? String
        n.keyParts = strings(t["used_key_parts"])
        n.keyLength = (t["key_length"] as? String) ?? num(t["key_length"]).map { String(Int($0)) }
        n.ref = strings(t["ref"])
        n.rowsExamined = num(t["rows_examined_per_scan"])
        n.rowsProduced = num(t["rows_produced_per_join"])
        n.filtered = num(t["filtered"])
        let c = t["cost_info"] as? [String: Any]
        n.readCost = num(c?["read_cost"]); n.evalCost = num(c?["eval_cost"]); n.prefixCost = num(c?["prefix_cost"])
        if c?["data_read_per_join"] != nil { sawMySQL8Field = true }
        n.usedColumns = strings(t["used_columns"])
        n.condition = t["attached_condition"] as? String
        n.indexCondition = t["index_condition"] as? String
        n.usingIndex = (t["using_index"] as? Bool) ?? false
        n.usingMRR = (t["using_MRR"] as? Bool) ?? false
        n.backwardScan = (t["backward_index_scan"] as? Bool) ?? false
        n.joinBuffer = (t["using_join_buffer"] as? String)
        n.usingFilesort = (t["using_filesort"] as? Bool) ?? false
        n.usingTemporary = (t["using_temporary_table"] as? Bool) ?? false
        for (flag, verb) in [("update", "UPDATE"), ("delete", "DELETE"), ("insert", "INSERT")] where (t[flag] as? Bool) == true {
            n.writeTarget = verb
        }
        if let m = t["message"] as? String { n.messages.append(m) }
        if let extra = t["using_index_for_group_by"] as? Bool, extra { n.messages.append("Reads the index once per group") }
        if let m = t["materialized_from_subquery"] as? [String: Any], let qb = m["query_block"] as? [String: Any] {
            var mat = PlanNode(kind: .materialize, children: [block(qb)])
            mat.dependent = (m["dependent"] as? Bool) ?? false
            mat.usingTemporary = (m["using_temporary_table"] as? Bool) ?? false
            mat.table = n.table
            n.children = [mat]
        }
        return n
    }
}
