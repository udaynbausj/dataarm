import Foundation

/// Turns a widget's SQL and the board's input values into the one statement to send.
///
/// `$name` in the SQL is replaced by a quoted SQL value. The user writes `WHERE country = $country`;
/// if they wrote `'$country'` the whole quoted text is replaced, so the value is never quoted twice.
/// A `$` inside a string, a comment or a backtick name is left alone.
public enum WidgetQuery {
    public static let readOnlyMessage = "Widgets can only run statements that read data."

    /// Names used as `$name` in the SQL (outside strings, comments and backticks), in order of appearance.
    public static func placeholders(in sql: String) -> [String] {
        var seen: [String] = []
        for p in scan(sql) where !seen.contains(p.name) { seen.append(p.name) }
        return seen
    }

    /// The statement to run.
    /// - Parameters:
    ///   - values: input values by name. A missing name uses the input's default.
    ///   - timeLimit: when set and the statement is a plain SELECT, adds a server-side time limit hint.
    public static func build(sql: String, inputs: [BoardInput], values: [String: String],
                             timeLimit: Duration? = nil) throws -> String {
        let found = scan(sql)
        var out = ""
        var cursor = sql.startIndex
        let units = Array(sql.utf16)
        func index(_ offset: Int) -> String.Index { String.Index(utf16Offset: offset, in: sql) }
        _ = units
        for p in found {
            guard let input = inputs.first(where: { $0.name == p.name }) else {
                throw DataArmError.invalid("This widget uses $\(p.name), but the board has no input with that name.")
            }
            let value = values[p.name] ?? input.defaultValue
            if case .choice(let options) = input.kind, !options.contains(value) {
                throw DataArmError.invalid("\"\(value)\" is not one of the choices for $\(p.name).")
            }
            let start = index(p.range.location), end = index(p.range.location + p.range.length)
            out += sql[cursor..<start]
            out += literal(value)
            cursor = end
        }
        out += sql[cursor...]

        let statements = StatementSplitter.split(out)
        guard statements.count == 1, let only = statements.first else {
            throw DataArmError.invalid(statements.isEmpty ? "This widget has no SQL." : "A widget runs one statement.")
        }
        guard StatementCheck.isReadOnly(only.text) else { throw DataArmError.invalid(readOnlyMessage) }
        var statement = only.text
        if let timeLimit { statement = addTimeLimit(statement, timeLimit) }
        return statement
    }

    /// A number written bare (so `LIMIT $n` works), anything else as a quoted string.
    static func literal(_ value: String) -> String {
        isSimpleNumber(value) ? value : SQLQuote.string(value)
    }

    /// `-?(0|[1-9][0-9]*)(.[0-9]+)?`, at most 18 digits. Leading zeros stay text (`007` is an ID, not 7).
    static func isSimpleNumber(_ s: String) -> Bool {
        let u = Array(s.utf8)
        var i = 0
        if i < u.count, u[i] == 0x2D { i += 1 }
        let intStart = i
        while i < u.count, u[i] >= 0x30, u[i] <= 0x39 { i += 1 }
        let intLen = i - intStart
        guard intLen > 0, intLen <= 18 else { return false }
        if intLen > 1 && u[intStart] == 0x30 { return false }
        if i < u.count, u[i] == 0x2E {
            i += 1
            let f = i
            while i < u.count, u[i] >= 0x30, u[i] <= 0x39 { i += 1 }
            if i == f || i - f > 18 { return false }
        }
        return i == u.count
    }

    // MARK: Time limit

    /// `SELECT /*+ MAX_EXECUTION_TIME(5000) */ ...`. Only for a statement that starts with SELECT and has no
    /// hint yet; anything else is returned unchanged (the runner's cancel still enforces the limit).
    static func addTimeLimit(_ statement: String, _ limit: Duration) -> String {
        let units = Array(statement.utf16)
        let tokens = SQLTokenizer.tokenize(utf16: units)
        guard let first = tokens.first, first.kind == .keyword || first.kind == .identifier else { return statement }
        let text = String(decoding: units[first.range.location..<(first.range.location + first.range.length)], as: UTF16.self)
        guard text.uppercased() == "SELECT" else { return statement }
        if tokens.count > 1, tokens[1].kind == .comment, tokens[1].range.length >= 3,
           units[tokens[1].range.location + 2] == 0x2B { return statement }
        let ms = max(1, Int(limit.components.seconds) * 1000 + Int(limit.components.attoseconds / 1_000_000_000_000_000))
        let cut = String.Index(utf16Offset: first.range.location + first.range.length, in: statement)
        return String(statement[..<cut]) + " /*+ MAX_EXECUTION_TIME(\(ms)) */" + String(statement[cut...])
    }

    // MARK: Scanning

    struct Found {
        var name: String
        /// UTF-16 range to replace: the bare token, or the whole quoted string.
        var range: NSRange
    }

    static func scan(_ sql: String) -> [Found] {
        let units = Array(sql.utf16)
        var out: [Found] = []
        for t in SQLTokenizer.tokenize(utf16: units) {
            let text = String(decoding: units[t.range.location..<(t.range.location + t.range.length)], as: UTF16.self)
            switch t.kind {
            case .identifier:
                if let name = placeholderName(text) { out.append(Found(name: name, range: t.range)) }
            case .string:
                // '$name' or "$name": the quotes belong to the placeholder.
                guard text.count >= 3, let q = text.first, q == "'" || q == "\"", text.last == q else { continue }
                if let name = placeholderName(String(text.dropFirst().dropLast())) {
                    out.append(Found(name: name, range: t.range))
                }
            default: break
            }
        }
        return out
    }

    /// `$name` where name is letters, digits and `_`, not starting with a digit.
    private static func placeholderName(_ text: String) -> String? {
        guard text.hasPrefix("$"), text.count > 1 else { return nil }
        let name = text.dropFirst()
        guard let first = name.unicodeScalars.first, first == "_" || (first.isASCII && CharacterSet.letters.contains(first))
        else { return nil }
        for s in name.unicodeScalars where !(s == "_" || (s.isASCII && CharacterSet.alphanumerics.contains(s))) { return nil }
        return String(name)
    }
}
