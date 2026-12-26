import Foundation

/// What to export.
public enum ExportInput: Sendable {
    /// `SELECT * FROM database.table`, with an optional WHERE and ORDER BY (both without the keyword).
    /// For SQL output the statements name only the table, so the file can be loaded into any database.
    case table(database: String, table: String, filterSQL: String? = nil, orderSQL: String? = nil)
    /// `tableName` is what SQL output names. `nil` means `exported_rows`.
    case query(sql: String, tableName: String?)
    /// Rows already in memory (a selection, a page, a loaded result). No database is touched.
    case rows(columns: [ResultColumn], rows: [Row], tableName: String?)

    /// The statement to run, or `nil` for rows in memory.
    public var sql: String? {
        switch self {
        case .table(let database, let table, let filter, let order):
            var sql = "SELECT * FROM " + SQLQuote.qualified(database: database, table: table)
            if let filter, !filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // On its own lines, so a trailing `-- note` cannot swallow the ORDER BY.
                sql += "\nWHERE " + filter + "\n"
            }
            if let order, !order.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { sql += "\nORDER BY " + order }
            return sql
        case .query(let sql, _): return sql
        case .rows: return nil
        }
    }

    public var tableName: String? {
        switch self {
        case .table(_, let table, _, _): return table
        case .query(_, let name), .rows(_, _, let name): return name
        }
    }
}

public enum ExportDestination: Sendable, Equatable {
    case file(URL)
    /// The text comes back in `ExportSummary.text`, for the clipboard. Limited in size.
    case text
}

public struct ExportProgress: Sendable, Equatable {
    public var rows: UInt64
    public var bytes: UInt64
    public var elapsed: Duration
    /// Known for rows in memory; an estimate (or `nil`) for a table.
    public var expectedRows: UInt64?

    public init(rows: UInt64, bytes: UInt64, elapsed: Duration, expectedRows: UInt64? = nil) {
        self.rows = rows
        self.bytes = bytes
        self.elapsed = elapsed
        self.expectedRows = expectedRows
    }

    public var rowsPerSecond: Double {
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return seconds > 0 ? Double(rows) / seconds : 0
    }
}

public struct ExportSummary: Sendable, Equatable {
    public var rows: UInt64
    public var bytes: UInt64
    public var duration: Duration
    /// The file, for a file export.
    public var url: URL?
    /// The text, for a clipboard export.
    public var text: String?
    /// Things worth telling the user, e.g. characters that did not fit the chosen encoding.
    public var warnings: [String]
}

public enum ExportOutcome: Sendable, Equatable {
    case finished(ExportSummary)
    /// The user cancelled. No file is left behind.
    case cancelled
}

/// Runs one export to a file (or to text). Rows go from the connection to the file in batches, so memory
/// stays flat. The file is written beside the destination under a temporary name and moved into place
/// only when everything worked.
public final class ExportJob: @unchecked Sendable {
    /// The most the clipboard takes.
    public static let clipboardByteLimit: UInt64 = 50_000_000
    public static let clipboardRowLimit: UInt64 = 100_000

    private let connection: QueryConnection?
    private let source: ExportInput
    private let format: ExportFormat
    private let options: ExportOptions
    private let destination: ExportDestination
    private let schema: SchemaReader?
    private let expectedRows: UInt64?
    private let onProgress: (@Sendable (ExportProgress) -> Void)?
    private let progressInterval: Duration

    private let lock = NSLock()
    private var cancelRequested = false

    /// - Parameters:
    ///   - connection: Needed for a table or a query; rows in memory do not use it.
    ///   - schema: Needed for `includeCreateTable`, and to find the primary key for SQL UPDATE.
    ///   - expectedRows: Only for the progress bar. Rows in memory know their own count.
    ///   - onProgress: Called from a background thread, at most about ten times a second.
    public init(connection: QueryConnection?, source: ExportInput, format: ExportFormat,
                options: ExportOptions = ExportOptions(), destination: ExportDestination, schema: SchemaReader? = nil,
                expectedRows: UInt64? = nil, progressInterval: Duration = .milliseconds(100),
                onProgress: (@Sendable (ExportProgress) -> Void)? = nil) {
        self.connection = connection
        self.source = source
        self.format = format
        self.options = options
        self.destination = destination
        self.schema = schema
        self.expectedRows = expectedRows
        self.progressInterval = progressInterval
        self.onProgress = onProgress
    }

    public convenience init(connection: QueryConnection?, source: ExportInput, format: ExportFormat,
                            options: ExportOptions = ExportOptions(), destination: URL, schema: SchemaReader? = nil,
                            expectedRows: UInt64? = nil, progressInterval: Duration = .milliseconds(100),
                            onProgress: (@Sendable (ExportProgress) -> Void)? = nil) {
        self.init(connection: connection, source: source, format: format, options: options,
                  destination: .file(destination), schema: schema, expectedRows: expectedRows,
                  progressInterval: progressInterval, onProgress: onProgress)
    }

    /// Stops the query and removes the temporary file. `run()` returns `.cancelled`.
    /// Safe to call at any time, also before `run()` has started.
    public func cancel() async {
        lock.withLock { cancelRequested = true }
        await connection?.cancel()
    }

    private var isCancelled: Bool { lock.withLock { cancelRequested } }

    public func run() async throws -> ExportOutcome {
        // An export only ever reads. Refuse anything else before a file or a query exists,
        // so "export" can never be a way to run an UPDATE.
        if let sql = source.sql, !StatementCheck.isReadOnly(sql) {
            throw DataArmError.invalid("Only statements that read data can be exported.")
        }
        let clock = ContinuousClock()
        let start = clock.now
        if case .text = destination, !format.isText {
            throw DataArmError.invalid("Excel files cannot be copied. Save it to a file instead.")
        }

        var temp: URL?
        let base: ExportSink
        let memory = MemorySink()
        switch destination {
        case .file(let url):
            let t = url.deletingLastPathComponent()
                .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).dataarm-tmp")
            temp = t
            base = try FileSink(url: t)
        case .text:
            base = memory
        }
        let counting = CountingSink(base, limit: destination == .text ? Self.clipboardByteLimit : nil)
        var encoder: EncodingSink?
        var sink: ExportSink = counting
        if format.isText, case .file = destination, options.encoding != .utf8 {
            let e = try EncodingSink(counting, encoding: options.encoding)
            encoder = e
            sink = e
        }

        do {
            let writer = try await makeWriter(sink: sink)
            let state = RunState(counting: counting, start: start, interval: progressInterval,
                                 expectedRows: expectedRows, onProgress: onProgress)
            let rows: UInt64
            switch source {
            case .rows(let columns, let all, _):
                rows = try runInMemory(columns: columns, rows: all, writer: writer, state: state)
            case .table, .query:
                rows = try await runQuery(writer: writer, state: state)
            }
            if isCancelled { throw DataArmError.cancelled }
            try writer.finish()

            var warnings: [String] = []
            if let encoder, encoder.replacements > 0 {
                warnings.append("\(encoder.replacements) characters are not in ISO-8859-1 and were written as ?.")
            }
            let duration = clock.now - start
            var summary = ExportSummary(rows: rows, bytes: counting.bytes, duration: duration, url: nil, text: nil,
                                        warnings: warnings)
            if let temp, case .file(let url) = destination {
                try Self.moveIntoPlace(temp, to: url)
                summary.url = url
            } else {
                summary.text = memory.string
            }
            onProgress?(ExportProgress(rows: rows, bytes: counting.bytes, elapsed: duration, expectedRows: rows))
            return .finished(summary)
        } catch {
            try? sink.close()
            if let temp { try? FileManager.default.removeItem(at: temp) }
            if case DataArmError.cancelled = error { return .cancelled }
            if error is CancellationError { return .cancelled }
            throw error
        }
    }

    // MARK: Paths

    private func runQuery(writer: ExportWriter, state: RunState) async throws -> UInt64 {
        guard let connection, let sql = source.sql else {
            throw DataArmError.invalid("There is no database connection to read the rows from.")
        }
        let job = self
        let pipeline = Pipeline(writer: writer, names: options.columnNames)
        let result = try await connection.stream(sql, onColumns: { columns in
            if job.isCancelled { throw DataArmError.cancelled }
            try pipeline.begin(columns)
        }, onRows: { rows in
            if job.isCancelled { throw DataArmError.cancelled }
            try pipeline.write(rows)
            state.rowsWritten(rows.count)
        })
        // A statement that returns no columns (an INSERT, say) never calls onColumns.
        if !pipeline.begun { throw DataArmError.invalid("The statement returned no rows to export.") }
        return result.rows
    }

    private func runInMemory(columns: [ResultColumn], rows: [Row], writer: ExportWriter, state: RunState) throws -> UInt64 {
        let pipeline = Pipeline(writer: writer, names: options.columnNames)
        state.setExpected(UInt64(rows.count))
        try pipeline.begin(columns)
        var i = 0
        while i < rows.count {
            if isCancelled { throw DataArmError.cancelled }
            let end = min(i + 1_000, rows.count)
            try pipeline.write(Array(rows[i..<end]))
            state.rowsWritten(end - i)
            i = end
        }
        return UInt64(rows.count)
    }

    // MARK: Writer

    private func makeWriter(sink: ExportSink) async throws -> ExportWriter {
        var create: String?
        var keys = options.keyColumns
        if case .table(let database, let table, _, _) = source, let schema {
            if (format == .sqlInsert && options.includeCreateTable) || (format == .sqlUpdate && keys.isEmpty) {
                let structure = try await schema.structure(database: database, table: table)
                if format == .sqlInsert, structure.table.kind == .table { create = structure.createStatement }
                if format == .sqlUpdate { keys = structure.primaryKey }
            }
        }
        var o = options
        o.keyColumns = keys
        return try Self.writer(format: format, options: o, sink: sink, tableName: source.tableName ?? "",
                               createTableSQL: create)
    }

    /// The writer for a format. The preview in the export sheet uses it too, so what you see is what you get.
    /// `sink` receives UTF-8; the file's encoding is applied by the job.
    public static func writer(format: ExportFormat, options: ExportOptions, sink: ExportSink,
                              tableName: String, createTableSQL: String? = nil) throws -> ExportWriter {
        let name = options.targetTable.isEmpty ? (tableName.isEmpty ? "exported_rows" : tableName) : options.targetTable
        var writer: ExportWriter
        switch format {
        case .csv, .tsv, .pipe, .semicolon, .custom:
            writer = DelimitedWriter(sink: sink, options: options.delimited(for: format))
        case .json, .jsonLines:
            writer = JSONWriter(sink: sink, options: JSONExportOptions(
                lines: format == .jsonLines, bigNumbersAsStrings: options.bigNumbersAsStrings,
                pretty: options.prettyJSON, arrays: options.jsonArrays))
        case .xml:
            writer = XMLWriter(sink: sink)
        case .sqlInsert:
            writer = SQLInsertWriter(sink: sink, options: SQLExportOptions(
                database: "", table: name, rowsPerStatement: options.rowsPerStatement, createTableSQL: createTableSQL,
                verb: options.insertVerb, includeColumnList: options.includeColumnList))
        case .sqlUpdate:
            writer = SQLUpdateWriter(sink: sink, options: SQLUpdateOptions(
                database: "", table: name, keyColumns: options.keyColumns))
        case .excel:
            writer = XLSXWriter(sink: sink, includeHeader: options.includeHeader, sheetName: name)
        case .html:
            writer = HTMLWriter(sink: sink, title: name)
        case .markdown:
            writer = MarkdownWriter(sink: sink)
        }
        if options.transpose, format.canTranspose { writer = TransposeWriter(writer) }
        return writer
    }

    private static func moveIntoPlace(_ temp: URL, to destination: URL) throws {
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: temp)
            } else {
                try fm.moveItem(at: temp, to: destination)
            }
        } catch {
            throw DataArmError.io("Cannot save \(destination.lastPathComponent): \(error.localizedDescription)")
        }
    }
}

/// Starts the writer with the ticked columns and passes rows through the same pick.
private final class Pipeline: @unchecked Sendable {
    private let writer: ExportWriter
    private let names: [String]?
    private var projection: ColumnProjection?
    private let lock = NSLock()

    init(writer: ExportWriter, names: [String]?) {
        self.writer = writer
        self.names = names
    }

    var begun: Bool { lock.withLock { projection != nil } }

    func begin(_ columns: [ResultColumn]) throws {
        let p = try ColumnProjection(names: names, from: columns)
        try writer.begin(columns: p.columns)
        lock.withLock { projection = p }
    }

    func write(_ rows: [Row]) throws {
        guard let p = lock.withLock({ projection }) else { return }
        try writer.write(rows: p.apply(rows))
    }
}

/// Things the stream callbacks share: the row count and when progress was last reported.
private final class RunState: @unchecked Sendable {
    private let lock = NSLock()
    private let counting: CountingSink
    private let start: ContinuousClock.Instant
    private let interval: Duration
    private let onProgress: (@Sendable (ExportProgress) -> Void)?
    private var rows: UInt64 = 0
    private var expected: UInt64?
    private var lastReport: ContinuousClock.Instant

    init(counting: CountingSink, start: ContinuousClock.Instant, interval: Duration, expectedRows: UInt64?,
         onProgress: (@Sendable (ExportProgress) -> Void)?) {
        self.counting = counting
        self.start = start
        self.interval = interval
        self.expected = expectedRows
        self.onProgress = onProgress
        lastReport = start
    }

    func setExpected(_ n: UInt64) { lock.withLock { expected = n } }

    func rowsWritten(_ n: Int) {
        let now = ContinuousClock.now
        let report: ExportProgress? = lock.withLock {
            rows += UInt64(n)
            guard now - lastReport >= interval else { return nil }
            lastReport = now
            return ExportProgress(rows: rows, bytes: counting.bytes, elapsed: now - start, expectedRows: expected)
        }
        if let report { onProgress?(report) }
    }
}
