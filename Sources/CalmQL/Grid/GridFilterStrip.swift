import AppKit

/// A slim strip above a grid that says why rows are missing: one removable chip per active filter
/// ("status = PAID ✕"), "Clear All", an optional count ("1,204 of 50,000 rows"), and optionally a
/// search-any-column field. The owner decides when it is shown and what the chips mean.
@MainActor
final class GridFilterStrip: NSView, NSSearchFieldDelegate {
    struct Chip: Equatable {
        /// The owner's key, handed back on remove or click (a column index, for example).
        var id: Int
        var title: String
    }

    var onRemove: ((Int) -> Void)?
    var onClick: ((Int) -> Void)?
    var onClearAll: (() -> Void)?
    /// Called on every change of the search text. The owner debounces if it needs to.
    var onSearch: ((String) -> Void)?
    /// Esc in an empty search field.
    var onSearchDone: (() -> Void)?

    let searchField = NSSearchField()
    private let chipStack = NSStackView()
    private let chipScroll = NSScrollView()
    private let note = NSTextField(labelWithString: "")
    private let clearAll = NSButton(title: "Clear All", target: nil, action: nil)
    private(set) var chips: [Chip] = []

    static let height: CGFloat = 30

    init(showsSearch: Bool, searchPlaceholder: String = "Search all columns") {
        super.init(frame: .zero)
        wantsLayer = true
        searchField.placeholderString = searchPlaceholder
        searchField.controlSize = .small
        searchField.font = .systemFont(ofSize: 12)
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        searchField.isHidden = !showsSearch
        searchField.setAccessibilityLabel(searchPlaceholder)

        chipStack.orientation = .horizontal
        chipStack.spacing = 6
        chipStack.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2)
        let doc = FlippedDocument()
        doc.translatesAutoresizingMaskIntoConstraints = false
        chipStack.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(chipStack)
        chipScroll.documentView = doc
        chipScroll.drawsBackground = false
        chipScroll.hasHorizontalScroller = false
        chipScroll.hasVerticalScroller = false
        chipScroll.horizontalScrollElasticity = .allowed

        note.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        note.textColor = Theme.Colors.secondaryText
        note.setContentCompressionResistancePriority(.required, for: .horizontal)
        clearAll.bezelStyle = .inline
        clearAll.controlSize = .small
        clearAll.font = .systemFont(ofSize: 11)
        clearAll.target = self
        clearAll.action = #selector(clearAllTapped)
        clearAll.setContentCompressionResistancePriority(.required, for: .horizontal)

        let line = StripHairline()
        for view in [searchField, chipScroll, note, clearAll, line] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let chipsLeading = showsSearch
            ? chipScroll.leadingAnchor.constraint(equalTo: searchField.trailingAnchor, constant: 8)
            : chipScroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            searchField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            searchField.centerYAnchor.constraint(equalTo: centerYAnchor),
            searchField.widthAnchor.constraint(equalToConstant: 220),
            chipsLeading,
            chipScroll.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            chipScroll.bottomAnchor.constraint(equalTo: line.topAnchor, constant: -4),
            chipScroll.trailingAnchor.constraint(lessThanOrEqualTo: note.leadingAnchor, constant: -8),
            note.trailingAnchor.constraint(equalTo: clearAll.leadingAnchor, constant: -8),
            note.centerYAnchor.constraint(equalTo: centerYAnchor),
            clearAll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            clearAll.centerYAnchor.constraint(equalTo: centerYAnchor),
            line.leadingAnchor.constraint(equalTo: leadingAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
            line.heightAnchor.constraint(equalToConstant: 1),
            doc.topAnchor.constraint(equalTo: chipScroll.contentView.topAnchor),
            doc.bottomAnchor.constraint(equalTo: chipScroll.contentView.bottomAnchor),
            doc.leadingAnchor.constraint(equalTo: chipScroll.contentView.leadingAnchor),
            chipStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            chipStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            chipStack.topAnchor.constraint(equalTo: doc.topAnchor),
            chipStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        ])
        let fill = chipScroll.widthAnchor.constraint(equalTo: chipStack.widthAnchor)
        fill.priority = .defaultLow
        fill.isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Active filters")
        update()
    }

    required init?(coder: NSCoder) { fatalError("built in code") }

    /// Replace the chips and the note ("1,204 of 50,000 rows"; nil hides it).
    func set(chips: [Chip], note text: String?) {
        if chips != self.chips {
            self.chips = chips
            for view in chipStack.arrangedSubviews { view.removeFromSuperview() }
            for chip in chips {
                let view = ChipView(chip: chip)
                view.onRemove = { [weak self] in self?.onRemove?(chip.id) }
                view.onClick = { [weak self] in self?.onClick?(chip.id) }
                chipStack.addArrangedSubview(view)
            }
        }
        note.stringValue = text ?? ""
        note.isHidden = text == nil
        update()
    }

    var searchText: String {
        get { searchField.stringValue }
        set { searchField.stringValue = newValue }
    }

    func focusSearch() {
        window?.makeFirstResponder(searchField)
    }

    private func update() {
        clearAll.isHidden = chips.isEmpty && searchField.stringValue.isEmpty
    }

    @objc private func clearAllTapped() {
        searchField.stringValue = ""
        update()
        onClearAll?()
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.Colors.gutterBackground.cgColor
        }
    }

    // MARK: Search field

    func controlTextDidChange(_ obj: Notification) {
        update()
        onSearch?(searchField.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            if searchField.stringValue.isEmpty {
                onSearchDone?()
            } else {
                searchField.stringValue = ""
                update()
                onSearch?("")
            }
            return true
        }
        if selector == #selector(NSResponder.insertNewline(_:)) || selector == #selector(NSResponder.moveDown(_:)) {
            onSearchDone?()
            return true
        }
        return false
    }
}

/// One filter: its words and a remove button, on a quiet accent capsule.
private final class ChipView: NSView {
    var onRemove: (() -> Void)?
    var onClick: (() -> Void)?
    private let label = NSTextField(labelWithString: "")
    private let remove = NSButton()

    init(chip: GridFilterStrip.Chip) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 9
        label.stringValue = chip.title
        label.font = .systemFont(ofSize: 11.5)
        label.textColor = Theme.Colors.headerText
        label.lineBreakMode = .byTruncatingTail
        remove.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Remove filter")?
            .withSymbolConfiguration(.init(pointSize: 8, weight: .bold))
        remove.isBordered = false
        remove.imagePosition = .imageOnly
        remove.contentTintColor = Theme.Colors.secondaryText
        remove.target = self
        remove.action = #selector(removeTapped)
        remove.setAccessibilityLabel("Remove \(chip.title)")
        for view in [label, remove] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 20),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 260),
            remove.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 4),
            remove.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            remove.centerYAnchor.constraint(equalTo: centerYAnchor),
            remove.widthAnchor.constraint(equalToConstant: 14),
            remove.heightAnchor.constraint(equalToConstant: 14),
        ])
        toolTip = chip.title
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(chip.title)
    }

    required init?(coder: NSCoder) { fatalError("built in code") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.Colors.chipBackground.cgColor
            layer?.borderColor = Theme.Colors.chipBorder.cgColor
            layer?.borderWidth = 1
        }
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    @objc private func removeTapped() { onRemove?() }
}

private final class FlippedDocument: NSView {
    override var isFlipped: Bool { true }
}

private final class StripHairline: NSView {
    override var wantsUpdateLayer: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("built in code") }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = Theme.Colors.headerLine.cgColor }
    }
}
