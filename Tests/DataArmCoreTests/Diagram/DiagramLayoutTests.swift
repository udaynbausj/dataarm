import CoreGraphics
import Foundation
import Testing
@testable import DataArmCore

/// Small repeatable random numbers, so graphs are the same on every run.
struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state ^ (state >> 29)
    }
}

enum DiagramFixtures {
    static func graph(tables n: Int, seed: UInt64 = 7, cycles: Bool = false)
        -> (sizes: [String: CGSize], tables: [String: DiagramTable], relations: [DiagramRelation]) {
        var rng = SeededRandom(state: seed)
        var sizes: [String: CGSize] = [:]
        var tables: [String: DiagramTable] = [:]
        var relations: [DiagramRelation] = []
        for i in 0..<n {
            let name = "t\(i)"
            let cols = Int.random(in: 3...20, using: &rng)
            var columns = [DiagramColumn(name: "id", type: "bigint", isPrimaryKey: true, isIndexed: true, isNullable: false)]
            for c in 1..<cols { columns.append(DiagramColumn(name: "c\(c)", type: "int")) }
            let t = DiagramTable(name: name, columns: columns)
            tables[name] = t
            sizes[name] = CGSize(width: CGFloat(Int.random(in: 180...320, using: &rng)),
                                 height: DiagramBox.height(of: t, mode: .all))
            // Mostly point at an earlier table (a tree-ish graph); about a fifth stay unconnected.
            let connected = Int.random(in: 0..<5, using: &rng) != 0
            if i > 0 && connected {
                let to = cycles ? Int.random(in: 0..<n, using: &rng) : Int.random(in: 0..<i, using: &rng)
                if to != i {
                    relations.append(DiagramRelation(constraint: "fk_\(i)", fromTable: name, fromColumns: ["c1"],
                                                     toTable: "t\(to)", toColumns: ["id"]))
                }
            }
        }
        return (sizes, tables, relations)
    }
}

@Suite struct DiagramLayoutTests {
    private func assertSound(_ sizes: [String: CGSize], _ result: DiagramLayout.Result) {
        #expect(result.positions.count == sizes.count)
        let rects = sizes.keys.sorted().map { CGRect(origin: result.positions[$0]!, size: sizes[$0]!) }
        // Sort by x so the overlap check stays quick for 500 boxes.
        let sorted = rects.sorted { $0.minX < $1.minX }
        var overlaps = 0
        for i in sorted.indices {
            for j in (i + 1)..<max(sorted.count, i + 1) {
                if sorted[j].minX >= sorted[i].maxX { break }
                if sorted[i].intersects(sorted[j]) { overlaps += 1 }
            }
        }
        #expect(overlaps == 0)
        #expect(rects.allSatisfy { result.bounds.contains($0) })
    }

    @Test func noOverlapsAndEverythingInsideBounds() {
        for seed in [1, 2, 3] as [UInt64] {
            let g = DiagramFixtures.graph(tables: 80, seed: seed)
            assertSound(g.sizes, DiagramLayout.layout(sizes: g.sizes, relations: g.relations))
        }
    }

    @Test func referencedTablesSitLeftOfReferencingOnes() {
        let g = DiagramFixtures.graph(tables: 120, seed: 4)
        let r = DiagramLayout.layout(sizes: g.sizes, relations: g.relations)
        for rel in g.relations {
            let from = rel.fromTable, to = rel.toTable
            guard let lf = r.layers[from], let lt = r.layers[to] else { continue }
            #expect(lt < lf, "\(from) → \(to)")
            #expect(r.positions[to]!.x + g.sizes[to]!.width <= r.positions[from]!.x)
        }
    }

    @Test func cyclesAreBrokenAndStillLayOut() {
        let g = DiagramFixtures.graph(tables: 80, seed: 5, cycles: true)
        let r = DiagramLayout.layout(sizes: g.sizes, relations: g.relations)
        assertSound(g.sizes, r)
        for rel in g.relations where rel.fromTable != rel.toTable {
            guard let lf = r.layers[rel.fromTable], let lt = r.layers[rel.toTable] else { continue }
            let broken = r.brokenEdges.contains(.init(from: rel.fromTable, to: rel.toTable))
            #expect(broken ? lt >= lf : lt < lf)
        }
    }

    @Test func threeTableCycleBreaksExactlyOneEdge() {
        let sizes = Dictionary(uniqueKeysWithValues: ["a", "b", "c"].map { ($0, CGSize(width: 100, height: 50)) })
        func rel(_ f: String, _ t: String) -> DiagramRelation {
            DiagramRelation(constraint: f + t, fromTable: f, fromColumns: ["i"], toTable: t, toColumns: ["i"])
        }
        let r = DiagramLayout.layout(sizes: sizes, relations: [rel("a", "b"), rel("b", "c"), rel("c", "a")])
        assertSound(sizes, r)
        #expect(r.brokenEdges.count == 1)
    }

    @Test func twoTableCycle() {
        let sizes = ["a": CGSize(width: 100, height: 50), "b": CGSize(width: 100, height: 50)]
        let rels = [DiagramRelation(constraint: "x", fromTable: "a", fromColumns: ["i"], toTable: "b", toColumns: ["i"]),
                    DiagramRelation(constraint: "y", fromTable: "b", fromColumns: ["i"], toTable: "a", toColumns: ["i"])]
        let r = DiagramLayout.layout(sizes: sizes, relations: rels)
        assertSound(sizes, r)
        #expect(r.brokenEdges.count == 1)
    }

    @Test func sameInputGivesSameOutput() {
        let g = DiagramFixtures.graph(tables: 150, seed: 9, cycles: true)
        let a = DiagramLayout.layout(sizes: g.sizes, relations: g.relations)
        let b = DiagramLayout.layout(sizes: g.sizes, relations: g.relations)
        #expect(a.positions == b.positions)
        #expect(a.bounds == b.bounds)
    }

    @Test func unrelatedTablesAreGatheredBelowTheRest() {
        let g = DiagramFixtures.graph(tables: 100, seed: 11)
        let r = DiagramLayout.layout(sizes: g.sizes, relations: g.relations)
        let connected = Set(g.relations.flatMap { [$0.fromTable, $0.toTable] })
        let loose = g.sizes.keys.filter { !connected.contains($0) }
        #expect(!loose.isEmpty)
        let lowestConnected = connected.map { r.positions[$0]!.y + g.sizes[$0]!.height }.max()!
        #expect(loose.allSatisfy { r.positions[$0]!.y >= lowestConnected })
    }

    @Test func fiveHundredBoxesLayOutQuickly() {
        let g = DiagramFixtures.graph(tables: 500, seed: 3)
        let start = ContinuousClock.now
        let r = DiagramLayout.layout(sizes: g.sizes, relations: g.relations)
        let took = ContinuousClock.now - start
        print("layout of 500 boxes: \(took)")
        assertSound(g.sizes, r)
        #expect(took < .seconds(1))
    }

    @Test func newTablesGoNextToTheirNeighbourAndKeepOldOnesPut() {
        let g = DiagramFixtures.graph(tables: 40, seed: 6)
        let base = DiagramLayout.layout(sizes: g.sizes, relations: g.relations)
        var sizes = g.sizes
        sizes["fresh"] = CGSize(width: 200, height: 120)
        var rels = g.relations
        rels.append(DiagramRelation(constraint: "f", fromTable: "fresh", fromColumns: ["c1"], toTable: "t0", toColumns: ["id"]))
        let r = DiagramLayout.place(sizes: sizes, relations: rels, fixed: base.positions)
        for (n, p) in base.positions { #expect(r.positions[n] == p) }
        assertSound(sizes, r)
        let near = hypot(r.positions["fresh"]!.x - base.positions["t0"]!.x, r.positions["fresh"]!.y - base.positions["t0"]!.y)
        #expect(near < 600)
    }
}

@Suite struct DiagramRoutingTests {
    private func table(_ name: String, _ cols: [String]) -> DiagramTable {
        DiagramTable(name: name, columns: cols.enumerated().map { DiagramColumn(name: $1, type: "int", isPrimaryKey: $0 == 0) })
    }

    @Test func routeStartsAtTheForeignKeyRowAndEndsAtTheKeyRow() {
        let p = table("p", ["id", "x"]), c = table("c", ["id", "p_id"])
        let boxes = ["p": CGRect(x: 0, y: 0, width: 200, height: 100), "c": CGRect(x: 400, y: 60, width: 200, height: 100)]
        let rel = DiagramRelation(constraint: "fk", fromTable: "c", fromColumns: ["p_id"], toTable: "p", toColumns: ["id"])
        let routes = DiagramRouter.route(relations: [rel], boxes: boxes, tables: ["p": p, "c": c], mode: .all)
        let r = routes[0]!
        #expect(r.fromSide == .left && r.toSide == .right)
        #expect(r.points.first!.x == 400 && r.points.last!.x == 200)
        #expect(r.points.first!.y == 60 + DiagramBox.rowCenterY(of: "p_id", in: c, mode: .all))
        #expect(r.points.last!.y == 0 + DiagramBox.rowCenterY(of: "id", in: p, mode: .all))
        for i in 1..<r.points.count {   // only horizontal and vertical segments
            #expect(r.points[i].x == r.points[i - 1].x || r.points[i].y == r.points[i - 1].y)
        }
        #expect(r.distance(to: r.points[1]) == 0)
        #expect(r.path().boundingBoxOfPath.width > 0)
    }

    @Test func selfReferenceLoopsOnTheRight() {
        let t = table("t", ["id", "parent_id"])
        let box = CGRect(x: 10, y: 10, width: 200, height: 100)
        let rel = DiagramRelation(constraint: "s", fromTable: "t", fromColumns: ["parent_id"], toTable: "t", toColumns: ["id"])
        let r = DiagramRouter.route(relations: [rel], boxes: ["t": box], tables: ["t": t], mode: .all)[0]!
        #expect(r.points.count == 4 && r.fromSide == .right && r.toSide == .right)
        #expect(r.points[1].x > box.maxX)
    }

    @Test func parallelRelationsGetDifferentLanes() {
        let p = table("p", ["id", "a", "b"]), c = table("c", ["id", "x", "y"])  // rows: a, b | x, y
        let boxes = ["p": CGRect(x: 0, y: 0, width: 200, height: 100), "c": CGRect(x: 400, y: 0, width: 200, height: 100)]
        let rels = [DiagramRelation(constraint: "1", fromTable: "c", fromColumns: ["x"], toTable: "p", toColumns: ["b"]),
                    DiagramRelation(constraint: "2", fromTable: "c", fromColumns: ["y"], toTable: "p", toColumns: ["a"])]
        let routes = DiagramRouter.route(relations: rels, boxes: boxes, tables: ["p": p, "c": c], mode: .all)
        #expect(routes[0]!.points[1].x != routes[1]!.points[1].x)
    }

    @Test func relationsToHiddenTablesAreNotRouted() {
        let rel = DiagramRelation(constraint: "fk", fromTable: "c", fromColumns: ["p_id"], toTable: "gone", toColumns: ["id"])
        let routes = DiagramRouter.route(relations: [rel], boxes: ["c": .zero], tables: [:], mode: .all)
        #expect(routes.isEmpty)
    }
}

@Suite struct DiagramModelTests {
    @Test func assemblyMarksKeysAndJoinsCompositeForeignKeys() {
        let tables = [TableSummary(database: "d", name: "a", kind: .table), TableSummary(database: "d", name: "b", kind: .view)]
        let cols = [DiagramColumnRow(table: "a", column: "id", type: "int", nullable: false, comment: ""),
                    DiagramColumnRow(table: "a", column: "k1", type: "int", nullable: true, comment: "c"),
                    DiagramColumnRow(table: "a", column: "k2", type: "int", nullable: true, comment: ""),
                    DiagramColumnRow(table: "b", column: "x", type: "int", nullable: true, comment: "")]
        let idx = [DiagramIndexRow(table: "a", column: "id", isPrimary: true), DiagramIndexRow(table: "a", column: "k1", isPrimary: false)]
        let fks = [DiagramForeignKeyRow(constraint: "f", table: "a", column: "k1", referencedSchema: "d", referencedTable: "b",
                                        referencedColumn: "x", onDelete: "CASCADE", onUpdate: "NO ACTION"),
                   DiagramForeignKeyRow(constraint: "f", table: "a", column: "k2", referencedSchema: "d", referencedTable: "b",
                                        referencedColumn: "y", onDelete: "CASCADE", onUpdate: "NO ACTION"),
                   DiagramForeignKeyRow(constraint: "other", table: "a", column: "id", referencedSchema: "elsewhere",
                                        referencedTable: "z", referencedColumn: "id", onDelete: "", onUpdate: "")]
        let m = DiagramModel.assemble(database: "d", tables: tables, columns: cols, indexes: idx, foreignKeys: fks)
        #expect(m.relations.count == 1)
        #expect(m.relations[0].fromColumns == ["k1", "k2"] && m.relations[0].toColumns == ["x", "y"])
        #expect(m.relations[0].summary == "a.k1, k2 → b.x, y · ON DELETE CASCADE")
        let a = m.table(named: "a")!
        #expect(a.columns.map(\.isPrimaryKey) == [true, false, false])
        #expect(a.columns.map(\.isForeignKey) == [false, true, true])
        #expect(a.columns.map(\.isIndexed) == [true, true, false])
        #expect(m.table(named: "b")?.kind == .view)
        #expect(m.neighbourhood(of: "a").tables.count == 2)
    }

    @Test func boxRowsPutKeysLast() {
        let t = DiagramTable(name: "t", columns: [DiagramColumn(name: "id", type: "int", isPrimaryKey: true),
                                                  DiagramColumn(name: "a", type: "int"),
                                                  DiagramColumn(name: "f", type: "int", isForeignKey: true)])
        #expect(DiagramBox.rows(of: t, mode: .all).data.map(\.name) == ["a", "f"])
        #expect(DiagramBox.rows(of: t, mode: .keysOnly).data.map(\.name) == ["f"])
        #expect(DiagramBox.rows(of: t, mode: .none).all.isEmpty)
        #expect(DiagramBox.rowCenterY(of: "id", in: t, mode: .all) > DiagramBox.rowCenterY(of: "f", in: t, mode: .all))
    }

    @Test func savedStateRoundTrips() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-diagram-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DiagramStateStore(directory: dir)
        let id = UUID()
        var s = DiagramSavedState()
        s.positions["a"] = .init(x: 1, y: 2)
        s.hidden = ["b"]
        s.columnMode = .keysOnly
        store.save(s, connection: id, database: "we/ird db")
        #expect(store.load(connection: id, database: "we/ird db") == s)
        #expect(store.load(connection: id, database: "other") == DiagramSavedState())
    }
}

@Suite(.enabled(if: TestDB.available)) struct DiagramLoaderTests {
    @Test func loadsShopWithItsTwoForeignKeys() async throws {
        let session = try await TestDB.session()
        defer { Task { await session.close() } }
        let m = try await DiagramModel.load(session: session, database: "dataarm_shop")
        let fks = m.relations.filter { $0.fromTable == "orders" }
        #expect(fks.count == 2)
        let byName = Dictionary(uniqueKeysWithValues: fks.map { ($0.constraint, $0) })
        #expect(byName["fk_orders_customer"]?.toTable == "customers")
        #expect(byName["fk_orders_customer"]?.onDelete == "CASCADE")
        #expect(byName["fk_orders_product"]?.toTable == "products")
        let orders = m.table(named: "orders")!
        #expect(orders.columns.first { $0.name == "id" }?.isPrimaryKey == true)
        #expect(orders.columns.first { $0.name == "customer_id" }?.isForeignKey == true)
        #expect(orders.columns.first { $0.name == "customer_id" }?.isIndexed == true)
        let tags = m.table(named: "order_tags")!
        #expect(tags.columns.filter(\.isPrimaryKey).count == 2)
        #expect(m.table(named: "audit_log")!.columns.allSatisfy { !$0.isPrimaryKey })
        #expect(m.table(named: "paid_orders")?.kind == .view)
        #expect(m.table(named: "paid_orders")!.columns.count == 5)
    }

    @Test func emptyDatabaseGivesEmptyModel() async throws {
        let session = try await TestDB.session()
        defer { Task { await session.close() } }
        let m = try await DiagramModel.load(session: session, database: "dataarm_empty")
        #expect(m.tables.isEmpty && m.relations.isEmpty)
    }

    @Test func fiveHundredTablesLoadInOneGo() async throws {
        let session = try await TestDB.session(database: nil)
        let db = "dataarm_diag_\(UUID().uuidString.prefix(8).lowercased())"
        do {
            _ = try await session.runTestWrite("CREATE DATABASE `\(db)`")
            // 500 tables x 20 columns = 10,000 columns, each pointing at the table before it.
            for chunk in stride(from: 0, to: 500, by: 25) {
                var sql = ""
                for i in chunk..<(chunk + 25) {
                    let cols = (1..<20).map { "c\($0) INT NULL" }.joined(separator: ", ")
                    let fk = i == 0 ? "" : ", prev_id BIGINT UNSIGNED NULL, KEY (prev_id), FOREIGN KEY (prev_id) REFERENCES t\(i - 1)(id)"
                    sql = "CREATE TABLE `\(db)`.t\(i) (id BIGINT UNSIGNED PRIMARY KEY, \(cols)\(fk))"
                    _ = try await session.runTestWrite(sql)
                }
            }
            let start = ContinuousClock.now
            let m = try await DiagramModel.load(session: session, database: db)
            let took = ContinuousClock.now - start
            print("diagram load of 500 tables / \(m.tables.reduce(0) { $0 + $1.columns.count }) columns: \(took)")
            #expect(m.tables.count == 500)
            #expect(m.relations.count == 499)
            #expect(took < .seconds(10))
            _ = try await session.runTestWrite("DROP DATABASE `\(db)`")
            await session.close()
        } catch {
            _ = try? await session.runTestWrite("DROP DATABASE IF EXISTS `\(db)`")
            await session.close()
            throw error
        }
    }
}
