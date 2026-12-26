import AppKit
import DataArmCore
import SwiftUI

/// The right side of the Modify dialog: a form for the selected node, labels on the left, fields on the right.
struct ModifyTableForm: View {
    @Bindable var model: ModifyTableModel
    /// Asks the sheet to read a foreign key target's columns.
    var loadTarget: (String) -> Void = { _ in }

    static let commonTypes = ["bigint", "bigint unsigned", "int", "int unsigned", "smallint", "tinyint", "tinyint(1)",
                              "decimal(16,4)", "double", "float", "varchar(255)", "varchar(50)", "char(36)", "text", "mediumtext",
                              "longtext", "json", "date", "datetime", "datetime(3)", "timestamp", "time", "year", "blob",
                              "varbinary(255)", "binary(16)", "enum('a','b')", "set('a','b')", "bit(1)", "geometry", "point"]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                content
                    .disabled(model.readOnly)
                if model.readOnly {
                    Text("View only: this connection is read-only. The Preview can still be copied.")
                        .font(.system(size: 12)).foregroundStyle(.secondary).padding(.top, 14)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 13))
        .controlSize(.regular)
    }

    @ViewBuilder private var content: some View {
        switch model.selection {
        case .table: tableForm
        case .folder(let f): folderHint(f)
        case .column(let id): if model.column(id) != nil { columnForm(id) }
        case .index(let id, _): if model.index(id) != nil { indexForm(id) }
        case .foreignKey(let id): if model.foreignKey(id) != nil { foreignKeyForm(id) }
        case .check(let id): if model.check(id) != nil { checkForm(id) }
        }
    }

    // MARK: Table

    private var tableForm: some View {
        FormGrid {
            row("Name", error: model.issue(nil, "Name")) {
                TextField("", text: Binding(get: { model.design.name }, set: { v in model.updateTable(field: "name") { $0.name = v } }))
            }
            row("Comment") {
                TextField("", text: Binding(get: { model.design.comment }, set: { v in model.updateTable(field: "comment") { $0.comment = v } }))
            }
            row("Engine", error: model.issue(nil, "Engine")) {
                Picker("", selection: Binding(get: { model.design.engine }, set: { v in model.updateTable(field: "engine") { $0.engine = v } })) {
                    ForEach(Array(Set(model.engines + [model.design.engine])).sorted { a, b in a == "InnoDB" || (b != "InnoDB" && a < b) }, id: \.self) { Text($0).tag($0) }
                }.labelsHidden()
            }
            row("Collation", error: model.issue(nil, "Collation")) {
                ComboField(text: model.design.collation ?? "", items: model.collations.map(\.collation), placeholder: "database default") { v in
                    model.setTableCollation(v.isEmpty ? nil : v)
                }
            }
            row("Auto Increment") {
                TextField("", text: Binding(get: { model.design.autoIncrement.map(String.init) ?? "" },
                                            set: { v in model.updateTable(field: "auto") { $0.autoIncrement = UInt64(v.filter(\.isNumber)) } }))
            }
            row("Options", error: model.issue(nil, "Options")) {
                TextField("ROW_FORMAT=DYNAMIC", text: Binding(get: { model.design.options }, set: { v in model.updateTable(field: "options") { $0.options = v } }))
                    .font(.system(size: 12, design: .monospaced))
            }
        }
    }

    private func folderHint(_ f: ModifyTableModel.Folder) -> some View {
        let text: String
        switch f {
        case .columns: text = "\(model.design.columns.count) columns. ＋ adds a column after the selected one; drag order with Move Up and Move Down."
        case .keys: text = "The primary key and unique keys. ＋ adds a key."
        case .indexes: text = "Every index, keys included. ＋ adds an index."
        case .foreignKeys: text = "Links to rows of other tables. ＋ adds a foreign key."
        case .checks: text = "Conditions every row must meet. ＋ adds a check."
        }
        return Text(text).foregroundStyle(.secondary).frame(maxWidth: 420, alignment: .leading)
    }

    // MARK: Column

    private func columnForm(_ id: UUID) -> some View {
        let c = model.column(id)!
        let isNumeric = ["tinyint", "smallint", "mediumint", "int", "integer", "bigint", "decimal", "numeric", "float", "double"].contains(c.baseType)
        func set(_ f: String, _ change: @escaping (inout TableDesign.Column) -> Void) { model.updateColumn(id, field: f, change) }
        return FormGrid {
            row("Name", error: model.issue(id, "Name")) {
                TextField("", text: Binding(get: { model.column(id)?.name ?? "" }, set: { model.renameColumn(id, to: $0) }))
            }
            row("Type", error: model.issue(id, "Type")) {
                ComboField(text: c.type, items: Self.commonTypes, placeholder: "varchar(255)", mono: true) { v in set("type") { $0.type = v } }
            }
            row("Not Null") {
                Toggle("", isOn: Binding(get: { !(model.column(id)?.nullable ?? true) }, set: { v in set("null") {
                    $0.nullable = !v
                    if v, case .null = $0.defaultValue { $0.defaultValue = .none }
                } })).labelsHidden()
            }
            row("Default", error: model.issue(id, "Default")) {
                HStack(spacing: 6) {
                    Picker("", selection: Binding(get: { DefaultKind(c.defaultValue) }, set: { k in set("defaultKind") { $0.defaultValue = k.value(keeping: $0.defaultValue) } })) {
                        ForEach(DefaultKind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().fixedSize()
                    switch c.defaultValue {
                    case .literal(let v):
                        TextField("value", text: Binding(get: { v }, set: { n in set("default") { $0.defaultValue = .literal(n) } }))
                    case .expression(let e):
                        TextField("CURRENT_TIMESTAMP", text: Binding(get: { e }, set: { n in set("default") { $0.defaultValue = .expression(n) } }))
                            .font(.system(size: 12, design: .monospaced))
                    default: Spacer()
                    }
                }
            }
            row("Auto Increment", error: model.issue(id, "Auto Increment")) {
                Toggle("", isOn: Binding(get: { model.column(id)?.autoIncrement ?? false }, set: { v in set("auto") {
                    $0.autoIncrement = v
                    if v { $0.defaultValue = .none; $0.nullable = false }
                } })).labelsHidden()
            }
            row("Unsigned") {
                Toggle("", isOn: Binding(get: { c.type.lowercased().contains("unsigned") }, set: { v in set("type") {
                    $0.type = v ? $0.type.trimmingCharacters(in: .whitespaces) + " unsigned"
                        : $0.type.replacingOccurrences(of: " unsigned", with: "", options: .caseInsensitive)
                } })).labelsHidden().disabled(!isNumeric)
            }
            row("On Update", error: model.issue(id, "On Update")) {
                TextField("CURRENT_TIMESTAMP", text: Binding(get: { model.column(id)?.onUpdate ?? "" }, set: { v in set("onUpdate") { $0.onUpdate = v.isEmpty ? nil : v } }))
                    .font(.system(size: 12, design: .monospaced))
            }
            row("Comment") {
                TextField("", text: Binding(get: { model.column(id)?.comment ?? "" }, set: { v in set("comment") { $0.comment = v } }))
            }
            row("Collation") {
                ComboField(text: c.collation ?? "", items: model.collations.map(\.collation), placeholder: "table default") { v in set("collation") {
                    $0.collation = v.isEmpty ? nil : v
                    $0.charset = v.isEmpty ? nil : (model.collations.first { $0.collation == v }?.charset ?? TableDesign.charset(ofCollation: v))
                } }.disabled(!c.isTextual)
            }
            row("Generated", error: model.issue(id, "Generated")) {
                HStack(spacing: 6) {
                    Picker("", selection: Binding(get: { c.generated == nil ? 0 : c.generated!.stored ? 2 : 1 }, set: { k in set("genKind") {
                        if k == 0 { $0.generated = nil } else {
                            $0.generated = .init(stored: k == 2, expression: $0.generated?.expression ?? "")
                            $0.defaultValue = .none
                            $0.autoIncrement = false
                        }
                    } })) {
                        Text("None").tag(0); Text("Virtual").tag(1); Text("Stored").tag(2)
                    }.labelsHidden().fixedSize()
                    if let g = c.generated {
                        TextField("expression", text: Binding(get: { g.expression }, set: { v in set("genExpr") { $0.generated?.expression = v } }))
                            .font(.system(size: 12, design: .monospaced))
                    } else { Spacer() }
                }
            }
            row("Position") {
                Menu(positionTitle(id)) {
                    Button("First") { model.edit { $0.moveColumn(id, after: nil) } }
                    ForEach(model.design.columns.filter { $0.id != id }) { o in
                        Button("After \(o.name)") { model.edit { $0.moveColumn(id, after: o.id) } }
                    }
                }.fixedSize()
            }
        }
    }

    private func positionTitle(_ id: UUID) -> String {
        guard let i = model.design.columns.firstIndex(where: { $0.id == id }) else { return "" }
        return i == 0 ? "First" : "After \(model.design.columns[i - 1].name)"
    }

    enum DefaultKind: String, CaseIterable {
        case none = "None", null = "NULL", value = "Value", expression = "Expression"
        init(_ d: TableDesign.ColumnDefault) {
            switch d { case .none: self = .none; case .null: self = .null; case .literal: self = .value; case .expression: self = .expression }
        }
        func value(keeping d: TableDesign.ColumnDefault) -> TableDesign.ColumnDefault {
            switch self {
            case .none: return .none
            case .null: return .null
            case .value: if case .literal = d { return d }; return .literal("")
            case .expression: if case .expression = d { return d }; return .expression("CURRENT_TIMESTAMP")
            }
        }
    }

    // MARK: Key / index

    private func indexForm(_ id: UUID) -> some View {
        let i = model.index(id)!
        let columns = model.design.columns.map(\.name)
        return FormGrid {
            row("Name", error: model.issue(id, "Name")) {
                TextField("", text: Binding(get: { model.index(id)?.name ?? "" }, set: { v in model.updateIndex(id, field: "name") { $0.name = v } }))
                    .disabled(i.kind == .primary)
            }
            row("Kind", error: model.issue(id, "Kind")) {
                Picker("", selection: Binding(get: { i.kind }, set: { model.setIndexKind(id, $0) })) {
                    ForEach(TableDesign.IndexKind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().fixedSize()
            }
            row("Columns", error: model.issue(id, "Columns")) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(i.parts.enumerated()), id: \.offset) { n, p in
                        HStack(spacing: 6) {
                            if let e = p.expression {
                                Text(e).font(.system(size: 12, design: .monospaced)).frame(minWidth: 160, alignment: .leading)
                            } else {
                                Picker("", selection: Binding(get: { p.column }, set: { v in model.updateIndex(id, field: "parts") { $0.parts[n].column = v } })) {
                                    ForEach(Array(Set(columns + [p.column])).sorted(), id: \.self) { Text($0).tag($0) }
                                }.labelsHidden().fixedSize()
                                TextField("length", text: Binding(get: { p.length.map(String.init) ?? "" },
                                                                  set: { v in model.updateIndex(id, field: "len\(n)") { $0.parts[n].length = Int(v.filter(\.isNumber)) } }))
                                    .frame(width: 58)
                            }
                            Picker("", selection: Binding(get: { p.descending }, set: { v in model.updateIndex(id, field: "parts") { $0.parts[n].descending = v } })) {
                                Text("ASC").tag(false); Text("DESC").tag(true)
                            }.labelsHidden().fixedSize()
                            iconButton("arrow.up", "Move up") { model.updateIndex(id, field: "parts") { if n > 0 { $0.parts.swapAt(n, n - 1) } } }.disabled(n == 0)
                            iconButton("arrow.down", "Move down") { model.updateIndex(id, field: "parts") { if n + 1 < $0.parts.count { $0.parts.swapAt(n, n + 1) } } }
                                .disabled(n + 1 >= i.parts.count)
                            iconButton("minus", "Remove") { model.updateIndex(id, field: "parts") { $0.parts.remove(at: n) } }
                        }
                    }
                    Menu("Add Column") {
                        ForEach(columns.filter { c in !i.parts.contains { $0.column == c } }, id: \.self) { c in
                            Button(c) { model.updateIndex(id, field: "parts") { $0.parts.append(.init(column: c)) } }
                        }
                    }.fixedSize()
                }
            }
            row("Type") {
                Picker("", selection: Binding(get: { i.algorithm?.rawValue ?? "" }, set: { v in model.updateIndex(id, field: "algo") { $0.algorithm = TableDesign.IndexAlgorithm(rawValue: v) } })) {
                    Text("Default").tag(""); Text("BTREE").tag("BTREE"); Text("HASH").tag("HASH")
                }.labelsHidden().fixedSize().disabled(i.kind == .fulltext || i.kind == .spatial)
            }
            row("Visible", error: model.issue(id, "Visible")) {
                Toggle("", isOn: Binding(get: { model.index(id)?.visible ?? true }, set: { v in model.updateIndex(id, field: "visible") { $0.visible = v } }))
                    .labelsHidden().disabled(i.kind == .primary)
            }
            row("Comment") {
                TextField("", text: Binding(get: { model.index(id)?.comment ?? "" }, set: { v in model.updateIndex(id, field: "comment") { $0.comment = v } }))
            }
        }
    }

    // MARK: Foreign key

    private func foreignKeyForm(_ id: UUID) -> some View {
        let f = model.foreignKey(id)!
        let local = model.design.columns
        let targets = targetColumns(for: f, matching: local)
        return FormGrid {
            row("Name", error: model.issue(id, "Name")) {
                TextField("", text: Binding(get: { model.foreignKey(id)?.name ?? "" }, set: { v in model.updateForeignKey(id, field: "name") { $0.name = v } }))
            }
            row("Target Table", error: model.issue(id, "Target Table")) {
                ComboField(text: f.referencedTable, items: model.tables, placeholder: "table") { v in
                    model.updateForeignKey(id, field: "target") { $0.referencedTable = v; $0.referencedDatabase = model.design.database }
                    loadTarget(v)
                }
            }
            row("Columns", error: model.issue(id, "Columns") ?? model.issue(id, "Target Columns")) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(f.columns.enumerated()), id: \.offset) { n, c in
                        HStack(spacing: 6) {
                            Picker("", selection: Binding(get: { c }, set: { v in model.updateForeignKey(id, field: "cols") { $0.columns[n] = v } })) {
                                ForEach(Array(Set(local.map(\.name) + [c])).sorted(), id: \.self) { Text($0).tag($0) }
                            }.labelsHidden().fixedSize()
                            Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            let ref = n < f.referencedColumns.count ? f.referencedColumns[n] : ""
                            Picker("", selection: Binding(get: { ref }, set: { v in model.updateForeignKey(id, field: "refs") {
                                while $0.referencedColumns.count <= n { $0.referencedColumns.append("") }
                                $0.referencedColumns[n] = v
                            } })) {
                                Text("—").tag("")
                                ForEach(Array(NSOrderedSet(array: targets(c) + [ref].filter { !$0.isEmpty })) as? [String] ?? [], id: \.self) { Text($0).tag($0) }
                            }.labelsHidden().fixedSize()
                            iconButton("minus", "Remove") { model.updateForeignKey(id, field: "cols") {
                                $0.columns.remove(at: n)
                                if n < $0.referencedColumns.count { $0.referencedColumns.remove(at: n) }
                            } }
                        }
                    }
                    Menu("Add Column") {
                        ForEach(local.map(\.name).filter { !f.columns.contains($0) }, id: \.self) { c in
                            Button(c) { model.updateForeignKey(id, field: "cols") {
                                $0.columns.append(c)
                                $0.referencedColumns.append(targets(c).first ?? "")
                            } }
                        }
                    }.fixedSize()
                }
            }
            row("On Update") { actionPicker(f.onUpdate) { v in model.updateForeignKey(id, field: "onUpdate") { $0.onUpdate = v } } }
            row("On Delete", error: model.issue(id, "On Delete")) { actionPicker(f.onDelete) { v in model.updateForeignKey(id, field: "onDelete") { $0.onDelete = v } } }
        }
    }

    /// Target columns for a local column, type-compatible ones first.
    private func targetColumns(for f: TableDesign.ForeignKey, matching local: [TableDesign.Column]) -> (String) -> [String] {
        let all = model.targetColumns[f.referencedTable] ?? []
        return { name in
            guard let type = local.first(where: { $0.name == name })?.type else { return all.map(\.name) }
            let t = TypeText.normalized(type)
            return all.filter { TypeText.normalized($0.type) == t }.map(\.name) + all.filter { TypeText.normalized($0.type) != t }.map(\.name)
        }
    }

    private func actionPicker(_ value: TableDesign.ReferentialAction, set: @escaping (TableDesign.ReferentialAction) -> Void) -> some View {
        Picker("", selection: Binding(get: { value }, set: set)) {
            ForEach([TableDesign.ReferentialAction.restrict, .cascade, .setNull, .noAction], id: \.self) { Text($0.rawValue).tag($0) }
        }.labelsHidden().fixedSize()
    }

    // MARK: Check

    private func checkForm(_ id: UUID) -> some View {
        FormGrid {
            row("Name", error: model.issue(id, "Name")) {
                TextField("", text: Binding(get: { model.check(id)?.name ?? "" }, set: { v in model.updateCheck(id, field: "name") { $0.name = v } }))
            }
            row("Expression", error: model.issue(id, "Expression")) {
                TextField("`price` >= 0", text: Binding(get: { model.check(id)?.expression ?? "" }, set: { v in model.updateCheck(id, field: "expr") { $0.expression = v } }),
                          axis: .vertical)
                    .lineLimit(3...8)
                    .font(.system(size: 12, design: .monospaced))
            }
            row("Enforced") {
                Toggle("", isOn: Binding(get: { model.check(id)?.enforced ?? true }, set: { v in model.updateCheck(id, field: "enforced") { $0.enforced = v } })).labelsHidden()
            }
        }
    }

    // MARK: Pieces

    private func iconButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 14, height: 14) }
            .buttonStyle(.borderless).help(help)
    }

    private func row<F: View>(_ label: String, error: String? = nil, @ViewBuilder field: () -> F) -> some View {
        FormRow(label: label, error: error, field: field())
    }
}

/// Two columns: labels (fixed width, left-aligned) and fields that fill the rest.
private struct FormGrid<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 12) { content }
    }
}

private struct FormRow<F: View>: View {
    let label: String
    let error: String?
    let field: F
    var body: some View {
        GridRow {
            Text(label).foregroundStyle(.primary).frame(width: 128, alignment: .leading).gridColumnAlignment(.leading)
            VStack(alignment: .leading, spacing: 3) {
                field.textFieldStyle(.roundedBorder).frame(maxWidth: .infinity, alignment: .leading)
                if let error {
                    Text(error).font(.system(size: 11)).foregroundStyle(Color(nsColor: .systemRed))
                }
            }
        }
    }
}

/// An editable combo box (type, collation, target table): pick from the list or type; typing completes.
struct ComboField: NSViewRepresentable {
    var text: String
    var items: [String]
    var placeholder: String = ""
    var mono = false
    var onCommit: (String) -> Void

    func makeNSView(context: Context) -> NSComboBox {
        let box = NSComboBox()
        box.completes = true
        box.usesDataSource = false
        box.numberOfVisibleItems = 14
        box.delegate = context.coordinator
        box.font = mono ? Theme.Fonts.cell : .systemFont(ofSize: 13)
        box.placeholderString = placeholder
        return box
    }

    func updateNSView(_ box: NSComboBox, context: Context) {
        context.coordinator.parent = self
        if box.objectValues as? [String] != items {
            box.removeAllItems()
            box.addItems(withObjectValues: items)
        }
        if box.currentEditor() == nil, box.stringValue != text { box.stringValue = text }
        box.placeholderString = placeholder
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor
    final class Coordinator: NSObject, NSComboBoxDelegate {
        var parent: ComboField
        init(_ p: ComboField) { parent = p }
        func controlTextDidChange(_ n: Notification) {
            if let box = n.object as? NSComboBox { parent.onCommit(box.stringValue) }
        }
        func comboBoxSelectionDidChange(_ n: Notification) {
            guard let box = n.object as? NSComboBox, box.indexOfSelectedItem >= 0,
                  let v = box.itemObjectValue(at: box.indexOfSelectedItem) as? String else { return }
            parent.onCommit(v)
        }
    }
}
