import Foundation

/// A value on the horizontal axis.
public enum ChartX: Hashable, Sendable {
    case category(String)
    case number(Double)
    case date(Date)
}

public enum ChartXKind: Sendable { case category, number, date }

public struct ChartPoint: Hashable, Sendable {
    public var x: ChartX
    public var y: Double
}

public struct ChartSeries: Hashable, Sendable {
    public var name: String
    public var points: [ChartPoint]
}

public struct PieSlice: Hashable, Sendable {
    public var label: String
    public var value: Double
    /// 0...1
    public var fraction: Double
    public var isOther: Bool
}

/// A result shaped for drawing. Nothing here knows about views.
public struct ChartData: Sendable {
    public var kind: WidgetKind
    public var xKind: ChartXKind
    public var series: [ChartSeries]
    public var slices: [PieSlice]
    /// Cells that were not numbers (and not NULL) and so were left out.
    public var skippedCells: Int

    public var isEmpty: Bool { kind == .pie ? slices.isEmpty : series.allSatisfy { $0.points.isEmpty } }

    /// More than this many pie slices are folded: the biggest keep their own slice, the rest become "Other".
    public static let maxPieSlices = 8

    public static func make(kind: WidgetKind, columns: [ResultColumn], rows: [Row],
                            mapping: WidgetMapping) throws -> ChartData {
        func column(_ name: String?, _ what: String) throws -> Int {
            guard let name, !name.isEmpty else { throw DataArmError.invalid("Choose a column for \(what).") }
            guard let i = columns.firstIndex(where: { $0.name == name }) else {
                throw DataArmError.invalid("The result has no column \"\(name)\".")
            }
            return i
        }
        switch kind {
        case .pie:
            let li = try column(mapping.label, "the slice names")
            let vi = try column(mapping.value, "the slice sizes")
            return pie(rows: rows, label: li, value: vi)
        case .bar, .line:
            let xi = try column(mapping.x, "the x axis")
            guard !mapping.y.isEmpty else { throw DataArmError.invalid("Choose at least one column for the y axis.") }
            let yis = try mapping.y.map { try column($0, "the y axis") }
            return cartesian(kind: kind, columns: columns, rows: rows, x: xi, ys: yis)
        default:
            throw DataArmError.invalid("Only bar, line and pie widgets draw charts.")
        }
    }

    private static func cartesian(kind: WidgetKind, columns: [ResultColumn], rows: [Row], x: Int, ys: [Int]) -> ChartData {
        let xKind: ChartXKind
        switch columns[x].kind {
        case .date, .datetime: xKind = .date
        case .integer, .decimal, .float, .year: xKind = kind == .bar ? .category : .number
        default: xKind = .category
        }
        var series = ys.map { ChartSeries(name: columns[$0].name, points: []) }
        var skipped = 0
        for row in rows {
            guard x < row.count, let xs = text(row[x]) else { continue }
            let xv: ChartX
            switch xKind {
            case .date:
                guard let d = parseDate(xs) else { skipped += 1; continue }
                xv = .date(d)
            case .number:
                guard let n = Double(xs) else { skipped += 1; continue }
                xv = .number(n)
            case .category:
                xv = .category(xs)
            }
            for (k, yi) in ys.enumerated() {
                guard yi < row.count, let ys = text(row[yi]) else { continue }
                guard let y = number(ys) else { skipped += 1; continue }
                series[k].points.append(ChartPoint(x: xv, y: y))
            }
        }
        return ChartData(kind: kind, xKind: xKind, series: series, slices: [], skippedCells: skipped)
    }

    private static func pie(rows: [Row], label: Int, value: Int) -> ChartData {
        var items: [(String, Double)] = []
        var skipped = 0
        for row in rows {
            guard label < row.count, value < row.count else { continue }
            guard let vs = text(row[value]) else { continue }
            guard let v = number(vs) else { skipped += 1; continue }
            // Zero and negative sizes cannot be drawn as a slice.
            guard v > 0 else { continue }
            items.append((text(row[label]) ?? "NULL", v))
        }
        let total = items.reduce(0) { $0 + $1.1 }
        guard total > 0 else { return ChartData(kind: .pie, xKind: .category, series: [], slices: [], skippedCells: skipped) }
        var sorted = items.sorted { $0.1 > $1.1 }
        var slices: [PieSlice] = []
        if sorted.count > maxPieSlices {
            let keep = maxPieSlices - 1
            let rest = sorted[keep...].reduce(0) { $0 + $1.1 }
            sorted = Array(sorted[..<keep])
            slices = sorted.map { PieSlice(label: $0.0, value: $0.1, fraction: $0.1 / total, isOther: false) }
            slices.append(PieSlice(label: "Other", value: rest, fraction: rest / total, isOther: true))
        } else {
            slices = sorted.map { PieSlice(label: $0.0, value: $0.1, fraction: $0.1 / total, isOther: false) }
        }
        return ChartData(kind: .pie, xKind: .category, series: [], slices: slices, skippedCells: skipped)
    }

    // MARK: Parsing

    private static func text(_ cell: CellValue) -> String? {
        switch cell {
        case .null: return nil
        case .text(let s): return s
        case .bytes(let d): return String(decoding: d, as: UTF8.self)
        }
    }

    /// Accepts what a person means by a number: spaces around it and thousands commas are fine.
    public static func number(_ s: String) -> Double? {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return nil }
        if let d = Double(t), d.isFinite { return d }
        let noCommas = t.replacingOccurrences(of: ",", with: "")
        if noCommas != t, let d = Double(noCommas), d.isFinite { return d }
        return nil
    }

    /// `2025-03-01`, `2025-03-01 14:05:09`, with optional `.ffffff` or `T`. Read as UTC so a chart does not
    /// move with the Mac's time zone.
    public static func parseDate(_ s: String) -> Date? {
        let u = Array(s.utf8)
        func digits(_ from: Int, _ n: Int) -> Int? {
            guard from + n <= u.count else { return nil }
            var v = 0
            for i in from..<(from + n) {
                guard u[i] >= 0x30, u[i] <= 0x39 else { return nil }
                v = v * 10 + Int(u[i] - 0x30)
            }
            return v
        }
        guard u.count >= 10, let y = digits(0, 4), u[4] == 0x2D, let mo = digits(5, 2), u[7] == 0x2D,
              let d = digits(8, 2), y > 0, (1...12).contains(mo), (1...31).contains(d) else { return nil }
        var h = 0, mi = 0, sec = 0
        var fraction = 0.0
        if u.count > 10 {
            guard u[10] == 0x20 || u[10] == 0x54, let hh = digits(11, 2), u.count >= 16, u[13] == 0x3A,
                  let mm = digits(14, 2) else { return nil }
            h = hh; mi = mm
            if u.count >= 19, u[16] == 0x3A, let ss = digits(17, 2) { sec = ss }
            if u.count > 20, u[19] == 0x2E {
                let frac = String(decoding: u[20...], as: UTF8.self)
                fraction = Double("0." + frac) ?? 0
            }
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        var comps = DateComponents()
        comps.year = y; comps.month = mo; comps.day = d; comps.hour = h; comps.minute = mi; comps.second = sec
        guard let date = cal.date(from: comps) else { return nil }
        return date.addingTimeInterval(fraction)
    }
}
