import AppKit
import DataArmCore

/// Shown when a statement is starred: edit the name, the folder and whether it is offered on every connection.
/// Changes are kept when the popover closes, by Done, Return or a click outside.
@MainActor
final class FavouritePopover: NSViewController, NSPopoverDelegate {
    private var query: SavedQuery
    private let folders: [String]
    private let connectionID: UUID
    private let saved: SavedQueries
    private let onRemove: () -> Void
    private let popover = NSPopover()
    private let nameField = NSTextField()
    private let folderBox = NSComboBox()
    private let globalBox = NSButton(checkboxWithTitle: "Available on all connections", target: nil, action: nil)
    private var removed = false

    private static var live: FavouritePopover?

    static func show(_ query: SavedQuery, folders: [String], connectionID: UUID, saved: SavedQueries,
                     relativeTo view: NSView, onRemove: @escaping () -> Void) {
        live?.popover.close()
        let p = FavouritePopover(query: query, folders: folders, connectionID: connectionID, saved: saved, onRemove: onRemove)
        live = p
        p.popover.contentViewController = p
        p.popover.behavior = .transient
        p.popover.delegate = p
        p.popover.show(relativeTo: view.bounds, of: view, preferredEdge: .maxY)
    }

    static var isShown: Bool { live?.popover.isShown == true }

    private init(query: SavedQuery, folders: [String], connectionID: UUID, saved: SavedQueries, onRemove: @escaping () -> Void) {
        self.query = query
        self.folders = folders
        self.connectionID = connectionID
        self.saved = saved
        self.onRemove = onRemove
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let title = NSTextField(labelWithString: "Added to Favourites")
        title.font = .systemFont(ofSize: 13, weight: .semibold)

        nameField.stringValue = query.name
        nameField.placeholderString = SavedQueries.autoName(for: query.sql)
        nameField.controlSize = .regular
        nameField.target = self
        nameField.action = #selector(done)
        folderBox.addItems(withObjectValues: folders)
        folderBox.stringValue = query.folder ?? ""
        folderBox.placeholderString = "No folder"
        folderBox.completes = true
        folderBox.numberOfVisibleItems = 8
        globalBox.state = query.connectionID == nil ? .on : .off
        globalBox.font = .systemFont(ofSize: 12)

        func label(_ s: String) -> NSTextField {
            let l = NSTextField(labelWithString: s)
            l.font = .systemFont(ofSize: 12)
            l.textColor = .secondaryLabelColor
            l.alignment = .right
            return l
        }
        let grid = NSGridView(views: [
            [label("Name"), nameField],
            [label("Folder"), folderBox],
            [NSGridCell.emptyContentView, globalBox],
        ])
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        nameField.widthAnchor.constraint(equalToConstant: 230).isActive = true
        folderBox.widthAnchor.constraint(equalToConstant: 230).isActive = true

        let remove = NSButton(title: "Remove", target: self, action: #selector(remove))
        remove.bezelStyle = .rounded
        let done = NSButton(title: "Done", target: self, action: #selector(done))
        done.bezelStyle = .rounded
        done.keyEquivalent = "\r"
        let buttons = NSStackView(views: [remove, NSView(), done])
        buttons.orientation = .horizontal
        buttons.distribution = .fill

        let stack = NSStackView(views: [title, grid, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        buttons.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true
        let container = NSView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -14),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
        ])
        view = container
        view.setAccessibilityLabel("Favourite")
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(nameField)
        nameField.currentEditor()?.selectAll(nil)
    }

    @objc private func done() { popover.close() }

    @objc private func remove() {
        removed = true
        popover.close()
        let saved = self.saved
        let id = query.id
        let onRemove = self.onRemove
        Task {
            try? await saved.delete(id: id)
            QuerySidePanel.postSavedChange()
            onRemove()
        }
    }

    func popoverDidClose(_ notification: Notification) {
        defer { if Self.live === self { Self.live = nil } }
        guard !removed else { return }
        var q = query
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        q.name = name.isEmpty ? SavedQueries.autoName(for: q.sql) : name
        let folder = folderBox.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        q.folder = folder.isEmpty ? nil : folder
        q.connectionID = globalBox.state == .on ? nil : connectionID
        guard q.name != query.name || q.folder != query.folder || q.connectionID != query.connectionID else { return }
        let saved = self.saved
        Task {
            try? await saved.update(q)
            QuerySidePanel.postSavedChange()
        }
    }
}

/// One confirmation for a whole run, listing every risky statement.
@MainActor
enum QueryRiskConfirm {
    /// `done(true)` means run.
    static func present(_ risky: [RiskyStatement], total: Int, profile: ConnectionProfile, on window: NSWindow,
                        done: @escaping (Bool) -> Void) -> NSAlert {
        let alert = makeAlert(risky, total: total, profile: profile)
        alert.beginSheetModal(for: window) { response in
            let runIndex: NSApplication.ModalResponse = profile.environment == .production ? .alertSecondButtonReturn : .alertFirstButtonReturn
            done(response == runIndex)
        }
        return alert
    }

    static func makeAlert(_ risky: [RiskyStatement], total: Int, profile: ConnectionProfile) -> NSAlert {
        let prod = profile.environment == .production
        let alert = NSAlert()
        alert.alertStyle = .warning
        let worst = risky.map(\.risk).max() ?? .changesData
        let count = risky.count == 1 ? "this statement" : "these \(risky.count) statements"
        if prod {
            alert.messageText = "Run \(count) on “\(profile.name)”?"
        } else if worst == .unboundedWrite {
            alert.messageText = risky.count == 1 ? "Run a statement with no WHERE clause?" : "Run \(risky.count) statements that touch every row?"
        } else {
            alert.messageText = "Run \(count)?"
        }
        var lines = risky.prefix(8).map { r in total > 1 ? "\(r.number). \(r.effect)" : r.effect }
        if risky.count > 8 { lines.append("…and \(risky.count - 8) more.") }
        if prod { lines.append("“\(profile.name)” is a production connection.") }
        if worst == .unboundedWrite || prod { lines.append("This can’t be undone.") }
        alert.informativeText = lines.joined(separator: "\n")

        let text = risky.prefix(8).map { r -> String in
            let s = r.statement.text
            return s.count > 600 ? String(s.prefix(599)) + "…" : s
        }.joined(separator: ";\n\n") + ";"
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 10))
        tv.string = text
        tv.isEditable = false
        tv.isSelectable = true
        tv.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        tv.textColor = .labelColor
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 6, height: 6)
        tv.isVerticallyResizable = true
        tv.textContainer?.widthTracksTextView = true
        tv.layoutManager?.ensureLayout(for: tv.textContainer!)
        let used = tv.layoutManager?.usedRect(for: tv.textContainer!).height ?? 40
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: min(max(used + 14, 36), 170)))
        scroll.documentView = tv
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        alert.accessoryView = scroll

        if prod {
            // Cancel first: it is the default button, so Return does not run anything on production.
            let cancel = alert.addButton(withTitle: "Cancel")
            cancel.keyEquivalent = "\r"
            let run = alert.addButton(withTitle: "Run on \(ShellTheme.environmentLabel(profile.environment).capitalized)")
            run.keyEquivalent = ""
            run.hasDestructiveAction = true
        } else {
            let run = alert.addButton(withTitle: "Run")
            run.hasDestructiveAction = true
            let cancel = alert.addButton(withTitle: "Cancel")
            cancel.keyEquivalent = "\u{1b}"
        }
        return alert
    }
}
