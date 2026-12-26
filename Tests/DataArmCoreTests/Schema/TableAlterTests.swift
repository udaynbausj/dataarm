import Foundation
import Testing
@testable import DataArmCore

/// A design as if just read from the server: every part knows its original name.
private func loaded(_ d: TableDesign) -> TableDesign {
    var d = d
    d.originalName = d.name
    for i in d.columns.indices { d.columns[i].originalName = d.columns[i].name }
    for i in d.indexes.indices { d.indexes[i].originalName = d.indexes[i].name }
    for i in d.foreignKeys.indices { d.foreignKeys[i].originalName = d.foreignKeys[i].name }
    for i in d.checks.indices { d.checks[i].originalName = d.checks[i].name }
    return d
}

private typealias C = TableDesign.Column

private func base() -> TableDesign {
    loaded(TableDesign(
        database: "shop", name: "items", comment: "", engine: "InnoDB", charset: "utf8mb4", collation: "utf8mb4_0900_ai_ci",
        columns: [
            C(name: "id", type: "bigint unsigned", nullable: false, autoIncrement: true),
            C(name: "email", type: "varchar(255)", nullable: false),
            C(name: "name", type: "varchar(100)", defaultValue: .null),
            C(name: "price", type: "decimal(10,2)", nullable: false, defaultValue: .literal("0.00")),
            C(name: "created_at", type: "timestamp", nullable: false, defaultValue: .expression("CURRENT_TIMESTAMP")),
        ],
        indexes: [
            .init(name: "PRIMARY", kind: .primary, parts: [.init(column: "id")]),
            .init(name: "uq_email", kind: .unique, parts: [.init(column: "email")]),
            .init(name: "ix_name", kind: .normal, parts: [.init(column: "name")]),
        ],
        checks: [.init(name: "ck_price", expression: "(`price` >= 0)")]))
}

private func sql(_ edit: (inout TableDesign) -> Void) throws -> [String] {
    let o = base()
    var e = o
    edit(&e)
    return try TableAlter.statements(from: o, to: e)
}

private func id(_ d: TableDesign, _ name: String) -> UUID { d.columns.first { $0.name == name }!.id }
private let T = "ALTER TABLE `shop`.`items`\n    "

struct TableAlterDiffTests {
    @Test func noChangeIsEmpty() throws {
        #expect(try sql { _ in }.isEmpty)
        // The same type written in another case is no change either.
        #expect(try sql { $0.columns[1].type = "VARCHAR(255)" }.isEmpty)
        // A nullable column with no default and one with DEFAULT NULL are the same.
        #expect(try sql { $0.columns[2].defaultValue = .none }.isEmpty)
    }

    @Test func addColumnAtTheEndHasNoPosition() throws {
        #expect(try sql { $0.columns.append(C(name: "note", type: "text")) } == [T + "ADD COLUMN `note` text NULL"])
    }

    @Test func addColumnInTheMiddleAndFirst() throws {
        #expect(try sql { $0.columns.insert(C(name: "sku", type: "varchar(20)", nullable: false, defaultValue: .literal("")), at: 2) }
                == [T + "ADD COLUMN `sku` varchar(20) NOT NULL DEFAULT '' AFTER `email`"])
        #expect(try sql { $0.columns.insert(C(name: "n", type: "int"), at: 0) } == [T + "ADD COLUMN `n` int NULL DEFAULT NULL FIRST".replacingOccurrences(of: " DEFAULT NULL", with: "")])
    }

    @Test func dropColumn() throws {
        #expect(try sql { $0.removeColumn(id($0, "created_at")) } == [T + "DROP COLUMN `created_at`"])
    }

    @Test func dropColumnTakesItsOnlyIndexWithIt() throws {
        // ix_name has only `name`; MySQL drops it with the column, so no DROP INDEX is written.
        #expect(try sql { $0.removeColumn(id($0, "name")) } == [T + "DROP COLUMN `name`"])
    }

    @Test func renameOnlyUsesRenameColumn() throws {
        #expect(try sql { $0.renameColumn(id($0, "name"), to: "full_name") } == [T + "RENAME COLUMN `name` TO `full_name`"])
    }

    @Test func retypeUsesModify() throws {
        #expect(try sql { $0.columns[3].type = "decimal(12,2)" } == [T + "MODIFY COLUMN `price` decimal(12,2) NOT NULL DEFAULT '0.00'"])
    }

    @Test func renameRetypeAndMoveInOneEdit() throws {
        let out = try sql { d in
            let p = id(d, "name")
            d.renameColumn(p, to: "full_name")
            d.columns[2].type = "varchar(200)"
            d.moveColumn(p, after: id(d, "id"))
        }
        #expect(out == [T + "CHANGE COLUMN `name` `full_name` varchar(200) NULL DEFAULT NULL AFTER `id`"])
    }

    @Test func swapTwoColumnsMovesOnlyOne() throws {
        let out = try sql { $0.moveColumn(id($0, "price"), by: -1) }
        #expect(out == [T + "MODIFY COLUMN `price` decimal(10,2) NOT NULL DEFAULT '0.00' AFTER `email`"])
    }

    @Test func moveToFirst() throws {
        #expect(try sql { $0.moveColumn(id($0, "created_at"), after: nil) }
                == [T + "MODIFY COLUMN `created_at` timestamp NOT NULL DEFAULT CURRENT_TIMESTAMP FIRST"])
    }

    @Test func defaultsNullabilityCommentCollation() throws {
        #expect(try sql { $0.columns[3].defaultValue = .literal("9.99") } == [T + "MODIFY COLUMN `price` decimal(10,2) NOT NULL DEFAULT '9.99'"])
        #expect(try sql { $0.columns[2].nullable = false; $0.columns[2].defaultValue = .none } == [T + "MODIFY COLUMN `name` varchar(100) NOT NULL"])
        #expect(try sql { $0.columns[1].comment = "it's mail" } == [T + "MODIFY COLUMN `email` varchar(255) NOT NULL COMMENT 'it\\'s mail'"])
        #expect(try sql { $0.columns[1].collation = "utf8mb4_bin" }
                == [T + "MODIFY COLUMN `email` varchar(255) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin NOT NULL"])
        #expect(try sql { $0.columns[4].onUpdate = "CURRENT_TIMESTAMP" }
                == [T + "MODIFY COLUMN `created_at` timestamp NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP"])
        #expect(try sql { $0.columns.append(C(name: "uid", type: "varchar(36)", defaultValue: .expression("uuid()"))) }
                == [T + "ADD COLUMN `uid` varchar(36) NULL DEFAULT (uuid())"])
        #expect(try sql { $0.columns.append(C(name: "total", type: "decimal(12,2)", generated: .init(stored: true, expression: "`price` * 2"))) }
                == [T + "ADD COLUMN `total` decimal(12,2) GENERATED ALWAYS AS (`price` * 2) STORED NULL"])
    }

    @Test func replacePrimaryKey() throws {
        let out = try sql { $0.indexes[0].parts.append(.init(column: "email")) }
        #expect(out == [T + "DROP PRIMARY KEY,\n    ADD PRIMARY KEY (`id`, `email`)"])
    }

    @Test func autoIncrementMustStayKeyed() throws {
        #expect(throws: TableAlter.Failure.self) { try sql { $0.indexes.removeAll { $0.kind == .primary } } }
        // Dropping AUTO_INCREMENT with the key is fine, in one statement.
        let out = try sql { $0.indexes.removeAll { $0.kind == .primary }; $0.columns[0].autoIncrement = false }
        #expect(out == [T + "DROP PRIMARY KEY,\n    MODIFY COLUMN `id` bigint unsigned NOT NULL"])
    }

    @Test func renameIndexVisibilityAndReshape() throws {
        #expect(try sql { $0.indexes[2].name = "ix_full" } == [T + "RENAME INDEX `ix_name` TO `ix_full`"])
        #expect(try sql { $0.indexes[2].visible = false } == [T + "ALTER INDEX `ix_name` INVISIBLE"])
        #expect(try sql { $0.indexes[2].parts = [.init(column: "name", length: 10), .init(column: "price", descending: true)] }
                == [T + "DROP INDEX `ix_name`,\n    ADD KEY `ix_name` (`name`(10), `price` DESC)"])
        #expect(try sql { $0.indexes.remove(at: 1) } == [T + "DROP INDEX `uq_email`"])
        #expect(try sql { $0.indexes.append(.init(name: "ft", kind: .fulltext, parts: [.init(column: "name")])) }
                == [T + "ADD FULLTEXT KEY `ft` (`name`)"])
        // A renamed column inside an index is followed, not rebuilt.
        #expect(try sql { $0.renameColumn(id($0, "email"), to: "mail") } == [T + "RENAME COLUMN `email` TO `mail`"])
    }

    @Test func foreignKeys() throws {
        let fk = TableDesign.ForeignKey(name: "fk_owner", columns: ["id"], referencedDatabase: "shop", referencedTable: "owners",
                                        referencedColumns: ["id"], onDelete: .cascade)
        #expect(try sql { $0.foreignKeys.append(fk) }
                == [T + "ADD CONSTRAINT `fk_owner` FOREIGN KEY (`id`) REFERENCES `owners` (`id`) ON DELETE CASCADE"])
        var o = base()
        o.foreignKeys = [fk]
        o = loaded(o)
        var e = o
        e.foreignKeys[0].onDelete = .restrict
        // Dropping and adding a foreign key needs two statements.
        #expect(try TableAlter.statements(from: o, to: e) == [
            T + "DROP FOREIGN KEY `fk_owner`",
            T + "ADD CONSTRAINT `fk_owner` FOREIGN KEY (`id`) REFERENCES `owners` (`id`) ON DELETE RESTRICT",
        ])
        e = o
        e.foreignKeys = []
        #expect(try TableAlter.statements(from: o, to: e) == [T + "DROP FOREIGN KEY `fk_owner`"])
        e = o
        e.foreignKeys[0].referencedDatabase = "other"
        #expect(try TableAlter.statements(from: o, to: e).last == T + "ADD CONSTRAINT `fk_owner` FOREIGN KEY (`id`) REFERENCES `other`.`owners` (`id`) ON DELETE CASCADE")
    }

    @Test func keepingTheIndexAForeignKeyNeeds() {
        var o = base()
        o.foreignKeys = [.init(name: "fk_owner", columns: ["name"], referencedDatabase: "shop", referencedTable: "owners", referencedColumns: ["id"])]
        o = loaded(o)
        var e = o
        e.indexes.removeAll { $0.name == "ix_name" }
        #expect(TableAlter.validate(e).contains { $0.message.hasPrefix("Foreign key fk_owner needs an index on (name)") })
        // A new foreign key is fine without one: MySQL makes it, and the risk note says so.
        var n = base()
        n.foreignKeys = [.init(name: "fk_new", columns: ["price"], referencedDatabase: "shop", referencedTable: "p", referencedColumns: ["id"])]
        #expect(TableAlter.validate(n).isEmpty)
        #expect(TableAlter.risks(from: base(), to: n).contains { $0.text.hasPrefix("MySQL adds an index `fk_new`") })
    }

    @Test func checks() throws {
        #expect(try sql { $0.checks[0].enforced = false } == [T + "ALTER CHECK `ck_price` NOT ENFORCED"])
        #expect(try sql { $0.checks[0].expression = "(`price` > 0)" } == [T + "DROP CHECK `ck_price`,\n    ADD CONSTRAINT `ck_price` CHECK (`price` > 0)"])
        #expect(try sql { $0.checks = [] } == [T + "DROP CHECK `ck_price`"])
        #expect(try sql { $0.checks.append(.init(name: "ck_mail", expression: "email <> ''", enforced: false)) }
                == [T + "ADD CONSTRAINT `ck_mail` CHECK (email <> '') NOT ENFORCED"])
    }

    @Test func renamingAColumnACheckUsesIsRefused() {
        #expect(throws: TableAlter.Failure.self) { try sql { $0.renameColumn(id($0, "price"), to: "cost") } }
    }

    @Test func tableRenameAloneAndWithChanges() throws {
        #expect(try sql { $0.name = "goods" } == ["RENAME TABLE `shop`.`items` TO `shop`.`goods`"])
        #expect(try sql { $0.name = "goods"; $0.comment = "x" } == ["RENAME TABLE `shop`.`items` TO `shop`.`goods`",
                                                                  "ALTER TABLE `shop`.`goods`\n    COMMENT='x'"])
    }

    @Test func tableOptions() throws {
        #expect(try sql { $0.engine = "MyISAM" } == [T + "ENGINE=MyISAM"])
        #expect(try sql { $0.setTableCollation("utf8mb4_bin") } == [T + "MODIFY COLUMN `email` varchar(255) CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci NOT NULL,\n    MODIFY COLUMN `name` varchar(100) CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci NULL DEFAULT NULL,\n    DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin"])
        #expect(try sql { $0.autoIncrement = 500 } == [T + "AUTO_INCREMENT=500"])
        #expect(try sql { $0.options = "ROW_FORMAT=DYNAMIC" } == [T + "ROW_FORMAT=DYNAMIC"])
        var o = base()
        o.options = "ROW_FORMAT=DYNAMIC CONNECTION='x'"
        var e = o
        e.options = "CONNECTION='x'"
        #expect(try TableAlter.statements(from: o, to: e) == [T + "ROW_FORMAT=DEFAULT"])
        e.options = ""
        #expect(throws: TableAlter.Failure.self) { try TableAlter.statements(from: o, to: e) }
        e.options = "ROW_FORMAT=DYNAMIC; DROP TABLE x"
        #expect(throws: TableAlter.Failure.self) { try TableAlter.statements(from: o, to: e) }
    }

    @Test func identifiersAndLiteralsAreQuoted() throws {
        let out = try sql { $0.columns.append(C(name: "we`ird", type: "varchar(5)", defaultValue: .literal("a'b\\c"), comment: "c")) }
        #expect(out == [T + "ADD COLUMN `we``ird` varchar(5) NULL DEFAULT 'a\\'b\\\\c' COMMENT 'c'"])
    }

    @Test func validationNamesTheField() {
        var d = base()
        d.columns.append(C(name: "Email", type: "int"))
        d.columns.append(C(name: "x", type: "int; drop table y"))
        d.columns.append(C(name: "y", type: "int", nullable: false, defaultValue: .null))
        d.indexes.append(.init(name: "empty", kind: .normal, parts: []))
        d.foreignKeys.append(.init(name: "fk", columns: ["id", "email"], referencedDatabase: "", referencedTable: "t", referencedColumns: ["id"]))
        d.checks.append(.init(name: "", expression: "a > (1"))
        let issues = TableAlter.validate(d)
        let fields = issues.map(\.field)
        #expect(issues.contains { $0.message.contains("Another column is called Email") })
        #expect(fields.contains("Type") && fields.contains("Default") && fields.contains("Target Columns"))
        #expect(issues.contains { $0.message == "The index has no columns." })
        #expect(issues.contains { $0.message == "The check needs a name." })
        #expect(issues.contains { $0.message == "Unbalanced parentheses" })
        #expect(throws: TableAlter.Failure.self) { try TableAlter.statements(from: base(), to: d) }
    }

    @Test func createStatementForNewTable() throws {
        var d = TableDesign.newTable(database: "shop", name: "notes")
        d.columns.append(C(name: "body", type: "text", comment: "the text"))
        d.comment = "Notes"
        let sql = try TableAlter.createStatement(for: d)
        #expect(sql == """
            CREATE TABLE `shop`.`notes` (
                `id` bigint unsigned NOT NULL AUTO_INCREMENT,
                `body` text NULL COMMENT 'the text',
                PRIMARY KEY (`id`)
            ) ENGINE=InnoDB COMMENT='Notes'
            """)
        #expect(try TableAlter.statements(from: d, to: d) == [sql])
    }

    @Test func risks() {
        let o = base()
        var e = o
        e.removeColumn(id(e, "created_at"))
        e.columns[1].type = "varchar(50)"
        e.columns[2].nullable = false
        e.columns[2].defaultValue = .none
        let r = TableAlter.risks(from: o, to: e)
        #expect(r.first?.level == .dataLoss)
        #expect(r.contains { $0.text == "Drops column `created_at` and its data." })
        #expect(r.contains { $0.text.hasPrefix("Narrowing `email` (varchar(255) → varchar(50))") })
        #expect(r.contains { $0.text == "NOT NULL on `name` fails if any row has NULL in it." })
        #expect(r.contains { $0.text.hasPrefix("May rebuild the table") })
        #expect(TableAlter.risks(from: o, to: o).isEmpty)
        #expect(TableAlter.narrowing(from: "int", to: "bigint") == nil)
        #expect(TableAlter.narrowing(from: "bigint", to: "int") == "Narrowing")
        #expect(TableAlter.narrowing(from: "enum('a','b')", to: "enum('a')") == "Removing values from")
        #expect(TableAlter.narrowing(from: "decimal(16,4)", to: "decimal(16,2)") == "Narrowing")
    }

    @Test func editingHelpers() {
        var d = base()
        let email = id(d, "email")
        d.renameColumn(email, to: "mail")
        #expect(d.indexes[1].parts[0].column == "mail")
        let copy = d.duplicateColumn(email)!
        #expect(d.columns[2].id == copy && d.columns[2].name == "mail_copy" && d.columns[2].originalName == nil)
        d.removeColumn(id(d, "name"))
        #expect(!d.indexes.contains { $0.name == "ix_name" })
        #expect(d.suggestedIndexName(kind: .unique, columns: ["mail"]) == "uq_items_mail")
        #expect(TableAlter.longestIncreasingRun([0, 3, 1, 2, 4]) == [0, 1, 2, 4])
    }

    @Test func tableOptionsFromCreate() {
        let ddl = "CREATE TABLE `t` (\n  `id` int\n) ENGINE=InnoDB AUTO_INCREMENT=42 DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin STATS_PERSISTENT=0 ROW_FORMAT=DYNAMIC COMMENT='a b'"
        let p = SchemaReader.tableOptions(fromCreate: ddl)
        #expect(p.options == "STATS_PERSISTENT=0 ROW_FORMAT=DYNAMIC")
        #expect(p.autoIncrement == 42)
    }
}

// MARK: - Against the Docker database

/// Every edit is applied to a fresh scratch table in a scratch database; the table read back must equal the edit.
@Suite(.enabled(if: TestDB.available), .serialized)
struct TableAlterDBTests {
    static let parent = """
        CREATE TABLE parent (id int unsigned NOT NULL, code varchar(10) NOT NULL, PRIMARY KEY (id), UNIQUE KEY uq_code (code))
        """
    static let table = """
        CREATE TABLE t (
          id bigint unsigned NOT NULL AUTO_INCREMENT,
          email varchar(255) NOT NULL,
          full_name varchar(100) DEFAULT NULL,
          price decimal(10,2) NOT NULL DEFAULT '0.00',
          qty int NOT NULL DEFAULT '1',
          parent_id int unsigned DEFAULT NULL,
          note text,
          created_at timestamp NOT NULL DEFAULT CURRENT_TIMESTAMP,
          PRIMARY KEY (id),
          UNIQUE KEY uq_email (email),
          KEY ix_name (full_name),
          KEY ix_parent (parent_id),
          CONSTRAINT fk_parent FOREIGN KEY (parent_id) REFERENCES parent (id) ON DELETE SET NULL,
          CONSTRAINT ck_price CHECK ((`price` >= 0))
        ) COMMENT='base'
        """

    private static func col(_ d: TableDesign, _ n: String) -> UUID { d.columns.first { $0.name == n }!.id }
    private static func ix(_ d: TableDesign, _ n: String) -> Int { d.indexes.firstIndex { $0.name == n }! }

    typealias Edit = (String, (inout TableDesign) -> Void)
    static let edits: [Edit] = [
        ("add column at end", { $0.columns.append(.init(name: "extra", type: "int")) }),
        ("add column first", { $0.columns.insert(.init(name: "seq", type: "int", nullable: false, defaultValue: .literal("0")), at: 0) }),
        ("add column in middle", { $0.columns.insert(.init(name: "sku", type: "varchar(20)", defaultValue: .literal("n/a")), at: 2) }),
        ("drop column", { $0.removeColumn(col($0, "note")) }),
        ("rename column used by an index", { $0.renameColumn(col($0, "full_name"), to: "display_name") }),
        ("retype column", { $0.columns[4].type = "bigint" }),
        ("rename + retype + move", { d in
            let q = col(d, "qty"); d.renameColumn(q, to: "quantity"); d.columns[4].type = "bigint"; d.moveColumn(q, after: col(d, "id")) }),
        ("swap two columns", { $0.moveColumn(col($0, "qty"), by: -1) }),
        ("move last column first", { $0.moveColumn(col($0, "created_at"), after: nil) }),
        ("reverse three columns", { d in d.moveColumn(col(d, "qty"), after: col(d, "email")); d.moveColumn(col(d, "price"), after: col(d, "qty")) }),
        ("change default", { $0.columns[3].defaultValue = .literal("9.99") }),
        ("nullable to not null", { $0.columns[2].nullable = false; $0.columns[2].defaultValue = .literal("") }),
        ("not null to nullable", { $0.columns[4].nullable = true }),
        ("column comment", { $0.columns[1].comment = "where we write" }),
        ("column collation", { $0.columns[1].collation = "utf8mb4_bin"; $0.columns[1].charset = "utf8mb4" }),
        ("on update", { $0.columns[7].onUpdate = "CURRENT_TIMESTAMP" }),
        // uuid() would be refused here: the server logs statements, and ALTER with a non-deterministic default is unsafe.
        ("expression default", { $0.columns.append(.init(name: "due", type: "int", defaultValue: .expression("(1 + 1)"))) }),
        ("virtual generated column", { $0.columns.append(.init(name: "total", type: "decimal(20,2)", generated: .init(stored: false, expression: "(`price` * `qty`)"))) }),
        ("stored generated column", { $0.columns.append(.init(name: "email_len", type: "int", generated: .init(stored: true, expression: "length(`email`)"))) }),
        ("widen primary key", { $0.indexes[ix($0, "PRIMARY")].parts.append(.init(column: "email")) }),
        ("replace primary key", { d in
            d.columns[0].autoIncrement = false
            d.indexes[ix(d, "PRIMARY")].parts = [.init(column: "email")]
            d.indexes.remove(at: ix(d, "uq_email"))
            d.indexes.append(.init(name: "uq_id", kind: .unique, parts: [.init(column: "id")])) }),
        ("add unique index", { $0.indexes.append(.init(name: "uq_name_qty", kind: .unique, parts: [.init(column: "full_name"), .init(column: "qty")])) }),
        ("rename index", { $0.indexes[ix($0, "ix_name")].name = "ix_full_name" }),
        ("invisible index", { $0.indexes[ix($0, "ix_name")].visible = false }),
        ("reshape index", { $0.indexes[ix($0, "ix_name")].parts = [.init(column: "full_name", length: 20), .init(column: "qty", descending: true)] }),
        ("index comment", { $0.indexes[ix($0, "ix_name")].comment = "for search" }),
        ("drop index", { $0.indexes.remove(at: ix($0, "ix_name")) }),
        ("fulltext index", { $0.indexes.append(.init(name: "ft_note", kind: .fulltext, parts: [.init(column: "note")])) }),
        ("drop foreign key", { $0.foreignKeys = [] }),
        ("change foreign key rule", { $0.foreignKeys[0].onDelete = .cascade; $0.foreignKeys[0].onUpdate = .restrict }),
        ("add foreign key on a new column", { d in
            d.columns.append(.init(name: "code", type: "varchar(10)"))
            d.indexes.append(.init(name: "fk_code", kind: .normal, parts: [.init(column: "code")]))
            d.foreignKeys.append(.init(name: "fk_code", columns: ["code"], referencedDatabase: d.database, referencedTable: "parent",
                                       referencedColumns: ["code"])) }),
        ("rename column used by a foreign key", { $0.renameColumn(col($0, "parent_id"), to: "pid") }),
        ("add check", { $0.checks.append(.init(name: "ck_qty", expression: "(`qty` > 0)")) }),
        ("check not enforced", { $0.checks[0].enforced = false }),
        ("change check", { $0.checks[0].expression = "(`price` > 0)" }),
        ("drop check", { $0.checks = [] }),
        ("table comment", { $0.comment = "changed" }),
        ("table collation", { $0.setTableCollation("utf8mb4_unicode_ci") }),
        ("table options", { $0.options = "STATS_PERSISTENT=0 ROW_FORMAT=DYNAMIC" }),
        ("drop column with its only index", { $0.removeColumn(col($0, "full_name")) }),
        ("rename table and add a column", { $0.name = "t_renamed"; $0.columns.append(.init(name: "extra", type: "int")) }),
    ]

    @Test func everyEditRoundTrips() async throws {
        try await TestDB.withScratchDatabase { session, tab, db in
            _ = try await tab.run(Self.parent, askedBy: .person)
            _ = try await tab.run("INSERT INTO parent VALUES (1, 'a'), (2, 'b')", askedBy: .person)
            var failures: [String] = []
            for (label, edit) in Self.edits {
                _ = try await tab.run(Self.table, askedBy: .person)
                _ = try await tab.run("INSERT INTO t (email, full_name, price, qty, parent_id, note) VALUES ('a@x', 'A', 1, 2, 1, 'n'), ('b@x', 'B', 3, 4, NULL, NULL)", askedBy: .person)
                let original = try await session.schema.design(database: db, table: "t")
                var edited = original
                edit(&edited)
                do {
                    let statements = try TableAlter.statements(from: original, to: edited)
                    if statements.isEmpty { failures.append("\(label): no statements") }
                    let report = await TableAlterRunner.run(statements, on: tab, askedBy: .person)
                    if let error = report.error {
                        failures.append("\(label): \(error)\n\(statements.joined(separator: ";\n"))")
                    } else {
                        let back = try await session.schema.design(database: db, table: edited.name)
                        if back.withoutIdentity() != edited.withoutIdentity() {
                            failures.append("\(label): read back differs\n\(statements.joined(separator: ";\n"))\nGOT  \(back.withoutIdentity())\nWANT \(edited.withoutIdentity())")
                        }
                        // Applying the same edit again finds nothing to do.
                        if try !TableAlter.statements(from: back, to: back).isEmpty { failures.append("\(label): not idempotent") }
                    }
                } catch {
                    failures.append("\(label): \(error)")
                }
                _ = try await tab.run("DROP TABLE IF EXISTS t, t_renamed", askedBy: .person)
            }
            for f in failures { Issue.record(Comment(rawValue: f)) }
            #expect(Self.edits.count >= 25)
        }
    }

    @Test func roundTripThroughCreateTable() async throws {
        try await TestDB.withScratchDatabase { session, tab, db in
            let copyDB = db + "_copy"
            _ = try await tab.run(Self.parent, askedBy: .person)
            _ = try await tab.run("""
                CREATE TABLE rt (
                  id bigint unsigned NOT NULL AUTO_INCREMENT,
                  email varchar(255) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin NOT NULL COMMENT 'login',
                  title varchar(40) DEFAULT 'untitled',
                  qty int NOT NULL,
                  amount decimal(16,4) DEFAULT '0.0000',
                  changed datetime(3) DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3),
                  flags bit(3) DEFAULT b'101',
                  uid varchar(36) DEFAULT (uuid()),
                  body text,
                  status enum('new','done') NOT NULL DEFAULT 'new',
                  doc json,
                  parent_id int unsigned DEFAULT NULL,
                  twice int GENERATED ALWAYS AS ((`qty` * 2)) VIRTUAL,
                  upper_title varchar(40) GENERATED ALWAYS AS (upper(`title`)) STORED,
                  secret int DEFAULT NULL /*!80023 INVISIBLE */,
                  PRIMARY KEY (id),
                  UNIQUE KEY uq_email (email),
                  KEY ix_mix (title(10), qty DESC) COMMENT 'mixed' INVISIBLE,
                  KEY ix_func ((lower(`title`))),
                  KEY ix_parent (parent_id),
                  FULLTEXT KEY ft_body (body),
                  CONSTRAINT fk_rt_parent FOREIGN KEY (parent_id) REFERENCES parent (id) ON DELETE SET NULL ON UPDATE CASCADE,
                  CONSTRAINT ck_rt_qty CHECK ((`qty` >= 0)),
                  CONSTRAINT ck_rt_amount CHECK ((`amount` < 1000)) /*!80016 NOT ENFORCED */
                ) ENGINE=InnoDB AUTO_INCREMENT=100 DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci STATS_PERSISTENT=0 ROW_FORMAT=DYNAMIC COMMENT='round trip'
                """, askedBy: .person)
            _ = try await tab.run("CREATE DATABASE `\(copyDB)`", askedBy: .person)
            do {
                let a = try await session.schema.design(database: db, table: "rt")
                #expect(a.columns.count == 15 && a.indexes.count == 6 && a.foreignKeys.count == 1 && a.checks.count == 2)
                #expect(a.options == "STATS_PERSISTENT=0 ROW_FORMAT=DYNAMIC" && a.autoIncrement == 100 && a.comment == "round trip")
                var copy = a.withoutIdentity()
                copy.database = copyDB
                // Constraint names are unique per database, so the copy lives in a second one.
                let create = try TableAlter.createStatement(for: copy)
                _ = try await tab.run(create, askedBy: .person)
                let b = try await session.schema.design(database: copyDB, table: "rt")
                #expect(a.withoutIdentity(keepName: false) == b.withoutIdentity(keepName: false), "\(create)")
                #expect(try TableAlter.statements(from: a, to: a).isEmpty)
            } catch {
                _ = try? await tab.run("DROP DATABASE `\(copyDB)`", askedBy: .person)
                throw error
            }
            _ = try await tab.run("DROP DATABASE `\(copyDB)`", askedBy: .person)
        }
    }

    @Test func runnerStopsAtTheFirstFailure() async throws {
        try await TestDB.withScratchDatabase { _, tab, _ in
            let report = await TableAlterRunner.run(["CREATE TABLE a (id int)", "ALTER TABLE missing ADD x int", "CREATE TABLE b (id int)"], on: tab, askedBy: .person)
            #expect(report.ran == ["CREATE TABLE a (id int)"])
            #expect(report.failed == "ALTER TABLE missing ADD x int")
            #expect(report.notRun == ["CREATE TABLE b (id int)"])
            #expect(report.error?.contains("1146") == true)
        }
    }

    @Test func enginesAndCollations() async throws {
        let session = try await TestDB.session()
        let engines = try await session.schema.engines()
        let collations = try await session.schema.collations()
        await session.close()
        #expect(engines.first == "InnoDB")
        #expect(collations.contains { $0.collation == "utf8mb4_bin" && $0.charset == "utf8mb4" })
    }
}
