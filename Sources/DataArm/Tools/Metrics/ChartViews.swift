import AppKit
import Charts
import Observation
import DataArmCore
import SwiftUI

/// Colours for charts: the accent colour first, then calm system colours that stay readable in both modes.
enum MetricsPalette {
    static var colors: [NSColor] {
        [.controlAccentColor, .systemTeal, .systemOrange, .systemPurple, .systemGreen, .systemPink, .systemIndigo, .systemBrown]
    }

    static func color(_ index: Int) -> Color { Color(nsColor: colors[index % colors.count]) }
    static var other: Color { Color(nsColor: .tertiaryLabelColor) }
}

/// What the SwiftUI chart shows. The AppKit side sets `data`; the hosted view follows.
@MainActor
@Observable
final class ChartState {
    var data: ChartData?
    var message: String?
    var xTitle = ""
}

/// Hosts one chart. Holds no data of its own: set `state.data`.
@MainActor
final class ChartHostView: NSView {
    let state = ChartState()
    private let host: NSHostingView<ChartContainer>

    override init(frame: NSRect) {
        host = NSHostingView(rootView: ChartContainer(state: state))
        super.init(frame: frame)
        host.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host)
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: topAnchor), host.bottomAnchor.constraint(equalTo: bottomAnchor),
            host.leadingAnchor.constraint(equalTo: leadingAnchor), host.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Shapes the result and shows it, or shows why it cannot.
    func show(kind: WidgetKind, columns: [ResultColumn], rows: [Row], mapping: WidgetMapping) {
        do {
            let data = try ChartData.make(kind: kind, columns: columns, rows: rows, mapping: mapping)
            state.xTitle = mapping.x ?? ""
            state.data = data
            state.message = data.isEmpty ? "No data to draw" : nil
        } catch {
            state.data = nil
            state.message = error.dataArmMessage
        }
    }
}

struct ChartContainer: View {
    var state: ChartState

    var body: some View {
        Group {
            if let message = state.message {
                Text(message).font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let data = state.data {
                switch data.kind {
                case .bar: BarChartView(data: data)
                case .line: LineChartView(data: data)
                case .pie: PieChartView(data: data)
                default: EmptyView()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        .padding(.top, 10)
    }
}

// MARK: - Shared pieces

private enum Format {
    static func short(_ label: String, limit: Int = 14) -> String {
        label.count > limit ? String(label.prefix(limit - 1)) + "…" : label
    }

    /// 1,234 for small numbers; 12K, 1.5M, 3B for big ones. Written out because the system's short form
    /// follows the Mac's region (it prints lakhs as "L"), which reads oddly on an axis.
    static func number(_ v: Double) -> String {
        let a = abs(v)
        func short(_ x: Double, _ suffix: String) -> String {
            let r = (x * 10).rounded() / 10
            return (r == r.rounded() ? String(Int(r)) : String(format: "%.1f", r)) + suffix
        }
        if a >= 1e9 { return short(v / 1e9, "B") }
        if a >= 1e6 { return short(v / 1e6, "M") }
        if a >= 1e4 { return short(v / 1e3, "K") }
        if v == v.rounded() { return v.formatted(.number.grouping(.automatic).precision(.fractionLength(0))) }
        return v.formatted(.number.precision(.fractionLength(0...2)))
    }

    static let utc = TimeZone(identifier: "UTC")!

    static func axisDate(span: TimeInterval) -> Date.FormatStyle {
        var style: Date.FormatStyle
        if span <= 2 * 86_400 { style = .dateTime.hour().minute() }
        else if span <= 70 * 86_400 { style = .dateTime.month(.abbreviated).day() }
        else { style = .dateTime.month(.abbreviated).year(.twoDigits) }
        style.timeZone = utc
        return style
    }

    static func fullDate(_ d: Date, span: TimeInterval) -> String {
        var style: Date.FormatStyle = span <= 2 * 86_400
            ? .dateTime.month(.abbreviated).day().hour().minute()
            : .dateTime.year().month(.abbreviated).day()
        style.timeZone = utc
        return d.formatted(style)
    }

    static func label(_ x: ChartX, span: TimeInterval = 0) -> String {
        switch x {
        case .category(let s): return s
        case .number(let n): return number(n)
        case .date(let d): return fullDate(d, span: span)
        }
    }
}

private struct TooltipRow: Identifiable {
    var id: String { name }
    var name: String
    var value: Double
    var color: Color
}

private struct Tooltip: View {
    var title: String
    var rows: [TooltipRow]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption.weight(.semibold))
            ForEach(rows) { r in
                HStack(spacing: 5) {
                    Circle().fill(r.color).frame(width: 7, height: 7)
                    Text(r.name).font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text(Format.number(r.value)).font(.caption.monospacedDigit())
                }
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .frame(minWidth: 110)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color(nsColor: .separatorColor), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
    }
}

private func legendColors(_ data: ChartData) -> [Color] {
    data.series.indices.map { MetricsPalette.color($0) }
}

// MARK: - Bar

private struct BarChartView: View {
    var data: ChartData
    @State private var hover: String?

    private var categories: [String] {
        var seen: [String] = []
        for s in data.series { for p in s.points { if case .category(let c) = p.x, !seen.contains(c) { seen.append(c) } } }
        return seen
    }

    var body: some View {
        let cats = categories
        let names = data.series.map(\.name)
        Chart {
            ForEach(data.series, id: \.name) { s in
                ForEach(Array(s.points.enumerated()), id: \.offset) { _, p in
                    if case .category(let c) = p.x {
                        BarMark(x: .value("x", c), y: .value(s.name, p.y), width: .ratio(0.7))
                            .foregroundStyle(by: .value("Series", s.name))
                            .position(by: .value("Series", s.name))
                            .cornerRadius(3)
                            .opacity(hover == nil || hover == c ? 1 : 0.55)
                    }
                }
            }
        }
        .chartForegroundStyleScale(domain: names, range: legendColors(data))
        .chartLegend(data.series.count > 1 ? .visible : .hidden)
        .chartXAxis {
            AxisMarks(values: cats) { value in
                AxisTick(stroke: StrokeStyle(lineWidth: 0.5))
                AxisValueLabel(orientation: cats.count > 7 ? .vertical : .horizontal) {
                    if let s = value.as(String.self) { Text(Format.short(s, limit: cats.count > 7 ? 16 : 10)).font(.caption2) }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color(nsColor: .separatorColor))
                AxisValueLabel { if let v = value.as(Double.self) { Text(Format.number(v)).font(.caption2) } }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                let frame = geo[proxy.plotFrame!]
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let p): hover = proxy.value(atX: p.x - frame.minX, as: String.self)
                        case .ended: hover = nil
                        }
                    }
                if let hover, let x = proxy.position(forX: hover) {
                    let rows = data.series.enumerated().compactMap { i, s -> TooltipRow? in
                        guard let p = s.points.first(where: { $0.x == .category(hover) }) else { return nil }
                        return TooltipRow(name: s.name, value: p.y, color: MetricsPalette.color(i))
                    }
                    Tooltip(title: hover, rows: rows)
                        .fixedSize()
                        .position(x: min(max(frame.minX + x, 70), geo.size.width - 70), y: max(frame.minY + 26, 26))
                        .allowsHitTesting(false)
                }
            }
        }
    }
}

// MARK: - Line

private struct LineChartView: View {
    var data: ChartData
    @State private var hoverX: ChartX?

    private var span: TimeInterval {
        var lo = Date.distantFuture, hi = Date.distantPast
        for s in data.series { for p in s.points { if case .date(let d) = p.x { lo = min(lo, d); hi = max(hi, d) } } }
        return hi > lo ? hi.timeIntervalSince(lo) : 0
    }

    private var allX: [ChartX] {
        var set: [ChartX] = []
        var seen = Set<ChartX>()
        for s in data.series { for p in s.points where seen.insert(p.x).inserted { set.append(p.x) } }
        return set
    }

    var body: some View {
        let names = data.series.map(\.name)
        let single = data.series.count == 1
        let manyPoints = (data.series.first?.points.count ?? 0) > 40
        Chart {
            ForEach(Array(data.series.enumerated()), id: \.offset) { i, s in
                ForEach(Array(s.points.enumerated()), id: \.offset) { _, p in
                    switch p.x {
                    case .date(let d):
                        LineMark(x: .value("x", d), y: .value(s.name, p.y), series: .value("Series", s.name))
                            .foregroundStyle(by: .value("Series", s.name)).interpolationMethod(.monotone)
                        if single {
                            AreaMark(x: .value("x", d), y: .value(s.name, p.y))
                                .foregroundStyle(LinearGradient(colors: [MetricsPalette.color(i).opacity(0.22), .clear],
                                                                startPoint: .top, endPoint: .bottom))
                                .interpolationMethod(.monotone)
                        }
                        if !manyPoints {
                            PointMark(x: .value("x", d), y: .value(s.name, p.y))
                                .foregroundStyle(by: .value("Series", s.name)).symbolSize(18)
                        }
                    case .number(let n):
                        LineMark(x: .value("x", n), y: .value(s.name, p.y), series: .value("Series", s.name))
                            .foregroundStyle(by: .value("Series", s.name)).interpolationMethod(.monotone)
                        if !manyPoints {
                            PointMark(x: .value("x", n), y: .value(s.name, p.y))
                                .foregroundStyle(by: .value("Series", s.name)).symbolSize(18)
                        }
                    case .category(let c):
                        LineMark(x: .value("x", c), y: .value(s.name, p.y), series: .value("Series", s.name))
                            .foregroundStyle(by: .value("Series", s.name)).interpolationMethod(.monotone)
                        PointMark(x: .value("x", c), y: .value(s.name, p.y))
                            .foregroundStyle(by: .value("Series", s.name)).symbolSize(18)
                    }
                }
            }
            if let hoverX {
                switch hoverX {
                case .date(let d): RuleMark(x: .value("x", d)).foregroundStyle(Color(nsColor: .tertiaryLabelColor)).lineStyle(StrokeStyle(lineWidth: 1))
                case .number(let n): RuleMark(x: .value("x", n)).foregroundStyle(Color(nsColor: .tertiaryLabelColor)).lineStyle(StrokeStyle(lineWidth: 1))
                case .category(let c): RuleMark(x: .value("x", c)).foregroundStyle(Color(nsColor: .tertiaryLabelColor)).lineStyle(StrokeStyle(lineWidth: 1))
                }
            }
        }
        .chartForegroundStyleScale(domain: names, range: legendColors(data))
        .chartLegend(data.series.count > 1 ? .visible : .hidden)
        .chartXAxis {
            switch data.xKind {
            case .date:
                AxisMarks(values: .automatic(desiredCount: 5)) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color(nsColor: .separatorColor))
                    AxisValueLabel(format: Format.axisDate(span: span), centered: false).font(.caption2)
                }
            default:
                AxisMarks(values: .automatic(desiredCount: 6)) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color(nsColor: .separatorColor))
                    AxisValueLabel { Text(labelFor(value)).font(.caption2) }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color(nsColor: .separatorColor))
                AxisValueLabel { if let v = value.as(Double.self) { Text(Format.number(v)).font(.caption2) } }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                let frame = geo[proxy.plotFrame!]
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let p): hoverX = nearest(proxy: proxy, x: p.x - frame.minX)
                        case .ended: hoverX = nil
                        }
                    }
                if let hoverX, let px = position(proxy, hoverX) {
                    let rows = data.series.enumerated().compactMap { i, s -> TooltipRow? in
                        guard let p = s.points.first(where: { $0.x == hoverX }) else { return nil }
                        return TooltipRow(name: s.name, value: p.y, color: MetricsPalette.color(i))
                    }
                    Tooltip(title: Format.label(hoverX, span: span), rows: rows)
                        .fixedSize()
                        .position(x: min(max(frame.minX + px, 75), geo.size.width - 75), y: max(frame.minY + 28, 28))
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private func labelFor(_ value: AxisValue) -> String {
        if let n = value.as(Double.self) { return Format.number(n) }
        if let s = value.as(String.self) { return Format.short(s) }
        return ""
    }

    private func position(_ proxy: ChartProxy, _ x: ChartX) -> CGFloat? {
        switch x {
        case .date(let d): return proxy.position(forX: d)
        case .number(let n): return proxy.position(forX: n)
        case .category(let c): return proxy.position(forX: c)
        }
    }

    /// The x value of a data point closest to the mouse.
    private func nearest(proxy: ChartProxy, x: CGFloat) -> ChartX? {
        var best: (ChartX, CGFloat)?
        for candidate in allX {
            guard let px = position(proxy, candidate) else { continue }
            let d = abs(px - x)
            if best == nil || d < best!.1 { best = (candidate, d) }
        }
        return best?.0
    }
}

// MARK: - Pie

private struct PieChartView: View {
    var data: ChartData
    @State private var selectedAngle: Double?

    private func slice(at angle: Double) -> PieSlice? {
        var running = 0.0
        for s in data.slices {
            running += s.value
            if angle <= running { return s }
        }
        return nil
    }

    private func color(_ index: Int, _ slice: PieSlice) -> Color {
        slice.isOther ? MetricsPalette.other : MetricsPalette.color(index)
    }

    private func legend(_ selected: PieSlice?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(data.slices.enumerated()), id: \.offset) { i, s in
                HStack(spacing: 6) {
                    Circle().fill(color(i, s)).frame(width: 8, height: 8)
                    Text(s.label).font(.caption).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 6)
                    Text(String(format: "%.1f%%", s.fraction * 100)).font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .opacity(selected == nil || selected == s ? 1 : 0.5)
            }
        }
        .padding(.trailing, 4)
    }

    var body: some View {
        let selected = selectedAngle.flatMap(slice(at:))
        HStack(spacing: 14) {
            Chart {
                ForEach(Array(data.slices.enumerated()), id: \.offset) { i, s in
                    SectorMark(angle: .value("Size", s.value), innerRadius: .ratio(0.62), angularInset: 1.5)
                        .cornerRadius(3)
                        .foregroundStyle(color(i, s))
                        .opacity(selected == nil || selected == s ? 1 : 0.45)
                }
            }
            .chartLegend(.hidden)
            .chartAngleSelection(value: $selectedAngle)
            .chartBackground { proxy in
                GeometryReader { geo in
                    if let plot = proxy.plotFrame {
                        let frame = geo[plot]
                        VStack(spacing: 1) {
                            Text(selected.map { String(format: "%.0f%%", $0.fraction * 100) }
                                 ?? Format.number(data.slices.reduce(0) { $0 + $1.value }))
                                .font(.system(size: 20, weight: .semibold, design: .rounded).monospacedDigit())
                            Text(selected?.label ?? "total").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .frame(width: frame.width * 0.5)
                        .position(x: frame.midX, y: frame.midY)
                    }
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .frame(minWidth: 90)

            // Short cards scroll the legend; tall ones centre it next to the donut.
            ViewThatFits(in: .vertical) {
                legend(selected)
                ScrollView { legend(selected) }
            }
            .frame(minWidth: 110, maxWidth: 220)
            .frame(maxHeight: .infinity, alignment: .center)
        }
    }
}
