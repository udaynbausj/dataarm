import Foundation

public enum WidgetKind: String, Codable, CaseIterable, Sendable {
    case table, scoreboard, bar, line, pie

    public var isChart: Bool { self == .bar || self == .line || self == .pie }

    public var title: String {
        switch self {
        case .table: return "Table"
        case .scoreboard: return "Scoreboard"
        case .bar: return "Bar Chart"
        case .line: return "Line Chart"
        case .pie: return "Pie Chart"
        }
    }
}

/// Which result columns feed a widget. Names, not positions, so a reordered SELECT still works.
public struct WidgetMapping: Codable, Hashable, Sendable {
    /// Bar and line: the horizontal axis.
    public var x: String?
    /// Bar and line: one series per column.
    public var y: [String]
    /// Pie: slice names.
    public var label: String?
    /// Pie: slice sizes.
    public var value: String?
    /// Scoreboard: the big number.
    public var score: String?
    /// Scoreboard: the small line under it.
    public var detail: String?

    public init(x: String? = nil, y: [String] = [], label: String? = nil, value: String? = nil,
                score: String? = nil, detail: String? = nil) {
        self.x = x
        self.y = y
        self.label = label
        self.value = value
        self.score = score
        self.detail = detail
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        x = try c.decodeIfPresent(String.self, forKey: .x)
        y = try c.decodeIfPresent([String].self, forKey: .y) ?? []
        label = try c.decodeIfPresent(String.self, forKey: .label)
        value = try c.decodeIfPresent(String.self, forKey: .value)
        score = try c.decodeIfPresent(String.self, forKey: .score)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
    }

    private enum Keys: String, CodingKey { case x, y, label, value, score, detail }

    /// Picks columns the way a person would: the first column that is not a number is the x axis or the
    /// label, the number columns are the values.
    public static func autoPick(kind: WidgetKind, columns: [ResultColumn]) -> WidgetMapping {
        func isNumber(_ c: ResultColumn) -> Bool {
            switch c.kind {
            case .integer, .decimal, .float: return true
            default: return false
            }
        }
        let numeric = columns.filter(isNumber)
        let axis = columns.first(where: { !isNumber($0) }) ?? columns.first
        let values = numeric.filter { $0.name != axis?.name }
        switch kind {
        case .table:
            return WidgetMapping()
        case .scoreboard:
            let score = numeric.first ?? columns.first
            let detail = columns.first(where: { $0.name != score?.name && !isNumber($0) })
            return WidgetMapping(score: score?.name, detail: detail?.name)
        case .bar, .line:
            return WidgetMapping(x: axis?.name, y: values.map(\.name))
        case .pie:
            return WidgetMapping(label: axis?.name, value: values.first?.name)
        }
    }
}

/// Position on a 12-column grid, in grid units.
public struct WidgetLayout: Codable, Hashable, Sendable {
    public static let columns = 12
    public var column: Int
    public var row: Int
    public var width: Int
    public var height: Int

    public init(column: Int, row: Int, width: Int, height: Int) {
        self.column = column
        self.row = row
        self.width = width
        self.height = height
        clamp()
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        column = try c.decodeIfPresent(Int.self, forKey: .column) ?? 0
        row = try c.decodeIfPresent(Int.self, forKey: .row) ?? 0
        width = try c.decodeIfPresent(Int.self, forKey: .width) ?? 4
        height = try c.decodeIfPresent(Int.self, forKey: .height) ?? 3
        clamp()
    }

    private enum Keys: String, CodingKey { case column, row, width, height }

    /// Keeps the card inside the grid with at least one unit of size.
    public mutating func clamp() {
        width = min(max(width, 1), Self.columns)
        height = max(height, 1)
        column = min(max(column, 0), Self.columns - width)
        row = max(row, 0)
    }

    public func overlaps(_ o: WidgetLayout) -> Bool {
        column < o.column + o.width && o.column < column + width && row < o.row + o.height && o.row < row + height
    }

    /// Default size for a new card of this kind.
    public static func defaultSize(for kind: WidgetKind) -> (width: Int, height: Int) {
        switch kind {
        case .scoreboard: return (3, 2)
        case .table: return (6, 4)
        case .bar, .line: return (6, 4)
        case .pie: return (4, 4)
        }
    }
}

public struct MetricsWidget: Codable, Hashable, Sendable, Identifiable {
    /// Refreshing faster than this is never allowed; smaller values are raised to it.
    public static let minimumRefreshSeconds = 5

    public var id: UUID
    public var title: String
    public var kind: WidgetKind
    public var sql: String
    /// Nil means only when the user asks.
    public var refreshSeconds: Int? {
        didSet { refreshSeconds = Self.clamped(refreshSeconds) }
    }
    public var mapping: WidgetMapping
    public var layout: WidgetLayout
    /// Scoreboard only: show how fast the number grows per second between two refreshes
    /// (for counters such as `Questions`). The first value appears after a second sample.
    public var perSecond: Bool

    public init(id: UUID = UUID(), title: String, kind: WidgetKind, sql: String, refreshSeconds: Int? = nil,
                mapping: WidgetMapping = WidgetMapping(), layout: WidgetLayout? = nil, perSecond: Bool = false) {
        self.id = id
        self.title = title
        self.kind = kind
        self.sql = sql
        self.refreshSeconds = Self.clamped(refreshSeconds)
        self.mapping = mapping
        let size = WidgetLayout.defaultSize(for: kind)
        self.layout = layout ?? WidgetLayout(column: 0, row: 0, width: size.width, height: size.height)
        self.perSecond = perSecond
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Untitled"
        kind = try c.decodeIfPresent(WidgetKind.self, forKey: .kind) ?? .table
        sql = try c.decodeIfPresent(String.self, forKey: .sql) ?? ""
        refreshSeconds = Self.clamped(try c.decodeIfPresent(Int.self, forKey: .refreshSeconds))
        mapping = try c.decodeIfPresent(WidgetMapping.self, forKey: .mapping) ?? WidgetMapping()
        let size = WidgetLayout.defaultSize(for: kind)
        layout = try c.decodeIfPresent(WidgetLayout.self, forKey: .layout)
            ?? WidgetLayout(column: 0, row: 0, width: size.width, height: size.height)
        perSecond = try c.decodeIfPresent(Bool.self, forKey: .perSecond) ?? false
    }

    private enum Keys: String, CodingKey { case id, title, kind, sql, refreshSeconds, mapping, layout, perSecond }

    static func clamped(_ seconds: Int?) -> Int? {
        guard let s = seconds else { return nil }
        return max(s, minimumRefreshSeconds)
    }

    /// Names of the `$inputs` this widget's SQL uses.
    public var inputNames: Set<String> { Set(WidgetQuery.placeholders(in: sql)) }
}

public enum BoardInputKind: Codable, Hashable, Sendable {
    case text
    case choice([String])

    private enum Keys: String, CodingKey { case type, options }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decodeIfPresent(String.self, forKey: .type) {
        case "choice": self = .choice(try c.decodeIfPresent([String].self, forKey: .options) ?? [])
        default: self = .text
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .text: try c.encode("text", forKey: .type)
        case .choice(let options):
            try c.encode("choice", forKey: .type)
            try c.encode(options, forKey: .options)
        }
    }
}

/// A box at the top of a board. Its value replaces `$name` in widget SQL.
public struct BoardInput: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    /// What the SQL uses: `$name`. Letters, digits and `_`.
    public var name: String
    public var label: String
    public var kind: BoardInputKind
    public var defaultValue: String

    public init(id: UUID = UUID(), name: String, label: String? = nil, kind: BoardInputKind = .text,
                defaultValue: String = "") {
        self.id = id
        self.name = name
        self.label = label ?? name
        self.kind = kind
        self.defaultValue = defaultValue
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "value"
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? name
        kind = try c.decodeIfPresent(BoardInputKind.self, forKey: .kind) ?? .text
        defaultValue = try c.decodeIfPresent(String.self, forKey: .defaultValue) ?? ""
    }

    private enum Keys: String, CodingKey { case id, name, label, kind, defaultValue }
}

public struct MetricsBoard: Codable, Hashable, Sendable, Identifiable {
    public static let currentVersion = 1

    public var id: UUID
    public var name: String
    /// Nil means the board can be used on any connection.
    public var connectionID: UUID?
    public var widgets: [MetricsWidget]
    public var inputs: [BoardInput]
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: UUID = UUID(), name: String, connectionID: UUID? = nil, widgets: [MetricsWidget] = [],
                inputs: [BoardInput] = [], createdAt: Date = Date(), updatedAt: Date? = nil) {
        self.id = id
        self.name = name
        self.connectionID = connectionID
        self.widgets = widgets
        self.inputs = inputs
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Untitled board"
        connectionID = try c.decodeIfPresent(UUID.self, forKey: .connectionID)
        widgets = try c.decodeIfPresent([MetricsWidget].self, forKey: .widgets) ?? []
        inputs = try c.decodeIfPresent([BoardInput].self, forKey: .inputs) ?? []
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
    }

    private enum Keys: String, CodingKey { case id, name, connectionID, widgets, inputs, createdAt, updatedAt }

    /// The default input values, by name.
    public var defaultInputValues: [String: String] {
        Dictionary(inputs.map { ($0.name, $0.defaultValue) }, uniquingKeysWith: { a, _ in a })
    }

    /// Row where a new card goes: under everything else.
    public var nextFreeRow: Int { widgets.map { $0.layout.row + $0.layout.height }.max() ?? 0 }

    /// Queries a minute that auto-refresh costs, for the note on production boards.
    public var queriesPerMinute: Double {
        widgets.reduce(0) { $0 + ($1.refreshSeconds.map { 60.0 / Double($0 == 0 ? 1 : $0) } ?? 0) }
    }

    // MARK: Layout

    /// Pushes cards down until none overlap. `anchor` (the card the user is moving) keeps its place and
    /// the others make room, like a dashboard. Result is compacted upward.
    public static func resolveLayout(_ widgets: [MetricsWidget], anchor: UUID? = nil) -> [MetricsWidget] {
        var items = widgets
        for i in items.indices { items[i].layout.clamp() }
        var order = items.indices.sorted {
            let a = items[$0].layout, b = items[$1].layout
            if a.row != b.row { return a.row < b.row }
            return a.column < b.column
        }
        // The anchor goes first so it keeps its place.
        if let anchor, let i = items.firstIndex(where: { $0.id == anchor }) {
            order.removeAll { $0 == i }
            order.insert(i, at: 0)
        }
        var placed: [Int] = []
        for i in order {
            var layout = items[i].layout
            if items[i].id != anchor {
                // Float up as far as nothing blocks it, then down past anything it overlaps.
                layout.row = 0
            }
            while let hit = placed.first(where: { items[$0].layout.overlaps(layout) }) {
                layout.row = items[hit].layout.row + items[hit].layout.height
            }
            items[i].layout = layout
            placed.append(i)
        }
        return items
    }
}

// MARK: - File format

/// What one board file holds.
struct BoardFile: Codable {
    var version: Int
    var board: MetricsBoard
}

// MARK: - Sample board

extension MetricsBoard {
    /// A server overview that needs no special grants where possible.
    public static func sampleServerOverview(connectionID: UUID? = nil) -> MetricsBoard {
        func score(_ status: String) -> String { "SHOW GLOBAL STATUS LIKE '\(status)'" }
        let w: [MetricsWidget] = [
            MetricsWidget(title: "Threads connected", kind: .scoreboard, sql: score("Threads_connected"), refreshSeconds: 10,
                          mapping: WidgetMapping(score: "Value"),
                          layout: WidgetLayout(column: 0, row: 0, width: 3, height: 2)),
            MetricsWidget(title: "Threads running", kind: .scoreboard, sql: score("Threads_running"), refreshSeconds: 10,
                          mapping: WidgetMapping(score: "Value"),
                          layout: WidgetLayout(column: 3, row: 0, width: 3, height: 2)),
            MetricsWidget(title: "Queries per second", kind: .scoreboard, sql: score("Questions"), refreshSeconds: 10,
                          mapping: WidgetMapping(score: "Value"),
                          layout: WidgetLayout(column: 6, row: 0, width: 3, height: 2), perSecond: true),
            MetricsWidget(title: "Slow queries (total)", kind: .scoreboard, sql: score("Slow_queries"), refreshSeconds: 30,
                          mapping: WidgetMapping(score: "Value"),
                          layout: WidgetLayout(column: 9, row: 0, width: 3, height: 2)),
            MetricsWidget(title: "Connections by user", kind: .pie,
                          sql: "SELECT USER AS user, COUNT(*) AS connections FROM information_schema.PROCESSLIST GROUP BY USER ORDER BY 2 DESC",
                          refreshSeconds: 30, mapping: WidgetMapping(label: "user", value: "connections"),
                          layout: WidgetLayout(column: 0, row: 2, width: 4, height: 4)),
            MetricsWidget(title: "Largest tables in this database (MB)", kind: .bar,
                          sql: "SELECT TABLE_NAME AS table_name, ROUND((DATA_LENGTH + INDEX_LENGTH) / 1024 / 1024, 1) AS size_mb "
                              + "FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() ORDER BY 2 DESC LIMIT 10",
                          refreshSeconds: nil, mapping: WidgetMapping(x: "table_name", y: ["size_mb"]),
                          layout: WidgetLayout(column: 4, row: 2, width: 8, height: 4)),
            MetricsWidget(title: "Running now", kind: .table,
                          sql: "SELECT ID, USER, DB, COMMAND, TIME, STATE FROM information_schema.PROCESSLIST "
                              + "WHERE COMMAND <> 'Sleep' ORDER BY TIME DESC LIMIT 20",
                          refreshSeconds: 10, layout: WidgetLayout(column: 0, row: 6, width: 12, height: 4)),
        ]
        return MetricsBoard(name: "MySQL server overview", connectionID: connectionID, widgets: w)
    }
}
