import Foundation

/// Turns an edit of a `TableDesign` into the DDL that makes the server match it.
///
/// One `ALTER TABLE` with comma-separated clauses where MySQL allows it. Separate statements only where needed:
/// `RENAME TABLE` first when the name changed, and new foreign keys after the rest when the same edit also drops
/// foreign keys (MySQL refuses to add and drop foreign keys in one table-copying ALTER).
public enum TableAlter {
    public struct Failure: Error, Equatable, CustomStringConvertible, Sendable {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var description: String { message }
    }

    /// One problem with an edit, shown next to the field it belongs to.
    public struct Issue: Hashable, Sendable {
        /// The column, index, foreign key or check; `nil` for the table itself.
        public var element: UUID?
        /// The field's label in the dialog: Name, Type, Default, Columns, …
        public var field: String
        public var message: String
        public init(element: UUID?, field: String, message: String) {
            self.element = element
            self.field = field
            self.message = message
        }
    }

    public struct Risk: Hashable, Sendable {
        public enum Level: Int, Comparable, Sendable {
            case note, warning, dataLoss
            public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
        }
        public var level: Level
        public var text: String
        public init(_ level: Level, _ text: String) {
            self.level = level
            self.text = text
        }
    }

    // MARK: Statements

    /// The DDL for the edit, in the order to run it. No change gives an empty list.
    /// Throws `Failure` when the edit is invalid or cannot be expressed safely.
    public static func statements(from original: TableDesign, to edited: TableDesign) throws -> [String] {
        if edited.isNew { return [try createStatement(for: edited)] }
        if let first = validate(edited).first { throw Failure(first.message) }
        guard edited.database == original.database else { throw Failure("Moving a table to another database is not supported here.") }

        var out: [String] = []
        let oldTarget = SQLQuote.qualified(database: original.database, table: original.originalName ?? original.name)
        let target = edited.qualifiedName
        if (original.originalName ?? original.name) != edited.name {
            out.append("RENAME TABLE \(oldTarget) TO \(target)")
        }

        // Columns: which original column each edited one came from.
        let originalColumns = Dictionary(original.columns.map { ($0.originalName ?? $0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let originalOrder = original.columns.map { $0.originalName ?? $0.name }
        var keptFrom: [UUID: TableDesign.Column] = [:]
        var claimed = Set<String>()
        for c in edited.columns {
            guard let from = c.originalName, let o = originalColumns[from] else { continue }
            guard claimed.insert(from).inserted else { throw Failure("Two columns claim to be `\(from)`.") }
            keptFrom[c.id] = o
        }
        let droppedColumns = originalOrder.filter { !claimed.contains($0) }
        var renamed: [String: String] = [:]
        for c in edited.columns { if let o = keptFrom[c.id] { renamed[o.name] = c.name } }
        for (old, new) in renamed where old != new {
            try checkRenameDependencies(old: old, new: new, original: original, edited: edited)
        }

        // Columns that keep their place: the longest run of kept columns already in their old order.
        let keptPositions = edited.columns.compactMap { c in keptFrom[c.id].flatMap { o in originalOrder.firstIndex(of: o.originalName ?? o.name) } }
        let staying = Set(longestIncreasingRun(keptPositions))

        var drops: [String] = []
        var columnClauses: [String] = []
        var late: [String] = []

        for name in droppedColumns { drops.append("DROP COLUMN \(SQLQuote.identifier(name))") }
        for (i, c) in edited.columns.enumerated() {
            let position = i == 0 ? "FIRST" : "AFTER \(SQLQuote.identifier(edited.columns[i - 1].name))"
            let def = edited.definitionSQL(of: c)
            guard let o = keptFrom[c.id] else {
                let trailing = edited.columns[i...].allSatisfy { keptFrom[$0.id] == nil }
                columnClauses.append("ADD COLUMN \(SQLQuote.identifier(c.name)) \(def)" + (trailing ? "" : " \(position)"))
                continue
            }
            let oldPos = originalOrder.firstIndex(of: o.originalName ?? o.name) ?? -1
            let moved = !staying.contains(oldPos)
            let changed = !c.sameDefinition(as: o)
            let isRenamed = o.name != c.name
            if !moved && !changed && !isRenamed { continue }
            if !moved && !changed {
                columnClauses.append("RENAME COLUMN \(SQLQuote.identifier(o.name)) TO \(SQLQuote.identifier(c.name))")
            } else if isRenamed {
                columnClauses.append("CHANGE COLUMN \(SQLQuote.identifier(o.name)) \(SQLQuote.identifier(c.name)) \(def)" + (moved ? " \(position)" : ""))
            } else {
                columnClauses.append("MODIFY COLUMN \(SQLQuote.identifier(c.name)) \(def)" + (moved ? " \(position)" : ""))
            }
        }

        // Indexes and keys. An original index is compared after following column renames and drops.
        func translate(_ parts: [TableDesign.IndexPart]) -> [TableDesign.IndexPart] {
            parts.compactMap { p in
                guard p.expression == nil else { return p }
                if droppedColumns.contains(p.column) { return nil }
                var q = p
                q.column = renamed[p.column] ?? p.column
                return q
            }
        }
        let originalIndexes = Dictionary(original.indexes.map { ($0.originalName ?? $0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var claimedIndexes = Set<String>()
        var indexDrops: [String] = []
        var indexAdds: [String] = []
        var indexTweaks: [String] = []
        func dropIndex(_ i: TableDesign.Index) -> String {
            i.kind == .primary ? "DROP PRIMARY KEY" : "DROP INDEX \(SQLQuote.identifier(i.originalName ?? i.name))"
        }
        for i in edited.indexes {
            guard let from = i.originalName, let o = originalIndexes[from], claimedIndexes.insert(from).inserted else {
                indexAdds.append("ADD " + edited.definitionSQL(of: i))
                continue
            }
            var o2 = o
            o2.parts = translate(o.parts)
            let sameShape = o2.kind == i.kind && o2.parts == i.parts && o2.algorithm == i.algorithm && o2.comment == i.comment
            if sameShape && o.name == i.name && o.visible == i.visible { continue }
            if sameShape && o.name == i.name {
                indexTweaks.append("ALTER INDEX \(SQLQuote.identifier(i.name)) \(i.visible ? "VISIBLE" : "INVISIBLE")")
            } else if sameShape && o.visible == i.visible && i.kind != .primary {
                indexTweaks.append("RENAME INDEX \(SQLQuote.identifier(o.name)) TO \(SQLQuote.identifier(i.name))")
            } else {
                indexDrops.append(dropIndex(o))
                indexAdds.append("ADD " + edited.definitionSQL(of: i))
            }
        }
        for o in original.indexes where !claimedIndexes.contains(o.originalName ?? o.name) {
            // MySQL drops an index by itself when every column in it is dropped.
            if !o.parts.isEmpty && translate(o.parts).isEmpty { continue }
            indexDrops.append(dropIndex(o))
        }
        // The primary key goes first among the additions, as MySQL lists it.
        indexAdds.sort { a, b in a.hasPrefix("ADD PRIMARY") && !b.hasPrefix("ADD PRIMARY") }

        // Foreign keys: changed ones are dropped and added again.
        let originalFKs = Dictionary(original.foreignKeys.map { ($0.originalName ?? $0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var claimedFKs = Set<String>()
        var fkDrops: [String] = []
        var fkAdds: [String] = []
        for f in edited.foreignKeys {
            if let from = f.originalName, let o = originalFKs[from], claimedFKs.insert(from).inserted {
                var o2 = o
                if droppedColumns.contains(where: o.columns.contains) {
                    fkDrops.append("DROP FOREIGN KEY \(SQLQuote.identifier(o.name))")
                    fkAdds.append("ADD " + edited.definitionSQL(of: f))
                    continue
                }
                o2.columns = o.columns.map { renamed[$0] ?? $0 }
                if o2.referencedTable == original.name && o2.referencedDatabase == original.database {
                    // A key that points at its own table follows the table's and the columns' new names.
                    o2.referencedTable = edited.name
                    o2.referencedColumns = o.referencedColumns.map { renamed[$0] ?? $0 }
                }
                var e2 = f
                if e2.referencedDatabase.isEmpty { e2.referencedDatabase = edited.database }
                o2.id = e2.id
                o2.originalName = e2.originalName
                if o2 == e2 { continue }
                fkDrops.append("DROP FOREIGN KEY \(SQLQuote.identifier(o.name))")
            }
            fkAdds.append("ADD " + edited.definitionSQL(of: f))
        }
        for o in original.foreignKeys where !claimedFKs.contains(o.originalName ?? o.name) {
            fkDrops.append("DROP FOREIGN KEY \(SQLQuote.identifier(o.name))")
        }

        // Checks.
        let originalChecks = Dictionary(original.checks.map { ($0.originalName ?? $0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var claimedChecks = Set<String>()
        var checkDrops: [String] = []
        var checkAdds: [String] = []
        for c in edited.checks {
            if let from = c.originalName, let o = originalChecks[from], claimedChecks.insert(from).inserted {
                if o.name == c.name && o.expression == c.expression {
                    if o.enforced != c.enforced {
                        checkAdds.append("ALTER CHECK \(SQLQuote.identifier(c.name)) \(c.enforced ? "ENFORCED" : "NOT ENFORCED")")
                    }
                    continue
                }
                checkDrops.append("DROP CHECK \(SQLQuote.identifier(o.name))")
            }
            checkAdds.append("ADD " + edited.definitionSQL(of: c))
        }
        for o in original.checks where !claimedChecks.contains(o.originalName ?? o.name) {
            checkDrops.append("DROP CHECK \(SQLQuote.identifier(o.name))")
        }

        // Table options.
        var options: [String] = []
        if edited.engine.caseInsensitiveCompare(original.engine) != .orderedSame { options.append("ENGINE=\(edited.engine)") }
        if (edited.collation ?? "").lowercased() != (original.collation ?? "").lowercased(), let coll = edited.collation, !coll.isEmpty {
            options.append("DEFAULT CHARSET=\(edited.charset ?? TableDesign.charset(ofCollation: coll)) COLLATE=\(coll)")
        } else if (edited.charset ?? "").lowercased() != (original.charset ?? "").lowercased(), let cs = edited.charset, !cs.isEmpty {
            options.append("DEFAULT CHARSET=\(cs)")
        }
        if edited.comment != original.comment { options.append("COMMENT=\(SQLQuote.string(edited.comment))") }
        if edited.autoIncrement != original.autoIncrement, let n = edited.autoIncrement { options.append("AUTO_INCREMENT=\(n)") }
        options += try optionChanges(from: original.options, to: edited.options)

        // Assemble: drops first, then column changes in their final order, then additions, then options.
        let addFKsLater = !fkDrops.isEmpty && !fkAdds.isEmpty
        var main = fkDrops + checkDrops + indexDrops + drops + columnClauses + indexAdds + indexTweaks + checkAdds
        if addFKsLater { late = fkAdds } else { main += fkAdds }
        main += options
        if !main.isEmpty { out.append("ALTER TABLE \(target)\n    " + main.joined(separator: ",\n    ")) }
        if !late.isEmpty { out.append("ALTER TABLE \(target)\n    " + late.joined(separator: ",\n    ")) }
        return out
    }

    /// `CREATE TABLE` for a design (New ▸ Table…, and the round-trip tests).
    public static func createStatement(for d: TableDesign) throws -> String {
        if let first = validate(d).first { throw Failure(first.message) }
        var lines = d.columns.map { "\(SQLQuote.identifier($0.name)) \(d.definitionSQL(of: $0))" }
        let ordered = d.indexes.filter { $0.kind == .primary } + d.indexes.filter { $0.kind != .primary }
        lines += ordered.map { d.definitionSQL(of: $0) }
        lines += d.foreignKeys.map { d.definitionSQL(of: $0) }
        lines += d.checks.map { d.definitionSQL(of: $0) }
        return "CREATE TABLE \(d.qualifiedName) (\n    " + lines.joined(separator: ",\n    ") + "\n) " + d.tableOptionsSQL()
    }

    // MARK: Validation

    /// Everything wrong with a design, in dialog order. Empty means it can be applied.
    public static func validate(_ d: TableDesign) -> [Issue] {
        var issues: [Issue] = []
        func add(_ e: UUID?, _ f: String, _ m: String) { issues.append(Issue(element: e, field: f, message: m)) }
        if d.name.trimmingCharacters(in: .whitespaces).isEmpty { add(nil, "Name", "The table needs a name.") }
        if d.columns.isEmpty { add(nil, "Name", "A table needs at least one column.") }
        if let p = optionsProblem(d.options) { add(nil, "Options", p) }
        if d.engine.range(of: "^[A-Za-z0-9_]+$", options: .regularExpression) == nil { add(nil, "Engine", "Not an engine name.") }
        for v in [d.collation, d.charset].compactMap({ $0 }) where !v.isEmpty && v.range(of: "^[A-Za-z0-9_]+$", options: .regularExpression) == nil {
            add(nil, "Collation", "Not a collation name.")
        }

        var seen = Set<String>()
        var autoCount = 0
        for c in d.columns {
            let n = c.name.trimmingCharacters(in: .whitespaces)
            if n.isEmpty { add(c.id, "Name", "The column needs a name.") }
            else if !seen.insert(n.lowercased()).inserted { add(c.id, "Name", "Another column is called \(n).") }
            if let p = typeProblem(c.type) { add(c.id, "Type", p) }
            if !c.nullable, case .null = c.defaultValue { add(c.id, "Default", "A NOT NULL column cannot default to NULL.") }
            if case .expression(let e) = c.defaultValue, let p = SQLText.problem(in: e) { add(c.id, "Default", p) }
            if let u = c.onUpdate, !u.isEmpty, !SQLText.isBareTimeFunction(u) { add(c.id, "On Update", "Only CURRENT_TIMESTAMP (or NOW()) can go here.") }
            if let g = c.generated {
                if let p = SQLText.problem(in: g.expression) { add(c.id, "Generated", p) }
                if c.autoIncrement { add(c.id, "Auto Increment", "A generated column cannot be auto increment.") }
                if c.defaultValue != .none && c.defaultValue != .null { add(c.id, "Default", "A generated column cannot have a default.") }
            }
            if c.autoIncrement {
                autoCount += 1
                if autoCount == 2 { add(c.id, "Auto Increment", "Only one column can be auto increment.") }
                if c.defaultValue != .none && c.defaultValue != .null { add(c.id, "Default", "An auto increment column cannot have a default.") }
                let keyed = d.indexes.contains { $0.parts.first?.column.lowercased() == c.name.lowercased() && $0.kind != .fulltext && $0.kind != .spatial }
                if !keyed { add(c.id, "Auto Increment", "An auto increment column must be the first column of a key or index.") }
            }
        }

        var indexNames = Set<String>()
        var primaries = 0
        for i in d.indexes {
            if i.kind == .primary {
                primaries += 1
                if primaries == 2 { add(i.id, "Kind", "A table has only one primary key.") }
                if !i.visible { add(i.id, "Visible", "The primary key cannot be invisible.") }
            } else {
                let n = i.name.trimmingCharacters(in: .whitespaces)
                if n.isEmpty { add(i.id, "Name", "The index needs a name.") }
                else if n.uppercased() == "PRIMARY" { add(i.id, "Name", "PRIMARY is the primary key's name.") }
                else if !indexNames.insert(n.lowercased()).inserted { add(i.id, "Name", "Another index is called \(n).") }
            }
            if i.parts.isEmpty { add(i.id, "Columns", "The index has no columns.") }
            for p in i.parts {
                if let e = p.expression { if let pr = SQLText.problem(in: e) { add(i.id, "Columns", pr) }; continue }
                if d.column(named: p.column) == nil { add(i.id, "Columns", "There is no column \(p.column).") }
                if let l = p.length, l <= 0 { add(i.id, "Columns", "A prefix length must be above zero.") }
            }
        }

        var fkNames = Set<String>()
        for f in d.foreignKeys {
            let n = f.name.trimmingCharacters(in: .whitespaces)
            if n.isEmpty { add(f.id, "Name", "The foreign key needs a name.") }
            else if !fkNames.insert(n.lowercased()).inserted { add(f.id, "Name", "Another foreign key is called \(n).") }
            if f.columns.isEmpty { add(f.id, "Columns", "Pick at least one column.") }
            if f.referencedTable.isEmpty { add(f.id, "Target Table", "Pick the table it points to.") }
            if f.columns.count != f.referencedColumns.count { add(f.id, "Target Columns", "Pick one target column for each column.") }
            for c in f.columns where d.column(named: c) == nil { add(f.id, "Columns", "There is no column \(c).") }
            // MySQL makes an index for a new foreign key by itself, but will not drop the one an existing key uses.
            if f.originalName != nil, !f.columns.isEmpty,
               !d.indexes.contains(where: { i in i.parts.count >= f.columns.count && i.parts.prefix(f.columns.count).map(\.column) == f.columns }) {
                add(f.id, "Columns", "Foreign key \(f.name) needs an index on (\(f.columns.joined(separator: ", "))); keep one.")
            }
            if f.onDelete == .setNull || f.onUpdate == .setNull {
                for c in f.columns where d.column(named: c)?.nullable == false { add(f.id, "On Delete", "SET NULL needs \(c) to allow NULL.") }
            }
        }

        var checkNames = Set<String>()
        for c in d.checks {
            let n = c.name.trimmingCharacters(in: .whitespaces)
            if n.isEmpty { add(c.id, "Name", "The check needs a name.") }
            else if !checkNames.insert(n.lowercased()).inserted { add(c.id, "Name", "Another check is called \(n).") }
            if let p = SQLText.problem(in: c.expression) { add(c.id, "Expression", p) }
        }
        return issues
    }

    static func typeProblem(_ type: String) -> String? {
        let t = type.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return "The column needs a type." }
        if let p = SQLText.problem(in: t) { return p }
        if t.range(of: "^[A-Za-z][A-Za-z0-9_]*( ?\\(.*\\))?( +(unsigned|signed|zerofill|binary|varying|precision))*$",
                   options: [.regularExpression, .caseInsensitive]) == nil {
            return "Not a type, e.g. varchar(255) or int unsigned."
        }
        return nil
    }

    // MARK: Table options

    /// Options known to have a "back to default" value, so removing them from the text can be written as SQL.
    static let optionResets: [String: String] = [
        "ROW_FORMAT": "DEFAULT", "STATS_PERSISTENT": "DEFAULT", "STATS_AUTO_RECALC": "DEFAULT", "STATS_SAMPLE_PAGES": "DEFAULT",
        "PACK_KEYS": "DEFAULT", "KEY_BLOCK_SIZE": "0", "CHECKSUM": "0", "DELAY_KEY_WRITE": "0", "COMPRESSION": "'None'",
        "MIN_ROWS": "0", "MAX_ROWS": "0", "AVG_ROW_LENGTH": "0",
    ]

    static func parseOptions(_ text: String) -> [(key: String, value: String)]? {
        var out: [(String, String)] = []
        var rest = Substring(text.trimmingCharacters(in: .whitespaces))
        let word = try? NSRegularExpression(pattern: "^([A-Za-z_]+)\\s*=\\s*('(?:[^'\\\\]|\\\\.|'')*'|[A-Za-z0-9_.\\-]+)\\s*,?\\s*")
        while !rest.isEmpty {
            let s = String(rest)
            guard let m = word?.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
                  let k = Range(m.range(at: 1), in: s), let v = Range(m.range(at: 2), in: s), let all = Range(m.range, in: s) else { return nil }
            out.append((s[k].uppercased(), String(s[v])))
            rest = Substring(s[all.upperBound...])
        }
        return out
    }

    static func optionsProblem(_ text: String) -> String? {
        parseOptions(text) == nil ? "Write options as KEY=VALUE, e.g. ROW_FORMAT=DYNAMIC." : nil
    }

    static func optionChanges(from old: String, to new: String) throws -> [String] {
        guard let a = parseOptions(old), let b = parseOptions(new) else { throw Failure("Write options as KEY=VALUE, e.g. ROW_FORMAT=DYNAMIC.") }
        let before = Dictionary(a.map { ($0.key, $0.value) }, uniquingKeysWith: { _, x in x })
        let after = Dictionary(b.map { ($0.key, $0.value) }, uniquingKeysWith: { _, x in x })
        var out: [String] = []
        for (k, v) in b where before[k]?.uppercased() != v.uppercased() { out.append("\(k)=\(v)") }
        for (k, _) in a where after[k] == nil {
            guard let reset = optionResets[k] else { throw Failure("\(k) cannot be removed here; set it to the value you want instead.") }
            out.append("\(k)=\(reset)")
        }
        return out
    }

    // MARK: Dependencies MySQL refuses

    /// MySQL will not rename a column that a check or a generated column still names.
    static func checkRenameDependencies(old: String, new: String, original: TableDesign, edited: TableDesign) throws {
        let quoted = SQLQuote.identifier(old)
        for c in edited.checks where c.originalName != nil && c.expression.contains(quoted) {
            throw Failure("Check \(c.name) uses column \(old); change the check to use \(new) first, or drop it.")
        }
        for c in edited.columns where c.generated?.expression.contains(quoted) == true {
            throw Failure("Generated column \(c.name) uses column \(old); change its expression to use \(new).")
        }
    }

    /// Indices into `values` of a longest strictly increasing run, as the values themselves.
    static func longestIncreasingRun(_ values: [Int]) -> [Int] {
        guard !values.isEmpty else { return [] }
        var tails: [Int] = []          // index into values of the smallest tail of each length
        var previous = [Int](repeating: -1, count: values.count)
        for (i, v) in values.enumerated() {
            var lo = 0, hi = tails.count
            while lo < hi { let mid = (lo + hi) / 2; if values[tails[mid]] < v { lo = mid + 1 } else { hi = mid } }
            if lo > 0 { previous[i] = tails[lo - 1] }
            if lo == tails.count { tails.append(i) } else { tails[lo] = i }
        }
        var out: [Int] = []
        var k = tails.last ?? -1
        while k >= 0 { out.append(values[k]); k = previous[k] }
        return out.reversed()
    }
}
