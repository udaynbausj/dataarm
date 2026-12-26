import Foundation

public enum FindingSeverity: Int, Sendable, Comparable {
    case good = 0, info, warning, critical
    public static func < (a: FindingSeverity, b: FindingSeverity) -> Bool { a.rawValue < b.rawValue }
}

public struct PlanFinding: Sendable, Equatable, Identifiable {
    public var id: Int { nodeID * 100 + kindCode }
    public var severity: FindingSeverity
    public var title: String
    public var hint: String
    public var nodeID: Int
    fileprivate var kindCode = 0
}

/// Plain-language reading of a plan. The hints say "consider"; none promises a fix.
public enum PlanAdvisor {
    public static let fullScanWarnRows = 1_000.0
    public static let fullScanCriticalRows = 50_000.0
    public static let filesortWarnRows = 10_000.0
    public static let lowSelectivityPercent = 10.0
    public static let lowSelectivityMinRows = 1_000.0
    public static let misEstimateFactor = 10.0
    public static let misEstimateMinRows = 100.0

    public static func findings(for plan: QueryPlan) -> [PlanFinding] {
        var out: [PlanFinding] = []
        func add(_ s: FindingSeverity, _ t: String, _ h: String, _ n: PlanNode, _ code: Int) {
            var f = PlanFinding(severity: s, title: t, hint: h, nodeID: n.id)
            f.kindCode = code
            out.append(f)
        }
        for n in plan.nodes {
            let tbl = n.table.map { "`\($0)`" } ?? "the table"
            switch n.kind {
            case .tableAccess:
                let rows = n.rowsExamined ?? 0
                if n.accessType == .all, rows >= fullScanWarnRows {
                    let cols = columns(in: n.condition)
                    let why = cols.isEmpty
                        ? "No condition on this table could use an index."
                        : "No index was usable for \(n.condition.map { shorten($0) } ?? "the condition"); consider an index on (\(cols.joined(separator: ", ")))."
                    add(rows >= fullScanCriticalRows ? .critical : .warning,
                        "Full table scan on \(tbl) (~\(compact(rows)) rows)", why, n, 1)
                }
                if n.accessType == .all, !n.possibleKeys.isEmpty, n.key == nil, rows >= fullScanWarnRows {
                    add(.warning, "Index not used on \(tbl) though available",
                        "MySQL could use \(n.possibleKeys.map { "`\($0)`" }.joined(separator: ", ")) but chose a scan, usually because many rows match or the statistics are off.", n, 2)
                }
                if let f = n.filtered, f < lowSelectivityPercent, rows >= lowSelectivityMinRows {
                    add(.info, "Low selectivity on \(tbl)",
                        "Reads ~\(compact(rows)) rows and keeps \(String(format: "%.1f", f))%. Consider a more selective index for the condition.", n, 3)
                }
                if let b = n.joinBuffer, n.accessType == .all || n.accessType == .index, rows >= fullScanWarnRows || b.lowercased().contains("hash") {
                    add(.warning, "Join without an index on \(tbl)",
                        "The join reads \(tbl) with a join buffer (\(b)). Consider an index on the join columns\(joinColumnsHint(n)).", n, 4)
                }
                if n.usingIndex, n.accessType != nil {
                    add(.good, "Covering index on \(tbl)", "Answered from index `\(n.key ?? "")` alone; the table rows are not read.", n, 5)
                }
                if n.accessType == .eq_ref || n.accessType == .const || n.accessType == .system {
                    add(.good, "\(n.accessType == .eq_ref ? "Unique lookup" : "Constant lookup") on \(tbl)",
                        "At most one row per lookup using `\(n.key ?? "index")`.", n, 6)
                }
            case .sort:
                if n.usingFilesort || plan.hasActuals {
                    let rows = n.children.first?.rowsOut ?? 0
                    add(rows >= filesortWarnRows ? .warning : .info, "Filesort",
                        "Sorts ~\(compact(rows)) rows in memory or on disk. An index on the ORDER BY columns can avoid the sort.", n, 7)
                }
            case .group:
                if n.usingTemporary { add(.warning, "Temporary table for GROUP BY", "Groups through a temporary table. An index on the GROUP BY columns can avoid it.", n, 8) }
            case .distinct:
                if n.usingTemporary { add(.warning, "Temporary table for DISTINCT", "Removes duplicates through a temporary table. An index covering the selected columns can avoid it.", n, 9) }
            case .subquery:
                if n.dependent && n.cacheable == false || n.dependent {
                    add(.warning, "Dependent subquery runs once per outer row", "The subquery depends on the outer query, so it can run for each outer row. Consider rewriting it as a join.", n, 10)
                }
            default: break
            }
            if plan.hasActuals, let est = n.rowsProduced, let act = n.actual?.rows, let loops = n.actual?.loops, loops > 0,
               max(est, act) >= misEstimateMinRows {
                let a = act, e = max(est, 0.0001)
                if a >= e * misEstimateFactor || a * misEstimateFactor <= e {
                    add(.warning, "Estimate badly off", "Planned \(compact(est)) rows, got \(compact(a)) per loop. The statistics may be stale; consider ANALYZE TABLE\(n.table.map { " `\($0)`" } ?? "").", n, 11)
                }
            }
        }
        return out.sorted { ($0.severity, -$0.nodeID) > ($1.severity, -$1.nodeID) }
    }

    /// "Estimated cost 31,204 · examines ~299K rows · 2 warnings"
    public static func headline(for plan: QueryPlan, findings: [PlanFinding]) -> String {
        var parts: [String] = []
        if let c = plan.queryCost { parts.append("Estimated cost \(grouped(c))") }
        let rows = plan.totalRowsExamined
        if rows > 0 { parts.append("examines ~\(compact(rows)) rows") }
        let w = findings.filter { $0.severity >= .warning }.count
        parts.append(w == 0 ? "no warnings" : "\(w) warning\(w == 1 ? "" : "s")")
        return parts.joined(separator: " · ")
    }

    // MARK: Helpers

    /// Row counts and costs: `198,211`. The grouping is fixed (en_US) so a plan reads the same on every Mac.
    public static func compact(_ v: Double) -> String {
        if v >= 10_000_000 { return String(format: "%.1fM", v / 1_000_000).replacingOccurrences(of: ".0M", with: "M") }
        if v >= 1_000 { return grouped(v) }
        return v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
    }

    static func grouped(_ v: Double) -> String {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "en_US")
        f.numberStyle = .decimal
        f.usesGroupingSeparator = true
        f.groupingSeparator = ","
        f.decimalSeparator = "."
        f.maximumFractionDigits = 0
        return f.string(from: NSNumber(value: v)) ?? String(Int(v))
    }

    private static func shorten(_ s: String) -> String { s.replacingOccurrences(of: "`dataarm_shop`.", with: "").count > 60 ? String(s.prefix(60)) + "…" : s }

    /// Column names from a condition like (`db`.`orders`.`status` = 'PAID'), in order of first appearance.
    static func columns(in condition: String?) -> [String] {
        guard let c = condition else { return [] }
        var seen: [String] = []
        // `a`.`b`.`col` or `t`.`col`: the last backtick-quoted piece of each dotted chain.
        let pattern = #"(?:`[^`]+`\.)+`([^`]+)`"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = c as NSString
        for m in re.matches(in: c, range: NSRange(location: 0, length: ns.length)) {
            let col = ns.substring(with: m.range(at: 1))
            if !seen.contains(col) { seen.append(col) }
        }
        return seen
    }

    private static func joinColumnsHint(_ n: PlanNode) -> String {
        let cols = columns(in: n.condition)
        return cols.isEmpty ? "" : " (\(cols.joined(separator: ", ")))"
    }
}
