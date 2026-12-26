import Foundation

/// A query the user kept.
public struct SavedQuery: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var sql: String
    /// Folder for grouping. `nil` means top level.
    public var folder: String?
    /// `nil` means the query is offered on every connection.
    public var connectionID: UUID?
    public var database: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var lastUsedAt: Date?
    public var useCount: Int

    public init(id: UUID = UUID(), name: String, sql: String, folder: String? = nil, connectionID: UUID? = nil,
                database: String? = nil, createdAt: Date = Date(), updatedAt: Date? = nil,
                lastUsedAt: Date? = nil, useCount: Int = 0) {
        self.id = id
        self.name = name
        self.sql = sql
        self.folder = folder
        self.connectionID = connectionID
        self.database = database
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.lastUsedAt = lastUsedAt
        self.useCount = useCount
    }
}

/// The user's favourite queries, kept as JSON in one file.
///
/// Same rules as `ConnectionStore`: writes are atomic, unknown fields in the file are ignored, and a file
/// that cannot be read is moved aside as `saved-queries.json.corrupt-<time>` instead of being overwritten.
public actor SavedQueries {
    public struct LoadResult: Sendable {
        public var queries: [SavedQuery]
        /// Set when the file could not be read. It was moved here and the list starts empty.
        public var corruptFileMovedTo: URL?
    }

    private struct FileFormat: Codable {
        var version: Int
        var queries: [SavedQuery]
    }

    public nonisolated let fileURL: URL
    public private(set) var queries: [SavedQuery] = []
    public private(set) var lastLoadIssue: URL?
    private var loaded = false

    public init(directory: URL = ConnectionStore.defaultDirectory) {
        fileURL = directory.appendingPathComponent("saved-queries.json")
    }

    // MARK: Reading

    @discardableResult
    public func load() throws -> LoadResult {
        loaded = true
        lastLoadIssue = nil
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else {
            queries = []
            return LoadResult(queries: [], corruptFileMovedTo: nil)
        }
        let data: Data
        do { data = try Data(contentsOf: fileURL) } catch {
            throw DataArmError.io("Cannot read saved queries: \(error.localizedDescription)")
        }
        let decoder = Self.decoder()
        if let f = try? decoder.decode(FileFormat.self, from: data) {
            queries = f.queries
        } else if data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) {
            queries = []
        } else {
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
            var target = fileURL.appendingPathExtension("corrupt-\(stamp)")
            var n = 2
            while fm.fileExists(atPath: target.path) {
                target = fileURL.appendingPathExtension("corrupt-\(stamp)-\(n)")
                n += 1
            }
            do { try fm.moveItem(at: fileURL, to: target) } catch {
                throw DataArmError.io("saved-queries.json is damaged and could not be moved aside: \(error.localizedDescription)")
            }
            queries = []
            lastLoadIssue = target
            return LoadResult(queries: [], corruptFileMovedTo: target)
        }
        return LoadResult(queries: queries, corruptFileMovedTo: nil)
    }

    public func all() throws -> [SavedQuery] {
        try ensureLoaded()
        return queries
    }

    public func query(id: UUID) -> SavedQuery? {
        queries.first { $0.id == id }
    }

    /// That connection's queries plus the ones that belong to every connection.
    public func queries(for connectionID: UUID) throws -> [SavedQuery] {
        try ensureLoaded()
        return queries.filter { $0.connectionID == nil || $0.connectionID == connectionID }
    }

    /// Folder names, sorted, without empty ones.
    public func folders() throws -> [String] {
        try ensureLoaded()
        return Set(queries.compactMap(\.folder).filter { !$0.isEmpty })
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Case-insensitive match on name and SQL. Name matches come first; each group is newest-updated first.
    /// An empty search returns everything.
    public func search(_ text: String) throws -> [SavedQuery] {
        try ensureLoaded()
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if needle.isEmpty { return queries }
        var byName: [SavedQuery] = []
        var bySQL: [SavedQuery] = []
        for q in queries {
            if q.name.range(of: needle, options: .caseInsensitive) != nil { byName.append(q) }
            else if q.sql.range(of: needle, options: .caseInsensitive) != nil { bySQL.append(q) }
        }
        let newest: (SavedQuery, SavedQuery) -> Bool = { $0.updatedAt > $1.updatedAt }
        return byName.sorted(by: newest) + bySQL.sorted(by: newest)
    }

    /// True if the same statement (ignoring white space, comments and a closing `;`) is already saved
    /// for this connection or for every connection. Drives the filled star.
    public func isSaved(sql: String, connectionID: UUID?) throws -> Bool {
        try ensureLoaded()
        return findSaved(sql: sql, connectionID: connectionID) != nil
    }

    // MARK: Changing

    @discardableResult
    public func add(_ query: SavedQuery) throws -> SavedQuery {
        try ensureLoaded()
        guard !queries.contains(where: { $0.id == query.id }) else {
            throw DataArmError.invalid("A saved query with this id already exists.")
        }
        queries.append(query)
        try save()
        return query
    }

    @discardableResult
    public func add(name: String, sql: String, folder: String? = nil, connectionID: UUID? = nil,
                    database: String? = nil, now: Date = Date()) throws -> SavedQuery {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return try add(SavedQuery(name: n.isEmpty ? Self.autoName(for: sql) : n, sql: sql, folder: Self.cleanFolder(folder),
                                  connectionID: connectionID, database: database, createdAt: now))
    }

    /// Replaces name, sql, folder, connection and database from `query` and sets `updatedAt`.
    /// Dates and use count of the stored copy are kept.
    public func update(_ query: SavedQuery, now: Date = Date()) throws {
        try ensureLoaded()
        guard let i = queries.firstIndex(where: { $0.id == query.id }) else { throw Self.gone }
        var q = queries[i]
        q.name = query.name
        q.sql = query.sql
        q.folder = Self.cleanFolder(query.folder)
        q.connectionID = query.connectionID
        q.database = query.database
        q.updatedAt = now
        queries[i] = q
        try save()
    }

    public func rename(id: UUID, to name: String, now: Date = Date()) throws {
        try ensureLoaded()
        guard let i = queries.firstIndex(where: { $0.id == id }) else { throw Self.gone }
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { throw DataArmError.invalid("A saved query needs a name.") }
        queries[i].name = n
        queries[i].updatedAt = now
        try save()
    }

    public func delete(id: UUID) throws {
        try ensureLoaded()
        queries.removeAll { $0.id == id }
        try save()
    }

    /// Removes every favourite that belongs to this connection. Favourites for every connection are left alone.
    @discardableResult
    public func deleteAll(for connectionID: UUID) throws -> Int {
        try ensureLoaded()
        let before = queries.count
        queries.removeAll { $0.connectionID == connectionID }
        if queries.count != before { try save() }
        return before - queries.count
    }

    /// Adds a copy right after the original with a new id, "copy" in the name, and fresh dates and count.
    @discardableResult
    public func duplicate(id: UUID, now: Date = Date()) throws -> SavedQuery {
        try ensureLoaded()
        guard let i = queries.firstIndex(where: { $0.id == id }) else { throw Self.gone }
        var copy = queries[i]
        copy.id = UUID()
        let base = copy.name + " copy"
        var name = base
        var n = 2
        while queries.contains(where: { $0.name == name }) {
            name = "\(base) \(n)"
            n += 1
        }
        copy.name = name
        copy.createdAt = now
        copy.updatedAt = now
        copy.lastUsedAt = nil
        copy.useCount = 0
        queries.insert(copy, at: i + 1)
        try save()
        return copy
    }

    /// `nil` or an empty name moves it to the top level.
    public func move(id: UUID, toFolder folder: String?, now: Date = Date()) throws {
        try ensureLoaded()
        guard let i = queries.firstIndex(where: { $0.id == id }) else { throw Self.gone }
        queries[i].folder = Self.cleanFolder(folder)
        queries[i].updatedAt = now
        try save()
    }

    /// Call when the user runs or opens the query. Does not change `updatedAt`.
    public func markUsed(id: UUID, now: Date = Date()) throws {
        try ensureLoaded()
        guard let i = queries.firstIndex(where: { $0.id == id }) else { throw Self.gone }
        queries[i].lastUsedAt = now
        queries[i].useCount += 1
        try save()
    }

    /// The star button. Saved already: removes it and returns false. Not saved: adds it with an automatic
    /// name and returns true.
    @discardableResult
    public func toggle(sql: String, connectionID: UUID?, database: String? = nil, now: Date = Date()) throws -> Bool {
        try ensureLoaded()
        if let existing = findSaved(sql: sql, connectionID: connectionID) {
            queries.removeAll { Self.normalized(existing.sql) == Self.normalized($0.sql)
                && ($0.connectionID == nil || $0.connectionID == connectionID) }
            try save()
            return false
        }
        guard !Self.normalized(sql).isEmpty else { throw DataArmError.invalid("There is no SQL to save.") }
        try add(name: "", sql: sql, connectionID: connectionID, database: database, now: now)
        return true
    }

    // MARK: Names and comparing

    /// First meaningful words, e.g. `SELECT orders …`. Falls back to the first few words.
    public static func autoName(for sql: String) -> String {
        let units = Array(sql.utf16)
        let toks = SQLTokenizer.tokenize(utf16: units).filter { $0.kind != .comment }
        func text(_ t: SQLToken) -> String {
            String(decoding: units[t.range.location..<(t.range.location + t.range.length)], as: UTF16.self)
        }
        guard let first = toks.first else { return "Untitled query" }
        let verb = text(first).uppercased()
        let anchors: Set<String> = ["FROM", "INTO", "UPDATE", "TABLE", "JOIN", "DESCRIBE", "DESC"]
        var target: (name: String, index: Int)?
        for (i, t) in toks.enumerated() where i > 0 || verb == "UPDATE" || verb == "DESCRIBE" || verb == "DESC" {
            guard t.kind == .keyword || t.kind == .identifier, anchors.contains(text(t).uppercased()),
                  i + 1 < toks.count else { continue }
            let next = toks[i + 1]
            guard next.kind == .identifier || next.kind == .quotedIdentifier else { continue }
            var name = text(next)
            var last = i + 1
            // db.table
            if last + 2 < toks.count, text(toks[last + 1]) == ".",
               toks[last + 2].kind == .identifier || toks[last + 2].kind == .quotedIdentifier {
                name += "." + text(toks[last + 2])
                last += 2
            }
            target = (name.replacingOccurrences(of: "`", with: ""), last)
            break
        }
        var result: String
        if let target {
            result = verb + " " + target.name
            if target.index + 1 < toks.count { result += " …" }
        } else {
            let words = toks.prefix(5).map(text)
            result = words.joined(separator: " ")
            if toks.count > 5 { result += " …" }
        }
        if result.count > 60 { result = String(result.prefix(59)) + "…" }
        return result
    }

    /// Tokens joined by one space; comments and a closing `;` dropped.
    static func normalized(_ sql: String) -> String {
        let units = Array(sql.utf16)
        var parts: [String] = []
        for t in SQLTokenizer.tokenize(utf16: units) where t.kind != .comment {
            parts.append(String(decoding: units[t.range.location..<(t.range.location + t.range.length)], as: UTF16.self))
        }
        while parts.last == ";" { parts.removeLast() }
        return parts.joined(separator: " ")
    }

    // MARK: Disk

    private func findSaved(sql: String, connectionID: UUID?) -> SavedQuery? {
        let key = Self.normalized(sql)
        guard !key.isEmpty else { return nil }
        return queries.first { q in
            (q.connectionID == nil || q.connectionID == connectionID) && Self.normalized(q.sql) == key
        }
    }

    private static var gone: DataArmError { DataArmError.invalid("This saved query no longer exists.") }

    private static func cleanFolder(_ f: String?) -> String? {
        guard let t = f?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    private static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    private func ensureLoaded() throws {
        if !loaded { try load() }
    }

    private func save() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoder.encode(FileFormat(version: 1, queries: queries))
            try data.write(to: fileURL, options: .atomic)
        } catch {
            throw DataArmError.io("Cannot save saved queries: \(error.localizedDescription)")
        }
    }
}
