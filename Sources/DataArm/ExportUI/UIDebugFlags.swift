import AppKit
import DataArmCore

/// Test aids for looking at the structure tab and the export sheet. Hidden launch flags:
///   --open-structure <table> [--structure-segment 0-3]
///   --open-export <table> [--export-format <csv|tsv|pipe|semicolon|custom|json|jsonLines|xml|sqlInsert|sqlUpdate|excel|html|markdown>]
///        [--export-scopes] [--export-demo custom|encoding] [--export-untick a,b] [--export-preset <name>]
///        [--export-columns] [--export-slow] [--export-auto <file>] [--export-clipboard]
/// They need `--open-tables` (or any flag that opens the test workspace) to get a workspace.
@MainActor
enum UIDebugFlags {
    /// Structure tabs made through `StructureTabs.make`, so the flag can reach the one it opened.
    nonisolated(unsafe) static var structureTabs: [StructureTab] = []

    static func run(context: WorkspaceContext, window: NSWindow?, tables: [TableSummary],
                    arguments: [String] = CommandLine.arguments) {
        func value(_ flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        if let name = value("--open-structure"), let t = tables.first(where: { $0.name == name }) {
            context.showStructure(of: t)
            if let segment = value("--structure-segment").flatMap(Int.init) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    structureTabs.last?.debugSelectSegment(segment)
                    if arguments.contains("--structure-select") { structureTabs.last?.debugSelectFirstRow() }
                }
            }
        }
        // The Export button of the table tab, as a click would send it (the sheet then shows that tab's scopes).
        if arguments.contains("--table-export") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                // The window is not key in a screenshot run, so ask the window controller who handles the command.
                let sel = Selector(("exportResults:"))
                if let target = window?.windowController?.supplementalTarget(forAction: sel, sender: nil) as? NSObject {
                    target.perform(sel, with: nil)
                }
                if let shot = value("--screenshot-delay").flatMap(Double.init), value("--screenshot-dir") != nil {
                    DispatchQueue.main.asyncAfter(deadline: .now() + shot + 0.2) {
                        for sheet in window?.sheets ?? [] { window?.endSheet(sheet) }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { NSApp.terminate(nil) }
                    }
                }
            }
            return
        }
        guard let name = value("--open-export"), let t = tables.first(where: { $0.name == name }), let window else { return }

        var choices: [ExportChoice] = []
        if arguments.contains("--export-slow") {
            choices = [ExportChoice(title: "big_join", source: .query(
                sql: "SELECT a.*, b.id AS other FROM orders a JOIN orders b ON b.id % 7 = a.id % 7 LIMIT 20000000",
                suggestedName: "big_join"))]
        } else if arguments.contains("--export-scopes") {
            choices = [
                ExportChoice(title: "Rows matching the current filter", detail: "status = 'PAID'",
                             source: .table(t, filterSQL: "`status` = 'PAID'", orderSQL: "`id` DESC")),
                ExportChoice(title: "All rows in the table", detail: "~\(t.estimatedRows ?? 0) rows", source: .table(t)),
                ExportChoice(title: "Selected rows (3)", detail: "from the grid", source: .rows(
                    columns: [ResultColumn(name: "id", typeName: "BIGINT", kind: .integer, isPrimaryKey: true),
                              ResultColumn(name: "status", typeName: "VARCHAR", kind: .text)],
                    rows: [[.text("1"), .text("PAID")], [.text("2"), .text("SHIPPED")], [.text("3"), .null]],
                    suggestedName: t.name)),
            ]
        } else {
            choices = [ExportChoice(title: t.name, source: .table(t))]
        }

        if let preset = value("--export-preset") {
            // A saved preset the sheet can show: Custom, pipe-ish, quoted always.
            var o = ExportOptions()
            o.delimiter = "|"
            o.quotePolicy = .always
            o.nullText = "\\N"
            let memory = ExportMemory(preferences: AppServices.shared.preferences, profileID: context.profile.id)
            memory.save(ExportPreset(name: preset, format: .custom, options: o))
            memory.save(ExportPreset(name: "Excel-friendly CSV", format: .csv, options: {
                var e = ExportOptions()
                e.encoding = .utf8BOM
                return e
            }()))
        }

        let sheet = ExportSheet.present(on: window, sources: choices, context: context)
        // As a click would: after the sheet has had its first layout.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { applyDemo(sheet, arguments, value) }
        finishSetup(sheet, arguments, value, context)
    }

    private static func applyDemo(_ sheet: ExportSheetController, _ arguments: [String], _ value: @escaping (String) -> String?) {
        if let f = value("--export-format").flatMap(ExportFormat.init(rawValue:)) { sheet.debugSelect(format: f) }
        switch value("--export-demo") {
        case "custom":
            sheet.debugSelect(format: .custom)
            sheet.debugSet { o in
                o.delimiter = "::"
                o.quotePolicy = .always
                o.nullText = "\\N"
                o.addRowNumbers = true
                o.rowSeparator = .crlf
                o.encoding = .latin1
            }
        case "encoding":
            sheet.debugSet { $0.encoding = .utf16LE }
        default: break
        }
    }

    private static func finishSetup(_ sheet: ExportSheetController, _ arguments: [String], _ value: @escaping (String) -> String?,
                                    _ context: WorkspaceContext) {
        if let names = value("--export-untick") { sheet.debugUntickColumnsWhenReady(names.split(separator: ",").map(String.init)) }
        if arguments.contains("--export-clipboard") { sheet.debugUseClipboard() }
        if let preset = value("--export-preset") { sheet.debugApplyPreset(named: preset) }
        if arguments.contains("--export-columns") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { sheet.debugOpenColumns() }
        }
        if let path = value("--export-auto") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                sheet.start(destination: URL(fileURLWithPath: path), format: value("--export-format")
                    .flatMap(ExportFormat.init(rawValue:)) ?? .csv)
            }
        }
        // NSApp.terminate is ignored while a sheet is attached, so a screenshot run would never end.
        // Close the sheet and quit shortly after the screenshots have been taken.
        if let shot = value("--screenshot-delay").flatMap(Double.init), value("--screenshot-dir") != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + shot + 0.6) {
                sheet.debugDismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { NSApp.terminate(nil) }
            }
        }
    }
}
