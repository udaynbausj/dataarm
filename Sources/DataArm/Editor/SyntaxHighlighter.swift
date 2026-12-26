import AppKit
import DataArmCore

/// Colours the text with `SQLTokenizer` without ever blocking typing.
///
/// - After an edit, only the text around it (a few thousand characters, cut at blank lines) is tokenized,
///   on the main thread, in well under a millisecond.
/// - The whole script is tokenized and split into statements on a background queue, 70 ms after typing
///   pauses. When it lands, the colours of the visible part (plus a margin) are refreshed.
/// - Colours are layout-manager temporary attributes, so they never touch undo or the text itself.
@MainActor
final class SyntaxHighlighter {
    fileprivate weak var textView: SQLTextView?
    private weak var layoutManager: NSLayoutManager?

    private(set) var tokens: [SQLToken] = []
    private(set) var statements: [SQLStatement] = []
    /// False from the first edit until the background pass for the latest text has landed.
    private(set) var isClean = false
    /// True when `statements` match the current text exactly (a background pass or a forced split has run since the last edit).
    private(set) var statementsExact = false
    private var generation = 0
    private var appliedRange = NSRange(location: 0, length: 0)
    private var pending: DispatchWorkItem?
    private var firstPendingEdit: CFAbsoluteTime = 0

    /// Called on the main thread when new statements arrive from the background pass.
    var onRefresh: (() -> Void)?

    // Numbers for the report.
    private(set) var lastLocalMicros = 0.0
    private(set) var lastFullPassMillis = 0.0

    private static let localContext = 800
    private static let localLimit = 20_000

    init(textView: SQLTextView) {
        self.textView = textView
        self.layoutManager = textView.layoutManager
    }

    // MARK: Edits

    /// Keeps statement ranges roughly right until the next background pass.
    func noteEdit(range edited: NSRange, delta: Int) {
        generation += 1
        isClean = false
        statementsExact = false
        appliedRange = NSRange(location: 0, length: 0)
        let oldEnd = edited.location + edited.length - delta
        for i in statements.indices {
            var s = statements[i]
            if s.range.location >= oldEnd {
                s.range.location += delta
                s.endOffset += delta
            } else if s.endOffset > edited.location || s.range.upperBound > edited.location {
                s.range.length = max(0, s.range.length + delta)
                s.endOffset = max(s.range.upperBound, s.endOffset + delta)
            }
            statements[i] = s
        }
    }

    /// Replace everything (a new script was loaded).
    func reset() {
        generation += 1
        isClean = false
        statementsExact = false
        tokens = []
        statements = []
        appliedRange = NSRange(location: 0, length: 0)
        pending?.cancel()
    }

    // MARK: Local pass

    /// Colours the text around `edited` right now.
    func highlightAround(_ edited: NSRange) {
        guard let storage = textView?.textStorage else { return }
        let start = CFAbsoluteTimeGetCurrent()
        defer { lastLocalMicros = (CFAbsoluteTimeGetCurrent() - start) * 1_000_000 }
        let length = storage.length
        if length == 0 { return }
        let loc = min(edited.location, length)
        let upper = min(edited.upperBound, length)
        if upper - loc > Self.localLimit { return }

        let ns = storage.mutableString
        let wStart = max(0, loc - Self.localContext)
        let wEnd = min(length, upper + Self.localContext)
        var buf = [UInt16](repeating: 0, count: wEnd - wStart)
        buf.withUnsafeMutableBufferPointer { ns.getCharacters($0.baseAddress!, range: NSRange(location: wStart, length: wEnd - wStart)) }

        // Cut at blank lines near the edit so we rarely start inside a string.
        func isBlankLine(at i: Int) -> Bool { buf[i] == 0x0A && i + 1 < buf.count && buf[i + 1] == 0x0A }
        var a = 0
        var i = loc - wStart
        while i > 0 {
            if isBlankLine(at: i - 1) { a = i + 1; break }
            i -= 1
        }
        if a == 0 && wStart > 0 {
            while a < buf.count && buf[a] != 0x0A { a += 1 }
            a = min(a + 1, buf.count)
        }
        var b = buf.count
        i = max(upper - wStart, a)
        while i < buf.count {
            if isBlankLine(at: i) { b = i; break }
            i += 1
        }
        if b == buf.count && wEnd < length {
            var j = buf.count - 1
            while j > a && buf[j] != 0x0A { j -= 1 }
            if j > a { b = j }
        }
        guard b > a else { return }

        let local = SQLTokenizer.tokenize(utf16: Array(buf[a..<b]))
        let base = wStart + a
        let range = NSRange(location: base, length: b - a)
        layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
        var previous: SQLToken?
        for t in local {
            defer { previous = t }
            if t.kind == .keyword, let p = previous, p.range.upperBound == t.range.location, p.kind == .punctuation,
               buf[a + p.range.location] == 0x2E { continue } // `o.status`: a column, not the keyword
            guard let color = EditorTheme.Colors.syntax(for: t.kind) else { continue }
            layoutManager?.addTemporaryAttribute(.foregroundColor, value: color,
                                                 forCharacterRange: NSRange(location: base + t.range.location, length: t.range.length))
        }
        scheduleFullPass()
    }

    // MARK: Full pass

    func scheduleFullPass(immediately: Bool = false) {
        pending?.cancel()
        let now = CFAbsoluteTimeGetCurrent()
        if firstPendingEdit == 0 { firstPendingEdit = now }
        var delay = immediately ? 0 : 0.07
        if now - firstPendingEdit > 0.4 { delay = 0 }
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.startFullPass() }
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func startFullPass() {
        firstPendingEdit = 0
        guard let storage = textView?.textStorage else { return }
        let ns = storage.mutableString
        let length = ns.length
        var units = [UInt16](repeating: 0, count: length)
        units.withUnsafeMutableBufferPointer { p in
            if length > 0 { ns.getCharacters(p.baseAddress!, range: NSRange(location: 0, length: length)) }
        }
        let gen = generation
        DispatchQueue.global(qos: .userInitiated).async { [weak self, units] in
            let t0 = CFAbsoluteTimeGetCurrent()
            let tokens = SQLTokenizer.tokenize(utf16: units)
            let statements = StatementSplitter.split(String(decoding: units, as: UTF16.self))
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == gen else { return }
                    self.tokens = tokens
                    self.statements = statements
                    self.isClean = true
                    self.statementsExact = true
                    self.lastFullPassMillis = ms
                    self.applyVisible(force: true)
                    self.onRefresh?()
                }
            }
        }
    }

    // MARK: Visible part

    /// Colours the visible lines (plus a margin) from the finished token list.
    func applyVisible(force: Bool = false) {
        guard isClean, let textView, let lm = layoutManager, textView.textStorage?.length ?? 0 > 0 else { return }
        let visible = textView.visibleCharacterRange()
        if !force, NSIntersectionRange(appliedRange, visible) == visible { return }
        let length = textView.textStorage?.length ?? 0
        let margin = max(visible.length, 2_000)
        let start = max(0, visible.location - margin)
        let end = min(length, visible.upperBound + margin)
        let range = NSRange(location: start, length: end - start)
        appliedRange = range

        lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
        var lo = 0, hi = tokens.count
        while lo < hi { // first token that ends after `start`
            let mid = (lo + hi) / 2
            if tokens[mid].range.upperBound <= start { lo = mid + 1 } else { hi = mid }
        }
        var i = lo
        let ns = textView.textStorage?.mutableString
        while i < tokens.count, tokens[i].range.location < end {
            let t = tokens[i]
            if t.kind == .keyword, i > 0, tokens[i - 1].kind == .punctuation, tokens[i - 1].range.upperBound == t.range.location,
               ns?.character(at: tokens[i - 1].range.location) == 0x2E {
                i += 1
                continue
            }
            if let color = EditorTheme.Colors.syntax(for: t.kind) {
                lm.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: t.range)
            }
            i += 1
        }
    }

    /// The token kind at an offset, or nil when the token list is stale.
    func tokenKind(at offset: Int) -> SQLTokenKind? {
        guard isClean else { return nil }
        var lo = 0, hi = tokens.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if tokens[mid].range.upperBound <= offset { lo = mid + 1 } else { hi = mid }
        }
        guard lo < tokens.count, tokens[lo].range.location <= offset else { return nil }
        return tokens[lo].kind
    }
}

extension SyntaxHighlighter {
    /// True when the offset is strictly inside a string or comment. False when unknown (stale tokens).
    func isInsideLiteral(at offset: Int) -> Bool {
        guard isClean else { return false }
        var lo = 0, hi = tokens.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if tokens[mid].range.upperBound <= offset { lo = mid + 1 } else { hi = mid }
        }
        guard lo < tokens.count else { return false }
        let t = tokens[lo]
        guard t.range.location < offset else { return false }
        return t.kind == .string || t.kind == .comment
    }

    /// Split the whole text now. Used when someone asks for the exact statement (run, status line).
    func splitNow() {
        guard !statementsExact, let storage = textView?.textStorage else { return }
        statements = StatementSplitter.split(storage.string)
        statementsExact = true
    }
}
