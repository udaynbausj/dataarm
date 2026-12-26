import AppKit

/// The suggestion list under the caret. A borderless panel that never takes focus: the text view keeps the keyboard.
@MainActor
final class CompletionPopup {
    private let panel: CompletionPanel
    private let list = CompletionListView()
    private let scroll = NSScrollView()
    private weak var parent: NSWindow?

    var onAccept: ((CompletionItem) -> Void)?
    private(set) var items: [CompletionItem] = []
    private(set) var anchorLocation = 0

    static let rowHeight: CGFloat = 22
    static let maxRows = 9

    var isVisible: Bool { panel.isVisible }
    var selected: CompletionItem? { items.indices.contains(list.selectedIndex) ? items[list.selectedIndex] : nil }

    init() {
        panel = CompletionPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 100),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        QuietRun.hide(panel)
        panel.hidesOnDeactivate = true

        let effect = NSVisualEffectView()
        effect.material = .menu
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 8
        effect.layer?.masksToBounds = true
        panel.contentView = effect

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.documentView = list
        scroll.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: effect.topAnchor, constant: 4),
            scroll.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -4),
        ])
        list.onClick = { [weak self] index in
            guard let self, self.items.indices.contains(index) else { return }
            self.onAccept?(self.items[index])
        }
    }

    /// `caretRect` is in screen coordinates: the line the new word starts on.
    func show(items: [CompletionItem], prefix: String, anchorLocation: Int, caretRect: NSRect, in window: NSWindow) {
        let keepSelection = isVisible ? selected : nil
        self.items = items
        self.anchorLocation = anchorLocation
        list.set(items: items, prefix: prefix)
        if let keep = keepSelection, let i = items.firstIndex(of: keep) { list.selectedIndex = i }

        let rows = min(items.count, Self.maxRows)
        let height = CGFloat(rows) * Self.rowHeight + 8
        let width = min(max(list.preferredWidth, 280), 560)
        list.frame = NSRect(x: 0, y: 0, width: width, height: CGFloat(items.count) * Self.rowHeight)

        var origin = NSPoint(x: caretRect.minX - 30, y: caretRect.minY - height - 2)
        if let screen = window.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            if origin.y < visible.minY { origin.y = caretRect.maxY + 2 }
            origin.x = min(max(origin.x, visible.minX + 4), visible.maxX - width - 4)
        }
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
        if !panel.isVisible {
            window.addChildWindow(panel, ordered: .above)
            parent = window
            if !QuietRun.isOn { panel.orderFront(nil) }
        }
        list.scrollSelectionIntoView()
    }

    /// A picture of the open list and where it is on screen. Used by the demo's `--snapshot`, because this
    /// machine does not allow screen capture.
    func snapshot() -> (image: NSImage, screenFrame: NSRect)? {
        guard panel.isVisible, let view = panel.contentView else { return nil }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let image = NSImage(size: view.bounds.size)
        image.lockFocus()
        NSColor.controlBackgroundColor.setFill()
        NSBezierPath(roundedRect: view.bounds, xRadius: 8, yRadius: 8).fill()
        rep.draw(in: view.bounds)
        image.unlockFocus()
        return (image, panel.frame)
    }

    func move(_ delta: Int) {
        guard !items.isEmpty else { return }
        list.selectedIndex = (list.selectedIndex + delta + items.count) % items.count
        list.scrollSelectionIntoView()
    }

    func hide() {
        guard panel.isVisible else { return }
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        items = []
    }
}

private final class CompletionPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Draws its rows by hand: with nine rows on screen this is cheap, and the selection stays blue
/// while the text view (not this panel) is the key view.
@MainActor
private final class CompletionListView: NSView {
    var onClick: ((Int) -> Void)?
    var selectedIndex = 0 { didSet { needsDisplay = true } }
    private var items: [CompletionItem] = []
    private var prefix = ""
    private(set) var preferredWidth: CGFloat = 300

    private let titleFont = Theme.Fonts.editor
    private let boldFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .bold)
    private let detailFont = NSFont.systemFont(ofSize: 11)

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func set(items: [CompletionItem], prefix: String) {
        self.items = items
        self.prefix = prefix
        selectedIndex = 0
        var widest: CGFloat = 0
        for item in items.prefix(60) {
            let t = (item.title as NSString).size(withAttributes: [.font: titleFont]).width
            let d = (item.detail as NSString).size(withAttributes: [.font: detailFont]).width
            widest = max(widest, t + d + (item.detail.isEmpty ? 0 : 24))
        }
        preferredWidth = widest + 62
        needsDisplay = true
    }

    func scrollSelectionIntoView() {
        scrollToVisible(NSRect(x: 0, y: CGFloat(selectedIndex) * CompletionPopup.rowHeight, width: 1, height: CompletionPopup.rowHeight))
    }

    private func icon(_ kind: CompletionKind, selected: Bool) -> NSImage? {
        let name: String
        switch kind {
        case .table: name = "tablecells"
        case .view: name = "eye"
        case .column: name = "rectangle.split.1x2"
        case .keyword: name = "textformat.abc"
        case .function: name = "function"
        case .database: name = "cylinder"
        case .key: name = "key.fill"
        case .value: name = "text.quote"
        }
        let color = selected ? NSColor.white
            : kind == .key ? Theme.Colors.keyIcon : EditorTheme.Colors.completionKind(kind == .value ? "column" : kind.rawValue)
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return (NSImage(systemSymbolName: name, accessibilityDescription: kind.rawValue)
            ?? NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil))?
            .withSymbolConfiguration(config)
    }

    override func draw(_ dirtyRect: NSRect) {
        let h = CompletionPopup.rowHeight
        let first = max(0, Int(dirtyRect.minY / h))
        let last = min(items.count - 1, Int(dirtyRect.maxY / h))
        guard first <= last else { return }
        let lowerPrefix = Array(prefix.lowercased().utf16)
        for i in first...last {
            let row = NSRect(x: 4, y: CGFloat(i) * h, width: bounds.width - 8, height: h)
            let selected = i == selectedIndex
            if selected {
                EditorTheme.Colors.popupSelection.setFill()
                NSBezierPath(roundedRect: row, xRadius: 5, yRadius: 5).fill()
            }
            let item = items[i]
            if let img = icon(item.kind, selected: selected) {
                let size = img.size
                img.draw(in: NSRect(x: row.minX + 8 + (14 - size.width) / 2, y: row.midY - size.height / 2,
                                    width: size.width, height: size.height))
            }

            // Title, with the typed letters in bold.
            let title = NSMutableAttributedString(string: item.title, attributes: [
                .font: titleFont, .foregroundColor: selected ? NSColor.white : NSColor.labelColor,
            ])
            if !lowerPrefix.isEmpty {
                let units = Array(item.title.lowercased().utf16)
                if units.count == (item.title as NSString).length {
                    var qi = 0
                    let isPrefix = units.starts(with: lowerPrefix)
                    for (ui, u) in units.enumerated() {
                        if isPrefix {
                            if ui < lowerPrefix.count { title.addAttribute(.font, value: boldFont, range: NSRange(location: ui, length: 1)) }
                        } else if qi < lowerPrefix.count, u == lowerPrefix[qi] {
                            title.addAttribute(.font, value: boldFont, range: NSRange(location: ui, length: 1))
                            qi += 1
                        }
                    }
                }
            }
            let titleSize = title.size()
            let detailAttrs: [NSAttributedString.Key: Any] = [
                .font: detailFont,
                .foregroundColor: selected ? NSColor.white.withAlphaComponent(0.75) : EditorTheme.Colors.popupDetail,
            ]
            var detailWidth: CGFloat = 0
            if !item.detail.isEmpty {
                let ds = (item.detail as NSString).size(withAttributes: detailAttrs)
                detailWidth = ds.width + 8
                (item.detail as NSString).draw(at: NSPoint(x: row.maxX - 8 - ds.width, y: row.midY - ds.height / 2),
                                               withAttributes: detailAttrs)
            }
            let titleRect = NSRect(x: row.minX + 30, y: row.midY - titleSize.height / 2,
                                   width: row.width - 38 - detailWidth, height: titleSize.height)
            title.draw(with: titleRect, options: [.truncatesLastVisibleLine, .usesLineFragmentOrigin])
        }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let index = Int(p.y / CompletionPopup.rowHeight)
        if items.indices.contains(index) {
            selectedIndex = index
            onClick?(index)
        }
    }
}
