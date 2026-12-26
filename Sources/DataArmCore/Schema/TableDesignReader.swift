import Foundation

extension SchemaReader {
    /// Everything the Modify Table dialog edits, read from information_schema (and the table options line of
    /// `SHOW CREATE TABLE`, the only place that has them all).
    public func design(database: String, table: String) async throws -> TableDesign {
        let db = SQLQuote.string(database)
        let tb = SQLQuote.string(table)
        let where_ = "TABLE_SCHEMA = \(db) AND TABLE_NAME = \(tb)"

        let info = try await textRows("""
            SELECT t.ENGINE, t.TABLE_COLLATION, t.TABLE_COMMENT, c.CHARACTER_SET_NAME, t.TABLE_TYPE
            FROM information_schema.TABLES t
            LEFT JOIN information_schema.COLLATIONS c ON c.COLLATION_NAME = t.TABLE_COLLATION
            WHERE t.TABLE_SCHEMA = \(db) AND t.TABLE_NAME = \(tb)
            """)
        guard let t = info.first else { throw DataArmError.invalid("Table \(database).\(table) does not exist.") }
        guard !(t[4] ?? "").uppercased().contains("VIEW") else { throw DataArmError.invalid("\(table) is a view, not a table.") }
        let engine = t[0] ?? "InnoDB"
        let tableCollation = t[1]
        var design = TableDesign(database: database, name: table, originalName: table, comment: t[2] ?? "", engine: engine,
                                 charset: t[3], collation: tableCollation)

        // Options and AUTO_INCREMENT from the last line of SHOW CREATE TABLE.
        let create = try await textRows("SHOW CREATE TABLE " + SQLQuote.qualified(database: database, table: table))
        if let ddl = create.first?.dropFirst().first ?? nil {
            let parsed = Self.tableOptions(fromCreate: ddl)
            design.options = parsed.options
            design.autoIncrement = parsed.autoIncrement
        }

        for r in try await textRows("""
            SELECT COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT, EXTRA, CHARACTER_SET_NAME, COLLATION_NAME,
                   COLUMN_COMMENT, GENERATION_EXPRESSION
            FROM information_schema.COLUMNS WHERE \(where_) ORDER BY ORDINAL_POSITION
            """) {
            let name = r[0] ?? ""
            let extra = (r[4] ?? "").lowercased()
            let nullable = r[2] == "YES"
            var c = TableDesign.Column(originalName: name, name: name, type: r[1] ?? "", nullable: nullable)
            c.autoIncrement = extra.contains("auto_increment")
            c.invisible = extra.contains("invisible")
            if extra.contains("virtual generated") || extra.contains("stored generated") {
                c.generated = .init(stored: extra.contains("stored generated"), expression: r[8] ?? "")
            }
            if let d = r[3] {
                c.defaultValue = extra.contains("default_generated") ? .expression(d) : .literal(d)
            } else {
                c.defaultValue = nullable && c.generated == nil && !c.autoIncrement ? .null : .none
            }
            if let range = extra.range(of: "on update ") {
                let raw = r[4] ?? ""
                let start = raw.index(raw.startIndex, offsetBy: extra.distance(from: extra.startIndex, to: range.upperBound))
                c.onUpdate = raw[start...].split(separator: " ").first.map(String.init)
            }
            // A column that just follows the table's collation shows none, so a new column and a loaded one compare equal.
            if let coll = r[6], coll.lowercased() != tableCollation?.lowercased() {
                c.charset = r[5]
                c.collation = coll
            }
            c.comment = r[7] ?? ""
            design.columns.append(c)
        }

        let defaultAlgorithm: TableDesign.IndexAlgorithm = ["MEMORY", "HEAP"].contains(engine.uppercased()) ? .hash : .btree
        for r in try await textRows("""
            SELECT INDEX_NAME, NON_UNIQUE, COLUMN_NAME, SUB_PART, COLLATION, INDEX_TYPE, IS_VISIBLE, INDEX_COMMENT, EXPRESSION
            FROM information_schema.STATISTICS WHERE \(where_)
            ORDER BY INDEX_NAME = 'PRIMARY' DESC, INDEX_NAME, SEQ_IN_INDEX
            """) {
            let name = r[0] ?? ""
            let part = TableDesign.IndexPart(column: r[2] ?? "", length: r[3].flatMap { Int($0) }, descending: r[4] == "D",
                                             expression: r[2] == nil ? r[8] : nil)
            if design.indexes.last?.originalName == name {
                design.indexes[design.indexes.count - 1].parts.append(part)
                continue
            }
            let type = (r[5] ?? "").uppercased()
            let kind: TableDesign.IndexKind = name == "PRIMARY" ? .primary : type == "FULLTEXT" ? .fulltext
                : type == "SPATIAL" ? .spatial : r[1] == "0" ? .unique : .normal
            let algorithm = TableDesign.IndexAlgorithm(rawValue: type)
            design.indexes.append(TableDesign.Index(originalName: name, name: name, kind: kind, parts: [part],
                                                    algorithm: algorithm == defaultAlgorithm ? nil : algorithm,
                                                    comment: r[7] ?? "", visible: r[6] != "NO"))
        }

        for r in try await textRows("""
            SELECT k.CONSTRAINT_NAME, k.COLUMN_NAME, k.REFERENCED_TABLE_SCHEMA, k.REFERENCED_TABLE_NAME,
                   k.REFERENCED_COLUMN_NAME, rc.UPDATE_RULE, rc.DELETE_RULE
            FROM information_schema.KEY_COLUMN_USAGE k
            JOIN information_schema.REFERENTIAL_CONSTRAINTS rc
              ON rc.CONSTRAINT_SCHEMA = k.CONSTRAINT_SCHEMA AND rc.CONSTRAINT_NAME = k.CONSTRAINT_NAME AND rc.TABLE_NAME = k.TABLE_NAME
            WHERE k.TABLE_SCHEMA = \(db) AND k.TABLE_NAME = \(tb) AND k.REFERENCED_TABLE_NAME IS NOT NULL
            ORDER BY k.CONSTRAINT_NAME, k.ORDINAL_POSITION
            """) {
            let name = r[0] ?? ""
            if design.foreignKeys.last?.originalName == name {
                design.foreignKeys[design.foreignKeys.count - 1].columns.append(r[1] ?? "")
                design.foreignKeys[design.foreignKeys.count - 1].referencedColumns.append(r[4] ?? "")
                continue
            }
            design.foreignKeys.append(TableDesign.ForeignKey(
                originalName: name, name: name, columns: [r[1] ?? ""], referencedDatabase: r[2] ?? database,
                referencedTable: r[3] ?? "", referencedColumns: [r[4] ?? ""],
                onUpdate: TableDesign.ReferentialAction(rawValue: r[5] ?? "") ?? .noAction,
                onDelete: TableDesign.ReferentialAction(rawValue: r[6] ?? "") ?? .noAction))
        }

        for r in try await textRows("""
            SELECT cc.CONSTRAINT_NAME, cc.CHECK_CLAUSE, tc.ENFORCED
            FROM information_schema.TABLE_CONSTRAINTS tc
            JOIN information_schema.CHECK_CONSTRAINTS cc
              ON cc.CONSTRAINT_SCHEMA = tc.CONSTRAINT_SCHEMA AND cc.CONSTRAINT_NAME = tc.CONSTRAINT_NAME
            WHERE tc.TABLE_SCHEMA = \(db) AND tc.TABLE_NAME = \(tb) AND tc.CONSTRAINT_TYPE = 'CHECK'
            ORDER BY cc.CONSTRAINT_NAME
            """) {
            let name = r[0] ?? ""
            design.checks.append(TableDesign.Check(originalName: name, name: name, expression: r[1] ?? "", enforced: r[2] != "NO"))
        }
        return design
    }

    /// Storage engines the server offers, InnoDB first.
    public func engines() async throws -> [String] {
        let rows = try await textRows("SELECT ENGINE FROM information_schema.ENGINES WHERE SUPPORT IN ('YES', 'DEFAULT') ORDER BY ENGINE")
        let names = rows.compactMap { $0.first ?? nil }
        return names.filter { $0 == "InnoDB" } + names.filter { $0 != "InnoDB" }
    }

    /// Every collation, sorted, with its character set.
    public func collations() async throws -> [(collation: String, charset: String)] {
        try await textRows("SELECT COLLATION_NAME, CHARACTER_SET_NAME FROM information_schema.COLLATIONS ORDER BY COLLATION_NAME")
            .map { ($0[0] ?? "", $0[1] ?? "") }
    }

    /// Splits the options line of `SHOW CREATE TABLE` (`) ENGINE=InnoDB AUTO_INCREMENT=5 … COMMENT='x'`) into
    /// AUTO_INCREMENT and the options the dialog does not show as their own fields.
    public static func tableOptions(fromCreate ddl: String) -> (options: String, autoIncrement: UInt64?) {
        guard let line = ddl.split(separator: "\n").last(where: { $0.hasPrefix(")") }) else { return ("", nil) }
        var words: [String] = []
        var current = ""
        var quote = false
        var text = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
        // COMMENT is always last and is read from information_schema instead.
        if let r = text.range(of: " COMMENT='") ?? (text.hasPrefix("COMMENT='") ? text.range(of: "COMMENT='") : nil) {
            text = String(text[..<r.lowerBound])
        }
        for ch in text {
            if ch == "'" { quote.toggle() }
            if ch == " " && !quote { if !current.isEmpty { words.append(current) }; current = ""; continue }
            current.append(ch)
        }
        if !current.isEmpty { words.append(current) }
        var auto: UInt64?
        var kept: [String] = []
        var i = 0
        while i < words.count {
            let w = words[i]
            let key = w.split(separator: "=", maxSplits: 1).first.map { $0.uppercased() } ?? ""
            if w.uppercased() == "DEFAULT" { i += 1; continue }
            switch key {
            case "ENGINE", "CHARSET", "COLLATE", "CHARACTER": break
            case "AUTO_INCREMENT": auto = w.split(separator: "=").last.flatMap { UInt64($0) }
            default: kept.append(w)
            }
            i += 1
        }
        return (kept.joined(separator: " "), auto)
    }

    private func textRows(_ sql: String) async throws -> [[String?]] {
        try await session.runOnControl(sql).rows.map { row in
            row.map { cell -> String? in
                switch cell {
                case .null: return nil
                case .text(let s): return s
                case .bytes(let d): return String(decoding: d, as: UTF8.self)
                }
            }
        }
    }
}
