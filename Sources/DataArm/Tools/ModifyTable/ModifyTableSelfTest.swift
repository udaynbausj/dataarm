import AppKit
import DataArmCore

/// `--selftest-modify`: drives the Modify dialog's model the way the UI does, against a scratch database on the
/// Docker MySQL (port 33306 only), and prints PASS / FAIL. No window comes to the front.
@MainActor
enum ModifyTableSelfTest {
    private static var failures = 0

    static func run() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task {
            await runAll()
            print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
            fflush(stdout)
            exit(failures == 0 ? 0 : 1)
        }
        NSApplication.shared.run()
    }

    private static func check(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
        if ok { print("PASS \(name)") } else { failures += 1; print("FAIL \(name) \(detail())") }
        fflush(stdout)
    }

    private static func runAll() async {
        let profile = ConnectionProfile(name: "selftest", group: nil, environment: .local, color: .green, host: "127.0.0.1", port: 33306,
                                        user: "root", database: nil, tls: .preferred, readOnly: false)
        precondition(profile.port != 3306)
        let session = Session(profile: profile, password: "dataarm")
        do { try await session.open() } catch { check(false, "connect to Docker MySQL", error.dataArmMessage); return }
        let db = "dataarm_modify_selftest_" + UUID().uuidString.prefix(6).lowercased()
        guard let tab = try? await session.makeQueryConnection() else { check(false, "open a connection"); return }
        do {
            _ = try await tab.run("CREATE DATABASE `\(db)`", askedBy: .person)
            try await tab.use(database: db)
            _ = try await tab.run("CREATE TABLE owners (id int unsigned NOT NULL PRIMARY KEY, name varchar(40) NOT NULL)", askedBy: .person)
            _ = try await tab.run("INSERT INTO owners VALUES (1, 'a')", askedBy: .person)
            _ = try await tab.run("""
                CREATE TABLE pets (
                  id bigint unsigned NOT NULL AUTO_INCREMENT,
                  nick varchar(40) NOT NULL,
                  weight int DEFAULT NULL,
                  owner_id int unsigned DEFAULT NULL,
                  born date DEFAULT NULL,
                  PRIMARY KEY (id),
                  KEY ix_nick (nick)
                )
                """, askedBy: .person)
            _ = try await tab.run("INSERT INTO pets (nick, weight, owner_id) VALUES ('rex', 12, 1), ('tom', 4, NULL)", askedBy: .person)
            await editAndApply(session, tab, db)
            gates()
        } catch {
            check(false, "set up scratch tables", error.dataArmMessage)
        }
        _ = try? await tab.run("DROP DATABASE IF EXISTS `\(db)`", askedBy: .person)
        await tab.close()
        await session.close()
    }

    private static func editAndApply(_ session: Session, _ tab: QueryConnection, _ db: String) async {
        guard let design = try? await session.schema.design(database: db, table: "pets") else { check(false, "read the design"); return }
        let m = ModifyTableModel(original: design, connectionName: "selftest", readOnly: false)
        check(m.statements.isEmpty && m.previewSQL.isEmpty && !m.canApply, "unchanged table: no SQL, OK disabled")

        let tree = ModifyTreeView(frame: NSRect(x: 0, y: 0, width: 360, height: 600))
        tree.model = m
        tree.reload()
        check(tree.rowTitles.prefix(3) == ["pets", "columns", "id"], "tree starts with table, columns, id", "\(tree.rowTitles)")

        // Rename a column, change a type: the same calls the form makes.
        let nick = m.design.column(named: "nick")!.id
        m.select(.column(nick))
        m.renameColumn(nick, to: "name")
        m.updateColumn(nick, field: "type") { $0.type = "varchar(80)" }
        check(m.design.indexes.first { $0.name == "ix_nick" }?.parts.first?.column == "name", "rename follows into the index")
        check(m.previewSQL.contains("CHANGE COLUMN `nick` `name` varchar(80) NOT NULL"), "Preview shows CHANGE COLUMN", m.previewSQL)

        // Add an index on weight with ＋ while the column is selected.
        let weight = m.design.column(named: "weight")!.id
        m.select(.column(weight))
        m.add(.index)
        check(m.previewSQL.contains("ADD KEY `ix_pets_weight` (`weight`)"), "＋ Index on the selected column", m.previewSQL)

        // Replace the primary key: (id) → (id, name).
        if let pk = m.design.primaryKey { m.updateIndex(pk.id, field: "parts") { $0.parts.append(.init(column: "name")) } }
        check(m.previewSQL.contains("DROP PRIMARY KEY") && m.previewSQL.contains("ADD PRIMARY KEY (`id`, `name`)"), "primary key replaced", m.previewSQL)

        // A foreign key to owners.
        let owner = m.design.column(named: "owner_id")!.id
        m.select(.column(owner))
        m.add(.foreignKey)
        if case .foreignKey(let f) = m.selection {
            m.updateForeignKey(f, field: "target") { $0.referencedTable = "owners"; $0.referencedColumns = ["id"]; $0.onDelete = .setNull }
        }
        check(m.previewSQL.contains("FOREIGN KEY (`owner_id`) REFERENCES `owners` (`id`) ON DELETE SET NULL"), "foreign key in Preview", m.previewSQL)
        check(m.failure == nil && m.canApply, "edit is valid", m.failure ?? "")
        check(m.mark(column: m.column(nick)!) == .changed, "renamed column is marked changed")

        // Undo / redo: four steps back to the type change, then forward again.
        let full = m.design
        m.undo()
        check(m.design.foreignKeys.first?.referencedTable == "", "undo takes back the target table")
        m.undo(); m.undo()
        check(m.design.primaryKey?.parts.count == 1 && m.design.foreignKeys.isEmpty, "undo walks back through the primary key and foreign key")
        m.redo(); m.redo(); m.redo()
        check(m.design == full, "redo restores every step")

        // Invalid edit: OK disabled, a red message.
        let auto = m.design.column(named: "id")!.id
        m.updateColumn(auto, field: "name") { $0.name = "" }
        check(!m.canApply && m.issue(auto, "Name") != nil, "empty name blocks OK and shows next to the field")
        m.undo()
        check(m.canApply, "undo clears the error")

        // Apply, read back, compare.
        let statements = m.statements
        let report = await TableAlterRunner.run(statements, on: tab, askedBy: .person)
        check(report.succeeded, "apply \(statements.count) statement(s)", report.error ?? "")
        check(m.risks.contains { $0.text.hasPrefix("MySQL adds an index `fk_pets_owner_id_target`") }, "risk note names the index MySQL adds")
        if let back = try? await session.schema.design(database: db, table: "pets") {
            check(((try? TableAlter.statements(from: back, to: back)) ?? ["x"]).isEmpty, "nothing left to do after applying")
            // The one difference allowed: the index MySQL made for the new foreign key, which the note announced.
            var trimmed = back
            trimmed.indexes.removeAll { $0.name == "fk_pets_owner_id_target" }
            check(trimmed.withoutIdentity() == m.design.withoutIdentity(), "read back equals the edit", "\(trimmed.withoutIdentity())\n\(m.design.withoutIdentity())")
        } else {
            check(false, "read back")
        }

        // Read-only model: edits are ignored, the Preview still works.
        let ro = ModifyTableModel(original: design, connectionName: "ro", readOnly: true)
        ro.renameColumn(ro.design.columns[0].id, to: "zzz")
        check(ro.design == design && !ro.canApply, "read-only dialog changes nothing")

        // New ▸ Table…: CREATE TABLE in the Preview.
        let n = ModifyTableModel(original: TableDesign.newTable(database: db, name: "notes"), connectionName: "selftest", readOnly: false)
        check(n.previewSQL.hasPrefix("CREATE TABLE `\(db)`.`notes`") && n.canApply, "New Table previews CREATE TABLE", n.previewSQL)
        let created = await TableAlterRunner.run(n.statements, on: tab, askedBy: .person)
        check(created.succeeded, "CREATE TABLE runs", created.error ?? "")
    }

    private static func gates() {
        let stmts = ["ALTER TABLE `d`.`t`\n    ADD COLUMN `x` int NULL", "ALTER TABLE `d`.`t`\n    ADD CONSTRAINT `f` FOREIGN KEY (`x`) REFERENCES `o` (`id`)"]
        var p = ConnectionProfile(name: "replica", group: nil, environment: .production, color: .red, host: "h", port: 33306, user: "u",
                                  database: nil, tls: .preferred, readOnly: true)
        if case .refuse = ModifyApplyGate.decide(profile: p, tableName: "t", statements: stmts, risks: []) {
            check(true, "read-only connection refuses OK")
        } else { check(false, "read-only connection refuses OK") }
        p.readOnly = false
        if case .confirmByTyping(let word, let text) = ModifyApplyGate.decide(profile: p, tableName: "t", statements: stmts,
                                                                             risks: [.init(.warning, "May rebuild the table")]) {
            check(word == "t" && text.contains("PRODUCTION") && text.contains("cannot undo DDL") && text.contains("ADD COLUMN `x`")
                  && text.contains("May rebuild"), "production asks to type the table name, shows SQL, risks and the DDL note", text)
        } else { check(false, "production asks to type the table name") }
        p.environment = .local
        check(ModifyApplyGate.decide(profile: p, tableName: "t", statements: stmts, risks: []) == .run, "local runs without asking")
        let a = ModifyTableSheet.productionConfirm(word: "t", message: "x", table: "t")
        check((a.accessoryView as? NSTextField)?.placeholderString == "t" && a.buttons.first?.title == "Modify", "confirm has the name field")
    }
}
