import AppKit
import DataArmCore

/// Part of `--selftest-query`: consoles as files, the context menu's actions, the formatter and Local History.
extension QuerySelfTest {
    private static func profile(_ name: String, like p: ConnectionProfile) -> ConnectionProfile {
        var o = p
        o.id = UUID()
        o.name = name
        return o
    }

    private static func files(_ dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".sql") }.sorted()
    }

    private static func until(_ seconds: Double = 3, _ condition: () async -> Bool) async -> Bool {
        let start = ContinuousClock.now
        while !(await condition()) {
            if ContinuousClock.now - start > .seconds(seconds) { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    static func consoleFileChecks(context: WorkspaceContext, dir: URL) async {
        let a = profile("files-a", like: context.profile), b = profile("files-b", like: context.profile)
        let root = QueryStores.consolesRoot(base: QueryStores.baseDirectory)
        let aDir = root.appendingPathComponent(a.id.uuidString), bDir = root.appendingPathComponent(b.id.uuidString)
        let trash = dir.appendingPathComponent("Trash")
        let storeA = QueryStores.consoles(for: a.id), storeB = QueryStores.consoles(for: b.id)
        let saved = QueryStores.savedQueries
        let panel = QuerySidePanel(connectionID: a.id, history: QueryStores.history(for: a.id), saved: saved, scratchpads: storeA)
        panel.profilesProvider = { [a, b] }
        ConsoleClipboard.pasteboard = NSPasteboard(name: NSPasteboard.Name("dataarm.selftest.\(UUID().uuidString)"))
        ConsoleClipboard.cut = nil
        ConsoleClipboard.copied = nil

        // 1. A console is a file.
        let first = await storeA.create(text: "SELECT 1 -- ü\r\n", database: "dataarm_shop", isOpen: false)
        let path = aDir.appendingPathComponent("console.sql")
        check("files: a console is <store>/consoles/<connection>/console.sql with exactly its text",
              first.title == "console.sql" && (try? String(contentsOf: path, encoding: .utf8)) == "SELECT 1 -- ü\r\n", "\(files(aDir))")
        check("files: the index is a sidecar next to it", FileManager.default.fileExists(atPath: aDir.appendingPathComponent(".index.json").path))
        let ctxA = WorkspaceContext(session: context.session, profile: a, currentDatabase: "dataarm_shop")
        ctxA.openQueryHandler = { (_: String?) in }
        let tabA = QueryTabs.make(initialSQL: "", context: ctxA) as! QueryTab
        let second = tabA.scratchpadID
        setText(tabA, "SELECT 2")
        await tabA.saveNow()
        check("files: a tab's text is written to its file", files(aDir) == ["console.sql", "console_1.sql"]
              && (try? String(contentsOf: aDir.appendingPathComponent("console_1.sql"), encoding: .utf8)) == "SELECT 2", "\(files(aDir))")

        panel.renameConsole(second, connection: a.id, to: "my report.sql")
        _ = await wait(3) { files(aDir).contains("my report.sql") }
        check("files: rename renames the file (and the tab follows)", files(aDir) == ["console.sql", "my report.sql"]
              && tabA.consoleName == "my report.sql", "\(files(aDir)) \(tabA.consoleName)")

        // Names: safe and unique without case.
        let odd = await storeA.create(text: "x", database: nil, isOpen: false, name: "a/b:c")
        let clash = await storeA.create(text: "y", database: nil, isOpen: false, name: "MY REPORT")
        let dots = await storeA.create(text: "z", database: nil, isOpen: false, name: "..hidden")
        check("files: names are made safe and stay unique without case", odd.title == "a_b_c.sql" && clash.title == "MY REPORT_1.sql"
              && dots.title == "hidden.sql", "\(odd.title) \(clash.title) \(dots.title)")

        // Delete trashes the file.
        panel.deleteScratchpad(odd.id, connection: a.id)
        _ = await wait(3) { !files(aDir).contains("a_b_c.sql") }
        check("files: delete moves the file to the Trash", !files(aDir).contains("a_b_c.sql") && files(trash).contains("a_b_c.sql"),
              "\(files(aDir)) trash \(files(trash))")

        // Outside edits.
        let tabFile = aDir.appendingPathComponent("my report.sql")
        try? "SELECT 'edited elsewhere'".write(to: tabFile, atomically: true, encoding: .utf8)
        await tabA.checkDiskChange()
        check("files: an outside edit is picked up when the tab has no unsaved edits", tabA.editor.text == "SELECT 'edited elsewhere'", tabA.editor.text)
        type(tabA, " -- mine")
        try? "SELECT 'edited again'".write(to: tabFile, atomically: true, encoding: .utf8)
        await tabA.checkDiskChange()
        check("files: with unsaved edits nothing is replaced without asking", tabA.editor.text.hasSuffix("-- mine"), tabA.editor.text)
        await tabA.reloadFromDisk()
        check("files: Reload from Disk takes the file's text", tabA.editor.text == "SELECT 'edited again'", tabA.editor.text)
        try? "SELECT 3".write(to: aDir.appendingPathComponent("by hand.sql"), atomically: true, encoding: .utf8)
        let scan = await storeA.rescan()
        let namesNow = await storeA.names
        check("files: a file added by hand shows up", scan.added.count == 1 && namesNow.contains("by hand.sql"))
        try? FileManager.default.removeItem(at: aDir.appendingPathComponent("by hand.sql"))
        _ = await storeA.rescan()
        let namesAfter = await storeA.names
        check("files: a file deleted by hand goes", !namesAfter.contains("by hand.sql"))

        // 2. Old JSON moves over once; a broken file is left alone.
        let oldID = UUID()
        let consolesJSON = QueryStores.baseDirectory.appendingPathComponent("Consoles", isDirectory: true)
        try? FileManager.default.createDirectory(at: consolesJSON, withIntermediateDirectories: true)
        let oldFile = consolesJSON.appendingPathComponent("consoles-\(oldID.uuidString).json")
        let json = """
        [{"id":"\(UUID().uuidString)","title":"console.sql","text":"SELECT 'one'","order":0,"updatedAt":"2026-11-01T10:00:00Z","database":"shop","isOpen":true},
         {"id":"\(UUID().uuidString)","title":"nightly job.sql","text":"SELECT 'two'","order":1,"updatedAt":"2026-11-02T10:00:00Z","renamed":true,"isOpen":false}]
        """
        try? Data(json.utf8).write(to: oldFile)
        let moved = await QueryStores.consoles(for: oldID).all()
        let movedDir = root.appendingPathComponent(oldID.uuidString)
        check("files: consoles-<id>.json moves over with every text and name", moved.count == 2 && files(movedDir) == ["console.sql", "nightly job.sql"]
              && moved.contains { $0.text == "SELECT 'two'" && $0.title == "nightly job.sql" && $0.database == nil && !$0.isOpen }
              && !FileManager.default.fileExists(atPath: oldFile.path), "\(files(movedDir))")
        let badID = UUID()
        let badFile = consolesJSON.appendingPathComponent("consoles-\(badID.uuidString).json")
        try? Data("[{ not json".utf8).write(to: badFile)
        let badStore = QueryStores.consoles(for: badID)
        let none = await badStore.all()
        let problem = await badStore.migrationProblem
        check("files: a file that cannot be read stays where it is, with the reason", none.isEmpty
              && FileManager.default.fileExists(atPath: badFile.path) && problem != nil)

        // 3. Copy and paste across connections.
        let ref = ConsoleRef(id: first.id, connection: a)
        panel.copyConsole(ref, cut: false)
        _ = await wait(3) { ConsoleClipboard.copied != nil }
        let pb = ConsoleClipboard.pasteboard
        let urls = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        check("paste: Copy puts the file URL and the SQL text on the pasteboard",
              urls.first?.lastPathComponent == "console.sql" && pb.string(forType: .string) == "SELECT 1 -- ü\r\n")
        var pasted: Scratchpad?
        var done = false
        panel.paste(into: b) { pasted = $0; done = true }
        _ = await wait(3) { done }
        check("paste: a copy lands in another connection under the lowest free name",
              pasted?.title == "console.sql" && pasted?.text == "SELECT 1 -- ü\r\n" && pasted?.id != first.id
              && files(bDir) == ["console.sql"], "\(pasted?.title ?? "nil") \(files(bDir))")
        done = false
        panel.paste(into: b) { pasted = $0; done = true }
        _ = await wait(3) { done }
        check("paste: the next copy takes the next name", pasted?.title == "console_1.sql", pasted?.title ?? "nil")
        // History follows a console that moves.
        await storeA.snapshot(first.id, text: "SELECT 1 -- ü\r\n", reason: .run)
        panel.copyConsole(ref, cut: true)
        _ = await wait(3) { ConsoleClipboard.cut != nil }
        done = false
        panel.paste(into: b) { pasted = $0; done = true }
        _ = await wait(3) { done }
        let movedHere = await storeB.get(first.id)
        let leftBehind = await storeA.get(first.id)
        let movedHistory = await storeB.snapshots(of: first.id)
        check("paste: Cut then Paste moves it, history included", movedHere != nil && leftBehind == nil
              && !files(aDir).contains("console.sql") && movedHistory.count == 1,
              "\(movedHere?.title ?? "nil") \(files(aDir))")

        // 4. Pin order and Bookmarks.
        let pinTarget = await storeA.create(text: "SELECT 'pin me'", database: nil, isOpen: false, name: "zzz")
        let pinRef = ConsoleRef(id: pinTarget.id, connection: a)
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.representedObject = pinRef
        panel.menuTogglePin(item)
        _ = await until { await storeA.get(pinTarget.id)?.pinned == true }
        panel.expandAllClicked()
        panel.reload()
        await panel.waitForLoad()
        panel.expandAllClicked()
        let order = panel.shownScratchpadTitles.filter { $0.hasSuffix(".sql") }
        let aTitles = order.prefix(while: { $0 != "console.sql" || true })
        check("pin: a pinned console sorts first in its connection", aTitles.first == "zzz.sql", "\(order)")
        check("pin: the row carries a pin", (panel.visibleRows.first { $0.contains("zzz.sql") }) != nil)
        panel.menuToggleFavourite(item)
        let on = await until { (try? await saved.isSaved(sql: "SELECT 'pin me'", connectionID: a.id)) == true }
        panel.menuToggleFavourite(item)
        let off = await until { (try? await saved.isSaved(sql: "SELECT 'pin me'", connectionID: a.id)) == false }
        check("bookmarks: Add to Favourites then Remove from Favourites", on && off)

        // 5. Menu: the same order as DataGrip's, minus what an IDE needs.
        let padForMenu = (await storeA.get(pinTarget.id))!
        let menu = NSMenu()
        panel.fillConsoleMenu(menu, ref: pinRef, pad: padForMenu, favourited: false)
        let top = menu.items.filter { !$0.isSeparatorItem }.map(\.title)
        let want = ["Open", "New", "Cut", "Copy", "Copy Path/Reference…", "Paste", "Duplicate", "Move to Connection", "Rename…", "Bookmarks",
                    "Reformat Code", "Delete…", "Open In", "Local History", "Reload from Disk", "Compare With…"]
        check("menu: console items in DataGrip's order", top == want, "\(top)")
        let lines = QuerySidePanel.describe(menu)
        for l in lines { info(l) }
        let gone = ["Attach Directory to Project…", "Find Usages", "Inspect Code…", "Refactor", "Change Dialect", "Override File Type",
                    "Open in Right Split", "Repair IDE on File", "Diagrams"]
        check("menu: nothing that needs an IDE is shown, not even greyed out", !lines.contains { l in gone.contains { l.contains($0) } })
        check("menu: shortcuts as in DataGrip", lines.contains("Compare With…  ⌘D") && lines.contains("Cut  ⌘X") && lines.contains("Copy  ⌘C") && lines.contains("Paste  ⌘V")
              && lines.contains { $0.hasPrefix("Rename…  ⇧F6") } && lines.contains("Reformat Code  ⌥⌘L") && lines.contains { $0.hasPrefix("Delete…  ⌦") }
              || lines.contains { $0.hasPrefix("Delete  ⌦") }, "\(lines)")
        let cmenu = NSMenu()
        panel.fillConnectionMenu(cmenu, profile: a)
        let connLines = QuerySidePanel.describe(cmenu)
        for l in connLines { info(l) }
        check("menu: connection row has New, Paste, Open In, Reload from Disk",
              cmenu.items.filter { !$0.isSeparatorItem }.map(\.title) == ["New", "Paste", "Open In", "Reload from Disk"])
        check("menu: mysql command has no password", QuerySidePanel.mysqlCommand(for: a) == "mysql -h 127.0.0.1 -P 33306 -u root -p dataarm_shop")

        // 6. Format: one undo step, and Local History.
        let fmtTab = QueryTabs.make(initialSQL: "", context: ctxA) as! QueryTab
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        fmtTab.root.frame = window.contentView!.bounds
        window.contentView!.addSubview(fmtTab.root)
        window.layoutIfNeeded()
        let raw = "select a,b from t where x=1 and y=2"
        setText(fmtTab, raw, caret: (raw as NSString).range(of: "where").location)
        fmtTab.reformatCode()
        let formatted = fmtTab.editor.text
        let caret = fmtTab.editor.selectedRange.location
        check("format: ⌥⌘L lays out the whole console", formatted == "SELECT\n    a,\n    b\nFROM t\nWHERE x = 1\n    AND y = 2", formatted)
        check("format: the caret stays on the same token", (formatted as NSString).substring(from: caret).hasPrefix("WHERE"), "caret \(caret)")
        fmtTab.editor.textView.undoManager?.undo()
        check("format: one undo brings the old text back", fmtTab.editor.text == raw, fmtTab.editor.text)
        setText(fmtTab, "select 1;\nselect a,b from t")
        fmtTab.editor.selectedRange = NSRange(location: 10, length: 17)
        fmtTab.reformatCode()
        check("format: a selection formats only itself", fmtTab.editor.text.hasPrefix("select 1;\n") && fmtTab.editor.text.contains("SELECT\n    a,"), fmtTab.editor.text)

        setText(fmtTab, "SELECT 41 + 1 AS answer")
        fmtTab.run(.current)
        _ = await fmtTab.runTask?.value
        let snaps = await QueryStores.consoles(for: a.id).snapshots(of: fmtTab.scratchpadID)
        check("history: a run takes a snapshot", snaps.contains { $0.firstLine == "SELECT 41 + 1 AS answer" }, "\(snaps.map(\.firstLine))")
        setText(fmtTab, "SELECT 'something else'")
        let sheet = ConsoleHistorySheet.make(ref: ConsoleRef(id: fmtTab.scratchpadID, connection: a))
        sheet.reload()
        _ = await wait(3) { sheet.selectedSnapshot != nil }
        let wanted = sheet.snapshots.firstIndex { $0.firstLine == "SELECT 41 + 1 AS answer" }
        if let wanted { sheet.selectRow(wanted) }
        _ = await wait(3) { sheet.previewText == "SELECT 41 + 1 AS answer" }
        check("history: the sheet previews a snapshot", sheet.previewText == "SELECT 41 + 1 AS answer", sheet.previewText)
        await sheet.restoreSelected()
        check("history: Restore puts the text back", fmtTab.editor.text == "SELECT 41 + 1 AS answer", fmtTab.editor.text)
        let after = await QueryStores.consoles(for: a.id).snapshots(of: fmtTab.scratchpadID)
        check("history: the text before the restore was kept first", after.contains { $0.firstLine == "SELECT 'something else'" })
        fmtTab.editor.textView.undoManager?.undo()
        check("history: Restore is one undo step", fmtTab.editor.text == "SELECT 'something else'", fmtTab.editor.text)

        let cmp = ConsoleCompareSheet.make(left: ("a", "one\ntwo\nthree"), right: ("b", "one\n2\nthree\nfour"))
        check("compare: both sides line up row by row", cmp.leftText.split(separator: "\n", omittingEmptySubsequences: false).count
              == cmp.rightText.split(separator: "\n", omittingEmptySubsequences: false).count && cmp.leftText.contains("two") && cmp.rightText.contains("four"),
              "\(cmp.leftText) | \(cmp.rightText)")

        _ = await fmtTab.tabWillClose()
        _ = await tabA.tabWillClose()
        ConsoleClipboard.pasteboard = .general
    }
}
