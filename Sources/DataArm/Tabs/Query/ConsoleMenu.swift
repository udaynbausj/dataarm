import AppKit
import UniformTypeIdentifiers
import DataArmCore

/// A console as a menu item or the clipboard knows it.
final class ConsoleRef: NSObject {
    let id: UUID
    let connection: ConnectionProfile
    init(id: UUID, connection: ConnectionProfile) {
        self.id = id
        self.connection = connection
    }
}

/// What Copy and Cut put on the pasteboard, so Paste knows whether it moves or copies.
@MainActor
enum ConsoleClipboard {
    /// The system pasteboard. The self-test uses its own so it never touches the user's clipboard.
    static var pasteboard = NSPasteboard.general
    static var copied: (ref: ConsoleRef, changeCount: Int)?
    static var cut: (ref: ConsoleRef, changeCount: Int)?
}

/// The right-click menu of a console, in DataGrip's order: New, Cut / Copy / Paste, Rename, Bookmarks, Reformat,
/// Delete, Open In, Local History, Reload from Disk. DataGrip items that need an IDE (Refactor, Find Usages,
/// Change Dialect …) are not here at all.
extension QuerySidePanel {
    // MARK: Building

    @discardableResult
    private func addItem(_ menu: NSMenu, _ title: String, _ action: Selector?, key: String = "",
                         mods: NSEvent.ModifierFlags = .command, symbol: String? = nil,
                         represented: Any? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        if !key.isEmpty { i.keyEquivalentModifierMask = mods }
        i.target = self
        i.representedObject = represented
        if let symbol { i.image = ShellTheme.symbol(symbol, size: 13, description: title) }
        menu.addItem(i)
        return i
    }

    private func addSubmenu(_ menu: NSMenu, _ title: String, symbol: String? = nil, _ fill: (NSMenu) -> Void) {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu(title: title)
        sub.autoenablesItems = false
        fill(sub)
        i.submenu = sub
        if let symbol { i.image = ShellTheme.symbol(symbol, size: 13, description: title) }
        menu.addItem(i)
    }

    private static let f6 = String(UnicodeScalar(NSF6FunctionKey)!)
    private static let forwardDelete = String(UnicodeScalar(NSDeleteFunctionKey)!)

    /// The items for one console. `favourited` says which Bookmarks wording to show.
    func fillConsoleMenu(_ menu: NSMenu, ref: ConsoleRef, pad: Scratchpad, favourited: Bool) {
        menu.autoenablesItems = false
        let represented = ref
        addItem(menu, "Open", #selector(menuOpenConsole(_:)), represented: represented)
        menu.addItem(.separator())
        addSubmenu(menu, "New") { sub in
            addItem(sub, "Query Console", #selector(menuNewConsoleFor(_:)), represented: represented)
            addItem(sub, "Query Console from File…", #selector(menuNewFromFile(_:)), represented: represented)
        }
        menu.addItem(.separator())
        addItem(menu, "Cut", #selector(menuCut(_:)), key: "x", symbol: "scissors", represented: represented)
        addItem(menu, "Copy", #selector(menuCopyConsole(_:)), key: "c", symbol: "doc.on.doc", represented: represented)
        addSubmenu(menu, "Copy Path/Reference…") { sub in
            addItem(sub, "Absolute Path", #selector(menuCopyPath(_:)), represented: represented)
            addItem(sub, "File Name", #selector(menuCopyFileName(_:)), represented: represented)
            addItem(sub, "SQL Text", #selector(menuCopySQL(_:)), represented: represented)
        }
        addItem(menu, "Paste", #selector(menuPaste(_:)), key: "v", symbol: "doc.on.clipboard", represented: represented)
        addItem(menu, "Duplicate", #selector(menuDuplicateConsole(_:)), represented: represented)
        let moveItem = NSMenuItem(title: "Move to Connection", action: nil, keyEquivalent: "")
        let moveMenu = NSMenu()
        for p in profiles() where p.id != ref.connection.id {
            let i = NSMenuItem(title: p.name, action: #selector(menuMoveConsoleTo(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = [ref, p] as [Any]
            moveMenu.addItem(i)
        }
        moveItem.submenu = moveMenu
        moveItem.isEnabled = !moveMenu.items.isEmpty
        menu.addItem(moveItem)
        menu.addItem(.separator())
        addItem(menu, "Rename…", #selector(menuRenameConsole(_:)), key: Self.f6, mods: .shift, represented: represented)
        addSubmenu(menu, "Bookmarks") { sub in
            addItem(sub, favourited ? "Remove from Favourites" : "Add to Favourites", #selector(menuToggleFavourite(_:)), represented: represented)
            addItem(sub, pad.pinned ? "Unpin" : "Pin to Top", #selector(menuTogglePin(_:)), represented: represented)
        }
        menu.addItem(.separator())
        addItem(menu, "Reformat Code", #selector(menuReformat(_:)), key: "l", mods: [.command, .option],
                symbol: "text.alignleft", represented: represented)
        addItem(menu, pad.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Delete" : "Delete…",
                #selector(menuDeleteConsoleItem(_:)), key: Self.forwardDelete, mods: [], represented: represented)
        menu.addItem(.separator())
        addSubmenu(menu, "Open In") { sub in
            addItem(sub, "Finder", #selector(menuRevealInFinder(_:)), represented: represented)
            addItem(sub, "Terminal", #selector(menuOpenTerminal(_:)), represented: represented)
            addItem(sub, "Copy mysql Command", #selector(menuCopyMySQL(_:)), represented: represented)
        }
        menu.addItem(.separator())
        addSubmenu(menu, "Local History") { sub in
            addItem(sub, "Show History…", #selector(menuShowHistory(_:)), represented: represented)
            addItem(sub, "Put Label…", #selector(menuPutLabel(_:)), represented: represented)
        }
        addItem(menu, "Reload from Disk", #selector(menuReloadConsole(_:)), symbol: "arrow.triangle.2.circlepath", represented: represented)
        menu.addItem(.separator())
        addItem(menu, "Compare With…", #selector(menuCompare(_:)), key: "d", represented: represented)
    }

    /// The items for a connection row.
    func fillConnectionMenu(_ menu: NSMenu, profile: ConnectionProfile) {
        menu.autoenablesItems = false
        let represented = profile
        addSubmenu(menu, "New") { sub in
            addItem(sub, "Query Console", #selector(menuNewConsoleInConnection(_:)), represented: represented)
            addItem(sub, "Query Console from File…", #selector(menuNewFromFileInConnection(_:)), represented: represented)
        }
        menu.addItem(.separator())
        addItem(menu, "Paste", #selector(menuPasteInConnection(_:)), key: "v", symbol: "doc.on.clipboard", represented: represented)
        menu.addItem(.separator())
        addSubmenu(menu, "Open In") { sub in
            addItem(sub, "Finder", #selector(menuRevealConnectionFolder(_:)), represented: represented)
        }
        menu.addItem(.separator())
        addItem(menu, "Reload from Disk", #selector(menuReloadConnection(_:)), symbol: "arrow.triangle.2.circlepath", represented: represented)
    }

    /// Titles and shortcuts of a built menu, indented per level. The self-test prints and checks it.
    nonisolated static func describe(_ menu: NSMenu, level: Int = 0) -> [String] {
        var out: [String] = []
        for i in menu.items {
            if i.isSeparatorItem { out.append(String(repeating: "  ", count: level) + "-"); continue }
            var keys = ""
            if !i.keyEquivalent.isEmpty {
                let m = i.keyEquivalentModifierMask
                if m.contains(.control) { keys += "⌃" }
                if m.contains(.option) { keys += "⌥" }
                if m.contains(.shift) { keys += "⇧" }
                if m.contains(.command) { keys += "⌘" }
                let k = i.keyEquivalent
                if let u = k.unicodeScalars.first {
                    if Int(u.value) == NSF6FunctionKey { keys += "F6" }
                    else if Int(u.value) == NSDeleteFunctionKey { keys += "⌦" }
                    else { keys += k.uppercased() }
                }
            }
            out.append(String(repeating: "  ", count: level) + i.title + (keys.isEmpty ? "" : "  \(keys)") + (i.submenu != nil ? "  ▸" : ""))
            if let sub = i.submenu { out += describe(sub, level: level + 1) }
        }
        return out
    }

    // MARK: Who the action is for

    private func ref(_ sender: Any?) -> ConsoleRef? {
        if let r = (sender as? NSMenuItem)?.representedObject as? ConsoleRef { return r }
        if let c = selectedNode as? ConsoleNode { return ConsoleRef(id: c.pad.id, connection: c.connection) }
        return nil
    }

    private func profile(_ sender: Any?) -> ConnectionProfile? {
        if let p = (sender as? NSMenuItem)?.representedObject as? ConnectionProfile { return p }
        if let c = selectedNode as? ConsoleConnectionNode { return c.profile }
        if let c = selectedNode as? ConsoleNode { return c.connection }
        return nil
    }

    private func store(_ id: UUID) -> ScratchpadStore { QueryStores.consoles(for: id) }

    /// Writes what the tab holds, so the file and the screen agree, then returns the console.
    private func current(_ r: ConsoleRef) async -> (pad: Scratchpad, url: URL)? {
        if let tab = QueryTabs.tab(for: r.id), tab.saveDirty { await tab.saveNow() }
        let s = store(r.connection.id)
        guard let pad = await s.get(r.id), let url = await s.fileURL(of: r.id) else { return nil }
        return (pad, url)
    }

    private func changed(_ connection: UUID...) {
        for c in connection { NotificationCenter.default.post(name: .dataArmScratchpadsDidChange, object: c) }
    }

    // MARK: Open, New

    @objc func menuOpenConsole(_ sender: Any?) {
        guard let r = ref(sender) else { return }
        onOpenScratchpad?(r.id, r.connection.id)
    }

    @objc func menuNewConsoleFor(_ sender: Any?) {
        guard let r = ref(sender) else { return }
        newConsole(for: r.connection)
    }

    @objc func menuNewConsoleInConnection(_ sender: Any?) {
        guard let p = profile(sender) else { return }
        newConsole(for: p)
    }

    @objc func menuNewFromFile(_ sender: Any?) {
        guard let r = ref(sender) else { return }
        newConsoleFromFile(in: r.connection)
    }

    @objc func menuNewFromFileInConnection(_ sender: Any?) {
        guard let p = profile(sender) else { return }
        newConsoleFromFile(in: p)
    }

    /// Picks a `.sql` file and makes a console with its text. The file itself is not touched.
    func newConsoleFromFile(in profile: ConnectionProfile) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "sql") ?? .plainText]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose a .sql file. A new console is made with its text; the file is not changed."
        let done: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated { self?.createConsole(in: profile, fromFile: url, open: true) }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: done) } else { panel.begin(completionHandler: done) }
    }

    /// A console in `profile` with the text of `url`. Returns once the task is started; `then` gets the console.
    func createConsole(in profile: ConnectionProfile, fromFile url: URL, open: Bool, then: ((Scratchpad) -> Void)? = nil) {
        guard let text = ConsoleFolder.readText(url) else { NSSound.beep(); return }
        let name = ConsoleNaming.withSuffix(url.deletingPathExtension().lastPathComponent)
        let database = workspace?.live[profile.id]?.schema.currentDatabase ?? profile.database
        let s = store(profile.id)
        let openNames = QueryTabs.openTabs.filter { $0.context.profile.id == profile.id }.map(\.consoleName)
        Task {
            let pad = await s.create(text: text, database: database, isOpen: open, takenAlso: openNames, name: name)
            changed(profile.id)
            if open { onOpenScratchpad?(pad.id, profile.id) }
            then?(pad)
        }
    }

    // MARK: Cut, Copy, Paste

    @objc func menuCopyConsole(_ sender: Any?) { copyConsole(ref(sender), cut: false) }
    @objc func menuCut(_ sender: Any?) { copyConsole(ref(sender), cut: true) }

    /// The console goes on the pasteboard as its file and as plain text.
    func copyConsole(_ r: ConsoleRef?, cut: Bool, then: (() -> Void)? = nil) {
        guard let r else { NSSound.beep(); return }
        Task {
            guard let (pad, url) = await current(r) else { NSSound.beep(); return }
            let pb = ConsoleClipboard.pasteboard
            pb.clearContents()
            pb.writeObjects([url as NSURL])
            pb.addTypes([.string], owner: nil)
            pb.setString(pad.text, forType: .string)
            ConsoleClipboard.copied = (r, pb.changeCount)
            ConsoleClipboard.cut = cut ? (r, pb.changeCount) : nil
            then?()
        }
    }

    @objc func menuPaste(_ sender: Any?) {
        guard let r = ref(sender) else { return }
        paste(into: r.connection)
    }

    @objc func menuPasteInConnection(_ sender: Any?) {
        guard let p = profile(sender) else { return }
        paste(into: p)
    }

    /// A `.sql` file on the pasteboard becomes a console here: a copy under the lowest free name, or, after Cut, the
    /// console itself moved. Works across connections.
    func paste(into target: ConnectionProfile, then: ((Scratchpad?) -> Void)? = nil) {
        let pb = ConsoleClipboard.pasteboard
        let urls = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard let url = urls.first(where: { $0.pathExtension.lowercased() == "sql" }) else { NSSound.beep(); then?(nil); return }
        if let cut = ConsoleClipboard.cut, cut.changeCount == pb.changeCount {
            ConsoleClipboard.cut = nil
            ConsoleClipboard.copied = nil
            if cut.ref.connection.id == target.id { then?(nil); return }
            moveConsole(cut.ref.id, from: cut.ref.connection.id, to: target.id) { then?($0) }
            return
        }
        let fromOurs = ConsoleClipboard.copied.flatMap { $0.changeCount == pb.changeCount ? $0.ref : nil }
        guard let text = ConsoleFolder.readText(url) else { NSSound.beep(); then?(nil); return }
        let s = store(target.id)
        let openNames = QueryTabs.openTabs.filter { $0.context.profile.id == target.id }.map(\.consoleName)
        let originalName = url.lastPathComponent
        Task {
            var database: String?
            if let fromOurs { database = await store(fromOurs.connection.id).get(fromOurs.id)?.database }
            let taken = await s.names + openNames
            // Default names (console_3.sql) get the lowest free number; a name the user chose is kept, made unique.
            let name: String? = ConsoleNaming.number(of: originalName) != nil ? nil
                : ConsoleNaming.unique(ConsoleNaming.withSuffix(originalName) ?? "console.sql", taken: taken)
            let pad = await s.create(text: text, database: database ?? target.database, isOpen: false, takenAlso: openNames, name: name)
            changed(target.id)
            then?(pad)
        }
    }

    @objc func menuCopyPath(_ sender: Any?) {
        guard let r = ref(sender) else { return }
        Task {
            guard let (_, url) = await current(r) else { return }
            Self.setPlain(url.path)
        }
    }

    @objc func menuCopyFileName(_ sender: Any?) {
        guard let r = ref(sender) else { return }
        Task {
            guard let (_, url) = await current(r) else { return }
            Self.setPlain(url.lastPathComponent)
        }
    }

    @objc func menuCopySQL(_ sender: Any?) {
        guard let r = ref(sender) else { return }
        Task {
            guard let (pad, _) = await current(r) else { return }
            Self.setPlain(pad.text)
        }
    }

    private static func setPlain(_ s: String) {
        ConsoleClipboard.pasteboard.clearContents()
        ConsoleClipboard.pasteboard.setString(s, forType: .string)
    }

    // MARK: Rename, Bookmarks

    @objc func menuRenameConsole(_ sender: Any?) {
        guard let r = ref(sender) else { return }
        expandToShow(r)
        reload { [weak self] in self?.startRename("console:\(r.id.uuidString)") }
    }

    private func expandToShow(_ r: ConsoleRef) {
        let k = QuerySettings.expandedKeys.union(["root", "consoles", "conn:\(r.connection.id.uuidString)"])
        QuerySettings.expandedKeys = k
    }

    @objc func menuToggleFavourite(_ sender: Any?) {
        guard let r = ref(sender) else { return }
        let saved = self.saved
        Task {
            guard let (pad, _) = await current(r) else { return }
            let sql = pad.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sql.isEmpty else { NSSound.beep(); return }
            _ = try? await saved.toggle(sql: sql, connectionID: r.connection.id, database: pad.database)
            Self.postSavedChange()
        }
    }

    @objc func menuTogglePin(_ sender: Any?) {
        guard let r = ref(sender) else { return }
        Task {
            await store(r.connection.id).update(r.id) { $0.pinned.toggle() }
            changed(r.connection.id)
        }
    }

    // MARK: Reformat, Delete

    @objc func menuReformat(_ sender: Any?) {
        guard let r = ref(sender) else { return }
        reformatConsole(r)
    }

    /// An open console formats in its editor (one undo step); a closed one is formatted in its file.
    func reformatConsole(_ r: ConsoleRef) {
        if let tab = QueryTabs.tab(for: r.id) {
            let had = tab.editor.selectedRange
            tab.editor.textView.setSelectedRange(NSRange(location: had.location, length: 0))
            tab.reformatCode()
            return
        }
        let s = store(r.connection.id)
        Task {
            guard let pad = await s.get(r.id) else { return }
            let out = SQLFormatter.format(pad.text)
            guard out != pad.text else { return }
            await s.snapshot(r.id, text: pad.text, reason: .restore)
            await s.update(r.id) { $0.text = out }
            changed(r.connection.id)
        }
    }

    @objc func menuDeleteConsoleItem(_ sender: Any?) {
        guard let r = ref(sender) else { return }
        confirmDelete(r)
    }

    func confirmDelete(_ r: ConsoleRef) {
        Task {
            guard let (pad, _) = await current(r) else { return }
            if pad.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                deleteScratchpad(r.id, connection: r.connection.id)
                return
            }
            guard let window else { return }
            let alert = NSAlert()
            alert.messageText = "Delete “\(pad.title)”?"
            alert.informativeText = "The file is moved to the Trash, so you can get it back from there."
            let delete = alert.addButton(withTitle: "Delete")
            delete.hasDestructiveAction = true
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard response == .alertFirstButtonReturn else { return }
                MainActor.assumeIsolated { self?.deleteScratchpad(r.id, connection: r.connection.id) }
            }
        }
    }

    // MARK: Open In

    @objc func menuRevealInFinder(_ sender: Any?) {
        guard let r = ref(sender) else { return }
        Task {
            guard let (_, url) = await current(r) else { return }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    @objc func menuRevealConnectionFolder(_ sender: Any?) {
        guard let p = profile(sender) else { return }
        let dir = store(p.id).folderURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    @objc func menuOpenTerminal(_ sender: Any?) {
        guard let r = ref(sender) else { return }
        let dir = store(r.connection.id).folderURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.open([dir], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func menuCopyMySQL(_ sender: Any?) {
        guard let r = ref(sender) else { return }
        Self.setPlain(Self.mysqlCommand(for: r.connection))
    }

    /// `mysql -h host -P port -u user -p database`. `-p` alone asks for the password; it is never written here.
    nonisolated static func mysqlCommand(for p: ConnectionProfile) -> String {
        func quote(_ s: String) -> String {
            let ok = !s.isEmpty && s.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "-_.:/@".unicodeScalars.contains($0) }
            return ok ? s : "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        var parts = ["mysql", "-h", quote(p.host), "-P", String(p.port), "-u", quote(p.user), "-p"]
        if let d = p.database, !d.isEmpty { parts.append(quote(d)) }
        return parts.joined(separator: " ")
    }

    // MARK: Reload

    @objc func menuReloadConsole(_ sender: Any?) {
        guard let r = ref(sender) else { return }
        Task {
            if let tab = QueryTabs.tab(for: r.id) { await tab.reloadFromDisk() } else { _ = await store(r.connection.id).rescan() }
            changed(r.connection.id)
        }
    }

    @objc func menuReloadConnection(_ sender: Any?) {
        guard let p = profile(sender) else { return }
        Task {
            _ = await store(p.id).rescan()
            for t in QueryTabs.openTabs where t.context.profile.id == p.id { await t.checkDiskChange() }
            changed(p.id)
        }
    }

    // MARK: Moving, history, compare

    @objc func menuMoveConsoleTo(_ sender: Any?) {
        guard let pair = (sender as? NSMenuItem)?.representedObject as? [Any], let r = pair.first as? ConsoleRef,
              let p = pair.last as? ConnectionProfile else { return }
        moveConsole(r.id, from: r.connection.id, to: p.id)
    }

    @objc func menuCompare(_ sender: Any?) {
        guard let r = ref(sender), let window else { return }
        ConsoleCompareSheet.present(on: window, ref: r, panel: self)
    }

    @objc func menuShowHistory(_ sender: Any?) {
        guard let r = ref(sender), let window else { return }
        ConsoleHistorySheet.present(on: window, ref: r)
    }

    @objc func menuPutLabel(_ sender: Any?) {
        guard let r = ref(sender), let window else { return }
        Task {
            guard let (pad, _) = await current(r) else { return }
            let s = store(r.connection.id)
            await s.snapshot(r.id, text: pad.text, reason: .manual)
            guard let newest = await s.snapshots(of: r.id).first else { NSSound.beep(); return }
            ConsoleHistorySheet.askLabel(on: window, current: newest.label) { label in
                Task { await s.labelSnapshot(of: r.id, newest, label) }
            }
        }
    }
}

extension QuerySidePanel {
    /// ⌘X ⌘C ⌘V, ⇧F6, ⌦ and ⌥⌘L on the selected row, as the menu shows them.
    func handleConsoleKey(keyCode: UInt16, flags: NSEvent.ModifierFlags, key: String) -> Bool {
        let node = selectedNode
        let ref: ConsoleRef? = (node as? ConsoleNode).map { ConsoleRef(id: $0.pad.id, connection: $0.connection) }
        let profile: ConnectionProfile? = (node as? ConsoleNode)?.connection ?? (node as? ConsoleConnectionNode)?.profile
        switch (flags, key, keyCode) {
        case ([.command], "c", _):
            guard let ref else { return false }
            copyConsole(ref, cut: false); return true
        case ([.command], "x", _):
            guard let ref else { return false }
            copyConsole(ref, cut: true); return true
        case ([.command], "v", _):
            guard let profile else { return false }
            paste(into: profile); return true
        case ([.shift], _, 97):
            guard let ref else { return false }
            menuRenameConsole(NSMenuItem(title: "", action: nil, keyEquivalent: "").withRepresented(ref)); return true
        case ([], _, 117):
            guard let ref else { return false }
            confirmDelete(ref); return true
        case ([.command], "d", _):
            guard let ref, let window else { return false }
            ConsoleCompareSheet.present(on: window, ref: ref, panel: self); return true
        case ([.command, .option], "l", _):
            guard let ref else { return false }
            reformatConsole(ref); return true
        default:
            return false
        }
    }
}

private extension NSMenuItem {
    func withRepresented(_ o: Any) -> NSMenuItem { representedObject = o; return self }
}

extension QuerySidePanel {
    /// "Console ▸" with the same items as the tree row, for the console's tab.
    func consoleTabMenuItem(for tab: QueryTab) -> NSMenuItem {
        let ref = ConsoleRef(id: tab.scratchpadID, connection: tab.context.profile)
        let known = (find("console:\(tab.scratchpadID.uuidString)") as? ConsoleNode)?.pad
        var pad = known ?? Scratchpad(id: tab.scratchpadID, title: tab.consoleName, text: tab.editor.text, order: 0)
        pad.text = tab.editor.text
        let sub = NSMenu(title: "Console")
        fillConsoleMenu(sub, ref: ref, pad: pad, favourited: isFavourite(pad.text, connection: ref.connection.id))
        let item = NSMenuItem(title: tab.consoleName, action: nil, keyEquivalent: "")
        item.submenu = sub
        return item
    }
}
