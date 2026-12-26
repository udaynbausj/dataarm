import Foundation

extension TableAlter {
    /// Plain warnings about what the edit does to data, locks and speed. Most serious first.
    public static func risks(from original: TableDesign, to edited: TableDesign) -> [Risk] {
        guard !edited.isNew else { return [] }
        var out: [Risk] = []
        var rebuild = false
        let byOriginal = Dictionary(original.columns.map { ($0.originalName ?? $0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let kept = Set(edited.columns.compactMap(\.originalName))
        let q = SQLQuote.identifier

        for o in original.columns where !kept.contains(o.originalName ?? o.name) {
            out.append(Risk(.dataLoss, "Drops column \(q(o.name)) and its data."))
            rebuild = true
        }
        let originalOrder = original.columns.map { $0.originalName ?? $0.name }
        let editedOrder = edited.columns.compactMap(\.originalName).filter(originalOrder.contains)
        if editedOrder != originalOrder.filter(editedOrder.contains) { rebuild = true }

        for c in edited.columns {
            guard let from = c.originalName, let o = byOriginal[from] else {
                if c.generated?.stored == true { rebuild = true }
                if !c.nullable, c.effectiveDefault == .none, !c.autoIncrement, c.generated == nil {
                    out.append(Risk(.note, "New NOT NULL column \(q(c.name)) has no default; existing rows get its zero value."))
                }
                continue
            }
            if let reason = narrowing(from: o.type, to: c.type) {
                out.append(Risk(.dataLoss, "\(reason) \(q(c.name)) (\(o.type) → \(c.type)) can cut values or fail on existing rows."))
            }
            if TypeText.normalized(o.type) != TypeText.normalized(c.type) { rebuild = true }
            if o.nullable && !c.nullable {
                out.append(Risk(.warning, "NOT NULL on \(q(c.name)) fails if any row has NULL in it."))
                rebuild = true
            }
            if (o.collation ?? "").lowercased() != (c.collation ?? "").lowercased() || (o.charset ?? "").lowercased() != (c.charset ?? "").lowercased() {
                out.append(Risk(.warning, "Converting \(q(c.name)) to another character set or collation can change how it sorts and compares, or lose characters."))
                rebuild = true
            }
            if o.generated != c.generated { rebuild = true }
        }

        let originalIndexes = Dictionary(original.indexes.map { ($0.originalName ?? $0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let keptIndexes = Set(edited.indexes.compactMap(\.originalName))
        for o in original.indexes where !keptIndexes.contains(o.originalName ?? o.name) {
            out.append(Risk(.note, o.kind == .primary ? "Drops the primary key; rows can no longer be edited safely in the grid without one."
                                                      : "Drops index \(q(o.name)); queries that used it may get slower."))
            if o.kind == .primary { rebuild = true }
        }
        for i in edited.indexes {
            let o = i.originalName.flatMap { originalIndexes[$0] }
            let newlyUnique = (i.kind == .primary || i.kind == .unique) && (o == nil || o!.parts != i.parts || (o!.kind != .primary && o!.kind != .unique))
            if newlyUnique {
                out.append(Risk(.warning, "\(i.kind == .primary ? "The primary key" : "Unique key \(q(i.name))") fails if (\(i.columnNames.joined(separator: ", "))) has duplicate values."))
            }
            if i.kind == .primary, o?.parts != i.parts { rebuild = true }
            if i.kind == .fulltext, o == nil { rebuild = true }
        }

        let originalFKs = Set(original.foreignKeys.map { $0.originalName ?? $0.name })
        for f in edited.foreignKeys where f.originalName == nil || !originalFKs.contains(f.originalName!) {
            out.append(Risk(.note, "Adding foreign key \(q(f.name)) checks every row; it fails if a row points at nothing."))
            let covered = edited.indexes.contains { i in i.parts.count >= f.columns.count && Array(i.parts.prefix(f.columns.count).map(\.column)) == f.columns }
            if !covered { out.append(Risk(.note, "MySQL adds an index \(q(f.name)) on (\(f.columns.joined(separator: ", "))) for this foreign key.")) }
        }
        if edited.engine.caseInsensitiveCompare(original.engine) != .orderedSame { rebuild = true }
        if (edited.collation ?? "") != (original.collation ?? "") {
            out.append(Risk(.note, "The new default collation applies to columns added later; existing columns keep theirs."))
        }
        if (original.originalName ?? original.name) != edited.name {
            out.append(Risk(.note, "Queries, views and code that use the old name \(q(original.originalName ?? original.name)) stop working."))
        }
        if rebuild {
            out.append(Risk(.warning, "May rebuild the table: on a large table this is slow and can block writes while it runs."))
        }
        return out.sorted { $0.level > $1.level }
    }

    /// Why going from `old` to `new` can lose data, or `nil` when every old value fits.
    static func narrowing(from old: String, to new: String) -> String? {
        let a = TypeText.normalized(old), b = TypeText.normalized(new)
        if a == b { return nil }
        let ba = TypeText.base(a), bb = TypeText.base(b)
        let ints = ["tinyint", "smallint", "mediumint", "int", "integer", "bigint"]
        let texts = ["tinytext", "text", "mediumtext", "longtext"]
        let blobs = ["tinyblob", "blob", "mediumblob", "longblob"]
        let strings = ["char", "varchar", "binary", "varbinary"]
        func rank(_ list: [String], _ t: String) -> Int? { list.firstIndex(of: t == "integer" ? "int" : t) }
        if let ra = rank(ints, ba), let rb = rank(ints, bb) {
            if rb < ra { return "Narrowing" }
            if a.contains("unsigned") != b.contains("unsigned") { return "Changing the sign of" }
            return nil
        }
        if strings.contains(ba) && strings.contains(bb) {
            let la = TypeText.arguments(a).first ?? 1, lb = TypeText.arguments(b).first ?? 1
            return lb < la ? "Narrowing" : nil
        }
        if let ra = rank(texts, ba), let rb = rank(texts, bb) { return rb < ra ? "Narrowing" : nil }
        if let ra = rank(blobs, ba), let rb = rank(blobs, bb) { return rb < ra ? "Narrowing" : nil }
        if (texts.contains(ba) || blobs.contains(ba)) && strings.contains(bb) { return "Narrowing" }
        if strings.contains(ba) && (texts.contains(bb) || blobs.contains(bb)) { return nil }
        if ba == "decimal" || ba == "numeric", bb == "decimal" || bb == "numeric" {
            let pa = TypeText.arguments(a), pb = TypeText.arguments(b)
            let (p1, s1) = (pa.first ?? 10, pa.count > 1 ? pa[1] : 0), (p2, s2) = (pb.first ?? 10, pb.count > 1 ? pb[1] : 0)
            return p2 - s2 < p1 - s1 || s2 < s1 ? "Narrowing" : nil
        }
        if (ba == "enum" || ba == "set") && ba == bb {
            let va = Set(TypeText.enumValues(old)), vb = Set(TypeText.enumValues(new))
            return va.isSubset(of: vb) ? nil : "Removing values from"
        }
        if ints.contains(ba) && (bb == "decimal" || bb == "bigint") { return nil }
        if ba == "float" && bb == "double" { return nil }
        if ints.contains(ba) && (strings.contains(bb) || texts.contains(bb)) { return nil }
        return "Converting"
    }
}

/// Runs a list of DDL statements in order and says which ran. MySQL commits each DDL statement by itself, so
/// a failure in the middle leaves the earlier ones done.
public enum TableAlterRunner {
    public struct Report: Sendable {
        public var ran: [String] = []
        public var failed: String?
        public var error: String?
        public var notRun: [String] = []
        public var duration: Duration = .zero
        public var succeeded: Bool { failed == nil }
        public init() {}
    }

    /// `askedBy` is `.person` only from the call that follows a person pressing OK in Modify Table.
    public static func run(_ statements: [String], on connection: QueryConnection,
                           askedBy: AskedBy = .dataarm) async -> Report {
        var report = Report()
        let clock = ContinuousClock()
        let start = clock.now
        for (i, sql) in statements.enumerated() {
            do {
                _ = try await connection.run(sql, askedBy: askedBy)
                report.ran.append(sql)
            } catch {
                report.failed = sql
                if case .server(let code, _, let message)? = error as? DataArmError {
                    report.error = "\(message) (\(code))"
                } else {
                    report.error = String(describing: error)
                }
                report.notRun = Array(statements[(i + 1)...])
                break
            }
        }
        report.duration = clock.now - start
        return report
    }
}
