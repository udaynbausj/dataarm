import AppKit
import DataArmCore

/// The Quick Documentation popover's content (F1 in the Database Explorer).
///
/// It opens at its last size (560 × 460 the first time), or grows to fit the text up to 70% of the window.
/// The grip in the bottom-right corner resizes it; the size is remembered.
@MainActor
final class QuickDocController: NSViewController {
    static let defaultSize = NSSize(width: 560, height: 460)
    static let minimumSize = NSSize(width: 360, height: 220)
    private static let sizeKey = "QuickDocumentationSize"

    weak var popover: NSPopover?
    /// 70% of the window it belongs to; the popover never grows past this.
    var maximumSize = NSSize(width: 1200, height: 900)

    private let heading: String
    private let textView = NSTextView()
    private let scroll = NSScrollView()

    init(title: String) {
        heading = title
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The size the user left it at, if they resized it before.
    static var rememberedSize: NSSize? {
        guard let s = UserDefaults.standard.string(forKey: sizeKey) else { return nil }
        let v = NSSizeFromString(s)
        return v.width >= minimumSize.width && v.height >= minimumSize.height ? v : nil
    }

    static func remember(_ size: NSSize) {
        UserDefaults.standard.set(NSStringFromSize(size), forKey: sizeKey)
    }

    func clamp(_ s: NSSize) -> NSSize {
        NSSize(width: min(max(s.width, Self.minimumSize.width), max(maximumSize.width, Self.minimumSize.width)),
               height: min(max(s.height, Self.minimumSize.height), max(maximumSize.height, Self.minimumSize.height)))
    }

    override func loadView() {
        let root = NSView(frame: NSRect(origin: .zero, size: Self.defaultSize))
        let title = NSTextField(labelWithString: heading)
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.textColor = ShellTheme.Colors.textPrimary
        title.lineBreakMode = .byTruncatingTail
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 4, height: 6)
        // Long lines (a CREATE TABLE, an enum type) scroll sideways instead of wrapping into the next column.
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = [.width, .height]
        scroll.documentView = textView
        let grip = ResizeGrip()
        grip.onDrag = { [weak self] delta in self?.resize(by: delta) }
        grip.onEnd = { [weak self] in if let s = self?.popover?.contentSize { Self.remember(s) } }
        grip.toolTip = "Drag to resize"
        for v in [title, scroll, grip] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            title.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            title.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -16),
            scroll.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            grip.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -3),
            grip.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -3),
            grip.widthAnchor.constraint(equalToConstant: 14),
            grip.heightAnchor.constraint(equalToConstant: 14),
        ])
        view = root
        setText("Reading…")
    }

    private func resize(by delta: NSSize) {
        guard let p = popover else { return }
        p.contentSize = clamp(NSSize(width: p.contentSize.width + delta.width, height: p.contentSize.height + delta.height))
    }

    /// Shows the text: facts as label/value pairs, the column list and DDL in the mono face.
    func setText(_ s: String) {
        _ = view
        textView.textStorage?.setAttributedString(Self.render(s))
        // Fit the text the first time, unless the user already chose a size.
        guard Self.rememberedSize == nil, s != "Reading…", let p = popover else { return }
        p.contentSize = clamp(fittingSize(for: textView.textStorage!))
    }

    private func fittingSize(for text: NSAttributedString) -> NSSize {
        let r = text.boundingRect(with: NSSize(width: 10_000, height: 10_000), options: [.usesLineFragmentOrigin])
        let want = NSSize(width: ceil(r.width) + 48, height: ceil(r.height) + 70)
        return NSSize(width: max(want.width, Self.defaultSize.width), height: max(want.height, Self.defaultSize.height))
    }

    static func render(_ s: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let ui = NSFont.systemFont(ofSize: 13)
        let bold = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let mono = Theme.Fonts.editor
        let primary = ShellTheme.Colors.textPrimary
        let secondary = ShellTheme.Colors.textSecondary
        let pairs = NSMutableParagraphStyle()
        pairs.tabStops = [NSTextTab(textAlignment: .left, location: 150)]
        pairs.headIndent = 150
        pairs.lineSpacing = 2
        let plain = NSMutableParagraphStyle()
        plain.lineSpacing = 2
        var inCode = false
        let pairLine = try? NSRegularExpression(pattern: "^(\\S.*?)\\s{2,}(\\S.*)$")
        for (i, line) in s.components(separatedBy: "\n").enumerated() {
            if i > 0 { out.append(NSAttributedString(string: "\n")) }
            if line.hasPrefix("CREATE ") { inCode = true }
            if inCode || line.hasPrefix("  ") {
                out.append(NSAttributedString(string: line, attributes: [.font: mono, .foregroundColor: primary, .paragraphStyle: plain]))
            } else if line == "Columns" || line == "Indexes" {
                out.append(NSAttributedString(string: line, attributes: [.font: bold, .foregroundColor: primary, .paragraphStyle: plain]))
            } else if let m = pairLine?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                      let k = Range(m.range(at: 1), in: line), let v = Range(m.range(at: 2), in: line) {
                out.append(NSAttributedString(string: String(line[k]), attributes: [.font: ui, .foregroundColor: secondary, .paragraphStyle: pairs]))
                out.append(NSAttributedString(string: "\t" + line[v], attributes: [.font: ui, .foregroundColor: primary, .paragraphStyle: pairs]))
            } else {
                out.append(NSAttributedString(string: line, attributes: [.font: ui, .foregroundColor: primary, .paragraphStyle: plain]))
            }
        }
        return out
    }

    /// Opens the popover for `node` next to `rect`, sized as described above.
    static func show(title: String, relativeTo rect: NSRect, of view: NSView) -> (NSPopover, QuickDocController) {
        let vc = QuickDocController(title: title)
        if let frame = view.window?.frame.size {
            vc.maximumSize = NSSize(width: frame.width * 0.7, height: frame.height * 0.7)
        }
        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentViewController = vc
        vc.popover = pop
        pop.contentSize = vc.clamp(rememberedSize ?? defaultSize)
        pop.show(relativeTo: rect, of: view, preferredEdge: .maxX)
        return (pop, vc)
    }
}

/// A small corner handle; dragging it resizes the popover it sits in.
@MainActor
private final class ResizeGrip: NSView {
    var onDrag: ((NSSize) -> Void)?
    var onEnd: (() -> Void)?
    private var last: NSPoint?

    override func draw(_ dirtyRect: NSRect) {
        ShellTheme.Colors.textTertiary.setStroke()
        let p = NSBezierPath()
        p.lineWidth = 1
        for i in 1...3 {
            let d = CGFloat(i) * 4
            p.move(to: NSPoint(x: bounds.maxX - d, y: bounds.minY + 1))
            p.line(to: NSPoint(x: bounds.maxX - 1, y: bounds.minY + d))
        }
        p.stroke()
    }

    override func resetCursorRects() {
        if #available(macOS 15.0, *) {
            addCursorRect(bounds, cursor: .frameResize(position: .bottomRight, directions: .all))
        } else {
            addCursorRect(bounds, cursor: .crosshair)
        }
    }

    override func mouseDown(with event: NSEvent) { last = NSEvent.mouseLocation }
    override func mouseDragged(with event: NSEvent) {
        let now = NSEvent.mouseLocation
        guard let l = last else { return }
        // Screen y grows upwards; dragging down makes the popover taller.
        onDrag?(NSSize(width: now.x - l.x, height: l.y - now.y))
        last = now
    }
    override func mouseUp(with event: NSEvent) { last = nil; onEnd?() }
}
