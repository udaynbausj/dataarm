import AppKit
import DataArmCore

struct EditorErrorMark {
    var range: NSRange
    var message: String
    /// Amber instead of red.
    var isWarning = false
    /// Who set it (see `SQLEditorView.setMarks`), so one checker can replace its own marks only.
    var source = 0
}

/// The text view: typing helpers (soft tabs, auto-indent, auto-close), extra drawing (current line, statement,
/// error squiggles) and the keys the completion list needs.
@MainActor
final class SQLTextView: NSTextView {
    weak var editor: SQLEditorView?

    /// The statement ⌘↩ would run; drawn as a faint band.
    var statementRange: NSRange? { didSet { if oldValue != statementRange { needsDisplay = true } } }
    var errorMarks: [EditorErrorMark] = []
    private var bracketRanges: [NSRange] = []
    private var typedKind: TypedKind = .none

    enum TypedKind { case none, wordChar, dot, other, delete }

    static func make() -> SQLTextView {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        layout.allowsNonContiguousLayout = true
        layout.usesDefaultHyphenation = false
        storage.addLayoutManager(layout)
        let size = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let container = NSTextContainer(size: size)
        container.lineFragmentPadding = 6
        layout.addTextContainer(container)
        let view = SQLTextView(frame: .zero, textContainer: container)
        view.configure()
        return view
    }

    private func configure() {
        isRichText = false
        importsGraphics = false
        usesFontPanel = false
        allowsUndo = true
        font = Theme.Fonts.editor
        textColor = EditorTheme.Colors.text
        backgroundColor = EditorTheme.Colors.background
        drawsBackground = true
        insertionPointColor = .controlAccentColor
        textContainerInset = NSSize(width: 2, height: 6)
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticTextCompletionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        smartInsertDeleteEnabled = false
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        isVerticallyResizable = true
        isHorizontallyResizable = true
        autoresizingMask = [.width]
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        typingAttributes = baseAttributes
        selectedTextAttributes = [.backgroundColor: NSColor.selectedTextBackgroundColor]
        updateTrackingAreas()
    }

    var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: Theme.Fonts.editor, .foregroundColor: EditorTheme.Colors.text]
    }

    // MARK: Geometry helpers

    func visibleCharacterRange() -> NSRange {
        guard let lm = layoutManager, let tc = textContainer else { return NSRange(location: 0, length: 0) }
        let glyphs = lm.glyphRange(forBoundingRect: visibleRect, in: tc)
        return lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
    }

    /// The line fragment holding a character, in this view's coordinates.
    func lineRect(forCharacter index: Int) -> NSRect? {
        guard let lm = layoutManager, let storage = textStorage else { return nil }
        let origin = textContainerOrigin
        var rect: NSRect
        if index >= storage.length {
            let extra = lm.extraLineFragmentRect
            if extra.height > 0 {
                rect = extra
            } else if storage.length > 0 {
                rect = lm.lineFragmentRect(forGlyphAt: lm.numberOfGlyphs - 1, effectiveRange: nil)
            } else {
                return nil
            }
        } else {
            rect = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: index), effectiveRange: nil)
        }
        rect.origin.x += origin.x
        rect.origin.y += origin.y
        return rect
    }

    /// Top and bottom (view coordinates) of a character range; the parts off screen are clamped so a huge
    /// statement never forces layout of text nobody sees.
    func verticalExtent(of range: NSRange) -> (top: CGFloat, bottom: CGFloat)? {
        let visible = visibleCharacterRange()
        guard range.length > 0, range.location <= visible.upperBound, range.upperBound >= visible.location else { return nil }
        let top: CGFloat
        if range.location >= visible.location, let r = lineRect(forCharacter: range.location) { top = r.minY } else { top = visibleRect.minY - 1 }
        let bottom: CGFloat
        if range.upperBound <= visible.upperBound, let r = lineRect(forCharacter: max(range.location, range.upperBound - 1)) {
            bottom = r.maxY
        } else {
            bottom = visibleRect.maxY + 1
        }
        return (top, bottom)
    }

    // MARK: Scrolling

    /// With a line-number ruler the scroll view insets its content, so the left edge of the text is at x = -inset,
    /// not 0. AppKit's own scroll-to-caret goes back to 0, which hides the first columns under the gutter.
    private func keepGutterOffset() {
        guard let scroll = enclosingScrollView else { return }
        let clip = scroll.contentView
        let left = max(scroll.contentInsets.left, clip.contentInsets.left)
        if left > 0, clip.bounds.origin.x > -left, clip.bounds.origin.x <= 0 {
            clip.scroll(to: NSPoint(x: -left, y: clip.bounds.origin.y))
            scroll.reflectScrolledClipView(clip)
        }
    }

    override func scrollRangeToVisible(_ range: NSRange) {
        super.scrollRangeToVisible(range)
        keepGutterOffset()
    }

    override func scrollToVisible(_ rect: NSRect) -> Bool {
        let result = super.scrollToVisible(rect)
        keepGutterOffset()
        return result
    }

    // MARK: Drawing

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let lm = layoutManager, let tc = textContainer else { return }

        if let range = statementRange, let extent = verticalExtent(of: range) {
            EditorTheme.Colors.statementFill.setFill()
            NSRect(x: 0, y: extent.top, width: bounds.width, height: extent.bottom - extent.top).fill(using: .sourceOver)
        }
        let selection = selectedRange()
        if selection.length == 0, let line = lineRect(forCharacter: selection.location) {
            EditorTheme.Colors.currentLine.setFill()
            NSRect(x: 0, y: line.minY, width: bounds.width, height: line.height).fill(using: .sourceOver)
        }
        let origin = textContainerOrigin
        for mark in errorMarks {
            let glyphs = lm.glyphRange(forCharacterRange: mark.range, actualCharacterRange: nil)
            lm.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: tc) { r, _ in
                var rect = r
                rect.origin.x += origin.x
                rect.origin.y += origin.y
                guard rect.intersects(self.visibleRect) else { return }
                self.drawSquiggle(in: rect, color: mark.isWarning ? .systemOrange : EditorTheme.Colors.errorUnderline)
            }
        }
    }

    private func drawSquiggle(in rect: NSRect, color: NSColor) {
        let y = rect.maxY - EditorTheme.lineSpacing - 2.5
        let path = NSBezierPath()
        path.lineWidth = 1
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        var x = rect.minX
        path.move(to: NSPoint(x: x, y: y))
        var up = true
        while x < rect.maxX {
            x = min(x + 2, rect.maxX)
            path.line(to: NSPoint(x: x, y: up ? y - 2 : y))
            up.toggle()
        }
        color.setStroke()
        path.stroke()
    }

    // MARK: Tooltip for errors

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard !errorMarks.isEmpty else { if toolTip != nil { toolTip = nil }; return }
        let point = convert(event.locationInWindow, from: nil)
        let index = characterIndexForInsertion(at: point)
        let hit = errorMarks.first { NSLocationInRange(index, NSRange(location: $0.range.location, length: $0.range.length + 1)) }
        if toolTip != hit?.message { toolTip = hit?.message }
    }

    // MARK: Editing helpers

    /// One undoable edit.
    func replace(_ range: NSRange, with string: String, select: NSRange? = nil) {
        guard shouldChangeText(in: range, replacementString: string) else { return }
        textStorage?.replaceCharacters(in: range, with: NSAttributedString(string: string, attributes: baseAttributes))
        didChangeText()
        if let select { setSelectedRange(select) }
    }

    private var ns: NSMutableString { textStorage?.mutableString ?? NSMutableString() }

    private func char(at i: Int) -> UInt16? {
        let s = ns
        return i >= 0 && i < s.length ? s.character(at: i) : nil
    }

    private static func isWordChar(_ c: UInt16) -> Bool {
        (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c == 0x24 || c >= 0x80
    }

    private static func isSpace(_ c: UInt16) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D }

    /// Typing is a new word, a dot, or something else; the editor reads this right after the edit.
    func takeTypedKind() -> TypedKind {
        defer { typedKind = .none }
        return typedKind
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? String) ?? (string as? NSAttributedString)?.string ?? ""
        let units = Array(text.utf16)
        guard units.count == 1, replacementRange.location == NSNotFound else {
            typedKind = .other
            super.insertText(string, replacementRange: replacementRange)
            return
        }
        let ch = units[0]
        let sel = selectedRange()
        let next = char(at: sel.upperBound)
        let prev = char(at: sel.location - 1)
        let inLiteral = editor?.isInStringOrComment(at: sel.location) ?? false
        func closes(_ c: UInt16?) -> Bool { c == nil || c.map { Self.isSpace($0) || $0 == 0x29 || $0 == 0x5D || $0 == 0x3B || $0 == 0x2C } == true }

        let closer: UInt16?
        switch ch {
        case 0x28: closer = 0x29
        case 0x5B: closer = 0x5D
        case 0x27, 0x22, 0x60: closer = ch
        default: closer = nil
        }

        if (ch == 0x29 || ch == 0x5D || ch == 0x27 || ch == 0x22 || ch == 0x60), sel.length == 0, next == ch {
            setSelectedRange(NSRange(location: sel.location + 1, length: 0)) // type over
            return
        }
        if let closer, !inLiteral || ch == 0x27 || ch == 0x22 || ch == 0x60 {
            let isQuote = closer == ch
            if sel.length > 0 {
                let inner = ns.substring(with: sel)
                let open = String(utf16CodeUnits: [ch], count: 1), close = String(utf16CodeUnits: [closer], count: 1)
                replace(sel, with: open + inner + close, select: NSRange(location: sel.location + 1, length: sel.length))
                typedKind = .other
                return
            }
            let afterWord = prev.map { Self.isWordChar($0) } ?? false
            if !inLiteral && !(isQuote && afterWord) && closes(next) {
                typedKind = .other
                let open = String(utf16CodeUnits: [ch], count: 1), close = String(utf16CodeUnits: [closer], count: 1)
                super.insertText(open + close, replacementRange: replacementRange)
                setSelectedRange(NSRange(location: sel.location + 1, length: 0))
                return
            }
        }
        typedKind = Self.isWordChar(ch) ? .wordChar : (ch == 0x2E ? .dot : .other)
        super.insertText(string, replacementRange: replacementRange)
    }

    override func deleteBackward(_ sender: Any?) {
        let sel = selectedRange()
        if sel.length == 0, sel.location > 0, let p = char(at: sel.location - 1), let n = char(at: sel.location) {
            let pairs: [(UInt16, UInt16)] = [(0x28, 0x29), (0x5B, 0x5D), (0x27, 0x27), (0x22, 0x22), (0x60, 0x60)]
            if pairs.contains(where: { $0.0 == p && $0.1 == n }) {
                typedKind = .delete
                replace(NSRange(location: sel.location - 1, length: 2), with: "")
                return
            }
        }
        typedKind = .delete
        super.deleteBackward(sender)
    }

    private func lineStart(of location: Int) -> Int {
        ns.lineRange(for: NSRange(location: min(location, ns.length), length: 0)).location
    }

    override func insertNewline(_ sender: Any?) {
        if let editor, editor.completionHandlesReturn() { return }
        let sel = selectedRange()
        let start = lineStart(of: sel.location)
        var i = start
        while i < sel.location, let c = char(at: i), c == 0x20 || c == 0x09 { i += 1 }
        let base = ns.substring(with: NSRange(location: start, length: i - start))
        var j = sel.location - 1
        while j >= start, let c = char(at: j), c == 0x20 || c == 0x09 { j -= 1 }
        let opensBracket = j >= start && char(at: j) == 0x28
        let step = String(repeating: " ", count: EditorTheme.tabWidth)
        typedKind = .other
        if opensBracket, char(at: sel.upperBound) == 0x29 {
            let text = "\n" + base + step + "\n" + base
            replace(sel, with: text, select: NSRange(location: sel.location + 1 + base.utf16.count + step.utf16.count, length: 0))
        } else {
            replace(sel, with: "\n" + base + (opensBracket ? step : ""),
                    select: nil)
        }
    }

    override func insertTab(_ sender: Any?) {
        if let editor, editor.completionAcceptsTab() { return }
        let sel = selectedRange()
        typedKind = .other
        if sel.length > 0, ns.substring(with: sel).contains("\n") {
            indentLines(by: 1)
            return
        }
        let column = sel.location - lineStart(of: sel.location)
        let n = EditorTheme.tabWidth - column % EditorTheme.tabWidth
        replace(sel, with: String(repeating: " ", count: n))
    }

    override func insertBacktab(_ sender: Any?) { indentLines(by: -1) }

    /// The lines touched by the selection, whole.
    private func selectedLineRange() -> NSRange {
        var sel = selectedRange()
        if sel.length > 0, let last = char(at: sel.upperBound - 1), last == 0x0A { sel.length -= 1 }
        return ns.lineRange(for: sel)
    }

    private func indentLines(by direction: Int) {
        let range = selectedLineRange()
        let text = ns.substring(with: range)
        let step = String(repeating: " ", count: EditorTheme.tabWidth)
        var out = ""
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if direction > 0 {
                out += (line.isEmpty ? line : step + line)
            } else if line.hasPrefix("\t") {
                out += String(line.dropFirst())
            } else {
                let spaces = line.prefix { $0 == " " }.count
                out += String(line.dropFirst(min(spaces, EditorTheme.tabWidth)))
            }
            out += "\n"
        }
        if !text.hasSuffix("\n") { out.removeLast() }
        replace(range, with: out, select: NSRange(location: range.location, length: (out as NSString).length - (out.hasSuffix("\n") ? 1 : 0)))
    }

    func toggleLineComment() {
        let range = selectedLineRange()
        let text = ns.substring(with: range)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let filled = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !filled.isEmpty else { return }
        let allCommented = filled.allSatisfy { $0.drop { $0 == " " || $0 == "\t" }.hasPrefix("--") }
        let indent = filled.map { $0.prefix { $0 == " " || $0 == "\t" }.count }.min() ?? 0
        let out = lines.map { line -> String in
            if line.trimmingCharacters(in: .whitespaces).isEmpty { return line }
            if allCommented {
                let lead = line.prefix { $0 == " " || $0 == "\t" }.count
                var rest = line.dropFirst(lead + 2)
                if rest.hasPrefix(" ") { rest = rest.dropFirst() }
                return String(line.prefix(lead)) + rest
            }
            let head = line.prefix(indent)
            return head + "-- " + line.dropFirst(indent)
        }.joined(separator: "\n")
        typedKind = .other
        replace(range, with: out, select: NSRange(location: range.location, length: (out as NSString).length - (out.hasSuffix("\n") ? 1 : 0)))
    }

    // MARK: Keys

    override func moveUp(_ sender: Any?) {
        if let editor, editor.completionMove(-1) { return }
        super.moveUp(sender)
    }

    override func moveDown(_ sender: Any?) {
        if let editor, editor.completionMove(1) { return }
        super.moveDown(sender)
    }

    override func cancelOperation(_ sender: Any?) {
        if let editor, editor.completionDismiss() { return }
        super.cancelOperation(sender)
    }

    /// Items the owner puts at the top of the right-click menu (Execute, Explain Plan …).
    var contextMenuLeading: (() -> [NSMenuItem])?

    override func menu(for event: NSEvent) -> NSMenu? {
        let base = super.menu(for: event)
        guard let items = contextMenuLeading?(), !items.isEmpty else { return base }
        let menu = base ?? NSMenu()
        for (i, item) in items.enumerated() { menu.insertItem(item, at: i) }
        menu.insertItem(.separator(), at: items.count)
        return menu
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 49, flags.contains(.control), !flags.contains(.command) {
            editor?.showCompletion()
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        if event.keyCode == 36 || event.keyCode == 76 {
            if flags == .command { editor?.runCurrentStatement(); return true }
            if flags == [.command, .shift] { editor?.runSelectionOrAll(); return true }
        }
        if flags == .command, event.charactersIgnoringModifiers == "/" {
            toggleLineComment()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func resignFirstResponder() -> Bool {
        editor?.completionDismiss()
        return super.resignFirstResponder()
    }

    override func didChangeText() {
        super.didChangeText()
        editor?.textViewDidEdit()
    }

    // MARK: Bracket matching

    func updateBracketMatch() {
        guard let lm = layoutManager else { return }
        let length = textStorage?.length ?? 0
        for r in bracketRanges where NSMaxRange(r) <= length {
            lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: r)
        }
        bracketRanges = []
        let sel = selectedRange()
        guard sel.length == 0 else { return }
        for index in [sel.location - 1, sel.location] {
            guard let c = char(at: index), let pair = Self.bracketPair(c) else { continue }
            if editor?.isInStringOrComment(at: index) == true { continue }
            if let match = findMatch(from: index, open: c, other: pair.other, forward: pair.forward) {
                bracketRanges = [NSRange(location: index, length: 1), NSRange(location: match, length: 1)]
                for r in bracketRanges {
                    lm.addTemporaryAttribute(.backgroundColor, value: EditorTheme.Colors.bracketMatch, forCharacterRange: r)
                }
                return
            }
        }
    }

    private static func bracketPair(_ c: UInt16) -> (other: UInt16, forward: Bool)? {
        switch c {
        case 0x28: return (0x29, true)
        case 0x5B: return (0x5D, true)
        case 0x29: return (0x28, false)
        case 0x5D: return (0x5B, false)
        default: return nil
        }
    }

    private func findMatch(from index: Int, open: UInt16, other: UInt16, forward: Bool) -> Int? {
        let s = ns
        var depth = 0
        var i = index
        var steps = 0
        while i >= 0 && i < s.length && steps < 20_000 {
            let c = s.character(at: i)
            if c == open || c == other, editor?.isInStringOrComment(at: i) != true {
                depth += c == open ? 1 : -1
                if depth == 0 { return i }
            }
            i += forward ? 1 : -1
            steps += 1
        }
        return nil
    }
}
