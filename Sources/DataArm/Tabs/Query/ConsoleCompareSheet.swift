import AppKit
import DataArmCore

/// Compare With…: pick another console, then see the two side by side, line by line, read-only.
@MainActor
final class ConsoleCompareSheet: NSObject {
    private static var open: ConsoleCompareSheet?

    private let sheet: NSWindow
    private let left = NSTextView()
    private let right = NSTextView()
    private let leftScroll = NSScrollView()
    private let rightScroll = NSScrollView()
    private var syncing = false

    /// The picker, then the comparison.
    static func present(on window: NSWindow, ref: ConsoleRef, panel: QuerySidePanel) {
        Task {
            var choices: [(label: String, ref: ConsoleRef)] = []
            for p in panel.profiles() {
                for pad in await QueryStores.consoles(for: p.id).all() where !(p.id == ref.connection.id && pad.id == ref.id) {
                    choices.append(("\(pad.title) [\(p.name)]", ConsoleRef(id: pad.id, connection: p)))
                }
            }
            choices.sort { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
            guard !choices.isEmpty else { NSSound.beep(); return }
            let alert = NSAlert()
            alert.messageText = "Compare With"
            alert.informativeText = "Choose the console to compare this one with."
            let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 26))
            popup.addItems(withTitles: choices.map(\.label))
            alert.accessoryView = popup
            alert.addButton(withTitle: "Compare")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { response in
                guard response == .alertFirstButtonReturn else { return }
                let other = choices[popup.indexOfSelectedItem].ref
                Task { @MainActor in await show(on: window, a: ref, b: other) }
            }
        }
    }

    private static func text(_ r: ConsoleRef) async -> (title: String, text: String)? {
        if let tab = QueryTabs.tab(for: r.id) { return (ConsoleNaming.tabTitle(tab.consoleName, connection: r.connection.name), tab.editor.text) }
        guard let pad = await QueryStores.consoles(for: r.connection.id).get(r.id) else { return nil }
        return (ConsoleNaming.tabTitle(pad.title, connection: r.connection.name), pad.text)
    }

    static func show(on window: NSWindow?, a: ConsoleRef, b: ConsoleRef) async {
        guard let l = await text(a), let r = await text(b) else { NSSound.beep(); return }
        let s = ConsoleCompareSheet(left: l, right: r)
        open = s
        if let window {
            window.beginSheet(s.sheet) { _ in MainActor.assumeIsolated { open = nil } }
        }
    }

    /// For screenshots and the self-test: the window without a parent.
    static func make(left: (title: String, text: String), right: (title: String, text: String)) -> ConsoleCompareSheet {
        ConsoleCompareSheet(left: left, right: right)
    }

    var window: NSWindow { sheet }
    var leftText: String { left.string }
    var rightText: String { right.string }

    private init(left l: (title: String, text: String), right r: (title: String, text: String)) {
        sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
        super.init()
        build(l, r)
    }

    private func build(_ l: (title: String, text: String), _ r: (title: String, text: String)) {
        let content = NSView()
        sheet.contentView = content
        let rows = LineDiff.rows(l.text, r.text)
        fill(left, rows, side: .left)
        fill(right, rows, side: .right)
        let changes = rows.filter { $0.kind != .same }.count
        let lt = NSTextField(labelWithString: l.title), rt = NSTextField(labelWithString: r.title)
        let summary = NSTextField(labelWithString: changes == 0 ? "No differences" : "\(changes) changed line\(changes == 1 ? "" : "s")")
        for t in [lt, rt] { t.font = .systemFont(ofSize: 12, weight: .semibold); t.lineBreakMode = .byTruncatingMiddle }
        summary.font = .systemFont(ofSize: 11.5)
        summary.textColor = .secondaryLabelColor
        for (tv, sv) in [(left, leftScroll), (right, rightScroll)] {
            tv.isEditable = false
            tv.isSelectable = true
            tv.isRichText = false
            tv.drawsBackground = true
            tv.backgroundColor = .textBackgroundColor
            tv.textContainerInset = NSSize(width: 6, height: 6)
            tv.isHorizontallyResizable = true
            tv.isVerticallyResizable = true
            tv.textContainer?.widthTracksTextView = false
            tv.textContainer?.containerSize = NSSize(width: 100_000, height: CGFloat.greatestFiniteMagnitude)
            sv.documentView = tv
            sv.hasVerticalScroller = true
            sv.hasHorizontalScroller = true
            sv.borderType = .noBorder
        }
        // The left one scrolls the right one and the other way round.
        for (sv, other) in [(leftScroll, rightScroll), (rightScroll, leftScroll)] {
            sv.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: sv.contentView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.syncing else { return }
                    self.syncing = true
                    other.contentView.scroll(to: sv.contentView.bounds.origin)
                    other.reflectScrolledClipView(other.contentView)
                    self.syncing = false
                }
            }
        }
        let close = NSButton(title: "Close", target: self, action: #selector(closeSheet))
        close.keyEquivalent = "\u{1b}"
        close.bezelStyle = .rounded
        let line1 = HairlineView(), line2 = HairlineView(), mid = HairlineView()
        for v in [lt, rt, summary, leftScroll, rightScroll, close, line1, line2, mid] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            lt.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            lt.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            lt.trailingAnchor.constraint(equalTo: content.centerXAnchor, constant: -12),
            rt.topAnchor.constraint(equalTo: lt.topAnchor),
            rt.leadingAnchor.constraint(equalTo: content.centerXAnchor, constant: 12),
            rt.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            line1.topAnchor.constraint(equalTo: lt.bottomAnchor, constant: 10),
            line1.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            line1.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            line1.heightAnchor.constraint(equalToConstant: 1),
            leftScroll.topAnchor.constraint(equalTo: line1.bottomAnchor),
            leftScroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            leftScroll.trailingAnchor.constraint(equalTo: content.centerXAnchor),
            leftScroll.bottomAnchor.constraint(equalTo: line2.topAnchor),
            rightScroll.topAnchor.constraint(equalTo: leftScroll.topAnchor),
            rightScroll.leadingAnchor.constraint(equalTo: content.centerXAnchor),
            rightScroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            rightScroll.bottomAnchor.constraint(equalTo: leftScroll.bottomAnchor),
            mid.topAnchor.constraint(equalTo: leftScroll.topAnchor),
            mid.bottomAnchor.constraint(equalTo: leftScroll.bottomAnchor),
            mid.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            mid.widthAnchor.constraint(equalToConstant: 1),
            line2.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            line2.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            line2.heightAnchor.constraint(equalToConstant: 1),
            line2.bottomAnchor.constraint(equalTo: close.topAnchor, constant: -10),
            summary.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            summary.centerYAnchor.constraint(equalTo: close.centerYAnchor),
            close.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            close.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
        ])
    }

    private enum Side { case left, right }

    /// One text per side with a blank line where the other side has an extra line, so rows line up.
    private func fill(_ view: NSTextView, _ rows: [LineDiff.Row], side: Side) {
        let font = ConsoleTheme.monoFont(12)
        let out = NSMutableAttributedString()
        let width = String(max(rows.compactMap { side == .left ? $0.leftLine : $0.rightLine }.max() ?? 1, 1)).count
        for (n, row) in rows.enumerated() {
            let text = side == .left ? row.left : row.right
            let number = side == .left ? row.leftLine : row.rightLine
            let gutter = number.map { String(format: "%\(width)d", $0) } ?? String(repeating: " ", count: width)
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
            switch (row.kind, side) {
            case (.removed, .left): attrs[.backgroundColor] = NSColor.systemRed.withAlphaComponent(0.18)
            case (.added, .right): attrs[.backgroundColor] = NSColor.systemGreen.withAlphaComponent(0.18)
            case (.changed, _): attrs[.backgroundColor] = NSColor.systemOrange.withAlphaComponent(0.18)
            case (.removed, .right), (.added, .left): attrs[.backgroundColor] = NSColor.quaternaryLabelColor.withAlphaComponent(0.08)
            default: break
            }
            var gutterAttrs = attrs
            gutterAttrs[.foregroundColor] = NSColor.tertiaryLabelColor
            out.append(NSAttributedString(string: gutter + "  ", attributes: gutterAttrs))
            out.append(NSAttributedString(string: (text ?? "") + (n == rows.count - 1 ? "" : "\n"), attributes: attrs))
        }
        view.textStorage?.setAttributedString(out)
    }

    @objc private func closeSheet() {
        if let p = sheet.sheetParent { p.endSheet(sheet) } else { sheet.orderOut(nil) }
    }
}
