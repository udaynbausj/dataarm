import AppKit

/// Line numbers beside the text. Draws only the visible lines, so 20,000 lines cost the same as 50.
@MainActor
final class LineNumberRuler: NSRulerView {
    private weak var textView: SQLTextView?
    let lines = LineIndex()
    private var digits = 0

    init(scrollView: NSScrollView, textView: SQLTextView) {
        self.textView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 40
    }

    required init(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    /// Widen for more digits.
    func updateThickness() {
        guard let storage = textView?.textStorage else { return }
        lines.refresh(storage)
        let count = String(lines.lineCount).count
        guard count != digits else { return }
        digits = count
        let width = ("0" as NSString).size(withAttributes: [.font: Theme.Fonts.gutter]).width
        ruleThickness = ceil(width * CGFloat(max(count, 2))) + 22
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer, let storage = tv.textStorage else { return }
        EditorTheme.Colors.gutterBackground.setFill()
        bounds.fill()
        EditorTheme.Colors.gutterBorder.setFill()
        NSRect(x: bounds.maxX - 1, y: rect.minY, width: 1, height: rect.height).fill()

        lines.refresh(storage)
        let caretLine = lines.line(containing: tv.selectedRange().location)
        let origin = tv.textContainerOrigin
        let font = Theme.Fonts.gutter
        let right = bounds.maxX - 9
        // Every line uses the same font, so the baseline is the same distance below the top of its fragment.
        let baseline = ceil(Theme.Fonts.editor.ascender)

        func draw(line: Int, fragment rect: NSRect) {
            let current = line == caretLine
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: current ? EditorTheme.Colors.gutterCurrentText : EditorTheme.Colors.gutterText,
            ]
            let s = String(line + 1) as NSString
            let size = s.size(withAttributes: attrs)
            let y = convert(NSPoint(x: 0, y: rect.minY + origin.y + baseline), from: tv).y - font.ascender
            s.draw(at: NSPoint(x: right - size.width, y: y), withAttributes: attrs)
        }

        if storage.length > 0 {
            let visible = tv.visibleRect
            let glyphs = lm.glyphRange(forBoundingRect: visible, in: tc)
            lm.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, glyphRange, _ in
                let chars = lm.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
                let line = self.lines.line(containing: chars.location)
                guard self.lines.starts[line] == chars.location else { return } // wrapped continuation
                draw(line: line, fragment: fragment)
            }
        }
        let extra = lm.extraLineFragmentRect
        if extra.height > 0 || storage.length == 0 {
            let r = extra.height > 0 ? extra : NSRect(x: 0, y: 0, width: 0, height: font.pointSize + 4)
            draw(line: lines.lineCount - 1, fragment: r)
        }

        // Bar beside the numbers for the statement ⌘↩ would run.
        if let range = tv.statementRange, let extent = tv.verticalExtent(of: range) {
            let top = convert(NSPoint(x: 0, y: extent.top), from: tv).y
            let bottom = convert(NSPoint(x: 0, y: extent.bottom), from: tv).y
            EditorTheme.Colors.statementBar.setFill()
            NSBezierPath(roundedRect: NSRect(x: bounds.maxX - 4, y: top + 1, width: 2.5, height: max(2, bottom - top - 2)),
                         xRadius: 1.25, yRadius: 1.25).fill()
        }
    }
}
