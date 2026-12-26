import AppKit
import DataArmCore

/// Everything a console tab does with its file: take snapshots, follow changes made outside, format, restore.
/// Kept out of `QueryTab.swift` so that file stays about running queries.
extension QueryTab {
    // MARK: Local history

    /// A statement run is about to start: keep the text as it is now.
    func snapshotForRun() {
        guard !isPending else { return }
        let store = QueryStores.consoles(for: context.profile.id)
        let id = scratchpadID
        let text = editor.text
        Task { await store.snapshot(id, text: text, reason: .run) }
    }

    /// Replaces the whole text as one undo step.
    func replaceAllText(_ new: String, caret: NSRange? = nil) {
        let length = (editor.text as NSString).length
        editor.textView.replace(NSRange(location: 0, length: length), with: new, select: caret)
    }

    /// Restore from history: the text now is kept first, then replaced, as one undo step.
    func restoreText(_ text: String) async {
        let store = QueryStores.consoles(for: context.profile.id)
        await store.snapshot(scratchpadID, text: editor.text, reason: .restore)
        replaceAllText(text)
        await saveNow()
    }

    // MARK: Changes made outside

    /// Looks at the file. If it changed and this tab has no unsaved edits, the text is replaced silently; if it has,
    /// the user is asked.
    func checkDiskChange() async {
        guard !isPending, !forgotten, !isClosed else { return }
        let store = QueryStores.consoles(for: context.profile.id)
        _ = await store.rescan()
        guard let pad = await store.get(scratchpadID) else { return }
        if pad.text == syncedText { return }
        if pad.text == editor.text { syncedText = pad.text; return }
        if !saveDirty && editor.text == syncedText {
            syncedText = pad.text
            replaceAllText(pad.text)
            return
        }
        guard ConsoleFocusWatcher.asking.insert(scratchpadID).inserted, let window = root.window else { return }
        let alert = NSAlert()
        alert.messageText = "\(consoleName) changed on disk"
        alert.informativeText = "This console has edits that are not saved yet. Reload takes the file’s text and drops them; Keep Mine overwrites the file."
        alert.addButton(withTitle: "Reload")
        alert.addButton(withTitle: "Keep Mine")
        let id = scratchpadID
        let diskText = pad.text
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                ConsoleFocusWatcher.asking.remove(id)
                guard let self else { return }
                self.syncedText = diskText
                if response == .alertFirstButtonReturn {
                    self.replaceAllText(diskText)
                } else {
                    Task { await self.saveNow() }
                }
            }
        }
    }

    /// Reload from Disk: take the file's text now, whatever the tab holds.
    func reloadFromDisk() async {
        let store = QueryStores.consoles(for: context.profile.id)
        _ = await store.rescan()
        guard let pad = await store.get(scratchpadID) else { NSSound.beep(); return }
        syncedText = pad.text
        if pad.text != editor.text { replaceAllText(pad.text) }
    }

    // MARK: Format

    /// ⌥⌘L: the selection if there is one, else everything. One undo step; the caret stays on the same token.
    func reformatCode() {
        guard editor.textView.isEditable else { NSSound.beep(); return }
        let text = editor.text
        let ns = text as NSString
        let sel = editor.selectedRange
        if sel.length > 0 {
            let part = ns.substring(with: sel)
            let out = SQLFormatter.format(part)
            guard out != part else { return }
            keepBeforeReformat(text)
            let end = NSRange(location: sel.location, length: (out as NSString).length)
            editor.textView.replace(sel, with: out, select: end)
            return
        }
        let out = SQLFormatter.format(text)
        guard out != text else { return }
        keepBeforeReformat(text)
        let caret = Self.caretAfterFormat(old: text, new: out, caret: sel.location)
        replaceAllText(out, caret: NSRange(location: caret, length: 0))
    }

    private func keepBeforeReformat(_ text: String) {
        let store = QueryStores.consoles(for: context.profile.id)
        let id = scratchpadID
        Task { await store.snapshot(id, text: text, reason: .restore) }
    }

    /// The caret goes to the same token (same count from the start) at the same distance into it.
    nonisolated static func caretAfterFormat(old: String, new: String, caret: Int) -> Int {
        let a = SQLTokenizer.tokenize(old), b = SQLTokenizer.tokenize(new)
        guard a.count == b.count, !a.isEmpty else { return (new as NSString).length }
        let k = a.firstIndex { $0.range.location + $0.range.length > caret } ?? (a.count - 1)
        if k == a.count - 1, caret >= a[k].range.location + a[k].range.length { return (new as NSString).length }
        let offset = max(0, min(caret - a[k].range.location, b[k].range.length))
        return b[k].range.location + offset
    }
}

/// Looks at console files when the app or a window comes forward.
@MainActor
enum ConsoleFocusWatcher {
    /// Consoles with a "changed on disk" question open, so it is asked once.
    static var asking: Set<UUID> = []
    private static var installed = false

    static func installOnce() {
        guard !installed else { return }
        installed = true
        for name in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { checkAll() }
            }
        }
    }

    static func checkAll() {
        let tabs = QueryTabs.openTabs
        Task { @MainActor in
            for t in tabs { await t.checkDiskChange() }
        }
    }
}
