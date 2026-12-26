import AppKit
import DataArmCore

/// The sheet shown before any kill. It lists every target and the exact statements. Cancel is the default.
@MainActor
enum ProcessKillConfirm {
    static func present(rows: [ProcessRow], mode: ProcessKillMode, ownIDs: Set<UInt64>, on window: NSWindow,
                        completion: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        let what = mode == .query ? "Kill Query" : "Kill Connection"
        alert.messageText = rows.count == 1 ? "\(what) \(rows[0].id)?" : "\(what) on \(rows.count) connections?"
        alert.informativeText = mode == .query
            ? "The running statement stops. The connection stays open."
            : "The connection closes. Anything it was doing is rolled back."
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\r"
        let kill = alert.addButton(withTitle: what)
        kill.hasDestructiveAction = true
        kill.keyEquivalent = ""
        alert.accessoryView = listView(rows: rows, mode: mode, ownIDs: ownIDs)
        alert.beginSheetModal(for: window) { response in
            completion(response == .alertSecondButtonReturn)
        }
    }

    private static func listView(rows: [ProcessRow], mode: ProcessKillMode, ownIDs: Set<UInt64>) -> NSView {
        let text = NSMutableAttributedString()
        let mono = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        let bold = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .semibold)
        let dim = NSColor.secondaryLabelColor
        func add(_ s: String, font: NSFont = mono, color: NSColor = .labelColor) {
            text.append(NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color]))
        }
        for r in rows {
            let first = r.firstLineOfInfo
            let sql = first.isEmpty ? "(no statement)" : (first.count > 90 ? String(first.prefix(89)) + "…" : first)
            add("\(r.id)", font: bold)
            add("  \(r.user)  \(ProcessList.humanDuration(seconds: r.seconds))", color: dim)
            if ownIDs.contains(r.id) { add("  this app", color: .controlAccentColor) }
            add("\n  \(sql)\n", color: first.isEmpty ? dim : .labelColor)
        }
        add("\nStatements\n", font: bold, color: dim)
        for r in rows { add(ProcessList.killStatement(id: r.id, mode: mode) + ";\n") }

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 440, height: 160))
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.textStorage?.setAttributedString(text)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 440, height: min(60 + CGFloat(rows.count) * 36, 220)))
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.drawsBackground = true
        textView.autoresizingMask = [.width]
        return scroll
    }
}
