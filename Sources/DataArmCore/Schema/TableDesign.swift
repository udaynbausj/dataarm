import Foundation

/// A table as the Modify Table dialog edits it: columns, keys and indexes, foreign keys, checks and table options.
///
/// Every part keeps an `id` (stable while editing) and the name it had on the server (`originalName`, `nil` for
/// something new). `TableAlter` uses `originalName` to tell a rename from a drop plus an add, so nothing is ever
/// matched by its position.
public struct TableDesign: Hashable, Sendable {
    public var database: String
    public var name: String
    /// The name on the server; `nil` for a table that does not exist yet.
    public var originalName: String?
    public var comment: String
    public var engine: String
    /// The table's default character set and collation. `nil` means the database's default.
    public var charset: String?
    public var collation: String?
    /// Other table options as `KEY=VALUE` words, e.g. `ROW_FORMAT=DYNAMIC STATS_PERSISTENT=0`.
    public var options: String
    /// The next AUTO_INCREMENT value, when the server shows one.
    public var autoIncrement: UInt64?
    /// In table order.
    public var columns: [Column]
    /// The primary key, unique keys and plain, fulltext and spatial indexes.
    public var indexes: [Index]
    public var foreignKeys: [ForeignKey]
    public var checks: [Check]

    public init(database: String, name: String, originalName: String? = nil, comment: String = "", engine: String = "InnoDB",
                charset: String? = nil, collation: String? = nil, options: String = "", autoIncrement: UInt64? = nil,
                columns: [Column] = [], indexes: [Index] = [], foreignKeys: [ForeignKey] = [], checks: [Check] = []) {
        self.database = database
        self.name = name
        self.originalName = originalName
        self.comment = comment
        self.engine = engine
        self.charset = charset
        self.collation = collation
        self.options = options
        self.autoIncrement = autoIncrement
        self.columns = columns
        self.indexes = indexes
        self.foreignKeys = foreignKeys
        self.checks = checks
    }

    public var isNew: Bool { originalName == nil }
    public var primaryKey: Index? { indexes.first { $0.kind == .primary } }

    public func column(named name: String) -> Column? {
        columns.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// What "New ▸ Table…" starts with: one `id BIGINT UNSIGNED AUTO_INCREMENT` primary key column.
    public static func newTable(database: String, name: String = "new_table") -> TableDesign {
        TableDesign(database: database, name: name,
                    columns: [Column(name: "id", type: "bigint unsigned", nullable: false, autoIncrement: true)],
                    indexes: [Index(name: "PRIMARY", kind: .primary, parts: [IndexPart(column: "id")])])
    }

    /// The same design with identities cleared, for comparing two loads of equal tables.
    public func withoutIdentity(keepName: Bool = true) -> TableDesign {
        var d = self
        let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        d.originalName = nil
        // The same definition written two ways compares equal: type case, a nullable column's implicit NULL default.
        for i in d.columns.indices {
            d.columns[i].id = zero
            d.columns[i].originalName = nil
            d.columns[i].type = TypeText.normalized(d.columns[i].type)
            d.columns[i].defaultValue = d.columns[i].effectiveDefault
            d.columns[i].onUpdate = d.columns[i].onUpdate?.uppercased()
            if let coll = d.columns[i].collation, d.columns[i].charset == nil { d.columns[i].charset = Self.charset(ofCollation: coll) }
        }
        for i in d.indexes.indices { d.indexes[i].id = zero; d.indexes[i].originalName = nil }
        for i in d.foreignKeys.indices {
            d.foreignKeys[i].id = zero
            d.foreignKeys[i].originalName = nil
            if d.foreignKeys[i].referencedDatabase.isEmpty { d.foreignKeys[i].referencedDatabase = database }
        }
        for i in d.checks.indices { d.checks[i].id = zero; d.checks[i].originalName = nil }
        // The server lists these by name; the dialog in the order they were made.
        d.indexes.sort { ($0.kind == .primary ? 0 : 1, $0.name) < ($1.kind == .primary ? 0 : 1, $1.name) }
        d.foreignKeys.sort { $0.name < $1.name }
        d.checks.sort { $0.name < $1.name }
        if let c = d.collation, d.charset == nil { d.charset = Self.charset(ofCollation: c) }
        if !keepName { d.name = ""; d.database = "" }
        d.autoIncrement = nil
        return d
    }
}

// MARK: - Parts

extension TableDesign {
    public enum ColumnDefault: Hashable, Sendable {
        /// No DEFAULT clause. For a nullable column this is the same as `.null`.
        case none
        case null
        /// A value, written as a quoted string (or bare for `b'…'` / `0x…` on binary types).
        case literal(String)
        /// An expression, e.g. `CURRENT_TIMESTAMP(3)` or `uuid()`.
        case expression(String)
    }

    public struct Generated: Hashable, Sendable {
        public var stored: Bool
        public var expression: String
        public init(stored: Bool, expression: String) {
            self.stored = stored
            self.expression = expression
        }
    }

    public struct Column: Hashable, Sendable, Identifiable {
        public var id: UUID
        public var originalName: String?
        public var name: String
        /// The full type as MySQL writes it: `decimal(16,4)`, `int unsigned`, `enum('a','b')`.
        public var type: String
        public var nullable: Bool
        public var defaultValue: ColumnDefault
        /// e.g. `CURRENT_TIMESTAMP(3)`.
        public var onUpdate: String?
        public var autoIncrement: Bool
        /// `nil` when the column uses the table's default.
        public var charset: String?
        public var collation: String?
        public var comment: String
        public var generated: Generated?
        public var invisible: Bool

        public init(id: UUID = UUID(), originalName: String? = nil, name: String, type: String, nullable: Bool = true,
                    defaultValue: ColumnDefault = .none, onUpdate: String? = nil, autoIncrement: Bool = false,
                    charset: String? = nil, collation: String? = nil, comment: String = "", generated: Generated? = nil,
                    invisible: Bool = false) {
            self.id = id
            self.originalName = originalName
            self.name = name
            self.type = type
            self.nullable = nullable
            self.defaultValue = defaultValue
            self.onUpdate = onUpdate
            self.autoIncrement = autoIncrement
            self.charset = charset
            self.collation = collation
            self.comment = comment
            self.generated = generated
            self.invisible = invisible
        }

        /// The default that applies: a nullable column without one defaults to NULL.
        public var effectiveDefault: ColumnDefault {
            if generated != nil || autoIncrement { return .none }
            if case .none = defaultValue, nullable { return .null }
            return defaultValue
        }

        /// The lower-case first word of the type: `varchar`, `int`, `enum`.
        public var baseType: String { TypeText.base(type) }

        /// Types that cannot have a literal default (MySQL only takes an expression for these).
        public var isBlobLike: Bool {
            ["tinyblob", "blob", "mediumblob", "longblob", "tinytext", "text", "mediumtext", "longtext", "json",
             "geometry", "point", "linestring", "polygon", "multipoint", "multilinestring", "multipolygon",
             "geometrycollection", "geomcollection"].contains(baseType)
        }

        /// Types with a character set and collation.
        public var isTextual: Bool {
            ["char", "varchar", "tinytext", "text", "mediumtext", "longtext", "enum", "set"].contains(baseType)
        }

        /// Same definition (everything but the name and identity).
        public func sameDefinition(as o: Column) -> Bool {
            TypeText.normalized(type) == TypeText.normalized(o.type) && nullable == o.nullable
                && effectiveDefault == o.effectiveDefault && onUpdate?.lowercased() == o.onUpdate?.lowercased()
                && autoIncrement == o.autoIncrement && charset?.lowercased() == o.charset?.lowercased()
                && collation?.lowercased() == o.collation?.lowercased() && comment == o.comment
                && generated == o.generated && invisible == o.invisible
        }
    }

    public enum IndexKind: String, Hashable, Sendable, CaseIterable {
        case primary = "Primary", unique = "Unique", normal = "Index", fulltext = "Fulltext", spatial = "Spatial"
    }

    public enum IndexAlgorithm: String, Hashable, Sendable, CaseIterable {
        case btree = "BTREE", hash = "HASH"
    }

    public struct IndexPart: Hashable, Sendable {
        /// The column; empty for a functional part.
        public var column: String
        /// Prefix length, e.g. 10 for `name(10)`.
        public var length: Int?
        public var descending: Bool
        /// A functional part's expression, e.g. `(lower(`email`))`.
        public var expression: String?

        public init(column: String, length: Int? = nil, descending: Bool = false, expression: String? = nil) {
            self.column = column
            self.length = length
            self.descending = descending
            self.expression = expression
        }
    }

    public struct Index: Hashable, Sendable, Identifiable {
        public var id: UUID
        public var originalName: String?
        /// `PRIMARY` for the primary key.
        public var name: String
        public var kind: IndexKind
        public var parts: [IndexPart]
        /// `nil` means the engine's default (BTREE for InnoDB).
        public var algorithm: IndexAlgorithm?
        public var comment: String
        public var visible: Bool

        public init(id: UUID = UUID(), originalName: String? = nil, name: String, kind: IndexKind, parts: [IndexPart],
                    algorithm: IndexAlgorithm? = nil, comment: String = "", visible: Bool = true) {
            self.id = id
            self.originalName = originalName
            self.name = name
            self.kind = kind
            self.parts = parts
            self.algorithm = algorithm
            self.comment = comment
            self.visible = visible
        }

        /// Primary and unique keys: what the dialog lists under "keys".
        public var isKey: Bool { kind == .primary || kind == .unique }
        public var columnNames: [String] { parts.map { $0.expression ?? $0.column } }
    }

    public enum ReferentialAction: String, Hashable, Sendable, CaseIterable {
        case restrict = "RESTRICT", cascade = "CASCADE", setNull = "SET NULL", noAction = "NO ACTION", setDefault = "SET DEFAULT"
    }

    public struct ForeignKey: Hashable, Sendable, Identifiable {
        public var id: UUID
        public var originalName: String?
        public var name: String
        public var columns: [String]
        public var referencedDatabase: String
        public var referencedTable: String
        public var referencedColumns: [String]
        public var onUpdate: ReferentialAction
        public var onDelete: ReferentialAction

        public init(id: UUID = UUID(), originalName: String? = nil, name: String, columns: [String], referencedDatabase: String,
                    referencedTable: String, referencedColumns: [String], onUpdate: ReferentialAction = .noAction,
                    onDelete: ReferentialAction = .noAction) {
            self.id = id
            self.originalName = originalName
            self.name = name
            self.columns = columns
            self.referencedDatabase = referencedDatabase
            self.referencedTable = referencedTable
            self.referencedColumns = referencedColumns
            self.onUpdate = onUpdate
            self.onDelete = onDelete
        }
    }

    public struct Check: Hashable, Sendable, Identifiable {
        public var id: UUID
        public var originalName: String?
        public var name: String
        public var expression: String
        public var enforced: Bool

        public init(id: UUID = UUID(), originalName: String? = nil, name: String, expression: String, enforced: Bool = true) {
            self.id = id
            self.originalName = originalName
            self.name = name
            self.expression = expression
            self.enforced = enforced
        }
    }
}

// MARK: - SQL text for each part

extension TableDesign {
    public var qualifiedName: String { SQLQuote.qualified(database: database, table: name) }

    /// `int unsigned NOT NULL DEFAULT '0' COMMENT 'x'`: everything after the column's name.
    public func definitionSQL(of c: Column) -> String {
        var out = c.type.trimmingCharacters(in: .whitespaces)
        if let collation = c.collation, !collation.isEmpty {
            let cs = c.charset ?? TableDesign.charset(ofCollation: collation)
            out += " CHARACTER SET \(cs) COLLATE \(collation)"
        } else if let cs = c.charset, !cs.isEmpty {
            out += " CHARACTER SET \(cs)"
        }
        if let g = c.generated {
            out += " GENERATED ALWAYS AS \(SQLText.parenthesized(g.expression)) \(g.stored ? "STORED" : "VIRTUAL")"
        }
        out += c.nullable ? " NULL" : " NOT NULL"
        if c.generated == nil, !c.autoIncrement {
            switch c.defaultValue {
            case .none: break
            case .null: if !c.isBlobLike { out += " DEFAULT NULL" }
            case .literal(let v): out += " DEFAULT " + Self.literalDefault(v, for: c)
            case .expression(let e): out += " DEFAULT " + (SQLText.isBareTimeFunction(e) ? e : SQLText.parenthesized(e))
            }
            if let u = c.onUpdate, !u.isEmpty { out += " ON UPDATE \(u)" }
        }
        if c.invisible { out += " INVISIBLE" }
        if c.autoIncrement { out += " AUTO_INCREMENT" }
        if !c.comment.isEmpty { out += " COMMENT \(SQLQuote.string(c.comment))" }
        return out
    }

    static func literalDefault(_ v: String, for c: Column) -> String {
        let b = c.baseType
        if b == "bit" || b == "binary" || b == "varbinary" {
            if v.range(of: "^b'[01]*'$", options: .regularExpression) != nil
                || v.range(of: "^0x[0-9A-Fa-f]+$", options: .regularExpression) != nil { return v }
        }
        return SQLQuote.string(v)
    }

    /// `PRIMARY KEY (`id`)`, `UNIQUE KEY `uq` (`a`,`b`(10) DESC) USING HASH COMMENT 'x' INVISIBLE`.
    public func definitionSQL(of i: Index) -> String {
        let parts = i.parts.map { p -> String in
            if let e = p.expression { return SQLText.parenthesized(e) + (p.descending ? " DESC" : "") }
            return SQLQuote.identifier(p.column) + (p.length.map { "(\($0))" } ?? "") + (p.descending ? " DESC" : "")
        }.joined(separator: ", ")
        var out: String
        switch i.kind {
        case .primary: out = "PRIMARY KEY (\(parts))"
        case .unique: out = "UNIQUE KEY \(SQLQuote.identifier(i.name)) (\(parts))"
        case .normal: out = "KEY \(SQLQuote.identifier(i.name)) (\(parts))"
        case .fulltext: out = "FULLTEXT KEY \(SQLQuote.identifier(i.name)) (\(parts))"
        case .spatial: out = "SPATIAL KEY \(SQLQuote.identifier(i.name)) (\(parts))"
        }
        if let a = i.algorithm, i.kind != .fulltext, i.kind != .spatial { out += " USING \(a.rawValue)" }
        if !i.comment.isEmpty { out += " COMMENT \(SQLQuote.string(i.comment))" }
        if !i.visible { out += " INVISIBLE" }
        return out
    }

    public func definitionSQL(of f: ForeignKey) -> String {
        let target = f.referencedDatabase.isEmpty || f.referencedDatabase == database
            ? SQLQuote.identifier(f.referencedTable)
            : SQLQuote.qualified(database: f.referencedDatabase, table: f.referencedTable)
        var out = "CONSTRAINT \(SQLQuote.identifier(f.name)) FOREIGN KEY (\(f.columns.map(SQLQuote.identifier).joined(separator: ", ")))"
            + " REFERENCES \(target) (\(f.referencedColumns.map(SQLQuote.identifier).joined(separator: ", ")))"
        if f.onDelete != .noAction { out += " ON DELETE \(f.onDelete.rawValue)" }
        if f.onUpdate != .noAction { out += " ON UPDATE \(f.onUpdate.rawValue)" }
        return out
    }

    public func definitionSQL(of c: Check) -> String {
        "CONSTRAINT \(SQLQuote.identifier(c.name)) CHECK \(SQLText.parenthesized(c.expression))" + (c.enforced ? "" : " NOT ENFORCED")
    }

    /// `utf8mb4_0900_ai_ci` → `utf8mb4`. Every MySQL collation name starts with its character set.
    public static func charset(ofCollation c: String) -> String {
        if c == "binary" { return "binary" }
        return c.split(separator: "_").first.map(String.init) ?? c
    }

    /// Table options for CREATE TABLE.
    func tableOptionsSQL() -> String {
        var parts = ["ENGINE=\(engine)"]
        if let collation, !collation.isEmpty {
            parts.append("DEFAULT CHARSET=\(charset ?? Self.charset(ofCollation: collation)) COLLATE=\(collation)")
        } else if let charset, !charset.isEmpty {
            parts.append("DEFAULT CHARSET=\(charset)")
        }
        if let autoIncrement, autoIncrement > 1 { parts.append("AUTO_INCREMENT=\(autoIncrement)") }
        let opts = options.trimmingCharacters(in: .whitespaces)
        if !opts.isEmpty { parts.append(opts) }
        if !comment.isEmpty { parts.append("COMMENT=\(SQLQuote.string(comment))") }
        return parts.joined(separator: " ")
    }
}

// MARK: - Text helpers

/// Small pieces of SQL text handling the generator needs. Expressions and types are typed by the user as SQL;
/// these check them lightly so one field can never smuggle a second statement in.
public enum SQLText {
    /// `(expr)` unless the whole text is already one parenthesized group.
    public static func parenthesized(_ e: String) -> String {
        let t = e.trimmingCharacters(in: .whitespacesAndNewlines)
        return isWrapped(t) ? t : "(\(t))"
    }

    static func isWrapped(_ t: String) -> Bool {
        guard t.hasPrefix("("), t.hasSuffix(")") else { return false }
        var depth = 0
        var quote: Character?
        for (i, ch) in t.enumerated() {
            if let q = quote { if ch == q { quote = nil }; continue }
            if ch == "'" || ch == "\"" || ch == "`" { quote = ch; continue }
            if ch == "(" { depth += 1 }
            if ch == ")" { depth -= 1; if depth == 0 && i < t.count - 1 { return false } }
        }
        return depth == 0
    }

    /// CURRENT_TIMESTAMP, NOW(), LOCALTIME(3)…: the defaults MySQL takes without parentheses.
    public static func isBareTimeFunction(_ e: String) -> Bool {
        e.range(of: "^(current_timestamp|now|localtime|localtimestamp)(\\(\\d*\\))?$", options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Why this text cannot go into a statement as an expression or type, or `nil` when it can.
    /// Rejects `;`, comments and unbalanced quotes or parentheses outside of quotes.
    public static func problem(in text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return "Empty" }
        var depth = 0
        var quote: Character?
        let chars = Array(t)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if let q = quote {
                if ch == "\\" && q != "`" { i += 2; continue }
                if ch == q {
                    if i + 1 < chars.count && chars[i + 1] == q { i += 2; continue }
                    quote = nil
                }
                i += 1
                continue
            }
            switch ch {
            case "'", "\"", "`": quote = ch
            case "(": depth += 1
            case ")": depth -= 1; if depth < 0 { return "Unbalanced parentheses" }
            case ";": return "No ; allowed"
            case "#": return "No comments allowed"
            case "-": if i + 1 < chars.count && chars[i + 1] == "-" { return "No comments allowed" }
            case "/": if i + 1 < chars.count && chars[i + 1] == "*" { return "No comments allowed" }
            default: break
            }
            i += 1
        }
        if quote != nil { return "Unclosed quote" }
        if depth != 0 { return "Unbalanced parentheses" }
        return nil
    }
}

/// Column type text: `VARCHAR(50)` and `varchar(50)` are the same type.
public enum TypeText {
    public static func base(_ type: String) -> String {
        let t = type.trimmingCharacters(in: .whitespaces).lowercased()
        let end = t.firstIndex(where: { !($0.isLetter || $0.isNumber || $0 == "_") }) ?? t.endIndex
        return String(t[..<end])
    }

    /// Lower case outside quotes, single spaces, no space before `(`.
    public static func normalized(_ type: String) -> String {
        var out = ""
        var quote: Character?
        var lastSpace = false
        for ch in type.trimmingCharacters(in: .whitespaces) {
            if let q = quote { out.append(ch); if ch == q { quote = nil }; continue }
            if ch == "'" || ch == "\"" { quote = ch; out.append(ch); lastSpace = false; continue }
            if ch.isWhitespace { lastSpace = true; continue }
            if lastSpace && ch != "(" && ch != ")" && ch != "," && !out.hasSuffix("(") && !out.hasSuffix(",") { out.append(" ") }
            lastSpace = false
            out.append(contentsOf: ch.lowercased())
        }
        return out
    }

    /// The numbers in `varchar(255)` / `decimal(16,4)`.
    public static func arguments(_ type: String) -> [Int] {
        guard let open = type.firstIndex(of: "("), let close = type[open...].firstIndex(of: ")") else { return [] }
        return type[type.index(after: open)..<close].split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// `enum('a','b')` → `["a", "b"]`.
    public static func enumValues(_ type: String) -> [String] {
        ColumnTypes.allowedValues(columnType: type)
    }
}
