import AppKit
import DataArmCore

private final class GroupNode {
    let name: String
    var children: [ProfileNode] = []
    init(name: String) { self.name = name }
}

private final class ProfileNode {
    var profile: ConnectionProfile
    init(_ p: ConnectionProfile) { profile = p }
}

private final class ConnectionOutlineView: NSOutlineView {
    var onReturn: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { onReturn?() } else { super.keyDown(with: event) }
    }
}

/// A flat button with a soft hover background, for the actions on the left.
private final class ActionButton: NSButton {
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(title: String, symbol: String, target: AnyObject?, action: Selector, chevron: Bool = false) {
        super.init(frame: .zero)
        self.title = title
        image = ShellTheme.symbol(symbol, size: 15, weight: .regular, description: title)
        imagePosition = .imageLeading
        alignment = .left
        isBordered = false
        font = .systemFont(ofSize: 13)
        contentTintColor = .labelColor
        imageHugsTitle = true
        self.target = target
        self.action = action
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 34).isActive = true
        widthAnchor.constraint(equalToConstant: 208).isActive = true
        if chevron {
            // A small down arrow at the right edge says "this opens a menu".
            let arrow = NSImageView(image: ShellTheme.symbol("chevron.down", size: 10, weight: .semibold) ?? NSImage())
            arrow.contentTintColor = .secondaryLabelColor
            arrow.translatesAutoresizingMaskIntoConstraints = false
            addSubview(arrow)
            NSLayoutConstraint.activate([
                arrow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                arrow.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The arrow is only a picture; the click belongs to the button.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        if isHighlighted {
            Theme.Colors.dynamic(light: NSColor(white: 0, alpha: 0.10), dark: NSColor(white: 1, alpha: 0.13)).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        } else if hovering {
            ShellTheme.Colors.rowHover.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        }
        super.draw(dirtyRect)
    }

    override var intrinsicContentSize: NSSize { NSSize(width: 208, height: 34) }
}

@MainActor
final class WelcomeViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate,
    NSSearchFieldDelegate, NSMenuDelegate {
    private let services: AppServices
    private static let pasteboardType = NSPasteboard.PasteboardType("io.github.udaynbausj.dataarm.connection-id")
    private static let collapsedKey = "DataArm.collapsedGroups"

    private let outline = ConnectionOutlineView()
    private let search = NSSearchField()
    private let emptyTitle = NSTextField(labelWithString: "No connections yet")
    private let emptySub = NSTextField(labelWithString: "Create one, or import what you have in DataGrip or MySQL Workbench.")
    private let emptyBox = NSStackView()
    private let toast = NSTextField(labelWithString: "")
    private weak var importButton: NSButton?
    private var toastTask: Task<Void, Never>?

    private var profiles: [ConnectionProfile] = []
    private var rootProfiles: [ProfileNode] = []
    private var groups: [GroupNode] = []
    private var states: [UUID: ConnectionRowState] = [:]
    private var query = ""
    private var applyingExpansion = false
    private lazy var collapsed: Set<String> = Set(services.preferences.strings(Self.collapsedKey))
    private let envBar = EnvironmentFilterBar()
    private let logo = WelcomeLogoView()
    private let backdrop = WelcomeBackdropView()
    private var introViews: [NSView] = []
    private var listScroll: NSScrollView?
    private var introPlayed = false
    private var rowsAnimated = false
    private var entranceMonitor: Any?
    private var envFilter: ConnectionEnvironment?
    private static let envKey = "DataArm.welcomeEnvironment"
    private var loadedOnce = false

    init(services: AppServices) {
        self.services = services
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Layout

    override func loadView() {
        let root = WelcomeRootView()
        root.onShortcut = { [weak self] n in self?.envBar.chooseByShortcut(n) ?? false }
        view = root
        if let raw = services.options.envFilter ?? services.preferences.string(Self.envKey) {
            envFilter = ConnectionEnvironment(rawValue: raw)
        }
        envBar.setSelected(envFilter, animated: false)
        envBar.onChange = { [weak self] env in
            guard let self else { return }
            self.crossFadeList()
            self.envFilter = env
            self.services.preferences.set(env?.rawValue ?? "all", for: Self.envKey)
            self.refilter()
        }

        let left = NSVisualEffectView()
        left.material = .sidebar
        left.blendingMode = .behindWindow
        left.state = .followsWindowActiveState
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        left.addSubview(backdrop)
        NSLayoutConstraint.activate([
            backdrop.leadingAnchor.constraint(equalTo: left.leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: left.trailingAnchor),
            backdrop.topAnchor.constraint(equalTo: left.topAnchor),
            backdrop.bottomAnchor.constraint(equalTo: left.bottomAnchor),
        ])
        left.translatesAutoresizingMaskIntoConstraints = false

        let icon = logo
        icon.translatesAutoresizingMaskIntoConstraints = false
        let title = NSTextField(labelWithString: "DataArm")
        title.font = .systemFont(ofSize: 30, weight: .semibold)
        let version = NSTextField(labelWithString: "Version \(Self.appVersion)")
        version.font = .systemFont(ofSize: 12)
        version.textColor = .secondaryLabelColor
        let tagline = NSTextField(labelWithString: "A calm MySQL client")
        tagline.font = .systemFont(ofSize: 12)
        tagline.textColor = .tertiaryLabelColor
        introViews = [title, version, tagline]

        let newButton = ActionButton(title: "  New Connection", symbol: "plus.circle", target: self, action: #selector(newConnectionClicked))
        newButton.setAccessibilityLabel("New Connection")
        newButton.toolTip = "New Connection (⌘N)"
        let importButton = ActionButton(title: "  Import…", symbol: "square.and.arrow.down", target: self, action: #selector(importClicked(_:)), chevron: true)
        importButton.setAccessibilityLabel("Import")
        self.importButton = importButton

        let top = NSStackView(views: [icon, title, version])
        top.orientation = .vertical
        top.alignment = .centerX
        top.spacing = 2
        top.setCustomSpacing(10, after: icon)
        let actions = NSStackView(views: [newButton, importButton])
        actions.orientation = .vertical
        actions.alignment = .leading
        actions.spacing = 4
        let column = NSStackView(views: [top, actions])
        column.orientation = .vertical
        column.alignment = .centerX
        column.spacing = 34
        column.translatesAutoresizingMaskIntoConstraints = false
        left.addSubview(column)
        left.addSubview(tagline)
        tagline.translatesAutoresizingMaskIntoConstraints = false

        // Right side.
        let right = NSView()
        right.translatesAutoresizingMaskIntoConstraints = false
        search.placeholderString = "Search connections"
        search.delegate = self
        search.sendsSearchStringImmediately = true
        search.setAccessibilityLabel("Search connections")
        search.translatesAutoresizingMaskIntoConstraints = false

        let col = NSTableColumn(identifier: .init("main"))
        col.resizingMask = .autoresizingMask
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.style = .plain
        outline.columnAutoresizingStyle = .noColumnAutoresizing
        outline.rowHeight = 54
        outline.intercellSpacing = NSSize(width: 0, height: 2)
        outline.indentationPerLevel = 10
        outline.floatsGroupRows = false
        outline.backgroundColor = .clear
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(rowDoubleClicked)
        outline.onReturn = { [weak self] in self?.connectSelected() }
        outline.registerForDraggedTypes([Self.pasteboardType])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        outline.setAccessibilityLabel("Connections")
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.wantsLayer = true
        listScroll = scroll
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 6, left: 0, bottom: 10, right: 0)
        scroll.translatesAutoresizingMaskIntoConstraints = false

        emptyTitle.font = .systemFont(ofSize: 15, weight: .medium)
        emptyTitle.textColor = .secondaryLabelColor
        emptySub.font = .systemFont(ofSize: 12)
        emptySub.textColor = .tertiaryLabelColor
        emptyBox.orientation = .vertical
        emptyBox.alignment = .centerX
        emptyBox.spacing = 4
        emptyBox.addArrangedSubview(emptyTitle)
        emptyBox.addArrangedSubview(emptySub)
        emptyBox.isHidden = true
        emptyBox.translatesAutoresizingMaskIntoConstraints = false

        toast.font = .systemFont(ofSize: 12)
        toast.textColor = .secondaryLabelColor
        toast.alignment = .center
        toast.isHidden = true
        toast.lineBreakMode = .byTruncatingTail
        toast.translatesAutoresizingMaskIntoConstraints = false

        for v in [search, envBar, scroll, emptyBox, toast] { right.addSubview(v) }
        root.addSubview(left)
        root.addSubview(right)

        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            left.topAnchor.constraint(equalTo: root.topAnchor),
            left.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            left.widthAnchor.constraint(equalToConstant: 270),
            column.centerXAnchor.constraint(equalTo: left.centerXAnchor),
            column.centerYAnchor.constraint(equalTo: left.centerYAnchor, constant: -12),
            tagline.centerXAnchor.constraint(equalTo: left.centerXAnchor),
            tagline.bottomAnchor.constraint(equalTo: left.bottomAnchor, constant: -18),
            icon.widthAnchor.constraint(equalToConstant: 112),
            icon.heightAnchor.constraint(equalToConstant: 112),

            right.leadingAnchor.constraint(equalTo: left.trailingAnchor),
            right.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            right.topAnchor.constraint(equalTo: root.topAnchor),
            right.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            search.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 14),
            search.leadingAnchor.constraint(equalTo: right.leadingAnchor, constant: 20),
            search.trailingAnchor.constraint(equalTo: right.trailingAnchor, constant: -20),
            envBar.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 10),
            envBar.leadingAnchor.constraint(equalTo: right.leadingAnchor, constant: 20),
            envBar.trailingAnchor.constraint(equalTo: right.trailingAnchor, constant: -20),
            scroll.topAnchor.constraint(equalTo: envBar.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: right.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: right.bottomAnchor),
            emptyBox.centerXAnchor.constraint(equalTo: right.centerXAnchor),
            emptyBox.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            toast.leadingAnchor.constraint(greaterThanOrEqualTo: right.leadingAnchor, constant: 20),
            toast.trailingAnchor.constraint(lessThanOrEqualTo: right.trailingAnchor, constant: -20),
            toast.centerXAnchor.constraint(equalTo: right.centerXAnchor),
            toast.bottomAnchor.constraint(equalTo: right.bottomAnchor, constant: -12),
        ])
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        fitColumn()
    }

    func outlineViewColumnDidResize(_ notification: Notification) { fitColumn() }

    /// The one column is exactly as wide as the list, so rows never run past the window edge.
    private func fitColumn() {
        guard let w = listScroll?.contentSize.width, w > 0, let column = outline.tableColumns.first,
              abs(column.width - w) > 0.5 else { return }
        column.width = w
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        focusList()
        playIntro()
    }

    // MARK: Motion

    private func playIntro() {
        guard !introPlayed else { return }
        introPlayed = true
        guard ShellTheme.Motion.enabled else { return }
        logo.play()
        for (i, v) in introViews.enumerated() {
            WelcomeMotion.fadeRise(v, delay: 0.50 + Double(i) * 0.09, distance: 4, duration: 0.34)
        }
        installEntranceMonitor()
    }

    /// Rows fade in and rise 6 pt, one after another, whatever the number of rows (about 250 ms in all).
    private func animateRowsIn() {
        guard !rowsAnimated else { return }
        rowsAnimated = true
        guard ShellTheme.Motion.enabled else { return }
        outline.layoutSubtreeIfNeeded()
        let range = outline.rows(in: outline.visibleRect)
        guard range.length > 0 else { return }
        let step = range.length > 1 ? min(0.018, 0.12 / Double(range.length - 1)) : 0
        for (k, row) in (range.location..<(range.location + range.length)).enumerated() {
            guard let rowView = outline.rowView(atRow: row, makeIfNecessary: false) else { continue }
            WelcomeMotion.fadeRise(rowView, delay: 0.03 + Double(k) * step, distance: 6, duration: 0.14)
        }
        installEntranceMonitor()
    }

    private func crossFadeList() {
        guard ShellTheme.Motion.enabled, let layer = listScroll?.layer else { return }
        let t = CATransition()
        t.type = .fade
        t.duration = 0.12
        layer.add(t, forKey: "environment")
    }

    /// A click or key during the entrance finishes it at once. Nothing is ever blocked.
    private func installEntranceMonitor() {
        guard entranceMonitor == nil else { return }
        entranceMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { [weak self] event in
            self?.finishEntrance()
            return event
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in self?.removeEntranceMonitor() }
    }

    private func removeEntranceMonitor() {
        if let m = entranceMonitor { NSEvent.removeMonitor(m) }
        entranceMonitor = nil
    }

    private func finishEntrance() {
        logo.finish()
        for v in introViews { v.layer?.removeAllAnimations() }
        outline.enumerateAvailableRowViews { rowView, _ in rowView.layer?.removeAllAnimations() }
        removeEntranceMonitor()
    }

    /// The list has focus on launch, so Return connects. Typing a search is one click away.
    private func focusList() {
        if outline.selectedRow < 0, let first = firstProfileNode() {
            outline.selectRowIndexes([outline.row(forItem: first)], byExtendingSelection: false)
        }
        guard view.window?.firstResponder !== outline else { return }
        view.window?.makeFirstResponder(outline)
    }

    private static var appVersion: String {
        // With the build number, so a bug report can name the build from the first screen.
        AppInfo.version == "dev" ? "dev" : AppInfo.versionLine
    }

    // MARK: Loading

    func reload(selecting id: UUID? = nil) {
        Task {
            do {
                let result = try await services.store.load()
                if result.corruptFileMovedTo != nil {
                    showToast("The saved connections file was damaged. It was moved aside and the list starts empty.")
                }
                apply(result.profiles, selecting: id)
            } catch {
                showToast(error.dataArmMessage)
            }
        }
    }

    private func apply(_ list: [ConnectionProfile], selecting id: UUID? = nil) {
        profiles = list
        var counts: [ConnectionEnvironment: Int] = [:]
        for p in list { counts[p.environment, default: 0] += 1 }
        // A remembered pick with nothing in it falls back to All.
        if let f = envFilter, (counts[f] ?? 0) == 0 { envFilter = nil }
        envBar.update(counts: counts, total: list.count)
        envBar.setSelected(envFilter, animated: false)
        rebuildNodes()
        outline.reloadData()
        fitColumn()
        applyExpansion()
        updateEmptyState()
        let firstLoad = !loadedOnce
        loadedOnce = true
        if firstLoad, let q = services.options.welcomeSearch {
            search.stringValue = q
            controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        }
        if firstLoad {
            focusList()
            DispatchQueue.main.async { [weak self] in self?.animateRowsIn() }
        }
        if let id, let node = node(for: id) {
            let row = outline.row(forItem: node)
            if row >= 0 {
                outline.selectRowIndexes([row], byExtendingSelection: false)
                outline.scrollRowToVisible(row)
            }
        } else if outline.selectedRow < 0, !query.isEmpty, let first = firstProfileNode() {
            outline.selectRowIndexes([outline.row(forItem: first)], byExtendingSelection: false)
        }
    }

    private func rebuildNodes() {
        let visible = profiles.filter(matchesQuery)
        rootProfiles = []
        groups = []
        var byName: [String: GroupNode] = [:]
        for p in visible {
            if let g = p.group, !g.isEmpty {
                let node = byName[g] ?? { let n = GroupNode(name: g); byName[g] = n; groups.append(n); return n }()
                node.children.append(ProfileNode(p))
            } else {
                rootProfiles.append(ProfileNode(p))
            }
        }
    }

    private func refilter() {
        rebuildNodes()
        outline.reloadData()
        fitColumn()
        applyExpansion()
        updateEmptyState()
        if let first = firstProfileNode() { outline.selectRowIndexes([outline.row(forItem: first)], byExtendingSelection: false) }
    }

    private func matchesQuery(_ p: ConnectionProfile) -> Bool {
        matchesEnvironment(p) && matchesText(p)
    }

    private func matchesEnvironment(_ p: ConnectionProfile) -> Bool {
        if let f = envFilter, p.environment != f { return false }
        return true
    }

    private func matchesText(_ p: ConnectionProfile) -> Bool {
        let q = query.trimmed.lowercased()
        if q.isEmpty { return true }
        let hay = [p.name, p.host, p.user, p.database ?? "", p.group ?? "", p.environment.rawValue].joined(separator: " ").lowercased()
        return q.split(separator: " ").allSatisfy { hay.contains($0) }
    }

    private func applyExpansion() {
        applyingExpansion = true
        for g in groups where !query.isEmpty || !collapsed.contains(g.name) { outline.expandItem(g) }
        applyingExpansion = false
    }

    private func updateEmptyState() {
        let empty = rootProfiles.isEmpty && groups.isEmpty
        emptyBox.isHidden = !empty
        if empty {
            if profiles.isEmpty {
                emptyTitle.stringValue = "No connections yet"
                emptySub.stringValue = "Create one, or import what you have in DataGrip or MySQL Workbench."
            } else {
                emptyTitle.stringValue = "No matches"
                let scope = envFilter.map { " in \(EnvironmentFilterBar.title(for: $0))" } ?? ""
                emptySub.stringValue = query.trimmed.isEmpty ? "No connections\(scope)." : "Nothing matches “\(query.trimmed)”\(scope)."
            }
        }
    }

    private func node(for id: UUID) -> ProfileNode? {
        for n in rootProfiles where n.profile.id == id { return n }
        for g in groups { for n in g.children where n.profile.id == id { return n } }
        return nil
    }

    private func firstProfileNode() -> ProfileNode? {
        rootProfiles.first ?? groups.first?.children.first
    }

    private func selectedProfile() -> ConnectionProfile? {
        let row = outline.selectedRow
        guard row >= 0 else { return nil }
        return (outline.item(atRow: row) as? ProfileNode)?.profile
    }

    private func showToast(_ text: String) {
        toastTask?.cancel()
        toast.stringValue = text
        toast.isHidden = false
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            self?.toast.isHidden = true
        }
    }

    // MARK: Search

    func controlTextDidChange(_ obj: Notification) {
        query = search.stringValue
        rebuildNodes()
        outline.reloadData()
        fitColumn()
        applyExpansion()
        updateEmptyState()
        if let first = firstProfileNode() { outline.selectRowIndexes([outline.row(forItem: first)], byExtendingSelection: false) }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if outline.selectedRow < 0, let first = firstProfileNode() {
                outline.selectRowIndexes([outline.row(forItem: first)], byExtendingSelection: false)
            }
            connectSelected()
            return true
        case #selector(NSResponder.moveDown(_:)):
            view.window?.makeFirstResponder(outline)
            if outline.selectedRow < 0, let first = firstProfileNode() {
                outline.selectRowIndexes([outline.row(forItem: first)], byExtendingSelection: false)
            }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            search.stringValue = ""
            controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
            return true
        default:
            return false
        }
    }

    // MARK: Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if item == nil { return rootProfiles.count + groups.count }
        return (item as? GroupNode)?.children.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if item == nil {
            return index < rootProfiles.count ? rootProfiles[index] : groups[index - rootProfiles.count]
        }
        return (item as! GroupNode).children[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { item is GroupNode }
    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool { item is GroupNode }
    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { item is ProfileNode }
    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        item is GroupNode ? 28 : 54
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        if let g = item as? GroupNode {
            let cell = outlineView.makeView(withIdentifier: ConnectionGroupCellView.reuse, owner: self) as? ConnectionGroupCellView
                ?? ConnectionGroupCellView()
            cell.identifier = ConnectionGroupCellView.reuse
            cell.configure(name: g.name, count: g.children.count)
            return cell
        }
        guard let n = item as? ProfileNode else { return nil }
        let cell = outlineView.makeView(withIdentifier: ConnectionRowCellView.reuse, owner: self) as? ConnectionRowCellView
            ?? ConnectionRowCellView()
        cell.identifier = ConnectionRowCellView.reuse
        cell.configure(profile: n.profile, state: states[n.profile.id] ?? ConnectionRowState())
        return cell
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        item is ProfileNode ? ConnectionRowBackground() : nil
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !applyingExpansion, query.isEmpty, let g = notification.userInfo?["NSObject"] as? GroupNode else { return }
        collapsed.insert(g.name)
        saveCollapsed()
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !applyingExpansion, query.isEmpty, let g = notification.userInfo?["NSObject"] as? GroupNode else { return }
        collapsed.remove(g.name)
        saveCollapsed()
    }

    private func saveCollapsed() {
        services.preferences.set(Array(collapsed), for: Self.collapsedKey)
    }

    // MARK: Drag to reorder

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard query.isEmpty, envFilter == nil, let n = item as? ProfileNode else { return nil }
        let pb = NSPasteboardItem()
        pb.setString(n.profile.id.uuidString, forType: Self.pasteboardType)
        return pb
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo,
                     proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard query.isEmpty, envFilter == nil, info.draggingPasteboard.string(forType: Self.pasteboardType) != nil else { return [] }
        if let g = item as? GroupNode {
            outlineView.setDropItem(g, dropChildIndex: index)
            return .move
        }
        if let n = item as? ProfileNode {
            // Dropping on a row means "put it here": retarget to the gap before that row.
            if let g = groups.first(where: { $0.children.contains { $0 === n } }) {
                outlineView.setDropItem(g, dropChildIndex: g.children.firstIndex { $0 === n } ?? 0)
            } else {
                outlineView.setDropItem(nil, dropChildIndex: rootProfiles.firstIndex { $0 === n } ?? 0)
            }
            return .move
        }
        // Top level: only the ungrouped part takes drops between rows.
        if index == NSOutlineViewDropOnItemIndex { return [] }
        outlineView.setDropItem(nil, dropChildIndex: min(index, rootProfiles.count))
        return .move
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo,
                     item: Any?, childIndex index: Int) -> Bool {
        guard let idString = info.draggingPasteboard.string(forType: Self.pasteboardType),
              let id = UUID(uuidString: idString), var moved = profiles.first(where: { $0.id == id }) else { return false }

        var top = rootProfiles.map(\.profile).filter { $0.id != id }
        var inGroups = groups.map { g in (name: g.name, list: g.children.map(\.profile).filter { $0.id != id }) }
        var removedBefore = 0
        if let target = item as? GroupNode {
            moved.group = target.name
            if let gi = inGroups.firstIndex(where: { $0.name == target.name }) {
                let original = target.children.map(\.profile.id)
                if index != NSOutlineViewDropOnItemIndex {
                    removedBefore = original.prefix(index).filter { $0 == id }.count
                }
                let at = index == NSOutlineViewDropOnItemIndex ? inGroups[gi].list.count
                    : min(max(index - removedBefore, 0), inGroups[gi].list.count)
                inGroups[gi].list.insert(moved, at: at)
            }
        } else {
            moved.group = nil
            let original = rootProfiles.map(\.profile.id)
            removedBefore = original.prefix(index).filter { $0 == id }.count
            top.insert(moved, at: min(max(index - removedBefore, 0), top.count))
        }
        // Profiles hidden by a filter cannot be dragged (drag is off while filtering), so what is shown is the whole
        // source. The other source keeps its order, after it.
        let shown = top + inGroups.flatMap(\.list)
        let shownIDs = Set(shown.map(\.id))
        let flat = shown + profiles.filter { !shownIDs.contains($0.id) }
        guard flat.count == profiles.count else { return false }
        profiles = flat
        Task {
            do {
                try await services.store.replaceAll(flat)
                apply(flat, selecting: id)
            } catch {
                showToast(error.dataArmMessage)
                reload()
            }
        }
        return true
    }

    // MARK: Connecting

    @objc private func rowDoubleClicked() {
        guard outline.clickedRow >= 0, let n = outline.item(atRow: outline.clickedRow) as? ProfileNode else { return }
        connect(n.profile)
    }

    private func connectSelected() {
        if let p = selectedProfile() { connect(p) }
    }

    private func connect(_ profile: ConnectionProfile) {
        if case .connecting = states[profile.id]?.phase { return }
        guard profile.environment == .production, !profile.readOnly, services.workspaces[profile.id] == nil,
              let window = view.window else {
            start(profile, forceReadOnly: false)
            return
        }
        confirmWriteAccess(for: profile, in: window)
    }

    func confirmWriteAccess(for profile: ConnectionProfile, in window: NSWindow) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Connect to production with write access?"
        alert.informativeText = "\(profile.name) can change production data. Open it read-only instead if you only need to look."
        let readOnly = alert.addButton(withTitle: "Open Read-Only")
        readOnly.keyEquivalent = "\r"
        alert.addButton(withTitle: "Connect with Write Access")
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self] response in
            switch response {
            case .alertFirstButtonReturn: self?.start(profile, forceReadOnly: true)
            case .alertSecondButtonReturn: self?.start(profile, forceReadOnly: false)
            default: break
            }
        }
    }

    /// Debug flag: shows the write-access sheet for the first writable production connection.
    func showProdConfirmForDemo() {
        Task {
            _ = try? await services.store.load()
            let list = await services.store.profiles
            if let p = list.first(where: { $0.environment == .production && !$0.readOnly }), let w = view.window {
                confirmWriteAccess(for: p, in: w)
            }
        }
    }

    private func start(_ profile: ConnectionProfile, forceReadOnly: Bool) {
        let id = profile.id
        setState(.init(phase: .connecting(spinner: false)), for: id)
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, case .connecting = self.states[id]?.phase else { return }
            self.setState(.init(phase: .connecting(spinner: true)), for: id)
        }
        Task {
            do {
                try await services.connect(profile, forceReadOnly: forceReadOnly)
                setState(nil, for: id)
            } catch {
                setState(.init(phase: .failed(error.dataArmMessage)), for: id)
            }
        }
    }

    private func setState(_ state: ConnectionRowState?, for id: UUID) {
        states[id] = state
        if let n = node(for: id) {
            let row = outline.row(forItem: n)
            if row >= 0 { outline.reloadData(forRowIndexes: [row], columnIndexes: [0]) }
        }
    }

    // MARK: Actions

    @objc private func newConnectionClicked() { newConnection() }
    @objc private func importClicked(_ sender: NSButton) {
        popImportMenu(from: sender, menu: importMenu())
    }

    /// The menu opens just under the button, left edges together.
    private func popImportMenu(from sender: NSButton, menu: NSMenu) {
        let y = sender.isFlipped ? sender.bounds.maxY + 2 : sender.bounds.minY - 2
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: y), in: sender)
    }

    /// The Import button's menu. Its own function so a test can read the items.
    func importMenu() -> NSMenu {
        let menu = NSMenu()
        let items: [(String, Selector)] = [("From DataGrip…", #selector(importDataGripChosen)),
                                           ("From MySQL Workbench…", #selector(importWorkbenchChosen))]
        for (title, action) in items {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        return menu
    }
    @objc private func importDataGripChosen() { importFrom(.dataGrip) }
    @objc private func importWorkbenchChosen() { importFrom(services.workbenchSource) }

    func newConnection() {
        presentForm(for: nil)
    }

    func editFirstConnection() {
        Task {
            _ = try? await services.store.load()
            if let first = await services.store.profiles.first { presentForm(for: first) }
        }
    }

    private func presentForm(for profile: ConnectionProfile?) {
        guard presentedViewControllers?.isEmpty ?? true else { return }
        Task {
            let groups = await services.store.groups
            let model = ConnectionFormModel(profile: profile, groups: groups)
            let controller = ConnectionFormController(model: model)
            let services = self.services
            model.onSave = { [weak self] saved, password in
                let isNew = model.isNew
                if isNew { try await services.store.add(saved) } else { try await services.store.update(saved) }
                let secrets = services.secrets
                // Only used to see if it changed; never stored or logged.
                let oldPassword: String? = isNew ? nil : (try? await Task.detached { try secrets.password(for: saved.id) }.value) ?? nil
                try await Task.detached {
                    if password.isEmpty { try secrets.deletePassword(for: saved.id) }
                    else { try secrets.setPassword(password, for: saved.id) }
                }.value
                self?.reload(selecting: saved.id)
                // The connection may be open in the main window: it must not keep the old settings silently.
                if !isNew, let main = services.mainWindow, main.live[saved.id] != nil {
                    await main.loadProfiles()
                    main.savedProfileChanged(saved, passwordChanged: (oldPassword ?? "") != password)
                }
            }
            model.onClose = { [weak self, weak controller] in
                guard let controller else { return }
                self?.dismiss(controller)
            }
            presentAsSheet(controller)
            if let profile {
                let id = profile.id
                let secrets = services.secrets
                Task {
                    let pw = try? await Task.detached { try secrets.password(for: id) }.value
                    if let pw = pw ?? nil, !pw.isEmpty { model.setLoadedPassword(pw) }
                    else { await model.offerImportedPassword(for: profile, reader: services.importedPasswords, secrets: secrets) }
                }
            }
        }
    }

    // MARK: Import

    /// One flow for every source: look, ask (a sheet), then do. What to ask is `ImportPlan.decide`, what to do
    /// is `ImportPlan.perform`; this only shows the sheet and the result.
    func importFrom(_ source: ImportSource, file: URL? = nil) {
        Task {
            let found = await Task.detached(priority: .userInitiated) { source.find(file) }.value
            _ = try? await services.store.load()
            let existing = Set(await services.store.profiles.map(\.id))
            guard let window = view.window else { return }
            let prompt = ImportPlan.decide(source: source, found: found, existing: existing, chosenFile: file)

            let alert = NSAlert()
            alert.icon = AppIcon.image(size: 64)
            alert.messageText = prompt.title
            alert.informativeText = prompt.text
            for b in prompt.buttons { alert.addButton(withTitle: b.title) }
            alert.beginSheetModal(for: window) { [weak self] response in
                let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                guard let self, prompt.buttons.indices.contains(index) else { return }
                let action = prompt.buttons[index].action
                if action == .chooseFile {
                    // Let this sheet finish leaving before the next one comes down.
                    DispatchQueue.main.async { self.chooseImportFile(for: source) }
                } else {
                    self.runImport(action, source: source, found: found)
                }
            }
        }
    }

    private func chooseImportFile(for source: ImportSource) {
        guard let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.message = "Choose a \(source.name) connections file"
        panel.prompt = "Choose"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.xml]
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.importFrom(source, file: url)
        }
    }

    private func runImport(_ action: ImportPrompt.Action, source: ImportSource, found: ImportCandidates) {
        Task {
            do {
                let outcome = try await ImportPlan.perform(action, source: source, found: found, store: services.store,
                                                           secrets: services.secrets)
                guard let outcome else { return }
                reload()
                showToast(outcome.message)
            } catch {
                showToast(error.dataArmMessage)
            }
        }
    }

    // MARK: Test hooks

    /// The rows as shown: folder headers (`▾ name`) and connections.
    var debugRows: [String] {
        (0..<outline.numberOfRows).compactMap { r in
            switch outline.item(atRow: r) {
            case let g as GroupNode: return "▾ " + g.name
            case let p as ProfileNode: return p.profile.name
            default: return nil
            }
        }
    }
    /// The environment filter's segments as text.
    var debugEnvTexts: [String] { envBar.segments.map { "\($0.title) \($0.count)" } }
    var debugEmptyText: String? { emptyBox.isHidden ? nil : emptyTitle.stringValue }
    /// The marks and tooltip on the home row of the connection called `name`.
    func debugRowMarks(_ name: String) -> (badges: [String], tooltip: String?)? {
        guard let n = (rootProfiles + groups.flatMap(\.children)).first(where: { $0.profile.name == name }) else { return nil }
        let row = outline.row(forItem: n)
        guard row >= 0, let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? ConnectionRowCellView else { return nil }
        return (cell.debugBadgeNames, cell.toolTip)
    }
    func debugChoose(environment: ConnectionEnvironment?) { envBar.choose(environment) }
    func debugSearch(_ text: String) {
        search.stringValue = text
        controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outline.clickedRow
        guard row >= 0, let n = outline.item(atRow: row) as? ProfileNode else { return }
        if outline.selectedRow != row { outline.selectRowIndexes([row], byExtendingSelection: false) }
        func add(_ title: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = n.profile
            menu.addItem(item)
        }
        add("Connect", #selector(menuConnect(_:)))
        menu.addItem(.separator())
        add("Edit…", #selector(menuEdit(_:)))
        add("Duplicate", #selector(menuDuplicate(_:)))
        add("Copy as URL", #selector(menuCopyURL(_:)))
        menu.addItem(.separator())
        add("Delete…", #selector(menuDelete(_:)))
    }

    private func profile(from sender: Any?) -> ConnectionProfile? {
        (sender as? NSMenuItem)?.representedObject as? ConnectionProfile
    }

    @objc private func menuConnect(_ sender: Any?) {
        if let p = profile(from: sender) { connect(p) }
    }

    @objc private func menuEdit(_ sender: Any?) {
        if let p = profile(from: sender) { presentForm(for: p) }
    }

    @objc private func menuDuplicate(_ sender: Any?) {
        guard let p = profile(from: sender) else { return }
        Task {
            do {
                let copy = try await services.store.duplicate(id: p.id)
                let secrets = services.secrets
                let sourceID = p.id
                try await Task.detached {
                    if let pw = try secrets.password(for: sourceID) { try secrets.setPassword(pw, for: copy.id) }
                }.value
                reload(selecting: copy.id)
            } catch {
                showToast(error.dataArmMessage)
            }
        }
    }

    /// `mysql://user@host:port/database`. Never includes the password.
    @objc private func menuCopyURL(_ sender: Any?) {
        guard let p = profile(from: sender) else { return }
        var c = URLComponents()
        c.scheme = "mysql"
        c.user = p.user
        c.host = p.host
        c.port = p.port
        if let db = p.database, !db.isEmpty { c.path = "/" + db }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(c.string ?? "mysql://\(p.user)@\(p.host):\(p.port)", forType: .string)
        showToast("Copied the URL without the password.")
    }

    @objc private func menuDelete(_ sender: Any?) {
        guard let p = profile(from: sender), let window = view.window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete “\(p.name)”?"
        alert.informativeText = AppServices.deleteWarning
        let delete = alert.addButton(withTitle: "Delete")
        delete.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            Task { @MainActor in
                let result = await self.services.deleteConnection(p)
                self.reload()
                if let problem = result.problems.first {
                    self.showToast(result.deleted ? "Some saved data could not be removed: " + result.problems.joined(separator: "; ") : problem)
                }
            }
        }
    }
}


/// Handles ⌘0…⌘4 (environment filter) before the menu sees them.
private final class WelcomeRootView: NSView {
    var onShortcut: ((Int) -> Bool)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods == .command, let c = event.charactersIgnoringModifiers, c.count == 1,
           let n = Int(c), (0...4).contains(n), window?.attachedSheet == nil, onShortcut?(n) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
