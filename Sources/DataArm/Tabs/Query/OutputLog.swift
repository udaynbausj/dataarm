import AppKit
import DataArmCore

/// What one console has run, like DataGrip's Output: a time, the statement's first line, a summary,
/// and the server's warnings. Newest at the bottom.
struct OutputEntry {
    enum Kind { case ok, error, cancelled, blocked, transaction }

    var time: Date
    var kind: Kind
    /// The statement as run, for its first line and to find it in the editor again.
    var statement: SQLStatement?
    var summary: String
    var warnings: [ServerWarningRow] = []
    /// Header text when there is no statement ("Commit", "Rollback").
    var title: String?
    /// Amber lines after the summary ("This statement committed the open transaction.").
    var notes: [String] = []
}

@MainActor
final class OutputLog {
    static let limit = 2_000
    private(set) var entries: [OutputEntry] = []
    /// Called after each change; `appended` is false when old entries were dropped or all were cleared.
    var onChange: ((_ appended: Bool) -> Void)?

    func append(_ e: OutputEntry) {
        entries.append(e)
        if entries.count > Self.limit {
            entries.removeFirst(entries.count - Self.limit)
            onChange?(false)
        } else {
            onChange?(true)
        }
    }

    func clear() {
        entries = []
        onChange?(false)
    }

    func entry(for item: QueryResultItem) -> OutputEntry {
        let kind: OutputEntry.Kind
        switch item.outcome {
        case .rows, .done: kind = .ok
        case .failed: kind = .error
        case .cancelled: kind = .cancelled
        }
        var e = OutputEntry(time: item.startedAt, kind: kind, statement: item.statement,
                            summary: ResultInfo.summary(item), warnings: item.warnings)
        if item.committedImplicitly { e.notes.append("This statement committed the open transaction.") }
        e.notes += item.notes
        return e
    }

    /// Entries in a kind, for the self-test.
    func count(_ kind: OutputEntry.Kind) -> Int { entries.filter { $0.kind == kind }.count }

    /// The whole log as plain text (Copy All).
    var plainText: String {
        entries.map { OutputView.lines(for: $0).map(\.text).joined(separator: "\n") }.joined(separator: "\n")
    }
}

/// The Output tab of a console's results: monospaced, selectable; a statement's first line is a link back
/// to it in the editor.
@MainActor
final class OutputView: NSView, NSTextViewDelegate {
    let log: OutputLog
    /// The user clicked a statement line.
    var onSelectStatement: ((SQLStatement) -> Void)?

    let textView = NSTextView()
    private let scroll = NSScrollView()
    private let emptyLabel = NSTextField(labelWithString: "Statements you run in this console are logged here.")
    private var shownCount = 0
    private var firstShownIndex = 0

    init(log: OutputLog) {
        self.log = log
        super.init(frame: .zero)
        wantsLayer = true
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = self
        textView.linkTextAttributes = [.foregroundColor: NSColor.labelColor, .cursor: NSCursor.pointingHand]
        textView.setAccessibilityLabel("Output")
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        let copy = NSButton(title: "Copy All", target: self, action: #selector(copyAll))
        let clear = NSButton(title: "Clear", target: self, action: #selector(clearLog))
        for b in [copy, clear] {
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
        }
        let buttons = NSStackView(views: [copy, clear])
        buttons.spacing = 6
        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = .secondaryLabelColor
        for v in [scroll, buttons, emptyLabel] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            // The buttons get a row of their own, so a long statement never runs under them.
            scroll.topAnchor.constraint(equalTo: buttons.bottomAnchor, constant: 2),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            buttons.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            buttons.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -ShellTheme.Spacing.m),
            emptyLabel.topAnchor.constraint(equalTo: topAnchor, constant: ShellTheme.Spacing.xl),
            emptyLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: ShellTheme.Spacing.xl),
        ])
        log.onChange = { [weak self] appended in
            if appended { self?.appendNew() } else { self?.rebuild() }
        }
        rebuild()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor }
    }

    // MARK: Text

    struct Line {
        var text: String
        var style: Style
        enum Style { case header, ok, error, cancelled, warning }
    }

    /// `14:02:11  SELECT * FROM orders …` then `    200 rows retrieved in 47 ms (…)` and any warnings.
    static func lines(for e: OutputEntry) -> [Line] {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        var first = e.statement.map { PanelEntryCell.firstLine($0.text) } ?? ""
        if let s = e.statement, s.text.contains("\n") || first.count > 120 {
            first = String(first.prefix(120)) + " …"
        }
        if e.statement == nil, let t = e.title { first = t }
        var out = [Line(text: "\(f.string(from: e.time))  \(first)", style: .header)]
        let style: Line.Style
        switch e.kind {
        case .ok, .transaction: style = .ok
        case .error: style = .error
        case .cancelled: style = .cancelled
        case .blocked: style = .warning
        }
        out.append(Line(text: "          " + e.summary, style: style))
        for n in e.notes { out.append(Line(text: "          " + n, style: .warning)) }
        for w in e.warnings {
            out.append(Line(text: "          [\(w.level) \(w.code)] \(w.message)", style: .warning))
        }
        return out
    }

    /// A statement's header links to its entry: `dataarm-output:3`.
    private static let linkScheme = "dataarm-output"
    private static func link(to index: Int) -> URL? { URL(string: "\(linkScheme):\(index)") }

    private func attributed(_ e: OutputEntry, index: Int) -> NSAttributedString {
        let mono = ConsoleTheme.monoFont(12)
        let out = NSMutableAttributedString()
        for (i, line) in Self.lines(for: e).enumerated() {
            var attrs: [NSAttributedString.Key: Any] = [.font: mono]
            switch line.style {
            case .header:
                attrs[.foregroundColor] = NSColor.labelColor
                if e.statement != nil { attrs[.link] = Self.link(to: index) }
            case .ok: attrs[.foregroundColor] = NSColor.secondaryLabelColor
            case .error: attrs[.foregroundColor] = NSColor.systemRed
            case .cancelled: attrs[.foregroundColor] = NSColor.secondaryLabelColor
            case .warning: attrs[.foregroundColor] = ConsoleTheme.warning
            }
            if i == 0, out.length == 0, index > firstShownIndex || shownCount > 0 {
                out.append(NSAttributedString(string: "\n", attributes: [.font: mono]))
            }
            out.append(NSAttributedString(string: (i > 0 ? "\n" : "") + line.text, attributes: attrs))
        }
        out.addAttributes(EditorTheme.logLineAttributes(for: mono), range: NSRange(location: 0, length: out.length))
        return out
    }

    private func rebuild() {
        let storage = textView.textStorage!
        storage.setAttributedString(NSAttributedString())
        shownCount = 0
        firstShownIndex = 0
        for (i, e) in log.entries.enumerated() {
            storage.append(attributed(e, index: i))
            shownCount += 1
        }
        emptyLabel.isHidden = !log.entries.isEmpty
        scrollToEnd()
    }

    private func appendNew() {
        let storage = textView.textStorage!
        while shownCount < log.entries.count {
            storage.append(attributed(log.entries[shownCount], index: shownCount))
            shownCount += 1
        }
        emptyLabel.isHidden = true
        scrollToEnd()
    }

    func scrollToEnd() {
        textView.scrollToEndOfDocument(nil)
    }

    /// Shows entry `index` (the warnings pill jumps here).
    func reveal(entry index: Int) {
        guard index < log.entries.count, let storage = textView.textStorage else { return }
        var found: NSRange?
        storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, range, stop in
            if let url = value as? URL, url == Self.link(to: index) { found = range; stop.pointee = true }
        }
        if let r = found {
            textView.scrollRangeToVisible(r)
            textView.showFindIndicator(for: r)
        }
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = link as? URL, url.scheme == Self.linkScheme,
              let i = Int(url.absoluteString.dropFirst(Self.linkScheme.count + 1)),
              i < log.entries.count, let st = log.entries[i].statement else { return false }
        onSelectStatement?(st)
        return true
    }

    @objc private func copyAll() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(log.plainText, forType: .string)
    }

    @objc private func clearLog() { log.clear() }
}
