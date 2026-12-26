import AppKit
import DataArmCore

/// The words and numbers that describe how a statement ran: the info line under the results, the detail
/// popover, and the Output log. Missing timings (older driver, statements without them) read as "—".
enum ResultInfo {
    static func ms(_ d: Duration?) -> String { d.map { QueryFormat.duration($0) } ?? "—" }

    static func bytes(_ n: UInt64?) -> String {
        guard let n else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
    }

    /// `200 rows · execution 41 ms · fetch 6 ms · total 47 ms · 18.4 KB`
    static func line(_ item: QueryResultItem) -> String {
        switch item.outcome {
        case .rows(let r):
            let rows = r.hitRowLimit ? "first \(QueryFormat.count(r.rows.count)) rows" : QueryFormat.rows(r.rows.count)
            var parts = [rows]
            if let e = r.executionTime { parts.append("execution \(QueryFormat.duration(e))") }
            if let f = r.fetchTime { parts.append("fetch \(QueryFormat.duration(f))") }
            parts.append("total \(QueryFormat.duration(r.duration))")
            if let b = r.bytesReceived { parts.append(bytes(b)) }
            return parts.joined(separator: " · ")
        case .done(let r):
            var parts = [r.affectedRows == 1 ? "1 row affected" : "\(QueryFormat.count(r.affectedRows)) rows affected"]
            if let id = r.lastInsertID { parts.append("last insert id \(id)") }
            if let e = r.executionTime { parts.append("execution \(QueryFormat.duration(e))") }
            parts.append("total \(QueryFormat.duration(r.duration))")
            return parts.joined(separator: " · ")
        case .failed(let e):
            if case .server(let code, _, _) = e { return "failed · error \(code)" }
            return "failed"
        case .cancelled(let after):
            return "cancelled after \(QueryFormat.duration(after))"
        }
    }

    /// "Local Docker · dataarm_shop · 70 ms": where the statement ran and how long it took.
    private static func whereItRan(_ item: QueryResultItem, connection: String) -> String {
        let took = item.result.map { QueryFormat.duration($0.duration) } ?? "—"
        return [connection, item.database ?? "no database", took].joined(separator: " · ")
    }

    /// The middle of an empty grid: "0 rows" and, under it, where it ran and how long it took.
    static func emptyResult(_ item: QueryResultItem, connection: String) -> String {
        guard let r = item.result, r.returnsRows, r.rows.isEmpty else { return "No rows" }
        return "0 rows\n" + whereItRan(item, connection: connection)
    }

    /// The status bar line for an empty result.
    static func emptyLine(_ item: QueryResultItem, connection: String) -> String {
        "0 rows · " + whereItRan(item, connection: connection)
    }

    /// Label and value pairs for the detail popover.
    static func details(_ item: QueryResultItem) -> [(String, String)] {
        let time = DateFormatter()
        time.dateStyle = .none
        time.timeStyle = .medium
        var out: [(String, String)] = [
            ("Started", time.string(from: item.startedAt)),
            ("Statement", item.total > 1 ? "\(item.number) of \(item.total)" : "1 of 1"),
            ("Database", item.database ?? "—"),
            ("Connection id", item.connectionID.map(String.init) ?? "—"),
        ]
        let r = item.result
        if let r {
            if r.returnsRows {
                out.append(("Rows", QueryFormat.count(r.rows.count) + (r.hitRowLimit ? " (limit reached)" : "")))
                out.append(("Columns", "\(r.columns.count)"))
            } else {
                out.append(("Rows affected", QueryFormat.count(r.affectedRows)))
                if let id = r.lastInsertID { out.append(("Last insert id", "\(id)")) }
            }
            out.append(("Execution", ms(r.executionTime)))
            out.append(("Fetch", ms(r.fetchTime)))
            out.append(("Total", QueryFormat.duration(r.duration)))
            out.append(("On screen", ms(item.clientTime)))
            out.append(("Received", bytes(r.bytesReceived)))
            let secs = QueryFormat.seconds(r.fetchTime ?? r.duration)
            if r.returnsRows, secs > 0 { out.append(("Rows per second", QueryFormat.count(Int(Double(r.rows.count) / secs)))) }
            out.append(("Warnings", "\(r.warningCount)"))
        }
        return out
    }

    // MARK: Output log lines

    /// `200 rows retrieved in 47 ms (execution: 41 ms, fetching: 6 ms)`
    static func summary(_ item: QueryResultItem) -> String {
        switch item.outcome {
        case .rows(let r):
            let n = r.hitRowLimit ? "first \(QueryFormat.count(r.rows.count)) rows" : QueryFormat.rows(r.rows.count)
            var s = "\(n) retrieved in \(QueryFormat.duration(r.duration))"
            if r.executionTime != nil || r.fetchTime != nil {
                s += " (execution: \(ms(r.executionTime)), fetching: \(ms(r.fetchTime)))"
            }
            return s
        case .done(let r):
            let what = r.affectedRows == 0 ? "completed" : (r.affectedRows == 1 ? "1 row affected" : "\(QueryFormat.count(r.affectedRows)) rows affected")
            var s = "\(what) in \(QueryFormat.duration(r.duration))"
            if let id = r.lastInsertID { s += ", last insert id \(id)" }
            return s
        case .failed(let e):
            if case .server(let code, _, let m) = e { return "[\(code)] \(m)" }
            return e.message
        case .cancelled(let after):
            return "Cancelled after \(QueryFormat.duration(after))"
        }
    }
}

/// The small popover the info line opens.
@MainActor
final class ResultInfoPopover: NSViewController {
    private let rows: [(String, String)]
    private let popover = NSPopover()
    private static var live: ResultInfoPopover?

    static func show(_ item: QueryResultItem, relativeTo view: NSView) {
        live?.popover.close()
        let p = ResultInfoPopover(rows: ResultInfo.details(item))
        live = p
        p.popover.contentViewController = p
        p.popover.behavior = .transient
        p.popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }

    static var isShown: Bool { live?.popover.isShown == true }

    /// Label honesty: what "execution" really measures.
    static let note = "Execution is from sending the statement to the first reply, so it includes one network round trip. "
        + "Fetch is reading the rows. On screen is the time this Mac took to show them."

    private init(rows: [(String, String)]) {
        self.rows = rows
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let grid = NSGridView(views: rows.map { label, value in
            let l = NSTextField(labelWithString: label)
            l.font = .systemFont(ofSize: 11.5)
            l.textColor = .secondaryLabelColor
            l.alignment = .right
            let v = NSTextField(labelWithString: value)
            v.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
            v.textColor = .labelColor
            v.isSelectable = true
            return [l, v]
        })
        grid.rowSpacing = 5
        grid.columnSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        let container = NSView()
        let note = NSTextField(wrappingLabelWithString: Self.note)
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.preferredMaxLayoutWidth = 260
        for v in [grid, note] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(v)
        }
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            note.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 10),
            note.leadingAnchor.constraint(equalTo: grid.leadingAnchor),
            note.widthAnchor.constraint(lessThanOrEqualToConstant: 260),
            note.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
            grid.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            grid.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
        ])
        view = container
        view.setAccessibilityLabel("Statement details")
    }
}
