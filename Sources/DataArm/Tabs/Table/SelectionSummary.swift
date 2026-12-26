import Foundation
import DataArmCore

/// What the status bar shows for the selected cells.
enum SelectionAggregate: String, CaseIterable, Sendable {
    case sum = "SUM", avg = "AVG", min = "MIN", max = "MAX", count = "COUNT"

    var next: SelectionAggregate {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }

    private static let key = "selectionAggregate"
    /// The choice is remembered across launches.
    static var remembered: SelectionAggregate {
        get { UserDefaults.standard.string(forKey: key).flatMap(SelectionAggregate.init(rawValue:)) ?? .sum }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}

enum SelectionSummary {
    /// Above this many cells the work leaves the main thread.
    static let backgroundThreshold = 50_000

    static func isNumeric(_ kind: ColumnKind) -> Bool { kind == .integer || kind == .decimal || kind == .float }

    /// `numeric` is true only when every selected column is a number column. Otherwise the result is a COUNT.
    /// NULLs are ignored; arithmetic is exact (`Decimal` on the text the server sent).
    static func text(texts: [String], numeric: Bool, mode: SelectionAggregate) -> String {
        guard numeric else { return "COUNT: \(texts.count)" }
        var values: [Decimal] = []
        values.reserveCapacity(texts.count)
        for t in texts {
            if let d = Decimal(string: t.trimmingCharacters(in: .whitespaces), locale: Locale(identifier: "en_US_POSIX")) {
                values.append(d)
            }
        }
        if mode == .count { return "COUNT: \(values.count)" }
        guard let first = values.first else { return "\(mode.rawValue): –" }
        switch mode {
        case .sum: return "SUM: \(format(values.reduce(0, +)))"
        case .avg: return "AVG: \(format(values.reduce(0, +) / Decimal(values.count)))"
        case .min: return "MIN: \(format(values.reduce(first) { Swift.min($0, $1) }))"
        case .max: return "MAX: \(format(values.reduce(first) { Swift.max($0, $1) }))"
        case .count: return "COUNT: \(values.count)"
        }
    }

    /// Plain digits, no grouping, at most 10 decimals, no trailing zeros.
    static func format(_ d: Decimal) -> String {
        var input = d, rounded = Decimal()
        NSDecimalRound(&rounded, &input, 10, .plain)
        return NSDecimalNumber(decimal: rounded).stringValue
    }

    /// Reads the cells of `rows` x `columns` (data indices) and builds the status text.
    /// Safe to call off the main thread: it only touches its arguments.
    static func summarize(rows: [Row], range: ClosedRange<Int>, columns: [Int], kinds: [ColumnKind],
                          mode: SelectionAggregate) -> String {
        let numeric = columns.allSatisfy { kinds.indices.contains($0) && isNumeric(kinds[$0]) }
        var texts: [String] = []
        for r in range where rows.indices.contains(r) {
            for c in columns where rows[r].indices.contains(c) {
                switch rows[r][c] {
                case .null: continue
                case .text(let s): texts.append(s)
                case .bytes(let d): texts.append(String(d.count)) // counted, never summed (numeric is false for binary)
                }
            }
        }
        return text(texts: texts, numeric: numeric, mode: mode)
    }
}
