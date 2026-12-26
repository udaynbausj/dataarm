import AppKit
import DataArmCore

/// `--selftest`: checks the completion logic against the fake schema. Prints one line per failure.
@MainActor
enum EditorSelfTest {
    static func run() -> Bool {
        let source = FakeSchema()
        var failures = 0
        var total = 0

        /// `|` marks the caret.
        func titles(_ marked: String, forced: Bool = false) -> [String] {
            let caret = (marked as NSString).range(of: "|").location
            let text = marked.replacingOccurrences(of: "|", with: "")
            let a = SQLCompletionEngine.analyze(text, caret: caret)
            return SQLCompletionEngine.suggest(a, source: source, forced: forced).map(\.title)
        }
        func check(_ name: String, _ ok: Bool, _ got: @autoclosure () -> String = "") {
            total += 1
            if !ok { failures += 1; print("FAIL \(name) \(got())") }
        }
        func firstIs(_ marked: String, _ expected: String) {
            let t = titles(marked)
            check("first of '\(marked)'", t.first == expected, "got \(t.prefix(5))")
        }
        func contains(_ marked: String, _ expected: String) {
            let t = titles(marked)
            check("'\(marked)' has \(expected)", t.contains(expected), "got \(t.prefix(8))")
        }
        func lacks(_ marked: String, _ unexpected: String) {
            let t = titles(marked)
            check("'\(marked)' lacks \(unexpected)", !t.contains(unexpected), "got \(t.prefix(8))")
        }

        // Tables after FROM / JOIN / UPDATE / INTO.
        firstIs("SELECT * FROM cust|", "customers")
        contains("SELECT * FROM |", "orders")
        contains("SELECT * FROM |", "v_daily_sales")
        firstIs("SELECT * FROM orders o JOIN pay|", "payments")
        firstIs("UPDATE ord|", "orders")
        firstIs("INSERT INTO rev|", "reviews")
        contains("SELECT * FROM orders, |", "customers")
        contains("USE |", "analytics")
        lacks("USE |", "orders")
        // db. gives that database's tables; alias. and table. give columns.
        contains("SELECT * FROM analytics.|", "events")
        lacks("SELECT * FROM analytics.|", "orders")
        firstIs("SELECT o.cu| FROM orders o", "customer_id")
        contains("SELECT o.| FROM orders AS o", "total")
        lacks("SELECT o.| FROM orders AS o JOIN customers c ON 1", "name")
        contains("SELECT c.| FROM orders o JOIN customers c ON 1", "email")
        contains("SELECT orders.| FROM orders", "status")
        contains("SELECT shop.orders.| FROM orders", "created_at")
        check("unknown qualifier", titles("SELECT x.| FROM customers").isEmpty)
        // Columns of the statement's tables come first, in any clause.
        contains("SELECT | FROM customers", "id")
        firstIs("SELECT em| FROM customers", "email")
        firstIs("SELECT * FROM customers WHERE cou|", "country")
        firstIs("SELECT * FROM customers ORDER BY cr|", "created_at")
        contains("SELECT | FROM customers", "COUNT")
        contains("SELECT | FROM customers", "DISTINCT")
        firstIs("UPDATE orders SET sta|", "status")
        firstIs("INSERT INTO orders (cust|", "customer_id")
        // After a table name only keywords make sense.
        firstIs("SELECT * FROM customers WH|", "WHERE")
        lacks("SELECT * FROM customers |", "email")
        firstIs("SELECT * FROM customers LEFT |", "JOIN")
        // Keywords, ranking, fuzzy.
        firstIs("sel|", "SELECT")
        firstIs("SELECT * FROM orders GR|", "GROUP")
        firstIs("SELECT * FROM orders o WHERE o.cid|", "customer_id") // not a prefix: word-start
        contains("SELECT * FROM |ord", "audit_log") // only the text before the caret counts: no prefix
        let t = titles("SELECT * FROM order_|")
        check("prefix beats subsequence", t.prefix(3).allSatisfy { $0.hasPrefix("order_") }, "got \(t.prefix(5))")
        // No suggestions inside strings, comments, numbers.
        check("string", titles("SELECT 'abc|'").isEmpty)
        check("comment", titles("SELECT 1 -- ord|").isEmpty)
        check("block comment", titles("SELECT /* or| */ 1").isEmpty)
        check("number", titles("SELECT 12|").isEmpty)
        check("variable", titles("SELECT @cut|").isEmpty)
        // Backticks only when needed.
        check("plain name", SQLCompletionEngine.quoted("orders") == "orders")
        check("space", SQLCompletionEngine.quoted("order details") == "`order details`")
        check("reserved", SQLCompletionEngine.quoted("order") == "`order`")
        check("not reserved", SQLCompletionEngine.quoted("status") == "status")
        check("digit first", SQLCompletionEngine.quoted("2024_sales") == "`2024_sales`")
        check("backtick inside", SQLCompletionEngine.quoted("a`b") == "`a``b`")
        let a = SQLCompletionEngine.analyze("SELECT * FROM `ord", caret: 18)
        check("typed backtick counts", a.replaceLength == 4 && a.prefix == "ord", "\(a.replaceLength) \(a.prefix)")
        let detail = SQLCompletionEngine.suggest(SQLCompletionEngine.analyze("SELECT * FROM ord", caret: 17), source: source, forced: false)
        check("table with space is quoted", detail.first(where: { $0.title == "order details" })?.insertText == "`order details`")
        // Matcher tiers.
        let q = FuzzyMatcher.Query("id")
        check("tier prefix", q.tier(of: "id_card", allowSubsequence: false) == 0)
        check("tier word start", q.tier(of: "customer_id", allowSubsequence: false) == 1)
        check("tier subsequence", FuzzyMatcher.Query("cmr").tier(of: "customer", allowSubsequence: true) == 2)
        check("keywords skip subsequence", FuzzyMatcher.Query("cmr").tier(of: "customer", allowSubsequence: false) == nil)

        // Typing helpers, on a real (off screen) editor.
        let editor = SQLEditorView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        let window = NSWindow(contentRect: editor.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = editor
        let tv = editor.textView
        func type(_ s: String) { for c in s { tv.insertText(String(c), replacementRange: NSRange(location: NSNotFound, length: 0)) } }
        func reset(_ text: String, caret: Int? = nil) {
            editor.text = text
            tv.setSelectedRange(NSRange(location: caret ?? (text as NSString).length, length: 0))
        }
        reset(""); type("(")
        check("auto-close bracket", editor.text == "()" && tv.selectedRange().location == 1, editor.text)
        type(")")
        check("type over closing bracket", editor.text == "()" && tv.selectedRange().location == 2, editor.text)
        reset(""); type("x = '")
        check("auto-close quote", editor.text == "x = ''", editor.text)
        type("a'")
        check("type over closing quote", editor.text == "x = 'a'" && tv.selectedRange().location == 7, editor.text)
        reset(""); type("don't")
        check("no pair after a letter", editor.text == "don't", editor.text)
        reset(""); type("(")
        tv.deleteBackward(nil)
        check("backspace removes the pair", editor.text == "", editor.text)
        reset("  SELECT (")
        tv.insertNewline(nil)
        check("return keeps indent and adds one level after (", editor.text == "  SELECT (\n      ", editor.text.debugDescription)
        reset("ab")
        tv.insertTab(nil)
        check("tab goes to the next 4-column stop", editor.text == "ab  ", editor.text.debugDescription)
        reset("SELECT 1;\n  SELECT 2;", caret: 3)
        tv.setSelectedRange(NSRange(location: 0, length: (editor.text as NSString).length))
        tv.toggleLineComment()
        check("comment two lines", editor.text == "-- SELECT 1;\n  -- SELECT 2;" || editor.text == "-- SELECT 1;\n--   SELECT 2;", editor.text.debugDescription)
        tv.toggleLineComment()
        check("uncomment restores", editor.text == "SELECT 1;\n  SELECT 2;", editor.text.debugDescription)
        tv.undoManager?.undo()
        tv.undoManager?.undo()
        check("undo goes back to the original", editor.text == "SELECT 1;\n  SELECT 2;", editor.text.debugDescription)
        tv.toggleLineComment()
        tv.undoManager?.undo()
        check("undo of a comment", editor.text == "SELECT 1;\n  SELECT 2;", editor.text.debugDescription)
        reset("SELECT 1;\nSELECT 2;\nSELECT 3;", caret: 14)
        check("current statement", editor.currentStatement?.text == "SELECT 2", editor.currentStatement?.text ?? "nil")
        check("all statements", editor.allStatements.count == 3)
        editor.markError(in: NSRange(location: 0, length: 6), message: "x")
        editor.markError(in: NSRange(location: 10, length: 6), message: "y")
        check("error mark set", tv.errorMarks.count == 2)
        type("a")
        check("edit clears the edited statement's marks only", tv.errorMarks.map(\.message) == ["x"])

        print(failures == 0 ? "selftest: all \(total) checks passed" : "selftest: \(failures) of \(total) failed")
        return failures == 0
    }
}
