import AppKit
import DataArmCore

/// The SQL editor. Knows nothing about connections: the owner sets `text` and `completionSource`
/// and reacts to the callbacks.
@MainActor
final class SQLEditorView: NSView, NSTextViewDelegate, NSTextStorageDelegate, NSLayoutManagerDelegate {
    // MARK: Owner API

    /// Fires after every edit. Read `text` if you need it; it is not passed so a 1 MB script is not copied per key.
    var onTextChange: (() -> Void)?
    /// ⌘↩. Gets the statement the caret is in.
    var onRunCurrentStatement: ((SQLStatement) -> Void)?
    /// ⇧⌘↩. Gets the selected text, or the whole script when nothing is selected (`isSelection` tells which).
    var onRunSelectionOrAll: ((_ text: String, _ isSelection: Bool) -> Void)?
    /// Caret moved. Line and column start at 1.
    var onCursorMove: ((_ line: Int, _ column: Int) -> Void)?

    weak var completionSource: SQLCompletionSource?

    var text: String {
        get { textView.textStorage?.string ?? "" }
        set { setText(newValue) }
    }

    var selectedRange: NSRange {
        get { textView.selectedRange() }
        set { textView.setSelectedRange(newValue); textView.scrollRangeToVisible(newValue) }
    }

    var selectedText: String {
        let r = textView.selectedRange()
        guard r.length > 0, let s = textView.textStorage?.mutableString else { return "" }
        return s.substring(with: r)
    }

    /// The statement the caret is in. Exact: splits the script now if it changed since the last background pass.
    var currentStatement: SQLStatement? {
        highlighter.splitNow()
        return StatementSplitter.statement(at: textView.selectedRange().location, among: highlighter.statements)
    }

    var allStatements: [SQLStatement] {
        highlighter.splitNow()
        return highlighter.statements
    }

    var wrapsLines = false { didSet { if oldValue != wrapsLines { applyWrap() } } }

    var isEditable: Bool {
        get { textView.isEditable }
        set { textView.isEditable = newValue }
    }

    /// A red squiggle under `range` (UTF-16 offsets in `text`) with `message` as the hover tip.
    /// Cleared when the statement it is in is edited, or by `clearErrors()`.
    func markError(in range: NSRange, message: String, reveal: Bool = true, warning: Bool = false, source: Int = 0) {
        guard let r = clampedMarkRange(range) else { return }
        textView.errorMarks.append(EditorErrorMark(range: r, message: message, isWarning: warning, source: source))
        textView.needsDisplay = true
        if reveal { textView.scrollRangeToVisible(r) }
    }

    /// Replaces the marks `source` set earlier with `issues` (warnings in amber). With `ranges`, only the old
    /// marks of that source inside those ranges go; the rest stay. Marks of other sources are never touched.
    func setMarks(_ issues: [SyntaxIssue], source: Int, within ranges: [NSRange]? = nil) {
        let before = textView.errorMarks.count
        textView.errorMarks.removeAll { m in
            guard m.source == source else { return false }
            guard let ranges else { return true }
            return ranges.contains { NSIntersectionRange($0, m.range).length > 0 || NSLocationInRange(m.range.location, $0) }
        }
        for issue in issues {
            guard let r = clampedMarkRange(issue.range) else { continue }
            textView.errorMarks.append(EditorErrorMark(range: r, message: issue.message,
                                                       isWarning: issue.severity == .warning, source: source))
        }
        if before > 0 || !issues.isEmpty { textView.needsDisplay = true }
    }

    private func clampedMarkRange(_ range: NSRange) -> NSRange? {
        let length = textView.textStorage?.length ?? 0
        guard length > 0 else { return nil }
        var r = NSIntersectionRange(range, NSRange(location: 0, length: length))
        if r.length == 0 {
            let at = min(range.location, length - 1)
            r = NSRange(location: at, length: 1)
        }
        return r
    }

    /// Marks follow the text they sit on. The statement being edited loses its marks at once, so a mark never
    /// argues with what the user is typing; marks elsewhere stay.
    private func moveMarks(edited: NSRange, delta: Int) {
        guard !textView.errorMarks.isEmpty else { return }
        let oldEnd = edited.upperBound - delta
        var statement: NSRange?
        if let s = highlighter.statements.first(where: { edited.location >= $0.range.location && edited.location <= $0.endOffset }) {
            statement = NSRange(location: s.range.location, length: max(s.endOffset, s.range.upperBound) - s.range.location)
        }
        var kept: [EditorErrorMark] = []
        for var m in textView.errorMarks {
            if m.range.location >= oldEnd {
                m.range.location += delta
            } else if m.range.upperBound > edited.location {
                continue
            }
            if let st = statement, m.range.location >= st.location, m.range.location <= st.upperBound { continue }
            kept.append(m)
        }
        textView.errorMarks = kept
        textView.needsDisplay = true
    }

    func clearErrors() {
        guard !textView.errorMarks.isEmpty else { return }
        textView.errorMarks = []
        textView.toolTip = nil
        textView.needsDisplay = true
    }

    func runCurrentStatement() {
        guard let s = currentStatement else { NSSound.beep(); return }
        onRunCurrentStatement?(s)
    }

    func runSelectionOrAll() {
        let selection = selectedText
        if selection.isEmpty { onRunSelectionOrAll?(text, false) } else { onRunSelectionOrAll?(selection, true) }
    }

    /// Ctrl-Space.
    func showCompletion() { refreshCompletion(forced: true) }

    func toggleComment() { textView.toggleLineComment() }

    func completionSnapshot() -> (image: NSImage, screenFrame: NSRect)? { popup.snapshot() }

    func focus() { window?.makeFirstResponder(textView) }

    // MARK: Parts

    let textView = SQLTextView.make()
    let scrollView = NSScrollView()
    private var ruler: LineNumberRuler!
    let highlighter: SyntaxHighlighter
    private let popup = CompletionPopup()
    private var lastEdited = NSRange(location: 0, length: 0)

    override init(frame frameRect: NSRect) {
        highlighter = SyntaxHighlighter(textView: textView)
        super.init(frame: frameRect)
        build()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func build() {
        textView.editor = self
        textView.delegate = self
        textView.textStorage?.delegate = self
        textView.layoutManager?.delegate = self

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = EditorTheme.Colors.background
        scrollView.borderType = .noBorder
        scrollView.documentView = textView
        scrollView.findBarPosition = .aboveContent
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        ruler = LineNumberRuler(scrollView: scrollView, textView: textView)
        scrollView.verticalRulerView = ruler
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true

        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification,
                                               object: scrollView.contentView)

        highlighter.onRefresh = { [weak self] in
            guard let self else { return }
            self.updateStatementBar()
            self.reportCursor()
        }
        popup.onAccept = { [weak self] item in self?.acceptCompletion(item) }
        applyWrap()
    }

    override func layout() {
        super.layout()
        if !wrapsLines {
            let size = scrollView.contentSize
            textView.minSize = NSSize(width: size.width, height: size.height)
        }
    }

    private func applyWrap() {
        guard let container = textView.textContainer else { return }
        let huge = CGFloat.greatestFiniteMagnitude
        if wrapsLines {
            scrollView.hasHorizontalScroller = false
            textView.isHorizontallyResizable = false
            container.widthTracksTextView = true
            container.containerSize = NSSize(width: max(scrollView.contentSize.width, 100), height: huge)
            textView.minSize = NSSize(width: 0, height: scrollView.contentSize.height)
            textView.setFrameSize(NSSize(width: scrollView.contentSize.width, height: textView.frame.height))
        } else {
            scrollView.hasHorizontalScroller = true
            textView.isHorizontallyResizable = true
            container.widthTracksTextView = false
            container.containerSize = NSSize(width: huge, height: huge)
            needsLayout = true
        }
        textView.layoutManager?.invalidateLayout(forCharacterRange: NSRange(location: 0, length: textView.textStorage?.length ?? 0),
                                                 actualCharacterRange: nil)
        textView.needsDisplay = true
        ruler?.needsDisplay = true
    }

    // MARK: Text

    private func setText(_ newValue: String) {
        completionDismiss()
        clearErrors()
        guard let storage = textView.textStorage else { return }
        storage.setAttributedString(NSAttributedString(string: newValue, attributes: textView.baseAttributes))
        textView.undoManager?.removeAllActions()
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: storage.length))
        ruler.lines.invalidate()
        ruler.updateThickness()
        highlighter.reset()
        highlighter.highlightAround(NSRange(location: 0, length: min(storage.length, 4_000)))
        updateStatementBar()
        reportCursor()
        ruler.needsDisplay = true
        // With a ruler the scroll view insets its content; "top left" is not (0, 0).
        let inset = scrollView.contentView.contentInsets
        scrollView.contentView.scroll(to: NSPoint(x: -inset.left, y: -inset.top))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    // The storage tells us what changed so the line index and the statement ranges stay right.
    nonisolated func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                                 range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        MainActor.assumeIsolated {
            lastEdited = editedRange
            ruler.lines.invalidate()
            highlighter.noteEdit(range: editedRange, delta: delta)
            moveMarks(edited: editedRange, delta: delta)
        }
    }

    /// Called by the text view after every user edit.
    func textViewDidEdit() {
        let kind = textView.takeTypedKind()
        highlighter.highlightAround(lastEdited)
        ruler.updateThickness()
        ruler.needsDisplay = true
        updateStatementBar()
        onTextChange?()
        switch kind {
        case .wordChar, .dot: refreshCompletion(forced: false)
        case .other, .delete, .none: if popup.isVisible { refreshCompletion(forced: false) }
        }
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        updateStatementBar()
        textView.updateBracketMatch()
        ruler.needsDisplay = true
        reportCursor()
        if popup.isVisible { validateCompletionAnchor() }
    }

    @objc private func scrolled() {
        highlighter.applyVisible()
        ruler.needsDisplay = true
    }

    private func updateStatementBar() {
        let loc = textView.selectedRange().location
        textView.statementRange = StatementSplitter.statement(at: loc, among: highlighter.statements)?.range
        ruler?.needsDisplay = true
    }

    private func reportCursor() {
        guard let onCursorMove, let storage = textView.textStorage else { return }
        ruler.lines.refresh(storage)
        let loc = min(textView.selectedRange().location, storage.length)
        let line = ruler.lines.line(containing: loc)
        onCursorMove(line + 1, loc - ruler.lines.starts[line] + 1)
    }

    func isInStringOrComment(at offset: Int) -> Bool { highlighter.isInsideLiteral(at: offset) }

    nonisolated func layoutManager(_ layoutManager: NSLayoutManager, lineSpacingAfterGlyphAt glyphIndex: Int,
                                   withProposedLineFragmentRect rect: NSRect) -> CGFloat {
        EditorTheme.lineSpacing
    }

    // MARK: Completion

    private func refreshCompletion(forced: Bool) {
        guard let window = textView.window, let storage = textView.textStorage else { return }
        let sel = textView.selectedRange()
        guard sel.length == 0 else { popup.hide(); return }
        let ns = storage.mutableString
        let length = ns.length
        let caret = sel.location

        // The statement around the caret, cut at the nearest `;` on each side. Cheap and good enough here.
        var start = caret
        var steps = 0
        while start > 0, steps < 20_000, ns.character(at: start - 1) != 0x3B { start -= 1; steps += 1 }
        var end = caret
        steps = 0
        while end < length, steps < 20_000, ns.character(at: end) != 0x3B { end += 1; steps += 1 }
        let statement = ns.substring(with: NSRange(location: start, length: end - start))

        let analysis = SQLCompletionEngine.analyze(statement, caret: caret - start)
        if analysis.inLiteral || (!forced && analysis.prefix.isEmpty && analysis.qualifier.isEmpty) {
            popup.hide()
            return
        }
        let items = SQLCompletionEngine.suggest(analysis, source: completionSource, forced: forced)
        if items.isEmpty || (!forced && items.count == 1 && items[0].title == analysis.prefix) {
            popup.hide()
            return
        }
        let anchor = caret - analysis.replaceLength
        let rect = textView.firstRect(forCharacterRange: NSRange(location: anchor, length: 0), actualRange: nil)
        popup.show(items: items, prefix: analysis.prefix, anchorLocation: anchor, caretRect: rect, in: window)
    }

    /// Close the list when the caret leaves the word it was opened for.
    private func validateCompletionAnchor() {
        guard let ns = textView.textStorage?.mutableString else { return }
        let caret = textView.selectedRange().location
        let anchor = popup.anchorLocation
        guard textView.selectedRange().length == 0, caret >= anchor, caret <= ns.length else { popup.hide(); return }
        var i = anchor
        while i < caret {
            let c = ns.character(at: i)
            let word = (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c == 0x24 || c >= 0x80 || c == 0x60
            if !word { popup.hide(); return }
            i += 1
        }
    }

    private func acceptCompletion(_ item: CompletionItem) {
        guard let ns = textView.textStorage?.mutableString else { return }
        let caret = textView.selectedRange().location
        let start = popup.anchorLocation
        guard start <= caret, caret <= ns.length else { popup.hide(); return }
        var end = caret
        var insert = item.insertText
        var back = item.caretBack
        // A backtick the user typed was auto-closed: take the closing one too.
        if start < ns.length, ns.character(at: start) == 0x60, end < ns.length, ns.character(at: end) == 0x60 { end += 1 }
        if item.kind == .function, end < ns.length, ns.character(at: end) == 0x28 {
            insert = item.title
            back = 0
        }
        if item.reopens { insert += "." }
        popup.hide()
        let newCaret = start + (insert as NSString).length - back
        textView.replace(NSRange(location: start, length: end - start), with: insert,
                         select: NSRange(location: newCaret, length: 0))
        if item.reopens {
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.showCompletion() } }
        }
    }

    // Hooks the text view calls for keys.

    func completionHandlesReturn() -> Bool {
        guard popup.isVisible, let item = popup.selected, let ns = textView.textStorage?.mutableString else { return false }
        let caret = textView.selectedRange().location
        let anchor = popup.anchorLocation
        if anchor <= caret, caret <= ns.length, ns.substring(with: NSRange(location: anchor, length: caret - anchor)) == item.insertText {
            popup.hide() // already typed in full: Return means a new line
            return false
        }
        acceptCompletion(item)
        return true
    }

    func completionAcceptsTab() -> Bool {
        guard popup.isVisible, let item = popup.selected else { return false }
        acceptCompletion(item)
        return true
    }

    func completionMove(_ delta: Int) -> Bool {
        guard popup.isVisible else { return false }
        popup.move(delta)
        return true
    }

    @discardableResult
    func completionDismiss() -> Bool {
        guard popup.isVisible else { return false }
        popup.hide()
        return true
    }
}

