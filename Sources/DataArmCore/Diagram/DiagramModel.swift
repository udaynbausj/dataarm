import Foundation

/// What the diagram draws: tables with their columns, and the foreign keys between them.

public struct DiagramColumn: Hashable, Sendable {
    public var name: String
    /// Type as MySQL prints it, e.g. `bigint unsigned`.
    public var type: String
    public var comment: String
    public var isPrimaryKey: Bool
    public var isForeignKey: Bool
    /// Part of any index (the primary key counts too).
    public var isIndexed: Bool
    public var isNullable: Bool

    public init(name: String, type: String, comment: String = "", isPrimaryKey: Bool = false,
                isForeignKey: Bool = false, isIndexed: Bool = false, isNullable: Bool = true) {
        self.name = name
        self.type = type
        self.comment = comment
        self.isPrimaryKey = isPrimaryKey
        self.isForeignKey = isForeignKey
        self.isIndexed = isIndexed
        self.isNullable = isNullable
    }
}

public struct DiagramTable: Hashable, Sendable, Identifiable {
    public var name: String
    public var kind: TableKind
    public var comment: String
    public var columns: [DiagramColumn]

    public var id: String { name }

    public init(name: String, kind: TableKind = .table, comment: String = "", columns: [DiagramColumn] = []) {
        self.name = name
        self.kind = kind
        self.comment = comment
        self.columns = columns
    }
}

/// One foreign key. `fromColumns` (in `fromTable`) point at `toColumns` (in `toTable`).
public struct DiagramRelation: Hashable, Sendable {
    /// Where the line comes from. Only `.declared` exists in the database; the rest live in DataArm only.
    public enum Source: Hashable, Sendable {
        case declared
        case guessed(VirtualConfidence, String)
        /// A guess the user accepted.
        case confirmed(String)
        case manual
    }

    public var source: Source = .declared
    public var isVirtual: Bool { source != .declared }
    public var constraint: String
    public var fromTable: String
    public var fromColumns: [String]
    public var toTable: String
    public var toColumns: [String]
    public var onDelete: String
    public var onUpdate: String

    public init(constraint: String, fromTable: String, fromColumns: [String], toTable: String, toColumns: [String],
                onDelete: String = "", onUpdate: String = "", source: Source = .declared) {
        self.source = source
        self.constraint = constraint
        self.fromTable = fromTable
        self.fromColumns = fromColumns
        self.toTable = toTable
        self.toColumns = toColumns
        self.onDelete = onDelete
        self.onUpdate = onUpdate
    }

    /// `orders.customer_id → customers.id · ON DELETE CASCADE`
    public var summary: String {
        var s = "\(fromTable).\(fromColumns.joined(separator: ", ")) → \(toTable).\(toColumns.joined(separator: ", "))"
        let rules = [("DELETE", onDelete), ("UPDATE", onUpdate)]
            .filter { !$0.1.isEmpty && $0.1 != "NO ACTION" && $0.1 != "RESTRICT" }
            .map { "ON \($0.0) \($0.1)" }
        if !rules.isEmpty { s += " · " + rules.joined(separator: " · ") }
        return s
    }
}

public struct DiagramModel: Sendable {
    public var database: String
    public var tables: [DiagramTable]
    public var relations: [DiagramRelation]
    /// Guessed, confirmed and manual links. Never written to the database.
    public var virtualRelations: [DiagramRelation]

    public init(database: String, tables: [DiagramTable], relations: [DiagramRelation],
                virtualRelations: [DiagramRelation] = []) {
        self.database = database
        self.tables = tables
        self.relations = relations
        self.virtualRelations = virtualRelations
    }

    public func table(named name: String) -> DiagramTable? { tables.first { $0.name == name } }

    /// `name` plus every table it references and every table that references it (one hop).
    public func neighbourhood(of name: String) -> DiagramModel {
        var keep: Set<String> = [name]
        for r in relations + virtualRelations {
            if r.fromTable == name { keep.insert(r.toTable) }
            if r.toTable == name { keep.insert(r.fromTable) }
        }
        return restricted(to: keep)
    }

    public func restricted(to names: Set<String>) -> DiagramModel {
        DiagramModel(database: database, tables: tables.filter { names.contains($0.name) },
                     relations: relations.filter { names.contains($0.fromTable) && names.contains($0.toTable) },
                     virtualRelations: virtualRelations.filter { names.contains($0.fromTable) && names.contains($0.toTable) })
    }
}

// MARK: - Putting the three query results together (pure, tested without a database)

public struct DiagramColumnRow: Sendable {
    public var table: String, column: String, type: String, nullable: Bool, comment: String
    public init(table: String, column: String, type: String, nullable: Bool, comment: String) {
        self.table = table; self.column = column; self.type = type; self.nullable = nullable; self.comment = comment
    }
}

public struct DiagramIndexRow: Sendable {
    public var table: String, column: String, isPrimary: Bool
    public init(table: String, column: String, isPrimary: Bool) {
        self.table = table; self.column = column; self.isPrimary = isPrimary
    }
}

public struct DiagramForeignKeyRow: Sendable {
    public var constraint: String, table: String, column: String
    public var referencedSchema: String, referencedTable: String, referencedColumn: String
    public var onDelete: String, onUpdate: String
    public init(constraint: String, table: String, column: String, referencedSchema: String, referencedTable: String,
                referencedColumn: String, onDelete: String, onUpdate: String) {
        self.constraint = constraint; self.table = table; self.column = column
        self.referencedSchema = referencedSchema; self.referencedTable = referencedTable
        self.referencedColumn = referencedColumn; self.onDelete = onDelete; self.onUpdate = onUpdate
    }
}

extension DiagramModel {
    /// Rows must arrive ordered by table and then column position (foreign key rows by constraint and position).
    /// Foreign keys into another database are dropped: that table is not in this diagram.
    public static func assemble(database: String, tables: [TableSummary], columns: [DiagramColumnRow],
                                indexes: [DiagramIndexRow], foreignKeys: [DiagramForeignKeyRow]) -> DiagramModel {
        var primary: [String: Set<String>] = [:]
        var indexed: [String: Set<String>] = [:]
        for i in indexes {
            indexed[i.table, default: []].insert(i.column)
            if i.isPrimary { primary[i.table, default: []].insert(i.column) }
        }
        var fk: [String: Set<String>] = [:]
        var relations: [DiagramRelation] = []
        var last: (key: String, index: Int)?
        let known = Set(tables.map(\.name))
        for r in foreignKeys where r.referencedSchema == database && known.contains(r.referencedTable) {
            fk[r.table, default: []].insert(r.column)
            let key = r.table + "\u{1}" + r.constraint
            if let last, last.key == key {
                relations[last.index].fromColumns.append(r.column)
                relations[last.index].toColumns.append(r.referencedColumn)
            } else {
                relations.append(DiagramRelation(constraint: r.constraint, fromTable: r.table, fromColumns: [r.column],
                                                 toTable: r.referencedTable, toColumns: [r.referencedColumn],
                                                 onDelete: r.onDelete, onUpdate: r.onUpdate))
                last = (key, relations.count - 1)
            }
        }
        var byTable: [String: [DiagramColumn]] = [:]
        for c in columns {
            byTable[c.table, default: []].append(DiagramColumn(
                name: c.column, type: c.type, comment: c.comment,
                isPrimaryKey: primary[c.table]?.contains(c.column) == true,
                isForeignKey: fk[c.table]?.contains(c.column) == true,
                isIndexed: indexed[c.table]?.contains(c.column) == true,
                isNullable: c.nullable))
        }
        let out = tables.map {
            DiagramTable(name: $0.name, kind: $0.kind, comment: $0.comment, columns: byTable[$0.name] ?? [])
        }
        return DiagramModel(database: database, tables: out, relations: relations)
    }
}
