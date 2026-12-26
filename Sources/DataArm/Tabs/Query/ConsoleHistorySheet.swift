import AppKit
import DataArmCore

/// Local History of one console: the snapshots on the left, a read-only preview on the right.
@MainActor
final class ConsoleHistorySheet: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private static var open: ConsoleHistorySheet?

    private let ref: ConsoleRef
    private let store: ScratchpadStore
    private let sheet: NSWindow
    private let table = NSTableView()
    private let preview = SQLEditorView()
    private let title = NSTextField(labelWithString: "")
    private let restoreButton = NSButton(title: "Restore", target: nil, action: nil)
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)
    private let labelButton = NSButton(title: "Put Label…", target: nil, action: nil)
    private let deleteButton = NSButton(title: "Delete", target: nil, action: nil)
    private let closeButton = NSButton(title: "Close", target: nil, action: nil)
    private(set) var snapshots: [ConsoleHistory.Snapshot] = []
    private weak var parent: NSWindow?

    /// For the self-test.
    var selectedSnapshot: ConsoleHistory.Snapshot? { table.selectedRow >= 0 ? snapshots[table.selectedRow] : nil }
    var previewText: String { preview.text }
    func selectRow(_ i: Int) { table.selectRowIndexes([i], byExtendingSelection: false) }

    static func present(on window: NSWindow, ref: ConsoleRef) {
        let s = ConsoleHistorySheet(ref: ref)
        open = s
        s.parent = window
        window.beginSheet(s.sheet) { _ in MainActor.assumeIsolated { open = nil } }
        s.reload()
    }

    /// A sheet with no parent window, for the screenshot and the self-test.
    static func make(ref: ConsoleRef) -> ConsoleHistorySheet { ConsoleHistorySheet(ref: ref) }

    var window: NSWindow { sheet }

    private init(ref: ConsoleRef) {
        self.ref = ref
        store = QueryStores.consoles(for: ref.connection.id)
        sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 540), styleMask: [.titled], backing: .buffered, defer: true)
        super.init()
        build()
    }

    private func build() {
        let content = NSView()
        sheet.contentView = content
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.stringValue = "Local History"
        let column = NSTableColumn(identifier: .init("snap"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 44
        table.style = .sourceList
        table.dataSource = self
        table.delegate = self
        table.allowsEmptySelection = true
        table.setAccessibilityLabel("Snapshots")
        let listScroll = NSScrollView()
        listScroll.documentView = table
        listScroll.hasVerticalScroller = true
        listScroll.borderType = .noBorder
        preview.isEditable = false
        let line = HairlineView()
        let line2 = HairlineView()
        for (b, action) in [(restoreButton, #selector(restore)), (copyButton, #selector(copyText)), (labelButton, #selector(putLabel)),
                            (deleteButton, #selector(deleteSnapshot)), (closeButton, #selector(close))] {
            b.target = self
            b.action = action
            b.bezelStyle = .rounded
        }
        restoreButton.keyEquivalent = ""
        closeButton.keyEquivalent = "\u{1b}"
        let buttons = NSStackView(views: [deleteButton, labelButton, copyButton, NSView(), closeButton, restoreButton])
        buttons.spacing = 8
        for v in [title, listScroll, preview, line, line2, buttons] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            title.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            listScroll.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 10),
            listScroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            listScroll.widthAnchor.constraint(equalToConstant: 300),
            listScroll.bottomAnchor.constraint(equalTo: line2.topAnchor),
            line.topAnchor.constraint(equalTo: listScroll.topAnchor),
            line.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            line.heightAnchor.constraint(equalToConstant: 1),
            preview.topAnchor.constraint(equalTo: listScroll.topAnchor),
            preview.leadingAnchor.constraint(equalTo: listScroll.trailingAnchor, constant: 1),
            preview.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            preview.bottomAnchor.constraint(equalTo: line2.topAnchor),
            line2.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            line2.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            line2.heightAnchor.constraint(equalToConstant: 1),
            line2.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -10),
            buttons.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
        ])
        updateButtons()
    }

    // MARK: Data

    func reload(select file: String? = nil) {
        let id = ref.id
        let store = self.store
        Task {
            let list = await store.snapshots(of: id)
            let name = (await store.get(id))?.title ?? "console.sql"
            snapshots = list
            title.stringValue = "Local History: \(name) [\(ref.connection.name)]"
            table.reloadData()
            if let f = file, let i = list.firstIndex(where: { $0.file == f }) {
                table.selectRowIndexes([i], byExtendingSelection: false)
            } else if !list.isEmpty {
                table.selectRowIndexes([0], byExtendingSelection: false)
            } else {
                showPreview()
            }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { snapshots.count }

    private static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = NSTableCellView()
        let field = NSTextField(labelWithString: "")
        field.maximumNumberOfLines = 2
        field.lineBreakMode = .byTruncatingTail
        field.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        let s = snapshots[row]
        let head = NSMutableAttributedString()
        if let l = s.label {
            head.append(NSAttributedString(string: "★ \(l)\n", attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                                                                          .foregroundColor: NSColor.controlAccentColor]))
        }
        let size = ByteCountFormatter.string(fromByteCount: Int64(s.size), countStyle: .file)
        head.append(NSAttributedString(
            string: "\(Self.dateFormat.string(from: s.date)) · \(ConsoleTreeCell.relative(s.date)) · \(size)\n",
            attributes: [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.labelColor]))
        head.append(NSAttributedString(string: s.firstLine, attributes: [.font: ConsoleTheme.monoFont(11),
                                                                         .foregroundColor: NSColor.secondaryLabelColor]))
        field.attributedStringValue = head
        field.maximumNumberOfLines = s.label == nil ? 2 : 3
        return cell
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { snapshots[row].label == nil ? 44 : 60 }

    func tableViewSelectionDidChange(_ notification: Notification) {
        showPreview()
        updateButtons()
    }

    private func showPreview() {
        guard let s = selectedSnapshot else { preview.text = ""; return }
        let id = ref.id
        let store = self.store
        Task {
            let text = await store.snapshotText(of: id, s) ?? ""
            if self.selectedSnapshot == s { preview.text = text }
        }
    }

    private func updateButtons() {
        let has = selectedSnapshot != nil
        for b in [restoreButton, copyButton, labelButton, deleteButton] { b.isEnabled = has }
    }

    // MARK: Buttons

    /// Puts the snapshot's text into the console. The text now is kept first.
    func restoreSelected() async {
        guard let s = selectedSnapshot, let text = await store.snapshotText(of: ref.id, s) else { return }
        if let tab = QueryTabs.tab(for: ref.id) {
            await tab.restoreText(text)
        } else if let pad = await store.get(ref.id) {
            await store.snapshot(ref.id, text: pad.text, reason: .restore)
            await store.update(ref.id) { $0.text = text }
        }
        NotificationCenter.default.post(name: .dataArmScratchpadsDidChange, object: ref.connection.id)
    }

    @objc private func restore() {
        Task {
            await restoreSelected()
            close()
        }
    }

    @objc private func copyText() {
        guard let s = selectedSnapshot else { return }
        let id = ref.id
        Task {
            guard let text = await store.snapshotText(of: id, s) else { return }
            ConsoleClipboard.pasteboard.clearContents()
            ConsoleClipboard.pasteboard.setString(text, forType: .string)
        }
    }

    @objc private func putLabel() {
        guard let s = selectedSnapshot else { return }
        Self.askLabel(on: sheet, current: s.label) { [weak self] label in
            guard let self else { return }
            Task {
                await self.store.labelSnapshot(of: self.ref.id, s, label)
                self.reload(select: s.file)
            }
        }
    }

    @objc private func deleteSnapshot() {
        guard let s = selectedSnapshot else { return }
        Task {
            await store.deleteSnapshot(of: ref.id, s)
            reload()
        }
    }

    @objc func close() {
        if let p = sheet.sheetParent { p.endSheet(sheet) } else { sheet.orderOut(nil) }
    }

    /// A small question for a label. An empty answer removes the label.
    static func askLabel(on window: NSWindow, current: String?, done: @escaping (String?) -> Void) {
        let alert = NSAlert()
        alert.messageText = "Put Label"
        alert.informativeText = "A labelled version is kept for good; the others are dropped after the newest 50."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        field.stringValue = current ?? ""
        field.placeholderString = "Label"
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            let t = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            done(t.isEmpty ? nil : t)
        }
    }
}
