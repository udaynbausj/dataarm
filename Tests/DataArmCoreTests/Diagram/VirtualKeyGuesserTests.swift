import Foundation
import Testing
@testable import DataArmCore

private func tbl(_ name: String, _ cols: [(String, String)], pk: String? = "id", comments: [String: String] = [:],
                 kind: TableKind = .table) -> DiagramTable {
    DiagramTable(name: name, kind: kind, columns: cols.map { c in
        DiagramColumn(name: c.0, type: c.1, comment: comments[c.0] ?? "", isPrimaryKey: c.0 == pk, isIndexed: c.0 == pk, isNullable: c.0 != pk)
    })
}

private func model(_ tables: [DiagramTable], db: String = "shop", fks: [DiagramRelation] = []) -> DiagramModel {
    DiagramModel(database: db, tables: tables, relations: fks)
}

private func one(_ t: [DiagramTable], db: String = "shop") -> GuessedRelation? {
    VirtualKeyGuesser.guess(model: model(t, db: db)).first
}

@Suite struct VirtualKeyGuesserTests {
    static let bigint = "bigint unsigned"

    /// (child column, child type, parent table, parent pk, parent type) -> expected confidence or nil
    struct Case: Sendable { var column: String; var type: String; var parent: String; var pk: String; var pkType: String; var expect: VirtualConfidence?; var note: String }
    static let cases: [Case] = [
        .init(column: "order_id", type: "bigint unsigned", parent: "order", pk: "id", pkType: "bigint unsigned", expect: .high, note: "plain"),
        .init(column: "order_id", type: "bigint(20)", parent: "orders", pk: "id", pkType: "bigint", expect: .high, note: "plural table, display width"),
        .init(column: "orderId", type: "int", parent: "order", pk: "id", pkType: "int", expect: .high, note: "camel"),
        .init(column: "order_ID", type: "int", parent: "order", pk: "id", pkType: "int", expect: .high, note: "upper"),
        .init(column: "id_order", type: "int", parent: "order", pk: "id", pkType: "int", expect: .high, note: "id_ prefix"),
        .init(column: "fk_order", type: "int", parent: "order", pk: "id", pkType: "int", expect: .high, note: "fk_ prefix"),
        .init(column: "category_id", type: "int", parent: "categories", pk: "id", pkType: "int", expect: .high, note: "ies"),
        .init(column: "status_id", type: "int", parent: "statuses", pk: "id", pkType: "int", expect: .high, note: "ses"),
        .init(column: "status_id", type: "int", parent: "status", pk: "id", pkType: "int", expect: .high, note: "status itself"),
        .init(column: "person_id", type: "int", parent: "people", pk: "id", pkType: "int", expect: .high, note: "irregular"),
        .init(column: "giftcardvalue_id", type: "int", parent: "gift_card_value", pk: "id", pkType: "int", expect: .high, note: "no separators"),
        .init(column: "gift_card_value_id", type: "int", parent: "giftcardvalue", pk: "id", pkType: "int", expect: .high, note: "separators on the column"),
        .init(column: "order_id", type: "int", parent: "shop_order", pk: "order_id", pkType: "int", expect: .high, note: "schema prefix and <table>_id key"),
        .init(column: "order_id", type: "bigint", parent: "order", pk: "id", pkType: "int", expect: .medium, note: "bigint vs int"),
        .init(column: "order_id", type: "int", parent: "order", pk: "id", pkType: "varchar(36)", expect: nil, note: "int vs char key"),
        .init(column: "order_id", type: "varchar(36)", parent: "order", pk: "id", pkType: "varchar(36)", expect: .high, note: "char keys"),
        .init(column: "order_id", type: "varchar(300)", parent: "order", pk: "id", pkType: "varchar(300)", expect: nil, note: "char key too long"),
        .init(column: "order_id", type: "text", parent: "order", pk: "id", pkType: "int", expect: nil, note: "text is not a key"),
        .init(column: "order_id", type: "json", parent: "order", pk: "id", pkType: "int", expect: nil, note: "json"),
        .init(column: "order_id", type: "decimal(10,2)", parent: "order", pk: "id", pkType: "int", expect: nil, note: "decimal"),
        .init(column: "order_id", type: "datetime", parent: "order", pk: "id", pkType: "int", expect: nil, note: "date"),
        .init(column: "order_id", type: "float", parent: "order", pk: "id", pkType: "int", expect: nil, note: "float"),
        .init(column: "customer_id", type: "int", parent: "order", pk: "id", pkType: "int", expect: nil, note: "no such table"),
        .init(column: "user_uuid", type: "char(36)", parent: "account", pk: "user_uuid", pkType: "char(36)", expect: .high, note: "distinctive key name"),
        .init(column: "created_by_order_id", type: "int", parent: "order", pk: "id", pkType: "int", expect: .medium, note: "role name"),
        .init(column: "parent_order_id", type: "int", parent: "order", pk: "id", pkType: "int", expect: .medium, note: "parent_<table>_id"),
        .init(column: "from_order_id", type: "int", parent: "order", pk: "id", pkType: "int", expect: .medium, note: "from_"),
        .init(column: "order_id_2", type: "int", parent: "order", pk: "id", pkType: "int", expect: .medium, note: "numbered"),
        .init(column: "ref", type: "int", parent: "order", pk: "id", pkType: "int", expect: nil, note: "not an id name"),
    ]

    @Test(arguments: cases) func table(_ c: Case) {
        let child = tbl("child", [("id", "bigint"), (c.column, c.type)])
        let parent = tbl(c.parent, [(c.pk, c.pkType)], pk: c.pk)
        let g = VirtualKeyGuesser.guess(model: model([child, parent])).first { $0.fromTable == "child" }
        #expect(g?.confidence == c.expect, "\(c.note): \(String(describing: g))")
        if c.expect != nil { #expect(g?.toTable == c.parent && g?.toColumn == c.pk && g?.fromColumn == c.column) }
    }

    @Test func reasonIsOneReadableLine() {
        let g = one([tbl("order", [("id", "int")]), tbl("line", [("id", "int"), ("order_id", "int")])])
        #expect(g?.reason == "`order_id` matches table `order`, same type as its primary key")
    }

    @Test func schemaNameAsPrefix() {
        let g = one([tbl("shop_order", [("id", "int")]), tbl("line", [("id", "int"), ("order_id", "int")])], db: "shop")
        #expect(g?.toTable == "shop_order")
    }

    @Test func commonPrefixIsStripped() {
        let g = VirtualKeyGuesser.guess(model: model([tbl("tbl_user", [("id", "int")]), tbl("tbl_order", [("id", "int"), ("user_id", "int")]),
                                                      tbl("tbl_item", [("id", "int")])]))
        #expect(g.map(\.toTable) == ["tbl_user"])
    }

    @Test func selfReference() {
        let g = one([tbl("item", [("id", "int"), ("parent_id", "int")])])
        #expect(g?.toTable == "item" && g?.confidence == .medium)
        let h = one([tbl("item", [("id", "int"), ("parent_item_id", "int")])])
        #expect(h?.toTable == "item" && h?.confidence == .medium)
        #expect(one([tbl("item", [("id", "int"), ("item_id", "int")])]) == nil)
        #expect(one([tbl("item", [("id", "int"), ("parent_id", "int")], pk: nil)]) == nil)
    }

    @Test func commentNamesATable() {
        let u = tbl("users", [("id", "int")])
        let a = tbl("post", [("id", "int"), ("author", "int")], comments: ["author": "references users.id"])
        #expect(VirtualKeyGuesser.guess(model: model([u, a])).first?.confidence == .medium)
        let b = tbl("post", [("id", "int"), ("author", "int")], comments: ["author": "-> users"])
        #expect(VirtualKeyGuesser.guess(model: model([u, b])).first?.toTable == "users")
        let c = tbl("post", [("id", "int"), ("author", "int")], comments: ["author": "FK users"])
        #expect(VirtualKeyGuesser.guess(model: model([u, c])).first?.toTable == "users")
    }

    @Test func lowRuleIsLow() {
        let g = one([tbl("gift_card_value", [("id", "int")]), tbl("rate", [("id", "int"), ("value_id", "int")])])
        #expect(g?.confidence == .low && g?.toTable == "gift_card_value")
    }

    @Test func neverOwnPrimaryKey() {
        #expect(one([tbl("order", [("id", "int")]), tbl("line", [("id", "int")])]) == nil)
        #expect(one([tbl("order", [("order_id", "int")], pk: "order_id")]) == nil)
    }

    @Test func neverWhenAlreadyDeclared() {
        let o = tbl("order", [("id", "int")]), l = tbl("line", [("id", "int"), ("order_id", "int")])
        let fk = DiagramRelation(constraint: "fk", fromTable: "line", fromColumns: ["order_id"], toTable: "order", toColumns: ["id"])
        #expect(VirtualKeyGuesser.guess(model: model([o, l], fks: [fk])).isEmpty)
    }

    @Test func tableWithoutSingleColumnKeyIsNotATarget() {
        let o = tbl("order", [("a", "int"), ("b", "int")], pk: nil)
        #expect(one([o, tbl("line", [("id", "int"), ("order_id", "int")])]) == nil)
        let two = DiagramTable(name: "order", columns: [DiagramColumn(name: "a", type: "int", isPrimaryKey: true), DiagramColumn(name: "b", type: "int", isPrimaryKey: true)])
        #expect(one([two, tbl("line", [("id", "int"), ("order_id", "int")])]) == nil)
    }

    @Test func viewsAreNeitherSourceNorTarget() {
        #expect(one([tbl("order", [("id", "int")], kind: .view), tbl("line", [("id", "int"), ("order_id", "int")])]) == nil)
        #expect(one([tbl("order", [("id", "int")]), tbl("line", [("id", "int"), ("order_id", "int")], kind: .view)]) == nil)
    }

    @Test func ambiguousIsReportedNotDrawn() {
        let r = VirtualKeyGuesser.analyse(model: model([tbl("tbl_user", [("id", "int")]), tbl("app_user", [("id", "int")]),
                                                        tbl("tbl_x", [("id", "int"), ("user_id", "int")]), tbl("app_y", [("id", "int")])]))
        #expect(r.guesses.isEmpty)
        #expect(r.ambiguous.count == 1 && r.ambiguous[0].candidates.map(\.table) == ["tbl_user", "app_user"])
    }

    @Test func exactNameBeatsPluralVariant() {
        let g = one([tbl("order", [("id", "int")]), tbl("orders", [("id", "int")]), tbl("line", [("id", "int"), ("order_id", "int")])])
        #expect(g?.toTable == "order")
    }

    @Test func sameDistinctiveKeyInTwoTablesIsNotDistinctive() {
        let a = tbl("a", [("user_uuid", "char(36)")], pk: "user_uuid"), b = tbl("b", [("user_uuid", "char(36)")], pk: "user_uuid")
        #expect(one([a, b, tbl("c", [("id", "int"), ("user_uuid", "char(36)")])]) == nil)
    }

    @Test func deterministicAndSorted() {
        let t = (0..<30).map { tbl("t\($0)", [("id", "int"), ("t\(($0 + 1) % 30)_id", "int")]) }
        let a = VirtualKeyGuesser.guess(model: model(t)), b = VirtualKeyGuesser.guess(model: model(t.reversed()))
        #expect(a == b && a.count == 30)
        #expect(a.map(\.fromTable) == a.map(\.fromTable).sorted())
    }

    @Test func tenThousandColumnsAreFast() {
        let t = (0..<500).map { i in tbl("table_\(i)", [("id", "bigint")] + (1..<20).map { ("col_\($0)", "int") } + [("table_\((i * 7 + 1) % 500)_id", "bigint")]) }
        let m = model(t)
        #expect(m.tables.reduce(0) { $0 + $1.columns.count } == 10_500)
        let start = Date()
        let g = VirtualKeyGuesser.guess(model: m)
        let ms = Date().timeIntervalSince(start) * 1000
        print("guess 10,500 columns: \(Int(ms)) ms, \(g.count) links")
        #expect(g.count > 400)
        #expect(ms < 100, "took \(ms) ms")
    }
}

@Suite struct VirtualKeyStateTests {
    private func world() -> DiagramModel {
        model([tbl("account", [("id", "int")]), tbl("entry", [("id", "int"), ("account_id", "int"), ("note_ref", "int")]), tbl("note", [("id", "int")])])
    }

    @Test func composeHidesRejectedAndDeclared() {
        var s = DiagramSavedState()
        var r = VirtualKeys.compose(model: world(), state: s).relations
        #expect(r.count == 1 && r[0].source == .guessed(.high, r[0].toTable == "account" ? "`account_id` matches table `account`, same type as its primary key" : ""))
        s.rejectedLinks.insert(VirtualKeys.key("entry", ["account_id"], "account", ["id"]))
        #expect(VirtualKeys.compose(model: world(), state: s).relations.isEmpty)
        s.rejectedLinks = []
        s.confirmedLinks = [VirtualLink(fromTable: "entry", fromColumns: ["account_id"], toTable: "account", toColumns: ["id"], reason: "ok")]
        s.manualLinks = [VirtualLink(fromTable: "entry", fromColumns: ["note_ref"], toTable: "note", toColumns: ["id"])]
        r = VirtualKeys.compose(model: world(), state: s).relations
        #expect(r.count == 2 && r.contains { $0.source == .manual } && r.contains { $0.source == .confirmed("ok") })
    }

    @Test func stateSurvivesSaveAndLoad() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vk-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DiagramStateStore(directory: dir), id = UUID()
        var s = DiagramSavedState()
        s.guessLevel = .all; s.rejectedLinks = ["a.b>c.d"]; s.showDeclared = false
        s.manualLinks = [VirtualLink(fromTable: "a", fromColumns: ["x"], toTable: "b", toColumns: ["id"])]
        store.save(s, connection: id, database: "db")
        #expect(store.load(connection: id, database: "db") == s)
        let rel = VirtualKeys.relations(connectionID: id, database: "db", model: model([tbl("a", [("id", "int"), ("x", "int")]), tbl("b", [("id", "int")])]), store: store)
        #expect(rel.count == 1)
    }

    @Test func oldFileWithoutLinkFieldsStillLoads() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vk-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let id = UUID()
        try Data(#"{"hidden":["x"],"positions":{}}"#.utf8).write(to: dir.appendingPathComponent("\(id.uuidString)-db.json"))
        let s = DiagramStateStore(directory: dir).load(connection: id, database: "db")
        #expect(s.hidden == ["x"] && s.guessLevel == .highAndMedium && s.manualLinks.isEmpty)
    }

    @Test func textForTheClipboard() {
        let r = DiagramRelation(constraint: "", fromTable: "entry", fromColumns: ["account_id"], toTable: "account", toColumns: ["id"], source: .manual)
        #expect(VirtualKeys.joinStatement(r) == "`entry` JOIN `account` ON `entry`.`account_id` = `account`.`id`")
        #expect(VirtualKeys.alterStatement(r, database: "shop").contains("FOREIGN KEY (`account_id`)"))
        #expect(VirtualKeys.alterStatement(r, database: "shop").contains("REFERENCES `shop`.`account` (`id`)"))
        #expect(VirtualKeys.typesFit("int unsigned", "bigint") && !VirtualKeys.typesFit("int", "varchar(20)") && !VirtualKeys.typesFit("text", "int"))
    }

    @Test func layoutGroupsLinkedTables() {
        // Linked tables share a layer ordering; a link must pull them out of the loose grid.
        let sizes = ["a": CGSize(width: 200, height: 100), "b": CGSize(width: 200, height: 100), "c": CGSize(width: 200, height: 100)]
        let rel = DiagramRelation(constraint: "", fromTable: "a", fromColumns: ["x"], toTable: "b", toColumns: ["id"], source: .manual)
        let r = DiagramLayout.layout(sizes: sizes, relations: [rel])
        #expect(r.layers["a"] != nil && r.layers["b"] != nil && r.layers["c"] == nil)
    }
}
