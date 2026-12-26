import Foundation

/// Finds out which real table each name in a statement stands for, so a plan that says `o` can show `orders`.
public enum PlanAliases {
    private static let notAlias: Set<String> = ["WHERE", "JOIN", "INNER", "LEFT", "RIGHT", "CROSS", "OUTER", "NATURAL", "STRAIGHT_JOIN", "ON", "USING",
                                                "SET", "GROUP", "ORDER", "LIMIT", "HAVING", "UNION", "FOR", "LOCK", "VALUES", "SELECT", "PARTITION",
                                                "USE", "IGNORE", "FORCE", "WINDOW", "INTO", "AS", "FROM"]

    /// Name used in the statement (alias, or the table itself) to the real table name.
    public static func map(in sql: String) -> [String: String] {
        let name = #"(?:`[^`]+`|[A-Za-z_][A-Za-z0-9_$]*)"#
        let pattern = "\\b(?:FROM|JOIN|UPDATE|INTO)\\s+(?:(" + name + ")\\s*\\.\\s*)?(" + name + ")(?:\\s+(?:AS\\s+)?(" + name + "))?"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [:] }
        let ns = sql as NSString
        func clean(_ s: String) -> String { s.hasPrefix("`") ? String(s.dropFirst().dropLast()) : s }
        var out: [String: String] = [:]
        for m in re.matches(in: sql, range: NSRange(location: 0, length: ns.length)) {
            let table = clean(ns.substring(with: m.range(at: 2)))
            if notAlias.contains(table.uppercased()) || table.uppercased() == "SELECT" { continue }
            out[table] = table
            if m.range(at: 3).location != NSNotFound {
                let raw = ns.substring(with: m.range(at: 3))
                let alias = clean(raw)
                if !raw.hasPrefix("`"), notAlias.contains(alias.uppercased()) { continue }
                out[alias] = table
            }
        }
        return out
    }
}

extension PlanAliases {
    /// Where the statement introduces `name` (an alias, or a table that has none): the table token with its alias.
    public static func referenceRange(of name: String, in sql: String) -> NSRange? {
        let ident = #"(?:`[^`]+`|[A-Za-z_][A-Za-z0-9_$]*)"#
        let pattern = "\\b(?:FROM|JOIN|UPDATE|INTO)\\s+((?:" + ident + "\\s*\\.\\s*)?(" + ident + ")(?:\\s+(?:AS\\s+)?(" + ident + "))?)"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = sql as NSString
        func clean(_ s: String) -> String { s.hasPrefix("`") ? String(s.dropFirst().dropLast()) : s }
        var tableOnly: NSRange?
        for m in re.matches(in: sql, range: NSRange(location: 0, length: ns.length)) {
            let table = clean(ns.substring(with: m.range(at: 2)))
            if notAlias.contains(table.uppercased()) { continue }
            var alias: String?
            var full = m.range(at: 1)
            if m.range(at: 3).location != NSNotFound {
                let raw = ns.substring(with: m.range(at: 3))
                if raw.hasPrefix("`") || !notAlias.contains(raw.uppercased()) { alias = clean(raw) } else { full = NSRange(location: full.location, length: m.range(at: 2).upperBound - full.location) }
            }
            if alias == name { return full }
            if alias == nil, table == name, tableOnly == nil { tableOnly = full }
        }
        return tableOnly
    }
}

extension QueryPlan {
    /// Replaces alias names with the real table and keeps the alias in `alias`. Names it cannot resolve stay as they are.
    public func resolvingAliases(statement sql: String) -> QueryPlan {
        let map = PlanAliases.map(in: sql)
        guard !map.isEmpty else { return self }
        func fix(_ n: PlanNode) -> PlanNode {
            var n = n
            n.children = n.children.map(fix)
            if let t = n.table, let real = map[t], real != t { n.alias = t; n.table = real }
            return n
        }
        var copy = self
        copy.root = fix(root)
        return copy
    }
}
