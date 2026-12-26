import Foundation

extension QueryPlan {
    /// Reads `EXPLAIN ANALYZE` (8.0.18+, tree text). Lines start with `-> ` and nest by four spaces.
    public static func parse(analyze text: String) -> QueryPlan? {
        var stack: [(depth: Int, node: PlanNode)] = []
        var roots: [PlanNode] = []

        func close(to depth: Int) {
            while let last = stack.last, last.depth >= depth {
                stack.removeLast()
                if !stack.isEmpty { stack[stack.count - 1].node.children.append(last.node) }
                else { roots.append(last.node) }
            }
        }

        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(raw)
            guard let arrow = line.range(of: "-> ") else { continue }
            let indent = line.distance(from: line.startIndex, to: arrow.lowerBound)
            let body = String(line[arrow.upperBound...]).trimmingCharacters(in: .whitespaces)
            close(to: indent)
            stack.append((indent, analyzeNode(body)))
        }
        close(to: 0)
        guard let first = roots.first else { return nil }
        var root = PlanNode(kind: .result, children: [first])
        root.queryCost = first.queryCost
        number(&root)
        return QueryPlan(root: root, queryCost: root.queryCost, flavour: .mysql, hasActuals: true)
    }

    /// One line of the tree.
    static func analyzeNode(_ body: String) -> PlanNode {
        // "<text>  (cost=.. rows=..) (actual time=a..b rows=n loops=m)"
        var head = body
        var costPart = "", actualPart = ""
        if let r = body.range(of: "  (cost=") ?? body.range(of: " (cost=") {
            head = String(body[..<r.lowerBound])
            let rest = String(body[r.lowerBound...])
            if let a = rest.range(of: "(actual time=") {
                costPart = String(rest[..<a.lowerBound])
                actualPart = String(rest[a.lowerBound...])
            } else { costPart = rest }
        } else if let a = body.range(of: "(actual time=") {
            head = String(body[..<a.lowerBound]).trimmingCharacters(in: .whitespaces)
            actualPart = String(body[a.lowerBound...])
        }
        var node = classify(head)
        node.label = body
        if let c = number(after: "cost=", in: costPart) { node.queryCost = c; node.prefixCost = c }
        if let r = number(after: "rows=", in: costPart) { node.rowsProduced = r; node.rowsExamined = r }
        if actualPart.contains("never executed") {
            node.actual = PlanActual(firstRowMs: nil, allRowsMs: nil, rows: 0, loops: 0)
        } else if !actualPart.isEmpty {
            var a = PlanActual()
            if let r = actualPart.range(of: "time=") {
                let t = actualPart[r.upperBound...].prefix { "0123456789.e-+".contains($0) || $0 == "." }
                let nums = String(actualPart[r.upperBound...].prefix { !$0.isWhitespace }).components(separatedBy: "..")
                _ = t
                a.firstRowMs = nums.first.flatMap(Double.init)
                a.allRowsMs = nums.count > 1 ? Double(nums[1]) : a.firstRowMs
            }
            a.rows = number(after: "rows=", in: actualPart)
            a.loops = number(after: "loops=", in: actualPart)
            node.actual = a
        }
        return node
    }

    private static func number(after key: String, in text: String) -> Double? {
        guard let r = text.range(of: key) else { return nil }
        let s = text[r.upperBound...].prefix { !$0.isWhitespace && $0 != ")" }
        return Double(s)
    }

    private static func classify(_ head: String) -> PlanNode {
        let lower = head.lowercased()
        func table() -> String? {
            guard let r = head.range(of: " on ") else { return nil }
            return String(head[r.upperBound...].prefix { !$0.isWhitespace })
        }
        func key() -> String? {
            guard let r = head.range(of: " using ") else { return nil }
            return String(head[r.upperBound...].prefix { !$0.isWhitespace })
        }
        func access(_ type: AccessType) -> PlanNode {
            var n = PlanNode(kind: .tableAccess)
            n.accessType = type
            n.table = table()
            n.key = type == .all ? nil : key()
            n.usingIndex = lower.contains("covering index")
            n.backwardScan = lower.contains("reverse")
            n.condition = head.range(of: " over ").map { String(head[$0.upperBound...]) }
            return n
        }
        if lower.hasPrefix("nested loop") { return PlanNode(kind: .nestedLoop) }
        if lower.contains("hash join") { return PlanNode(kind: .hashJoin) }
        if lower.hasPrefix("sort") {
            var n = PlanNode(kind: .sort); n.usingFilesort = true; n.condition = String(head.dropFirst(5)); return n
        }
        if lower.hasPrefix("aggregate") || lower.hasPrefix("group") {
            var n = PlanNode(kind: .group); n.usingTemporary = lower.contains("temporary"); return n
        }
        if lower.hasPrefix("table scan") { return access(.all) }
        if lower.hasPrefix("covering index scan") || lower.hasPrefix("index scan") { return access(.index) }
        if lower.contains("index range scan") { return access(.range) }
        if lower.hasPrefix("single-row") { return access(lower.contains("primary") ? .const : .eq_ref) }
        if lower.contains("index lookup") { return access(.ref) }
        if lower.hasPrefix("filter:") {
            var n = PlanNode(kind: .filter); n.condition = String(head.dropFirst(7)).trimmingCharacters(in: .whitespaces); return n
        }
        if lower.hasPrefix("materialize") { return PlanNode(kind: .materialize) }
        if lower.hasPrefix("union") { return PlanNode(kind: .union) }
        if lower.hasPrefix("window") { return PlanNode(kind: .window) }
        if lower.hasPrefix("remove duplicate") || lower.hasPrefix("table scan on <temporary>") { return PlanNode(kind: .distinct) }
        if lower.hasPrefix("zero rows") || lower.contains("no matching row") || lower.hasPrefix("rows fetched before") {
            var n = PlanNode(kind: .message); n.messages = [head]; return n
        }
        return PlanNode(kind: .other)
    }
}
