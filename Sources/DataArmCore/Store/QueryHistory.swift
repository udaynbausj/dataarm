import Foundation

/// One executed statement.
public struct HistoryEntry: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var sql: String
    public var executedAt: Date
    /// Seconds.
    public var duration: TimeInterval
    /// `nil` for statements that return no rows or when it failed.
    public var rowCount: Int?
    /// `nil` when it worked.
    public var errorMessage: String?
    public var database: String?
    /// Seconds from sending to the first byte of the answer (the server working). `nil` when not measured,
    /// and in entries written before it was kept.
    public var executionTime: TimeInterval?
    /// Seconds from the first byte to the last row (network and decoding). `nil` when not measured.
    public var fetchTime: TimeInterval?
    /// Where it came from when it was not typed in a console, e.g. `table: orders`. `nil` for console runs and old entries.
    public var source: String?

    public init(id: UUID = UUID(), sql: String, executedAt: Date = Date(), duration: TimeInterval,
                rowCount: Int? = nil, errorMessage: String? = nil, database: String? = nil,
                executionTime: TimeInterval? = nil, fetchTime: TimeInterval? = nil, source: String? = nil) {
        self.source = source
        self.id = id
        self.sql = sql
        self.executedAt = executedAt
        self.duration = duration
        self.rowCount = rowCount
        self.errorMessage = errorMessage
        self.database = database
        self.executionTime = executionTime
        self.fetchTime = fetchTime
    }

    public var failed: Bool { errorMessage != nil }
}

/// Statements one connection has run. One JSON Lines file per connection, newest at the end.
/// Keeps the newest 5,000 entries. Safe to call from any thread.
public actor QueryHistory {
    public static let defaultLimit = 5_000
    /// A statement longer than this is cut, so a pasted dump cannot fill the disk.
    public static let maxSQLLength = 100_000

    public nonisolated let fileURL: URL
    private let limit: Int
    private let slack: Int
    private var count: Int?

    /// - Parameters:
    ///   - directory: folder for the history files.
    ///   - limit: entries to keep.
    ///   - slack: the file may grow this far past `limit` before it is rewritten, so most appends are cheap.
    public init(directory: URL, connectionID: UUID, limit: Int = QueryHistory.defaultLimit, slack: Int = 250) {
        fileURL = directory.appendingPathComponent("history-\(connectionID.uuidString).jsonl")
        self.limit = max(limit, 1)
        self.slack = max(slack, 0)
    }

    public static func defaultDirectory() -> URL {
        ConnectionStore.defaultDirectory.appendingPathComponent("History", isDirectory: true)
    }

    public func append(_ entry: HistoryEntry) throws {
        var e = entry
        if e.sql.count > QueryHistory.maxSQLLength {
            e.sql = String(e.sql.prefix(QueryHistory.maxSQLLength)) + "…"
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var line = try encoder.encode(e)
        line.append(0x0A)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: fileURL.path) { fm.createFile(atPath: fileURL.path, contents: nil) }
            let handle = try FileHandle(forUpdating: fileURL)
            defer { try? handle.close() }
            let end = try handle.seekToEnd()
            // After a crash the last line may be cut short. Start on a fresh line so this entry is not lost with it.
            if end > 0 {
                try handle.seek(toOffset: end - 1)
                if try handle.read(upToCount: 1) != Data([0x0A]) { line.insert(0x0A, at: 0) }
                try handle.seekToEnd()
            }
            try handle.write(contentsOf: line)
        } catch {
            throw DataArmError.io("Cannot write history: \(error.localizedDescription)")
        }
        let n = count.map { $0 + 1 } ?? readAll().count
        count = n
        if n > limit + slack { try trim() }
    }

    /// Newest first.
    public func recent(limit n: Int = 100) -> [HistoryEntry] {
        Array(readAll().suffix(limit).reversed().prefix(max(n, 0)))
    }

    /// Entries whose SQL contains `text` (ignoring case), newest first.
    public func search(_ text: String, limit n: Int = 200) -> [HistoryEntry] {
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = readAll().suffix(limit).reversed()
        let hits = needle.isEmpty ? Array(all) : all.filter { $0.sql.range(of: needle, options: .caseInsensitive) != nil }
        return Array(hits.prefix(max(n, 0)))
    }

    public func clear() throws {
        try? FileManager.default.removeItem(at: fileURL)
        count = 0
    }

    // MARK: Disk

    private func readAll() -> [HistoryEntry] {
        guard let data = try? Data(contentsOf: fileURL) else { count = 0; return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var out: [HistoryEntry] = []
        for line in data.split(separator: 0x0A) where !line.isEmpty {
            // A torn or damaged line is skipped, not fatal.
            if let e = try? decoder.decode(HistoryEntry.self, from: Data(line)) { out.append(e) }
        }
        count = out.count
        return out
    }

    private func trim() throws {
        let kept = readAll().suffix(limit)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var data = Data()
        for e in kept {
            data.append(try encoder.encode(e))
            data.append(0x0A)
        }
        do { try data.write(to: fileURL, options: .atomic) } catch {
            throw DataArmError.io("Cannot trim history: \(error.localizedDescription)")
        }
        count = kept.count
    }
}
