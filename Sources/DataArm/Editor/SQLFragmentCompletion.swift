import Foundation
import DataArmCore

/// Completion for a piece of SQL about one known table: the WHERE condition or the ORDER BY list of a table
/// tab. There is no FROM clause to read, so the owner hands over the table's columns.
struct FragmentColumn: Hashable, Sendable {
    var name: String
    /// As shown in the list, e.g. `varchar(255)`.
    var type: String
    var kind: ColumnKind
    var isPrimaryKey = false
    /// ENUM and SET members.
    var allowedValues: [String] = []

    /// Columns whose values are 0 or 1: BOOLEAN, which MySQL reports as TINYINT(1).
    var isBooleanLike: Bool {
        kind == .boolean || type.lowercased().hasPrefix("tinyint(1)") || type.lowercased() == "bool"
            || type.lowercased() == "boolean"
    }
}

enum FragmentClause: Sendable {
    case whereCondition, orderBy
}

/// Where the caret is inside the fragment, and what may come next.
struct FragmentAnalysis: Sendable {
    enum Position: Equatable, Sendable {
        /// A column, a function, NOT or `(`: the start of a condition, or of an ORDER BY item.
        case operand
        /// After a column in WHERE: a comparison.
        case comparison(column: String)
        /// After `col =` (or IN, LIKE, ...): a value of that column.
        case value(column: String)
        /// After `IS` / `IS NOT`.
        case afterIs(not: Bool)
        /// After a whole condition: AND / OR.
        case connective
        /// After a column in ORDER BY: ASC / DESC / `,`.
        case direction
        /// After ASC / DESC: `,`.
        case nextItem
    }

    var position = Position.operand
    /// The word typed so far (for a value: the text so far, with its opening quote).
    var prefix = ""
    /// UTF-16 units before the caret that a suggestion replaces.
    var replaceLength = 0
    /// Inside a comment or a closed string: nothing to suggest.
    var inLiteral = false
    /// ORDER BY columns already listed (lower-cased), so they go to the end of the list.
    var usedColumns: Set<String> = []
}

extension SQLCompletionEngine {
    static let comparisonOperators = ["=", "!=", "<", ">", "<=", ">=", "IN", "NOT IN", "LIKE", "BETWEEN",
                                      "IS NULL", "IS NOT NULL"]
    /// The functions people reach for in a filter, shown before the long list.
    static let filterFunctions = ["NOW", "CURDATE", "DATE", "LOWER", "UPPER", "LENGTH", "TRIM", "CONCAT", "COALESCE",
                                  "IFNULL", "YEAR", "MONTH", "DATE_SUB", "DATE_ADD", "JSON_EXTRACT"]

    /// `caret` is a UTF-16 offset in `text`.
    static func analyzeFragment(_ text: String, caret: Int, clause: FragmentClause,
                                columns: [FragmentColumn]) -> FragmentAnalysis {
        let ns = text as NSString
        let tokens = SQLTokenizer.tokenize(text)
        var result = FragmentAnalysis()
        let names = Dictionary(columns.map { ($0.name.lowercased(), $0.name) }, uniquingKeysWith: { a, _ in a })

        func raw(_ t: SQLToken) -> String { ns.substring(with: t.range) }
        func end(_ t: SQLToken) -> Int { t.range.location + t.range.length }
        func word(_ t: SQLToken) -> String { raw(t).uppercased() }
        func columnName(_ t: SQLToken) -> String? {
            switch t.kind {
            case .identifier, .keyword, .function: return names[raw(t).lowercased()]
            case .quotedIdentifier:
                var s = raw(t)
                if s.hasPrefix("`") { s.removeFirst() }
                if s.hasSuffix("`") { s.removeLast() }
                return names[s.replacingOccurrences(of: "``", with: "`").lowercased()]
            default: return nil
            }
        }
        func isPunct(_ t: SQLToken, _ c: String) -> Bool { (t.kind == .punctuation || t.kind == .operator) && raw(t) == c }

        // The token the caret is in or touches.
        var prefixIndex: Int?
        for (i, t) in tokens.enumerated() {
            if caret <= t.range.location { break }
            let stop = end(t)
            switch t.kind {
            case .keyword, .function, .identifier:
                if caret <= stop { prefixIndex = i }
            case .quotedIdentifier:
                let s = raw(t)
                if caret < stop || !(s.count >= 2 && s.hasSuffix("`")) { prefixIndex = i }
            case .number:
                if caret <= stop { prefixIndex = i }
            case .string:
                let s = raw(t)
                let closed = s.count >= 2 && s.last == s.first
                if caret < stop { result.inLiteral = true }
                if !closed, caret == stop { prefixIndex = i }
            case .comment:
                if caret <= stop { result.inLiteral = true }
            default:
                break
            }
            if prefixIndex != nil || result.inLiteral { break }
        }
        if result.inLiteral { return result }
        let beforeCount: Int
        if let p = prefixIndex {
            let t = tokens[p]
            result.replaceLength = caret - t.range.location
            var s = ns.substring(with: NSRange(location: t.range.location, length: result.replaceLength))
            if t.kind == .quotedIdentifier, s.hasPrefix("`") { s.removeFirst() }
            result.prefix = s
            beforeCount = p
        } else {
            beforeCount = tokens.prefix { end($0) <= caret }.count
        }
        let before = tokens[0..<beforeCount].filter { $0.kind != .comment }

        if clause == .orderBy {
            // Columns already in the list: every column token that starts an item.
            var atItemStart = true
            for t in before {
                if isPunct(t, ",") { atItemStart = true; continue }
                if atItemStart, let name = columnName(t) { result.usedColumns.insert(name.lowercased()) }
                atItemStart = false
            }
            guard let last = before.last, !isPunct(last, ",") else { result.position = .operand; return result }
            if ["ASC", "DESC"].contains(word(last)) { result.position = .nextItem }
            else if columnName(last) != nil || isPunct(last, ")") { result.position = .direction }
            else { result.position = .operand }
            return result
        }

        // WHERE. Look back from the caret for the pattern that decides what comes next.
        guard let last = before.last else {
            result.position = .operand
            return result
        }
        let lastWord = last.kind == .keyword || last.kind == .identifier || last.kind == .function ? word(last) : ""
        let comparisons: Set<String> = ["=", "!=", "<>", "<", ">", "<=", ">=", "<=>"]
        let valueWords: Set<String> = ["LIKE", "IN", "BETWEEN", "REGEXP", "RLIKE"]

        /// The column a value at the end of `before` belongs to: `col op`, `col NOT? IN ( v, `, `col BETWEEN v AND`.
        func valueColumn() -> String? {
            var i = before.count - 1
            // Inside an IN list: skip back over `v ,` pairs and the opening bracket.
            if isPunct(before[i], ",") || isPunct(before[i], "(") {
                var j = i
                while j >= 0, !isPunct(before[j], "(") {
                    if isPunct(before[j], ")") { return nil }
                    j -= 1
                }
                guard j >= 1, word(before[j - 1]) == "IN" else { return nil }
                i = j - 1
            } else if lastWord == "AND", i >= 2, word(before[i - 2]) == "BETWEEN" {
                i -= 2
            }
            let op = before[i]
            let opText = raw(op).uppercased()
            guard comparisons.contains(opText) || valueWords.contains(opText) else { return nil }
            var c = i - 1
            if c >= 0, word(before[c]) == "NOT" { c -= 1 }
            return c >= 0 ? columnName(before[c]) : nil
        }

        if let column = valueColumn() {
            result.position = .value(column: column)
            return result
        }
        if lastWord == "IS" { result.position = .afterIs(not: false); return result }
        if lastWord == "NOT", before.count >= 2, word(before[before.count - 2]) == "IS" {
            result.position = .afterIs(not: true)
            return result
        }
        if ["AND", "OR", "NOT", "XOR"].contains(lastWord) || isPunct(last, "(") || comparisons.contains(raw(last)) {
            result.position = .operand
            return result
        }
        if let column = columnName(last) {
            // `name` alone, or `a.b`: a comparison follows.
            result.position = .comparison(column: column)
            return result
        }
        result.position = .connective
        return result
    }

    /// Suggestions for an analysed fragment. `values` are the known values for a `.value` position
    /// (quoted for SQL already); nil means none are known yet.
    static func suggestFragment(_ a: FragmentAnalysis, clause: FragmentClause, columns: [FragmentColumn],
                                values: [String]?, limit: Int = 200) -> [CompletionItem] {
        if a.inLiteral { return [] }
        var pool: [(item: CompletionItem, group: Int, loose: Bool)] = []
        func add(_ item: CompletionItem, _ group: Int, loose: Bool = false) { pool.append((item, group, loose)) }
        func keyword(_ w: String, _ group: Int) { add(CompletionItem(kind: .keyword, title: w, insertText: w, detail: ""), group) }
        func addColumns(group: Int, usedGroup: Int? = nil) {
            for c in columns {
                let used = a.usedColumns.contains(c.name.lowercased())
                add(CompletionItem(kind: c.isPrimaryKey ? .key : .column, title: c.name, insertText: quoted(c.name),
                                   detail: c.type), used ? (usedGroup ?? group) : group, loose: true)
            }
        }
        func addFunctions(group: Int) {
            for f in filterFunctions {
                add(CompletionItem(kind: .function, title: f + "()", insertText: f + "()", detail: "function", caretBack: 1), group)
            }
            if !a.prefix.isEmpty {
                for f in functionNames where !filterFunctions.contains(f) {
                    add(CompletionItem(kind: .function, title: f + "()", insertText: f + "()", detail: "function", caretBack: 1),
                        group + 1)
                }
            }
        }

        switch (clause, a.position) {
        case (.orderBy, .operand):
            addColumns(group: 0, usedGroup: 1)
            addFunctions(group: 2)
        case (.orderBy, .direction):
            keyword("ASC", 0); keyword("DESC", 0); keyword(",", 1)
        case (.orderBy, _):
            keyword(",", 0)
        case (_, .operand):
            addColumns(group: 0)
            keyword("NOT", 1); keyword("(", 1)
            addFunctions(group: 2)
        case (_, .comparison):
            for op in comparisonOperators { keyword(op, 0) }
            keyword("AND", 1); keyword("OR", 1)
        case (_, .value(let name)):
            for v in values ?? [] { add(CompletionItem(kind: .value, title: v, insertText: v, detail: ""), 0) }
            if let column = columns.first(where: { $0.name == name }), column.kind.isTemporal, values?.isEmpty ?? true {
                for f in ["NOW", "CURDATE"] {
                    add(CompletionItem(kind: .function, title: f + "()", insertText: f + "()", detail: "function"), 1)
                }
            }
            if a.prefix.first != "'" { addColumns(group: 2); if !a.prefix.isEmpty { addFunctions(group: 3) } }
        case (_, .afterIs(let not)):
            keyword("NULL", 0)
            if !not { keyword("NOT NULL", 0) }
            keyword("TRUE", 1); keyword("FALSE", 1)
        case (_, .connective):
            keyword("AND", 0); keyword("OR", 0)
        case (_, .direction), (_, .nextItem):
            break
        }

        // Keep the owner's order inside each group: columns in table order, operators as listed.
        let query = FuzzyMatcher.Query(a.prefix)
        var scored: [(item: CompletionItem, tier: Int, group: Int, index: Int)] = []
        var seen = Set<String>()
        for (index, entry) in pool.enumerated() {
            guard let tier = query.tier(of: entry.item.title, allowSubsequence: entry.loose) else { continue }
            guard seen.insert("\(entry.item.kind.rawValue)|\(entry.item.title)").inserted else { continue }
            scored.append((entry.item, tier, entry.group, index))
        }
        scored.sort { ($0.tier, $0.group, $0.index) < ($1.tier, $1.group, $1.index) }
        return scored.prefix(limit).map(\.item)
    }
}

private extension ColumnKind {
    var isTemporal: Bool {
        switch self {
        case .date, .datetime, .time: return true
        default: return false
        }
    }
}
