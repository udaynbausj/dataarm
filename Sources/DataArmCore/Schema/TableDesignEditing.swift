import Foundation

/// Edits the dialog makes that touch more than one part, so the design stays consistent: renaming a column
/// renames it in its indexes and foreign keys, removing one takes it out of them.
extension TableDesign {
    public mutating func renameColumn(_ id: UUID, to newName: String) {
        guard let i = columns.firstIndex(where: { $0.id == id }) else { return }
        let old = columns[i].name
        columns[i].name = newName
        guard !old.isEmpty else { return }
        for x in indexes.indices {
            for p in indexes[x].parts.indices where indexes[x].parts[p].column == old { indexes[x].parts[p].column = newName }
        }
        for f in foreignKeys.indices {
            foreignKeys[f].columns = foreignKeys[f].columns.map { $0 == old ? newName : $0 }
            if foreignKeys[f].referencedTable == name && (foreignKeys[f].referencedDatabase.isEmpty || foreignKeys[f].referencedDatabase == database) {
                foreignKeys[f].referencedColumns = foreignKeys[f].referencedColumns.map { $0 == old ? newName : $0 }
            }
        }
    }

    /// Removes a column, its parts in indexes (an index left with none goes too) and the foreign keys that use it.
    public mutating func removeColumn(_ id: UUID) {
        guard let i = columns.firstIndex(where: { $0.id == id }) else { return }
        let name = columns[i].name
        columns.remove(at: i)
        for x in indexes.indices { indexes[x].parts.removeAll { $0.expression == nil && $0.column == name } }
        indexes.removeAll { $0.parts.isEmpty }
        foreignKeys.removeAll { $0.columns.contains(name) }
    }

    /// Changes the table's default collation. Existing text columns keep the one they have (that is what MySQL
    /// does), so they now name it.
    public mutating func setTableCollation(_ collation: String?) {
        let oldCollation = self.collation, oldCharset = self.charset
        for c in columns.indices where columns[c].isTextual && columns[c].collation == nil && columns[c].charset == nil {
            columns[c].collation = oldCollation
            columns[c].charset = oldCharset ?? oldCollation.map(TableDesign.charset(ofCollation:))
        }
        self.collation = collation
        self.charset = collation.map(TableDesign.charset(ofCollation:))
        // Columns that now match the table again follow it.
        for c in columns.indices where columns[c].collation != nil && columns[c].collation?.lowercased() == collation?.lowercased() {
            columns[c].collation = nil
            columns[c].charset = nil
        }
    }

    /// A copy of a column as a new one, named `name_copy` (or `_copy2`, …), placed after it.
    @discardableResult
    public mutating func duplicateColumn(_ id: UUID) -> UUID? {
        guard let i = columns.firstIndex(where: { $0.id == id }) else { return nil }
        var c = columns[i]
        c.id = UUID()
        c.originalName = nil
        c.autoIncrement = false
        c.name = uniqueName(c.name + "_copy", taken: Set(columns.map { $0.name.lowercased() }))
        columns.insert(c, at: i + 1)
        return c.id
    }

    /// Moves a column up (-1) or down (+1). Returns false at the ends.
    @discardableResult
    public mutating func moveColumn(_ id: UUID, by delta: Int) -> Bool {
        guard let i = columns.firstIndex(where: { $0.id == id }) else { return false }
        let j = i + delta
        guard columns.indices.contains(j) else { return false }
        columns.swapAt(i, j)
        return true
    }

    /// Moves a column right after another one, or first when `after` is nil.
    public mutating func moveColumn(_ id: UUID, after: UUID?) {
        guard let i = columns.firstIndex(where: { $0.id == id }) else { return }
        let c = columns.remove(at: i)
        if let after, let j = columns.firstIndex(where: { $0.id == after }) { columns.insert(c, at: j + 1) } else { columns.insert(c, at: 0) }
    }

    /// A name not in `taken` (compared in lower case): `base`, `base2`, `base3`, …
    public func uniqueName(_ base: String, taken: Set<String>) -> String {
        if !taken.contains(base.lowercased()) { return base }
        var n = 2
        while taken.contains("\(base)\(n)".lowercased()) { n += 1 }
        return "\(base)\(n)"
    }

    /// Names MySQL would pick for new parts, made unique within the table (and, for constraints, a little more).
    public func suggestedIndexName(kind: IndexKind, columns cols: [String]) -> String {
        let prefix = kind == .unique ? "uq" : kind == .fulltext ? "ft" : kind == .spatial ? "sp" : "ix"
        let base = ([prefix, name] + cols.prefix(2)).joined(separator: "_")
        return uniqueName(base, taken: Set(indexes.map { $0.name.lowercased() }))
    }

    public func suggestedForeignKeyName(columns cols: [String], target: String) -> String {
        let base = (["fk", name] + cols.prefix(1) + [target]).joined(separator: "_")
        return uniqueName(base, taken: Set(foreignKeys.map { $0.name.lowercased() }))
    }

    public func suggestedCheckName() -> String {
        uniqueName("\(name)_chk_1", taken: Set(checks.map { $0.name.lowercased() }))
    }
}
