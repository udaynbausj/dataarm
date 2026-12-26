import Foundation
import Testing
@testable import DataArmCore

private func columnDef(_ name: String, _ pos: Int, _ kind: ColumnKind, pk: Bool = false, extra: String = "") -> ColumnDefinition {
    ColumnDefinition(name: name, position: pos, columnType: kind.rawValue, kind: kind, isNullable: !pk, isPrimaryKey: pk, extra: extra)
}

private func structure(pk: [String] = ["id"], kind: TableKind = .table, extraColumns: [ColumnDefinition] = []) -> TableStructure {
    let cols = [columnDef("id", 1, .integer, pk: pk.contains("id")), columnDef("name", 2, .text), columnDef("qty", 3, .integer),
                columnDef("note", 4, .text)] + extraColumns
    let idx = pk.isEmpty ? [] : [IndexDefinition(name: "PRIMARY", columns: pk, isUnique: true, isPrimary: true, type: "BTREE")]
    return TableStructure(table: TableSummary(database: "shop", name: "items", kind: kind), columns: cols, indexes: idx, foreignKeys: [], createStatement: "")
}

private let rows: [Row] = [
    [.text("1"), .text("apple"), .text("5"), .null],
    [.text("2"), .text("pear"), .text("7"), .text("")],
    [.text("3"), .text("fig"), .text("0"), .text("x")],
]

@Suite struct PendingEditsTests {
    func edits() -> PendingEdits { PendingEdits(structure: structure(), rows: rows) }

    @Test func startsEmpty() {
        let e = edits()
        #expect(e.canEdit)
        #expect(e.readOnlyReason == nil)
        #expect(!e.hasChanges)
        #expect(e.totalCount == 0)
        #expect(e.statements().isEmpty)
        #expect(!e.canUndo)
    }

    @Test func simpleUpdate() {
        var e = edits()
        let r1 = e.setValue(.text("banana"), row: 0, column: 1)
        #expect(r1)
        let s = e.statements()
        #expect(s.count == 1)
        #expect(s[0].kind == .update)
        #expect(s[0].sql == "UPDATE `shop`.`items` SET `name` = 'banana' WHERE `id` = 1 LIMIT 1")
        #expect(s[0].preview == "Update items where id = '1': name 'apple' → 'banana'")
        #expect(e.updatedRowCount == 1)
        #expect(e.value(row: 0, column: 1) == .text("banana"))
        #expect(e.isCellChanged(row: 0, column: 1))
        #expect(!e.isCellChanged(row: 0, column: 2))
    }

    @Test func severalEditsToOneRowMergeIntoOneUpdate() {
        var e = edits()
        e.setValue(.text("banana"), row: 0, column: 1)
        e.setValue(.text("9"), row: 0, column: 2)
        e.setValue(.text("fresh"), row: 0, column: 3)
        e.setValue(.text("cherry"), row: 0, column: 1)   // same cell again: last one wins
        let s = e.statements()
        #expect(s.count == 1)
        #expect(s[0].sql == "UPDATE `shop`.`items` SET `name` = 'cherry', `qty` = 9, `note` = 'fresh' WHERE `id` = 1 LIMIT 1")
        #expect(e.totalCount == 1)
    }

    @Test func editsToDifferentRowsAreSeparateAndOrdered() {
        var e = edits()
        e.setValue(.text("z"), row: 2, column: 1)
        e.setValue(.text("y"), row: 0, column: 1)
        let s = e.statements()
        #expect(s.map(\.rowIndex) == [0, 2])
        #expect(e.updatedRowCount == 2)
    }

    @Test func editingBackToOriginalDropsTheChange() {
        var e = edits()
        e.setValue(.text("banana"), row: 0, column: 1)
        e.setValue(.text("apple"), row: 0, column: 1)
        #expect(!e.hasChanges)
        #expect(e.statements().isEmpty)
        #expect(!e.isCellChanged(row: 0, column: 1))
    }

    @Test func editingBackKeepsOtherChangesOnTheRow() {
        var e = edits()
        e.setValue(.text("banana"), row: 0, column: 1)
        e.setValue(.text("9"), row: 0, column: 2)
        e.setValue(.text("apple"), row: 0, column: 1)
        #expect(e.statements().map(\.sql) == ["UPDATE `shop`.`items` SET `qty` = 9 WHERE `id` = 1 LIMIT 1"])
    }

    @Test func nullAndEmptyStringAreDifferent() {
        var e = edits()
        // row 0 note is NULL; setting it to "" is a change
        e.setValue(.text(""), row: 0, column: 3)
        #expect(e.statements().map(\.sql) == ["UPDATE `shop`.`items` SET `note` = '' WHERE `id` = 1 LIMIT 1"])
        // row 1 note is ""; setting it to NULL is a change
        e.setValue(.null, row: 1, column: 3)
        #expect(e.statements().last?.sql == "UPDATE `shop`.`items` SET `note` = NULL WHERE `id` = 2 LIMIT 1")
        // setting NULL to NULL and "" to "" is no change
        e.discardAll()
        e.setValue(.null, row: 0, column: 3)
        e.setValue(.text(""), row: 1, column: 3)
        #expect(!e.hasChanges)
    }

    @Test func editThenDeleteIsJustTheDelete() {
        var e = edits()
        e.setValue(.text("banana"), row: 0, column: 1)
        e.deleteRow(0)
        let s = e.statements()
        #expect(s.count == 1)
        #expect(s[0].kind == .delete)
        #expect(s[0].sql == "DELETE FROM `shop`.`items` WHERE `id` = 1 LIMIT 1")
        #expect(e.updatedRowCount == 0 && e.deletedRowCount == 1)
    }

    @Test func cannotEditADeletedRow() {
        var e = edits()
        e.deleteRow(0)
        let r2 = e.setValue(.text("x"), row: 0, column: 1)
        #expect(!r2)
        #expect(e.statements().count == 1)
        e.undeleteRow(0)
        #expect(e.statements().isEmpty)
    }

    @Test func primaryKeyEditUsesTheOriginalKeyInWhere() {
        var e = edits()
        e.setValue(.text("100"), row: 0, column: 0)
        #expect(e.statements().map(\.sql) == ["UPDATE `shop`.`items` SET `id` = 100 WHERE `id` = 1 LIMIT 1"])
        e.setValue(.text("101"), row: 0, column: 0)
        e.setValue(.text("pie"), row: 0, column: 1)
        #expect(e.statements().map(\.sql) == ["UPDATE `shop`.`items` SET `id` = 101, `name` = 'pie' WHERE `id` = 1 LIMIT 1"])
    }

    @Test func compositeKey() {
        let rows: [Row] = [[.text("7"), .text("a"), .text("1"), .null]]
        var e = PendingEdits(structure: structure(pk: ["id", "name"]), rows: rows)
        e.setValue(.text("9"), row: 0, column: 2)
        e.deleteRow(0)
        #expect(e.statements().map(\.sql) == ["DELETE FROM `shop`.`items` WHERE `id` = 7 AND `name` = 'a' LIMIT 1"])
        e.undeleteRow(0)
        e.setValue(.text("9"), row: 0, column: 2)
        #expect(e.statements().map(\.sql) == ["UPDATE `shop`.`items` SET `qty` = 9 WHERE `id` = 7 AND `name` = 'a' LIMIT 1"])
    }

    @Test func textPrimaryKeyIsQuotedAndEscaped() {
        let rows: [Row] = [[.text("o'neil"), .text("a"), .text("1"), .null]]
        let s = TableStructure(table: TableSummary(database: "d", name: "t", kind: .table),
                               columns: [columnDef("code", 1, .text, pk: true), columnDef("name", 2, .text), columnDef("qty", 3, .integer), columnDef("note", 4, .text)],
                               indexes: [IndexDefinition(name: "PRIMARY", columns: ["code"], isUnique: true, isPrimary: true, type: "BTREE")],
                               foreignKeys: [], createStatement: "")
        var e = PendingEdits(structure: s, rows: rows)
        e.deleteRow(0)
        #expect(e.statements().map(\.sql) == ["DELETE FROM `d`.`t` WHERE `code` = 'o\\'neil' LIMIT 1"])
    }

    @Test func binaryPrimaryKey() {
        let rows: [Row] = [[.bytes(Data([0xAB, 0xCD])), .text("a"), .text("1"), .null]]
        let s = TableStructure(table: TableSummary(database: "d", name: "t", kind: .table),
                               columns: [columnDef("id", 1, .binary, pk: true), columnDef("name", 2, .text), columnDef("qty", 3, .integer), columnDef("note", 4, .text)],
                               indexes: [IndexDefinition(name: "PRIMARY", columns: ["id"], isUnique: true, isPrimary: true, type: "BTREE")],
                               foreignKeys: [], createStatement: "")
        var e = PendingEdits(structure: s, rows: rows)
        e.deleteRow(0)
        #expect(e.statements().map(\.sql) == ["DELETE FROM `d`.`t` WHERE `id` = 0xABCD LIMIT 1"])
    }

    @Test func valuesAreEscaped() {
        var e = edits()
        e.setValue(.text("x'; DROP TABLE items; --"), row: 0, column: 1)
        e.setValue(.text("5 OR 1=1"), row: 0, column: 2)
        let sql = e.statements()[0].sql
        #expect(sql.contains("`name` = 'x\\'; DROP TABLE items; --'"))
        #expect(sql.contains("`qty` = '5 OR 1=1'"))
        #expect(StatementSplitter.split(sql).count == 1)
        #expect(StatementCheck.risk(sql) == .changesData)
    }

    @Test func insertOnlyContainsColumnsTheUserSet() {
        var e = edits()
        let n = e.addRow()
        #expect(n == 0)
        e.setInsertedValue(.text("kiwi"), insertedRow: 0, column: 1)
        e.setInsertedValue(.null, insertedRow: 0, column: 3)
        let s = e.statements()
        #expect(s.count == 1)
        #expect(s[0].kind == .insert)
        #expect(s[0].sql == "INSERT INTO `shop`.`items` (`name`, `note`) VALUES ('kiwi', NULL)")
        #expect(e.insertedRowCount == 1)
        #expect(e.insertedValue(insertedRow: 0, column: 1) == .text("kiwi"))
        #expect(e.insertedValue(insertedRow: 0, column: 2) == nil)
    }

    @Test func insertWithNothingSetUsesDefaults() {
        var e = edits()
        e.addRow()
        #expect(e.statements().map(\.sql) == ["INSERT INTO `shop`.`items` () VALUES ()"])
    }

    @Test func unsettingAnInsertedValueOmitsTheColumn() {
        var e = edits()
        e.addRow()
        e.setInsertedValue(.text("a"), insertedRow: 0, column: 1)
        e.setInsertedValue(nil, insertedRow: 0, column: 1)
        #expect(e.statements().map(\.sql) == ["INSERT INTO `shop`.`items` () VALUES ()"])
    }

    @Test func removeInsertedRow() {
        var e = edits()
        e.addRow(); e.addRow()
        e.setInsertedValue(.text("b"), insertedRow: 1, column: 1)
        e.removeInsertedRow(0)
        #expect(e.insertedRowCount == 1)
        #expect(e.statements().map(\.sql) == ["INSERT INTO `shop`.`items` (`name`) VALUES ('b')"])
    }

    @Test func statementOrderIsDeleteUpdateInsert() {
        var e = edits()
        e.addRow()
        e.setInsertedValue(.text("1"), insertedRow: 0, column: 0)
        e.setValue(.text("p"), row: 1, column: 1)
        e.deleteRow(0)
        #expect(e.statements().map(\.kind) == [.delete, .update, .insert])
        #expect(e.totalCount == 3)
        #expect(e.script.hasSuffix(";"))
        #expect(StatementSplitter.split(e.script).count == 3)
    }

    @Test func undoWalksBackOneChangeAtATime() {
        var e = edits()
        e.setValue(.text("a"), row: 0, column: 1)
        e.setValue(.text("b"), row: 1, column: 1)
        e.deleteRow(2)
        #expect(e.totalCount == 3)
        let r3 = e.undo()
        #expect(r3)
        #expect(e.totalCount == 2)
        let r4 = e.undo()
        #expect(r4)
        #expect(e.totalCount == 1)
        #expect(e.value(row: 0, column: 1) == .text("a"))
        let r5 = e.undo()
        #expect(r5)
        #expect(!e.hasChanges)
        let r6 = e.undo()
        #expect(!r6)
    }

    @Test func groupIsOneUndoStepAndRedoComesBack() {
        var e = edits()
        e.setValue(.text("a"), row: 0, column: 1)
        e.group { g in
            g.deleteRow(1)
            g.deleteRow(2)
            g.setValue(.text("z"), row: 0, column: 2)
        }
        #expect(e.deletedRowCount == 2)
        e.undo()
        #expect(e.deletedRowCount == 0)
        #expect(e.value(row: 0, column: 1) == .text("a"))
        #expect(e.value(row: 0, column: 2) == .text("5"))
        #expect(e.canRedo)
        e.redo()
        #expect(e.deletedRowCount == 2)
        #expect(e.value(row: 0, column: 2) == .text("z"))
        e.undo()
        e.setValue(.text("q"), row: 1, column: 1)
        #expect(!e.canRedo)
    }

    @Test func emptyGroupAddsNoUndoStep() {
        var e = edits()
        e.group { _ in }
        #expect(!e.canUndo)
    }

    @Test func undoRestoresPreviousValueOfSameCell() {
        var e = edits()
        e.setValue(.text("a"), row: 0, column: 1)
        e.setValue(.text("b"), row: 0, column: 1)
        e.undo()
        #expect(e.value(row: 0, column: 1) == .text("a"))
    }

    @Test func discardAll() {
        var e = edits()
        e.setValue(.text("a"), row: 0, column: 1)
        e.addRow()
        e.deleteRow(2)
        e.discardAll()
        #expect(!e.hasChanges)
        #expect(!e.canUndo)
        #expect(e.statements().isEmpty)
    }

    @Test func noPrimaryKeyMeansReadOnly() {
        var e = PendingEdits(structure: structure(pk: []), rows: rows)
        #expect(!e.canEdit)
        #expect(e.readOnlyReason?.contains("no primary key") == true)
        #expect(e.readOnlyReason?.contains("items") == true)
        let r7 = e.setValue(.text("x"), row: 0, column: 1)
        #expect(!r7)
        let r8 = e.deleteRow(0)
        #expect(!r8)
        let r9 = e.addRow()
        #expect(r9 == nil)
        #expect(!e.hasChanges)
        #expect(e.statements().isEmpty)
        #expect(!e.canEditCell(column: 1))
    }

    @Test func viewsAreReadOnly() {
        let e = PendingEdits(structure: structure(kind: .view), rows: rows)
        #expect(!e.canEdit)
        #expect(e.readOnlyReason?.contains("view") == true)
    }

    @Test func missingKeyColumnInResultIsReadOnly() {
        let e = PendingEdits(structure: structure(), rows: [[.text("a")]], columnNames: ["name"])
        #expect(!e.canEdit)
        #expect(e.readOnlyReason?.contains("`id`") == true)
    }

    @Test func customColumnOrder() {
        let rows: [Row] = [[.text("apple"), .text("1")]]
        var e = PendingEdits(structure: structure(), rows: rows, columnNames: ["name", "id"])
        e.setValue(.text("pear"), row: 0, column: 0)
        #expect(e.statements().map(\.sql) == ["UPDATE `shop`.`items` SET `name` = 'pear' WHERE `id` = 1 LIMIT 1"])
    }

    @Test func generatedColumnsCannotBeEdited() {
        let s = structure(extraColumns: [columnDef("total", 5, .integer, extra: "STORED GENERATED")])
        let r: [Row] = [[.text("1"), .text("a"), .text("1"), .null, .text("10")]]
        var e = PendingEdits(structure: s, rows: r)
        #expect(!e.canEditCell(column: 4))
        let r10 = e.setValue(.text("11"), row: 0, column: 4)
        #expect(!r10)
        #expect(e.canEditCell(column: 1))
    }

    @Test func outOfRangeIsIgnored() {
        var e = edits()
        let r11 = e.setValue(.text("x"), row: 99, column: 1)
        #expect(!r11)
        let r12 = e.setValue(.text("x"), row: 0, column: 99)
        #expect(!r12)
        let r13 = e.setValue(.text("x"), row: -1, column: 1)
        #expect(!r13)
        let r14 = e.deleteRow(99)
        #expect(!r14)
        let r15 = e.setInsertedValue(.text("x"), insertedRow: 0, column: 1)
        #expect(!r15)
        #expect(e.value(row: 99, column: 0) == nil)
        #expect(!e.hasChanges)
    }

    @Test func previewIsReadable() {
        var e = edits()
        e.setValue(.text("banana"), row: 0, column: 1)
        e.setValue(.text("x"), row: 0, column: 3)
        e.deleteRow(2)
        e.addRow()
        e.setInsertedValue(.text("kiwi"), insertedRow: 0, column: 1)
        let lines = e.previewText.split(separator: "\n").map(String.init)
        #expect(lines.count == 3)
        #expect(lines[0] == "Delete from items where id = '3'")
        #expect(lines[1] == "Update items where id = '1': name 'apple' → 'banana'; note NULL → 'x'")
        #expect(lines[2] == "Insert into items: name = 'kiwi'")
    }

    @Test func previewShortensLongValues() {
        var e = edits()
        e.setValue(.text(String(repeating: "a", count: 100) + "\nb"), row: 0, column: 1)
        #expect(e.previewText.contains("…"))
        #expect(!e.previewText.contains("\n'"))
    }

    @Test func generatedUpdatesArePassedByTheRiskCheckAsBounded() {
        var e = edits()
        e.setValue(.text("x"), row: 0, column: 1)
        e.deleteRow(1)
        for s in e.statements() { #expect(StatementCheck.risk(s.sql) == .changesData, "\(s.sql)") }
    }
}
