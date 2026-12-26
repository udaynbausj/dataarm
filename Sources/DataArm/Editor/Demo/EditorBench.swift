import AppKit
import DataArmCore

/// `--bench`: opens the 1 MB script, types in the middle of it, scrolls through it, prints the numbers.
@MainActor
struct EditorBench {
    let editor: SQLEditorView
    let window: NSWindow

    /// Waits without blocking the main queue, so background results and timers can land.
    private func spin(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
    private func now() -> Double { CFAbsoluteTimeGetCurrent() * 1000 }

    private func stats(_ values: [Double]) -> String {
        let s = values.sorted()
        guard !s.isEmpty else { return "n/a" }
        func p(_ q: Double) -> Double { s[min(s.count - 1, Int(Double(s.count) * q))] }
        return String(format: "p50 %.2f  p95 %.2f  max %.2f", p(0.5), p(0.95), s.last!)
    }

    func run() async {
        let script = ScriptFactory.big()
        let nsScript = script as NSString
        print("script: \(nsScript.length) UTF-16 units, \(script.utf8.count) bytes")

        let t0 = now()
        editor.text = script
        let tSet = now()
        window.displayIfNeeded()
        let tPaint = now()
        var waited = 0.0
        while !editor.highlighter.isClean && waited < 5 { await spin(0.01); waited += 0.01 }
        let tClean = now()
        let lineCount = editor.textView.textStorage.map { _ in script.reduce(0) { $1 == "\n" ? $0 + 1 : $0 } + 1 } ?? 0
        print(String(format: "open: setText %.1f ms, first paint %.1f ms, fully highlighted + statements %.1f ms after set (%d lines)",
                     tSet - t0, tPaint - tSet, tClean - t0, lineCount))
        print(String(format: "background pass (tokenize + split): %.1f ms, statements: %d, tokens: %d",
                     editor.highlighter.lastFullPassMillis, editor.highlighter.statements.count, editor.highlighter.tokens.count))

        // Type in the middle.
        let mid = nsScript.lineRange(for: NSRange(location: nsScript.length / 2, length: 0)).location
        editor.selectedRange = NSRange(location: mid, length: 0)
        window.displayIfNeeded()
        await spin(0.3)
        let phrase = "SELECT 'abc', 42 /* note */ FROM orders o WHERE o.id = 1 AND name LIKE `x`; -- done\n"
        var insertMs: [Double] = [], totalMs: [Double] = [], highlightMs: [Double] = []
        for _ in 0..<4 {
            for ch in phrase {
                let a = now()
                editor.textView.insertText(String(ch), replacementRange: NSRange(location: NSNotFound, length: 0))
                let b = now()
                window.displayIfNeeded()
                let c = now()
                insertMs.append(b - a)
                totalMs.append(c - a)
                highlightMs.append(editor.highlighter.lastLocalMicros / 1000)
                await spin(0.012)
            }
        }
        print("typing in the middle (\(totalMs.count) keystrokes, ms):")
        print("  insert + local highlight + hooks: " + stats(insertMs))
        print("  local highlight alone:            " + stats(highlightMs))
        print("  keystroke to pixels (insert + layout + draw): " + stats(totalMs))

        // How long until the whole script is consistent again after typing stops.
        let stop = now()
        waited = 0
        while !editor.highlighter.isClean && waited < 5 { await spin(0.005); waited += 0.005 }
        print(String(format: "after the last key, full re-highlight + statements landed in %.0f ms (background pass %.1f ms)",
                     now() - stop, editor.highlighter.lastFullPassMillis))

        // Exact statement on demand (⌘↩).
        let c0 = now()
        _ = editor.currentStatement
        print(String(format: "currentStatement when statements are fresh: %.2f ms", now() - c0))
        editor.textView.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        let c1 = now()
        _ = editor.currentStatement
        print(String(format: "currentStatement right after an edit (forces a split): %.1f ms", now() - c1))

        // Scroll.
        let clip = editor.scrollView.contentView
        let docHeight = editor.textView.frame.height
        var frames: [Double] = []
        var y: CGFloat = 0
        let step: CGFloat = 520
        while y < min(docHeight - 700, step * 200) {
            let a = now()
            clip.scroll(to: NSPoint(x: 0, y: y))
            editor.scrollView.reflectScrolledClipView(clip)
            window.displayIfNeeded()
            frames.append(now() - a)
            y += step
            await spin(0.002)
        }
        print("scrolling \(frames.count) steps of \(Int(step)) pt, one step = scroll + highlight + draw (ms): " + stats(frames))
        let j0 = now()
        clip.scroll(to: NSPoint(x: 0, y: docHeight * 0.8))
        editor.scrollView.reflectScrolledClipView(clip)
        window.displayIfNeeded()
        print(String(format: "jump to 80%% of the document: %.1f ms", now() - j0))
        fflush(stdout)
        exit(0)
    }
}
