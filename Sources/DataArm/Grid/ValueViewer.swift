import AppKit
import DataArmCore

/// Popover that shows one value in full: monospaced, selectable, JSON pretty-printed, binary as a hex dump.
///
/// It opens at once with whatever is cheap to show, then formats big values on a background task and swaps
/// the text in. The text view uses TextKit 2, which lays out only what is on screen.
@MainActor
final class ValueViewerPopover: NSObject, NSPopoverDelegate {
    private let popover = NSPopover()
    private let column: ResultColumn
    private let value: CellValue
    private let textView: NSTextView
    private let infoLabel = NSTextField(labelWithString: "")
    private var formatTask: Task<Void, Never>?

    /// Formatting runs inline below this size; above it, on a background task.
    private static let inlineLimit = 64 * 1024
    /// Hex dumps stop after this many bytes.
    nonisolated static let hexDumpLimit = 1024 * 1024

    init(column: ResultColumn, value: CellValue) {
        self.column = column
        self.value = value
        textView = NSTextView(usingTextLayoutManager: true)
        super.init()
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        popover.contentViewController = makeContent()
        load()
    }

    func show(relativeTo rect: NSRect, of view: NSView) {
        popover.show(relativeTo: rect, of: view, preferredEdge: .maxY)
    }

    func close() {
        formatTask?.cancel()
        popover.close()
    }

    var contentView: NSView? { popover.contentViewController?.view }

    func popoverDidClose(_ notification: Notification) {
        formatTask?.cancel()
    }

    // MARK: Content

    private func makeContent() -> NSViewController {
        let controller = NSViewController()
        // A hex dump line is 78 characters; give it room so lines never wrap.
        let isBinary: Bool
        if case .bytes = value { isBinary = true } else { isBinary = false }
        let root = NSView(frame: NSRect(x: 0, y: 0, width: isBinary ? 640 : 560, height: 380))

        let title = NSTextField(labelWithString: column.name)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        let type = NSTextField(labelWithString: column.typeName.lowercased())
        type.font = .systemFont(ofSize: 11)
        type.textColor = Theme.Colors.headerType
        infoLabel.font = .systemFont(ofSize: 11)
        infoLabel.textColor = Theme.Colors.secondaryText
        infoLabel.lineBreakMode = .byTruncatingTail

        let copyButton = NSButton(title: "Copy", target: self, action: #selector(copyValue))
        copyButton.bezelStyle = .push
        copyButton.controlSize = .small

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.Colors.gridBackground
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = Theme.Fonts.cell
        textView.textColor = Theme.Colors.gridText
        textView.backgroundColor = Theme.Colors.gridBackground
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = textView

        let separator = NSBox()
        separator.boxType = .separator

        for view in [title, type, infoLabel, copyButton, scroll, separator] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            title.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            type.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 6),
            type.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            type.trailingAnchor.constraint(lessThanOrEqualTo: copyButton.leadingAnchor, constant: -8),
            copyButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            copyButton.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            infoLabel.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            infoLabel.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -12),
            infoLabel.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            separator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            separator.topAnchor.constraint(equalTo: infoLabel.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: separator.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        controller.view = root
        return controller
    }

    private func setText(_ text: String, dim: Bool = false) {
        textView.string = text
        textView.font = Theme.Fonts.cell
        textView.textColor = dim ? Theme.Colors.nullText : Theme.Colors.gridText
        textView.scroll(.zero)
    }

    private func load() {
        switch value {
        case .null:
            infoLabel.stringValue = "NULL"
            setText("NULL", dim: true)
        case .bytes(let data):
            infoLabel.stringValue = Self.binaryInfo(data)
            if data.count <= Self.inlineLimit {
                setText(ValueFormatting.hexDump(data, limit: Self.hexDumpLimit))
            } else {
                setText("Formatting…", dim: true)
                formatInBackground { ValueFormatting.hexDump(data, limit: Self.hexDumpLimit) }
            }
        case .text(let string):
            let bytes = string.utf8.count
            infoLabel.stringValue = "\(bytes.formatted()) bytes"
            if bytes <= Self.inlineLimit {
                let shown = ValueFormatting.display(string, kind: column.kind)
                infoLabel.stringValue = Self.textInfo(string, shown: shown)
                setText(shown.text)
            } else {
                setText("Formatting…", dim: true)
                let kind = column.kind
                formatTask = Task { [weak self] in
                    let shown = await Task.detached(priority: .userInitiated) {
                        ValueFormatting.display(string, kind: kind)
                    }.value
                    let info = await Task.detached(priority: .userInitiated) {
                        Self.textInfo(string, shown: shown)
                    }.value
                    guard let self, !Task.isCancelled else { return }
                    self.infoLabel.stringValue = info
                    self.setText(shown.text)
                }
            }
        }
    }

    private func formatInBackground(_ work: @escaping @Sendable () -> String) {
        formatTask = Task { [weak self] in
            let text = await Task.detached(priority: .userInitiated) { work() }.value
            guard let self, !Task.isCancelled else { return }
            self.setText(text)
        }
    }

    nonisolated private static func textInfo(_ string: String, shown: ValueFormatting.Display) -> String {
        var parts = ["\(string.count.formatted()) characters", "\(string.utf8.count.formatted()) bytes"]
        if shown.isPrettyJSON { parts.append("JSON, formatted") }
        if shown.brokeLongLines { parts.append("long lines wrapped for display") }
        return parts.joined(separator: " · ")
    }

    private static func binaryInfo(_ data: Data) -> String {
        var info = "\(data.count.formatted()) bytes, binary"
        if data.count > hexDumpLimit {
            info += " · hex shows the first \(CellRenderer.byteCount(hexDumpLimit))"
        }
        return info
    }

    @objc private func copyValue() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        switch value {
        case .null: pasteboard.setString("NULL", forType: .string)
        case .text(let string): pasteboard.setString(string, forType: .string)
        case .bytes(let data): pasteboard.setString(GridCopy.field(.bytes(data)), forType: .string)
        }
    }
}

/// Text formatting for the value viewer. Pure functions, safe off the main thread.
enum ValueFormatting {
    struct Display: Sendable {
        var text: String
        var isPrettyJSON: Bool
        var brokeLongLines: Bool
    }

    /// One paragraph longer than this is split for display, because text layout works a paragraph at a time
    /// and a single 5 MB line would freeze the view.
    static let maxParagraph = 20_000

    static func display(_ string: String, kind: ColumnKind) -> Display {
        if let pretty = prettyJSON(string) {
            let (text, broke) = breakLongLines(pretty)
            return Display(text: text, isPrettyJSON: true, brokeLongLines: broke)
        }
        let (text, broke) = breakLongLines(string)
        return Display(text: text, isPrettyJSON: false, brokeLongLines: broke)
    }

    /// Re-indents JSON without parsing it into dictionaries, so key order is kept exactly as stored.
    /// Returns nil if the text is not valid JSON.
    static func prettyJSON(_ string: String) -> String? {
        let utf8 = Array(string.utf8)
        guard let first = utf8.first(where: { !isSpace($0) }), first == UInt8(ascii: "{") || first == UInt8(ascii: "[") else {
            return nil
        }
        guard (try? JSONSerialization.jsonObject(with: Data(utf8), options: [.fragmentsAllowed])) != nil else {
            return nil
        }
        var out: [UInt8] = []
        out.reserveCapacity(utf8.count + utf8.count / 4)
        var depth = 0
        var inString = false
        var escaped = false
        var index = 0

        func newline() {
            out.append(UInt8(ascii: "\n"))
            for _ in 0..<(depth * 2) { out.append(UInt8(ascii: " ")) }
        }

        while index < utf8.count {
            let byte = utf8[index]
            index += 1
            if inString {
                out.append(byte)
                if escaped { escaped = false }
                else if byte == UInt8(ascii: "\\") { escaped = true }
                else if byte == UInt8(ascii: "\"") { inString = false }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""):
                inString = true
                out.append(byte)
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                // Keep empty {} and [] on one line.
                var next = index
                while next < utf8.count, isSpace(utf8[next]) { next += 1 }
                let closing = byte == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]")
                if next < utf8.count, utf8[next] == closing {
                    out.append(byte)
                    out.append(closing)
                    index = next + 1
                } else {
                    out.append(byte)
                    depth += 1
                    newline()
                }
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                depth -= 1
                newline()
                out.append(byte)
            case UInt8(ascii: ","):
                out.append(byte)
                newline()
            case UInt8(ascii: ":"):
                out.append(byte)
                out.append(UInt8(ascii: " "))
            default:
                if !isSpace(byte) { out.append(byte) }
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09
    }

    static func breakLongLines(_ string: String) -> (String, Bool) {
        // Cheap check first: most values have no paragraph anywhere near the limit.
        var run = 0
        var needsBreak = false
        for byte in string.utf8 {
            if byte == 0x0A { run = 0 } else {
                run += 1
                if run > maxParagraph { needsBreak = true; break }
            }
        }
        guard needsBreak else { return (string, false) }
        var out = String()
        out.reserveCapacity(string.utf8.count + string.utf8.count / maxParagraph + 1)
        var count = 0
        for character in string {
            if character == "\n" { count = 0 } else if count >= maxParagraph {
                out.append("\n")
                count = 0
            }
            out.append(character)
            count += 1
        }
        return (out, true)
    }

    static func hexDump(_ data: Data, limit: Int) -> String {
        let shown = data.prefix(limit)
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(shown.count / 16 * 78 + 80)
        var offset = 0
        let bytes = [UInt8](shown)
        while offset < bytes.count {
            let line = bytes[offset..<min(offset + 16, bytes.count)]
            for shift in stride(from: 28, through: 0, by: -4) {
                out.append(digits[(offset >> shift) & 0xF])
            }
            out.append(contentsOf: [0x20, 0x20])
            for i in 0..<16 {
                if i < line.count {
                    let byte = line[line.startIndex + i]
                    out.append(digits[Int(byte >> 4)])
                    out.append(digits[Int(byte & 0xF)])
                } else {
                    out.append(contentsOf: [0x20, 0x20])
                }
                out.append(0x20)
                if i == 7 { out.append(0x20) }
            }
            out.append(contentsOf: [0x20, UInt8(ascii: "|")])
            for byte in line { out.append(byte >= 0x20 && byte < 0x7F ? byte : UInt8(ascii: ".")) }
            out.append(UInt8(ascii: "|"))
            out.append(0x0A)
            offset += 16
        }
        if data.count > limit {
            out.append(contentsOf: Array("… \(data.count - limit) more bytes not shown\n".utf8))
        }
        return String(decoding: out, as: UTF8.self)
    }
}
