import AppKit
import DataArmCore

/// Sheet for the boxes at the top of a board: name (used as `$name` in SQL), label, kind, default, options.
@MainActor
final class InputsEditorController: NSObject {
    private final class Row {
        let id: UUID
        let name = NSTextField()
        let label = NSTextField()
        let kind = NSPopUpButton(frame: .zero, pullsDown: false)
        let defaultValue = NSTextField()
        let options = NSTextField()
        let remove = NSButton()
        var view = NSStackView()
        init(_ input: BoardInput) {
            id = input.id
            name.stringValue = input.name
            name.placeholderString = "name"
            label.stringValue = input.label
            label.placeholderString = "Label"
            kind.addItems(withTitles: ["Text", "Choice"])
            defaultValue.stringValue = input.defaultValue
            defaultValue.placeholderString = "Default"
            options.placeholderString = "a, b, c"
            if case .choice(let o) = input.kind {
                kind.selectItem(at: 1)
                options.stringValue = o.joined(separator: ", ")
            }
            options.isEnabled = kind.indexOfSelectedItem == 1
        }
    }

    private let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 340),
                                 styleMask: [.titled], backing: .buffered, defer: false)
    private var rows: [Row] = []
    private let list = NSStackView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private var completion: (([BoardInput]?) -> Void)?

    init(inputs: [BoardInput]) {
        super.init()
        sheet.title = "Board Inputs"
        sheet.isReleasedWhenClosed = false
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 8
        list.translatesAutoresizingMaskIntoConstraints = false

        let hint = NSTextField(wrappingLabelWithString:
            "Each input is a box at the top of the board. Use its name in widget SQL as $name, for example WHERE country = $country. "
            + "The value is always quoted for you; do not add quotes.")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        let add = NSButton(title: "Add Input", target: self, action: #selector(addRow))
        add.bezelStyle = .rounded
        message.font = .systemFont(ofSize: 11)
        message.textColor = .systemRed
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelPressed))
        cancel.keyEquivalent = "\u{1b}"
        let save = NSButton(title: "Save", target: self, action: #selector(savePressed))
        save.keyEquivalent = "\r"
        let spacer = NSView()
        let buttons = NSStackView(views: [add, message, spacer, cancel, save])
        buttons.orientation = .horizontal
        buttons.spacing = 10

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let doc = NSView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(list)
        scroll.documentView = doc
        NSLayoutConstraint.activate([
            list.topAnchor.constraint(equalTo: doc.topAnchor), list.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: doc.trailingAnchor), list.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])

        let stack = NSStackView(views: [hint, scroll, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        sheet.contentView = content
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor), stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor), stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            hint.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            scroll.heightAnchor.constraint(equalToConstant: 190),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
        ])
        for i in inputs { appendRow(Row(i)) }
        if inputs.isEmpty { addRow() }
    }

    func present(on window: NSWindow, completion: @escaping ([BoardInput]?) -> Void) {
        self.completion = completion
        window.beginSheet(sheet)
    }

    private func appendRow(_ row: Row) {
        row.remove.image = ShellTheme.symbol("minus.circle", size: 13, description: "Remove input")
        row.remove.isBordered = false
        row.remove.target = self
        row.remove.action = #selector(removeRow(_:))
        row.kind.target = self
        row.kind.action = #selector(kindChanged)
        for (f, w) in [(row.name, 110.0), (row.label, 120.0), (row.defaultValue, 100.0), (row.options, 150.0)] as [(NSTextField, CGFloat)] {
            f.translatesAutoresizingMaskIntoConstraints = false
            f.widthAnchor.constraint(equalToConstant: w).isActive = true
        }
        let v = NSStackView(views: [row.name, row.label, row.kind, row.defaultValue, row.options, row.remove])
        v.orientation = .horizontal
        v.spacing = 8
        row.view = v
        rows.append(row)
        list.addArrangedSubview(v)
        row.remove.identifier = NSUserInterfaceItemIdentifier(row.id.uuidString)
    }

    @objc private func addRow() {
        appendRow(Row(BoardInput(name: "", label: "")))
    }

    @objc private func removeRow(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue, let i = rows.firstIndex(where: { $0.id.uuidString == id }) else { return }
        rows[i].view.removeFromSuperview()
        rows.remove(at: i)
    }

    @objc private func kindChanged() {
        for r in rows { r.options.isEnabled = r.kind.indexOfSelectedItem == 1 }
    }

    @objc private func cancelPressed() { finish(nil) }

    @objc private func savePressed() {
        var out: [BoardInput] = []
        var seen = Set<String>()
        for r in rows {
            let name = r.name.stringValue.trimmingCharacters(in: .whitespaces)
            if name.isEmpty && r.label.stringValue.isEmpty && r.defaultValue.stringValue.isEmpty { continue }
            let ok = name.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil
            guard ok else { message.stringValue = "\"\(name)\" is not a name. Use letters, digits and _."; return }
            guard seen.insert(name).inserted else { message.stringValue = "Two inputs are called \(name)."; return }
            var kind = BoardInputKind.text
            if r.kind.indexOfSelectedItem == 1 {
                let options = r.options.stringValue.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                guard !options.isEmpty else { message.stringValue = "\(name) is a choice and needs options."; return }
                kind = .choice(options)
            }
            var def = r.defaultValue.stringValue
            if case .choice(let o) = kind, !o.contains(def) { def = o[0] }
            let label = r.label.stringValue.trimmingCharacters(in: .whitespaces)
            out.append(BoardInput(id: r.id, name: name, label: label.isEmpty ? name : label, kind: kind, defaultValue: def))
        }
        finish(out)
    }

    private func finish(_ result: [BoardInput]?) {
        sheet.sheetParent?.endSheet(sheet)
        sheet.orderOut(nil)
        completion?(result)
        completion = nil
    }
}
