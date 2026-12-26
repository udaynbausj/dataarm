import AppKit
import DataArmCore

/// Test aid for looking at table states. Hidden launch flag, used with `--open-tables <table>`:
///   --table-debug filter | raw | edits | sheet | error | wherebad | slow | sort | newrow | builder
///                 | popover:<column name> | search:<text> | where:<sql> | orderby:<text>
/// Several requests can be joined with ";;", e.g. "where:status = 'PAID';;orderby:quantity DESC".
/// It acts on the first table tab that finishes loading, then does nothing more.
@MainActor
enum TableDebug {
    private static var used = false

    static func run(_ tab: TableTab, arguments: [String] = CommandLine.arguments) {
        guard !used, let i = arguments.firstIndex(of: "--table-debug"), i + 1 < arguments.count else { return }
        used = true
        for request in arguments[i + 1].components(separatedBy: ";;") where !request.isEmpty {
            perform(request, on: tab)
        }
    }

    private static func perform(_ request: String, on tab: TableTab) {
        let columns = tab.engine.columnNames
        func pick(_ name: String, _ fallback: Int) -> String {
            columns.contains(name) ? name : (columns.indices.contains(fallback) ? columns[fallback] : "")
        }
        if request.hasPrefix("popover:") {
            let name = String(request.dropFirst("popover:".count))
            // With the usual filter in force, so the top values show the other filters at work.
            tab.setColumnFilter(GridColumnFilter(op: .greater, value: "1"), column: pick("quantity", 2))
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(700))
                if let column = tab.grid.columns.firstIndex(where: { $0.name == name }) {
                    tab.grid.showColumnPopover(column: column)
                }
            }
            return
        }
        if request.hasPrefix("complete:") {
            // complete:where:<text> or complete:orderby:<text>: type into the field and open its suggestions.
            let rest = String(request.dropFirst("complete:".count))
            let inOrder = rest.hasPrefix("orderby:")
            let text = String(rest.drop(while: { $0 != ":" }).dropFirst())
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(900))
                let field = inOrder ? tab.queryFields.orderField : tab.queryFields.whereField
                tab.root.window?.makeFirstResponder(field)
                field.currentEditor()?.string = text
                field.currentEditor()?.selectedRange = NSRange(location: (text as NSString).length, length: 0)
                tab.queryFields.completion.refresh(field, forced: true)
                // Values from a query arrive a moment later; the list is shown again then.
                try? await Task.sleep(for: .milliseconds(1200))
                tab.queryFields.completion.refresh(field, forced: true)
                // Let the window finish drawing before it is captured.
                try? await Task.sleep(for: .milliseconds(1200))
                writeComposite(tab)
            }
            return
        }
        if request.hasPrefix("search:") {
            var state = tab.engine.filters
            state.search = String(request.dropFirst("search:".count))
            tab.applyFilter(state)
            return
        }
        if request.hasPrefix("where:") {
            let text = String(request.dropFirst("where:".count))
            tab.queryFields.whereField.stringValue = text
            tab.applyWhere(text)
            return
        }
        if request.hasPrefix("orderby:") {
            let text = String(request.dropFirst("orderby:".count))
            tab.queryFields.orderField.stringValue = text
            tab.applyOrderBy(text)
            return
        }
        if request == "paste" {
            // A block pasted near the end of the page, so the last rows become new rows.
            let names = tab.engine.page?.columns.map(\.name) ?? []
            let last = max((tab.engine.page?.rows.count ?? 1) - 2, 0)
            if let si = names.firstIndex(of: pick("status", 1)) {
                tab.grid.selectCell(row: last, column: si)
                let summary = tab.pasteParsed(ClipboardParser.parse("PAID\tpasted one\nSHIPPED\tpasted two\nPENDING\tpasted three\nPAID\tpasted four",
                                                                  columnNames: names), asNewRows: false)
                tab.context.setStatusMessage(summary.statusText)
            }
            return
        }
        switch request {
        case "filter":
            tab.applyBuilder([
                FilterRow(column: pick("status", 1), op: .equal, value: "PAID"),
                FilterRow(column: pick("quantity", 2), op: .greater, value: "1"),
            ])
        case "builder":
            tab.applyBuilder([
                FilterRow(column: pick("status", 1), op: .equal, value: "PAID"),
                FilterRow(column: pick("quantity", 2), op: .greater, value: "1"),
            ])
            tab.toggleBuilder()
        case "raw":
            tab.applyWhere("status = 'PAID' AND quantity > 2")
        case "error", "wherebad":
            tab.queryFields.whereField.stringValue = "no_such_column = 1"
            tab.applyWhere("no_such_column = 1")
        case "slow":
            tab.applyWhere("SLEEP(0.05) = 0")
        case "sort":
            tab.engine.clickSort(column: pick("status", 1), additive: false)
            tab.engine.clickSort(column: pick("quantity", 2), additive: true)
            tab.updateSortArrows()
        case "newrow":
            tab.addRow(nil)
            if let edits = tab.engine.edits, let page = tab.engine.page,
               let col = (0..<page.columns.count).first(where: { edits.canEditCell(column: $0) && page.columns[$0].kind == .text }) {
                tab.engine.mutateEdits { $0.setInsertedValue(.text("typed value"), insertedRow: 0, column: col) }
                tab.grid.reloadData()
            }
        case "edits", "sheet":
            makeEdits(tab)
            if request == "sheet" {
                Task { _ = await tab.applyFlow() }
            }
        default:
            break
        }
    }

    /// The window with the suggestion list drawn where it is on screen, as one PNG in the screenshot folder.
    /// The list is a separate panel, so a capture of the window alone would not show where it sits.
    private static func writeComposite(_ tab: TableTab) {
        let arguments = CommandLine.arguments
        guard let i = arguments.firstIndex(of: "--screenshot-dir"), i + 1 < arguments.count, let window = tab.root.window,
              let shot = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber),
                                                 [.boundsIgnoreFraming, .bestResolution]) else { return }
        let name = arguments.firstIndex(of: "--screenshot-name").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil } ?? "shot"
        // Drawn in points, with the window's bottom-left at the origin, like screen coordinates.
        let frame = window.frame
        let image = NSImage(size: frame.size)
        image.lockFocus()
        NSImage(cgImage: shot, size: frame.size).draw(in: NSRect(origin: .zero, size: frame.size))
        let snap = tab.queryFields.completion.popup.snapshot()
        print("suggestions \(snap.map { "at \($0.screenFrame)" } ?? "not shown"), window \(frame)")
        if let popup = snap {
            popup.image.draw(in: popup.screenFrame.offsetBy(dx: -frame.minX, dy: -frame.minY))
        }
        image.unlockFocus()
        let url = URL(fileURLWithPath: arguments[i + 1]).appendingPathComponent("\(name)-composite.png")
        if let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
            print("wrote \(url.path) (window with suggestions)")
        }
    }

    private static func makeEdits(_ tab: TableTab) {
        guard let edits = tab.engine.edits, tab.engine.canEdit, let page = tab.engine.page else { return }
        let editable = (0..<page.columns.count).filter { edits.canEditCell(column: $0) && !page.columns[$0].isAutoIncrement }
        guard let first = editable.first else { return }
        let nullable = editable.first { page.columns[$0].isNullable } ?? first
        let numeric = editable.first { [.integer, .decimal].contains(page.columns[$0].kind) } ?? first
        tab.engine.mutateEdits { e in
            e.setValue(page.columns[numeric].kind == .integer ? .text("99") : .text("edited"), row: 1, column: numeric)
            e.setValue(.null, row: 2, column: nullable)
            e.setValue(.text("changed"), row: 3, column: nullable)
            e.deleteRow(5)
            e.deleteRow(6)
            if let n = e.addRow() {
                e.setInsertedValue(.text("new"), insertedRow: n, column: nullable)
            }
        }
        tab.grid.reloadData()
    }
}
