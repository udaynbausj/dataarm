import Foundation
import Testing
@testable import DataArmCore

struct PlanTests {
    func plan(_ json: String) throws -> QueryPlan { try #require(QueryPlan.parse(json: json)) }
    func tables(_ p: QueryPlan) -> [PlanNode] { p.nodes.filter { $0.kind == .tableAccess } }
    func kinds(_ p: QueryPlan) -> [PlanNodeKind] { p.nodes.map(\.kind) }

    @Test func constLookup() throws {
        let p = try plan(PlanFixtures.const)
        let t = try #require(tables(p).first)
        #expect(t.accessType == .const && t.key == "PRIMARY" && t.table == "orders")
        #expect(p.root.children.first?.id == 1)
        let f = PlanAdvisor.findings(for: p)
        #expect(f.contains { $0.severity == .good && $0.title.contains("Constant lookup") })
    }

    @Test func rangeScan() throws {
        let t = try #require(tables(try plan(PlanFixtures.range)).first)
        #expect(t.accessType == .range && t.key == "idx_orders_customer")
        #expect(t.rowsExamined != nil)
    }

    @Test func fullScanFinding() throws {
        let p = try plan(PlanFixtures.fullscan)
        let t = try #require(tables(p).first)
        #expect(t.accessType == .all && (t.rowsExamined ?? 0) > 200_000)
        let f = try #require(PlanAdvisor.findings(for: p).first)
        #expect(f.severity == .critical && f.title.hasPrefix("Full table scan on `orders`"))
        #expect(f.nodeID == t.id)
        #expect(f.hint.contains("status"))
        #expect(!f.hint.contains("will"))
    }

    @Test func coveringIndex() throws {
        let p = try plan(PlanFixtures.covering)
        #expect(tables(p).first?.usingIndex == true)
        #expect(PlanAdvisor.findings(for: p).contains { $0.title.hasPrefix("Covering index") })
    }

    @Test func joinWithEqRefAndFilesort() throws {
        let p = try plan(PlanFixtures.join)
        let ts = tables(p)
        #expect(ts.count == 3)
        #expect(ts.filter { $0.accessType == .eq_ref }.count == 2)
        #expect(kinds(p).filter { $0 == .nestedLoop }.count == 2)
        #expect(p.root.children.first?.kind == .sort && p.root.children.first?.usingFilesort == true)
        #expect(PlanAdvisor.findings(for: p).contains { $0.title == "Filesort" })
        // Left-deep: the first table is the deepest leaf.
        #expect(ts[0].accessType == .range)
    }

    @Test func joinWithoutIndex() throws {
        let p = try plan(PlanFixtures.noIndexJoin)
        #expect(kinds(p).contains(.hashJoin))
        let f = PlanAdvisor.findings(for: p)
        #expect(f.contains { $0.title.hasPrefix("Join without an index") })
    }

    @Test func groupByTemporaryAndFilesort() throws {
        let p = try plan(PlanFixtures.groupby)
        #expect(kinds(p).starts(with: [.result, .sort, .group, .tableAccess]))
        let titles = PlanAdvisor.findings(for: p).map(\.title)
        #expect(titles.contains("Temporary table for GROUP BY") && titles.contains("Filesort"))
    }

    @Test func orderByIndexHasNoSort() throws {
        let p = try plan(PlanFixtures.orderidx)
        #expect(!kinds(p).contains(.sort))
        #expect(!PlanAdvisor.findings(for: p).contains { $0.title == "Filesort" })
    }

    @Test func derivedTable() throws {
        let p = try plan(PlanFixtures.derived)
        let outer = try #require(tables(p).first { $0.table == "t" })
        #expect(outer.children.first?.kind == .materialize)
        #expect(outer.children.first?.children.first?.kind == .group)
    }

    @Test func dependentSubquery() throws {
        let p = try plan(PlanFixtures.depsub)
        #expect(kinds(p).contains(.materialize))
        // exists() is turned into a materialised semi-join on 8.0; the scan inside is still found.
        #expect(tables(p).contains { $0.accessType == .all && $0.table == "o" })
    }

    @Test func unionResult() throws {
        let p = try plan(PlanFixtures.union)
        let u = try #require(p.nodes.first { $0.kind == .union })
        #expect(u.children.count == 2 && u.usingTemporary)
    }

    @Test func windowFunction() throws {
        let p = try plan(PlanFixtures.window)
        let w = try #require(p.nodes.first { $0.kind == .window })
        #expect(w.usingFilesort && w.messages.first?.contains("row_number") == true)
    }

    @Test func updateAndDeleteTargets() throws {
        let u = try #require(tables(try plan(PlanFixtures.update)).first)
        #expect(u.writeTarget == "UPDATE" && u.accessType == .range)
        let d = try plan(PlanFixtures.delete)
        #expect(!d.nodes.isEmpty)
    }

    @Test func impossibleWhere() throws {
        let p = try plan(PlanFixtures.impossible)
        #expect(p.nodes.contains { $0.kind == .message && $0.messages == ["Impossible WHERE"] })
        _ = try plan(PlanFixtures.insert)
    }

    @Test func analyzeTree() throws {
        let p = try #require(QueryPlan.parse(analyze: PlanFixtures.analyze))
        #expect(p.hasActuals)
        #expect(p.root.children.first?.kind == .sort)
        let loop = try #require(p.nodes.first { $0.kind == .nestedLoop })
        #expect(loop.children.count == 2)
        let lookup = try #require(p.nodes.first { $0.accessType == .const || $0.accessType == .eq_ref })
        #expect(lookup.actual?.loops == 99 && lookup.actual?.rows == 1)
        #expect(lookup.table == "c")
        let range = try #require(p.nodes.first { $0.accessType == .range })
        #expect(range.actual?.rows == 99 && range.actual?.allRowsMs == 0.0296)
        #expect(p.node(0)?.kind == .result)
    }

    @Test func estimateBadlyOff() throws {
        let text = """
        -> Table scan on t  (cost=10 rows=100) (actual time=0.1..5 rows=50000 loops=1)
        """
        let p = try #require(QueryPlan.parse(analyze: text))
        #expect(PlanAdvisor.findings(for: p).contains { $0.title == "Estimate badly off" })
    }

    @Test func garbageNeverCrashes() {
        for s in ["", "{", "[]", "null", "{\"query_block\": 5}", "{\"query_block\": {\"nested_loop\": [1, null, {\"table\": []}]}}",
                  "{\"query_block\": {\"future_key\": {\"x\": 1}}}", "not json", "\u{0}"] {
            _ = QueryPlan.parse(json: s)
            _ = QueryPlan.parse(analyze: s)
        }
        #expect(QueryPlan.parse(json: "not json") == nil)
        #expect(QueryPlan.parse(analyze: "no arrows here") == nil)
    }

    @Test func mariaDBIsUnsupported() throws {
        let p = try #require(QueryPlan.parse(json: #"{"table": {"table_name": "t", "access_type": "ALL", "r_loops": 1}}"#))
        if case .unsupported = p.flavour {} else { Issue.record("expected unsupported") }
    }

    @Test func headline() throws {
        let p = try plan(PlanFixtures.groupby)
        let h = PlanAdvisor.headline(for: p, findings: PlanAdvisor.findings(for: p))
        #expect(h.hasPrefix("Estimated cost 31,015") && h.contains("299,") && h.hasSuffix("warnings"))
    }

    @Test func insertSelect() throws {
        let p = try plan(PlanFixtures.insertSelect)
        let names = p.nodes.compactMap(\.table)
        #expect(names.contains("o") && names.contains("c"))
        #expect(p.nodes.contains { $0.writeTarget == "INSERT" || $0.table == "audit_log" })
    }

    @Test func aliasesResolveFromTheStatement() throws {
        let sql = "INSERT INTO audit_log (happened_at, message) SELECT o.placed_at, c.email FROM orders o JOIN `customers` AS c ON c.id = o.customer_id WHERE o.id < 50"
        let map = PlanAliases.map(in: sql)
        #expect(map["o"] == "orders" && map["c"] == "customers" && map["audit_log"] == "audit_log")
        let resolved = try plan(PlanFixtures.insertSelect).resolvingAliases(statement: sql)
        let o = try #require(resolved.nodes.first { $0.alias == "o" })
        #expect(o.table == "orders")
        // An alias the statement does not explain stays as the server wrote it.
        let unresolved = try plan(PlanFixtures.insertSelect).resolvingAliases(statement: "SELECT 1")
        #expect(unresolved.nodes.contains { $0.table == "o" && $0.alias == nil })
        #expect(PlanAliases.map(in: "SELECT * FROM orders WHERE id = 1 ORDER BY id")["WHERE"] == nil)
    }

    @Test func numbersUseFixedGrouping() {
        #expect(PlanAdvisor.compact(198_211) == "198,211")
        #expect(PlanAdvisor.compact(999) == "999")
        #expect(PlanAdvisor.compact(12_500_000) == "12.5M")
    }

    @Test func referenceRangeFindsTheTableToken() {
        let sql = "SELECT 1 FROM orders o JOIN customers c ON c.id = o.customer_id JOIN products WHERE 1"
        let ns = sql as NSString
        #expect(ns.substring(with: PlanAliases.referenceRange(of: "o", in: sql)!) == "orders o")
        #expect(ns.substring(with: PlanAliases.referenceRange(of: "c", in: sql)!) == "customers c")
        #expect(ns.substring(with: PlanAliases.referenceRange(of: "products", in: sql)!) == "products")
        #expect(PlanAliases.referenceRange(of: "nope", in: sql) == nil)
    }
}
