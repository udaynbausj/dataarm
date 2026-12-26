import Foundation
import Testing
@testable import DataArmCore

@Suite(.enabled(if: TestDB.available))
struct SchemaReaderTests {
    private func withSchema<T>(_ body: (SchemaReader) async throws -> T) async throws -> T {
        let session = try await TestDB.session()
        do {
            let result = try await body(session.schema)
            await session.close()
            return result
        } catch {
            await session.close()
            throw error
        }
    }

    @Test func listsDatabases() async throws {
        let names = try await withSchema { try await $0.databases() }
        #expect(names.contains("dataarm_shop"))
        #expect(names.contains("dataarm_empty"))
        #expect(names.contains("information_schema"))
        #expect(names == names.sorted())
    }

    @Test func listsTablesAndViews() async throws {
        let tables = try await withSchema { try await $0.tables(in: "dataarm_shop") }
        let names = tables.map(\.name).filter { !$0.hasPrefix("scratch") }
        #expect(names == ["all_types", "audit_log", "customers", "order_tags", "orders", "paid_orders",
                          "products", "seed_done"])
        let byName = Dictionary(uniqueKeysWithValues: tables.map { ($0.name, $0) })
        #expect(byName["paid_orders"]?.kind == .view)
        #expect(byName["paid_orders"]?.comment == "")
        #expect(byName["paid_orders"]?.estimatedRows == nil)
        #expect(byName["customers"]?.kind == .table)
        #expect(byName["customers"]?.engine == "InnoDB")
        #expect(byName["customers"]?.comment == "People who buy things")
        #expect(byName["customers"]?.database == "dataarm_shop")
        #expect(byName["orders"]?.estimatedRows != nil)
    }

    @Test func emptyDatabaseHasNoTables() async throws {
        let tables = try await withSchema { try await $0.tables(in: "dataarm_empty") }
        #expect(tables.isEmpty)
    }

    @Test func listsRoutines() async throws {
        let routines = try await withSchema { try await $0.routines(in: "dataarm_shop") }
        #expect(routines == [
            RoutineSummary(database: "dataarm_shop", name: "customer_order_count", kind: .procedure),
            RoutineSummary(database: "dataarm_shop", name: "price_with_tax", kind: .function),
        ])
    }

    @Test func columnNamesForAutocompleteInOneQuery() async throws {
        let columns = try await withSchema { try await $0.columnNames(in: "dataarm_shop") }
        #expect(columns["customers"] == ["id", "email", "full_name", "country", "created_at"])
        #expect(columns["order_tags"] == ["order_id", "tag", "added_by"])
        #expect(columns["paid_orders"] == ["id", "email", "title", "quantity", "placed_at"])
        #expect(columns["all_types"]?.count == 30)
    }

    @Test func customersStructure() async throws {
        let s = try await withSchema { try await $0.structure(database: "dataarm_shop", table: "customers") }
        #expect(s.table.name == "customers" && s.table.kind == .table)
        #expect(s.columns.map(\.name) == ["id", "email", "full_name", "country", "created_at"])
        #expect(s.columns.map(\.position) == [1, 2, 3, 4, 5])
        let id = s.columns[0]
        #expect(id.columnType == "bigint unsigned" && id.kind == .integer)
        #expect(id.isPrimaryKey && id.isAutoIncrement && !id.isNullable)
        #expect(id.extra == "auto_increment")
        let email = s.columns[1]
        #expect(email.columnType == "varchar(255)" && email.kind == .text && !email.isPrimaryKey)
        #expect(email.charset == "utf8mb4" && email.collation == "utf8mb4_0900_ai_ci")
        let country = s.columns[3]
        #expect(country.isNullable && country.defaultValue == nil)
        let created = s.columns[4]
        #expect(created.kind == .datetime && created.defaultValue == "CURRENT_TIMESTAMP(3)")
        #expect(created.extra == "")
        #expect(created.charset == nil)

        #expect(s.primaryKey == ["id"])
        #expect(s.indexes == [
            IndexDefinition(name: "PRIMARY", columns: ["id"], isUnique: true, isPrimary: true, type: "BTREE"),
            IndexDefinition(name: "idx_customers_country", columns: ["country"], isUnique: false, isPrimary: false, type: "BTREE"),
            IndexDefinition(name: "uq_customers_email", columns: ["email"], isUnique: true, isPrimary: false, type: "BTREE"),
        ])
        #expect(s.foreignKeys.isEmpty)
        #expect(s.createStatement.hasPrefix("CREATE TABLE `customers`"))
        #expect(s.createStatement.contains("COMMENT='People who buy things'"))
    }

    @Test func ordersStructure() async throws {
        let s = try await withSchema { try await $0.structure(database: "dataarm_shop", table: "orders") }
        #expect(s.primaryKey == ["id"])
        // InnoDB adds an index for the product foreign key on its own; the customer key reuses ours.
        #expect(s.indexes.map(\.name) == ["PRIMARY", "fk_orders_product", "idx_orders_customer"])
        #expect(s.indexes.first { $0.name == "idx_orders_customer" }?.columns == ["customer_id", "placed_at"])
        #expect(s.foreignKeys == [
            ForeignKeyDefinition(name: "fk_orders_customer", columns: ["customer_id"], referencedDatabase: "dataarm_shop",
                                 referencedTable: "customers", referencedColumns: ["id"],
                                 onUpdate: "NO ACTION", onDelete: "CASCADE"),
            ForeignKeyDefinition(name: "fk_orders_product", columns: ["product_id"], referencedDatabase: "dataarm_shop",
                                 referencedTable: "products", referencedColumns: ["id"],
                                 onUpdate: "NO ACTION", onDelete: "NO ACTION"),
        ])
        let status = try #require(s.columns.first { $0.name == "status" })
        #expect(status.kind == .enumeration)
        #expect(status.allowedValues == ["PENDING", "PAID", "SHIPPED", "CANCELLED"])
        #expect(status.defaultValue == "PENDING")
        let note = try #require(s.columns.first { $0.name == "note" })
        #expect(note.kind == .text && note.isNullable)
    }

    @Test func orderTagsHasATwoColumnPrimaryKey() async throws {
        let s = try await withSchema { try await $0.structure(database: "dataarm_shop", table: "order_tags") }
        #expect(s.primaryKey == ["order_id", "tag"])
        #expect(s.columns.map(\.isPrimaryKey) == [true, true, false])
    }

    @Test func auditLogHasNoPrimaryKey() async throws {
        let s = try await withSchema { try await $0.structure(database: "dataarm_shop", table: "audit_log") }
        #expect(s.primaryKey.isEmpty)
        #expect(s.indexes.isEmpty)
        #expect(s.columns.allSatisfy { !$0.isPrimaryKey })
    }

    @Test func viewStructure() async throws {
        let s = try await withSchema { try await $0.structure(database: "dataarm_shop", table: "paid_orders") }
        #expect(s.table.kind == .view)
        #expect(s.columns.map(\.name) == ["id", "email", "title", "quantity", "placed_at"])
        #expect(s.createStatement.contains("VIEW `paid_orders`"))
        #expect(s.indexes.isEmpty && s.primaryKey.isEmpty)
    }

    @Test func allTypesKinds() async throws {
        let s = try await withSchema { try await $0.structure(database: "dataarm_shop", table: "all_types") }
        let kinds = Dictionary(uniqueKeysWithValues: s.columns.map { ($0.name, $0.kind) })
        #expect(kinds["c_bool"] == .boolean)
        #expect(kinds["c_tinyint"] == .integer)
        #expect(kinds["c_decimal"] == .decimal)
        #expect(kinds["c_double"] == .float)
        #expect(kinds["c_bit"] == .bit)
        #expect(kinds["c_longtext"] == .text)
        #expect(kinds["c_blob"] == .binary)
        #expect(kinds["c_time"] == .time)
        #expect(kinds["c_timestamp"] == .datetime)
        #expect(kinds["c_year"] == .year)
        #expect(kinds["c_json"] == .json)
        #expect(kinds["c_point"] == .geometry)
        #expect(s.columns.first { $0.name == "c_set" }?.allowedValues == ["x", "y", "z"])
        #expect(s.columns.first { $0.name == "c_enum" }?.allowedValues == ["a", "b", "c"])
    }

    @Test func missingTableIsAnError() async throws {
        try await withSchema { schema in
            await expectDataArmError({ try await schema.structure(database: "dataarm_shop", table: "nope") }) {
                if case .invalid = $0 { return true }
                return false
            }
        }
    }

    @Test func trickyEnumValuesRoundTrip() async throws {
        try await TestDB.withScratchDatabase { session, tab, db in
            _ = try await tab.run(#"""
                CREATE TABLE t (
                    e ENUM('a,b', 'it''s', 'back\\slash', '', 'q"d', 'x\'y', 'two  spaces'),
                    s SET('p q', 'it''s'),
                    id INT, other INT,
                    PRIMARY KEY (other, id),
                    KEY by_expr ((id + 1)),
                    CONSTRAINT fk_self FOREIGN KEY (id, other) REFERENCES t (other, id) ON UPDATE CASCADE
                )
                """#, askedBy: .person)
            let s = try await session.schema.structure(database: db, table: "t")
            let e = try #require(s.columns.first { $0.name == "e" })
            #expect(e.allowedValues == ["a,b", "it's", #"back\slash"#, "", "q\"d", "x'y", "two  spaces"])
            #expect(s.columns.first { $0.name == "s" }?.allowedValues == ["p q", "it's"])
            #expect(s.primaryKey == ["other", "id"])
            #expect(s.indexes.first { $0.name == "by_expr" }?.columns.first?.hasPrefix("(") == true)
            #expect(s.foreignKeys.first?.columns == ["id", "other"])
            #expect(s.foreignKeys.first?.referencedColumns == ["other", "id"])
            #expect(s.foreignKeys.first?.onUpdate == "CASCADE")

            // The values we parsed are the values the server stores.
            _ = try await tab.run("SET SESSION foreign_key_checks = 0", askedBy: .person)
            for value in e.allowedValues {
                _ = try await tab.run("INSERT INTO t (e, id, other) VALUES (\(SQLQuote.string(value)), 1, 1)", askedBy: .person)
                let back = try await tab.run("SELECT e FROM t")
                #expect(back.rows == [[.text(value)]])
                _ = try await tab.run("DELETE FROM t", askedBy: .person)
            }
        }
    }
}

@Suite struct ColumnTypeParsingTests {
    @Test func enumValues() {
        #expect(ColumnTypes.allowedValues(columnType: "enum('a','b')") == ["a", "b"])
        #expect(ColumnTypes.allowedValues(columnType: "enum('a,b','it''s','')") == ["a,b", "it's", ""])
        #expect(ColumnTypes.allowedValues(columnType: #"enum('back\\slash','new\nline')"#) == [#"back\slash"#, "new\nline"])
        #expect(ColumnTypes.allowedValues(columnType: "set('x','y')") == ["x", "y"])
        #expect(ColumnTypes.allowedValues(columnType: "varchar(10)") == [])
        #expect(ColumnTypes.allowedValues(columnType: "enum('日本','🙂')") == ["日本", "🙂"])
    }

    @Test func kinds() {
        #expect(ColumnTypes.kind(dataType: "tinyint", columnType: "tinyint(1)") == .boolean)
        #expect(ColumnTypes.kind(dataType: "tinyint", columnType: "tinyint(1) unsigned") == .integer)
        #expect(ColumnTypes.kind(dataType: "tinyint", columnType: "tinyint") == .integer)
        #expect(ColumnTypes.kind(dataType: "bigint", columnType: "bigint unsigned") == .integer)
        #expect(ColumnTypes.kind(dataType: "decimal", columnType: "decimal(10,2)") == .decimal)
        #expect(ColumnTypes.kind(dataType: "mediumblob", columnType: "mediumblob") == .binary)
        #expect(ColumnTypes.kind(dataType: "multipolygon", columnType: "multipolygon") == .geometry)
        #expect(ColumnTypes.kind(dataType: "something", columnType: "something") == .other)
    }
}
