import Foundation

/// A console: a named, kept SQL document of one connection, like DataGrip's `console.sql`. On disk it is a plain
/// `.sql` file; everything that is not text lives in the folder's `.index.json`.
public struct Scratchpad: Codable, Hashable, Sendable {
    public var id: UUID
    /// `console.sql`, `console_1.sql`, … or the name the user gave it. Always ends in `.sql`. It is the file name.
    public var title: String
    public var text: String
    public var savedQueryID: UUID?
    /// Open tabs come back in this order.
    public var order: Int
    /// The file's last change. Set by the store from the file; what you pass in is ignored.
    public var updatedAt: Date
    /// The database the console runs in (the schema chooser). Follows a typed `USE`.
    public var database: String?
    /// The user chose the name.
    public var renamed: Bool
    /// Open in a tab. Kept when the window closes or the app quits, so the tab comes back next time.
    public var isOpen: Bool
    /// Manual transactions (autocommit off). Nil: the connection's default.
    public var manualCommit: Bool?
    /// Sorts first in its connection.
    public var pinned: Bool
    public var createdAt: Date

    public init(id: UUID = UUID(), title: String, text: String, savedQueryID: UUID? = nil, order: Int, updatedAt: Date = Date(),
                database: String? = nil, renamed: Bool = false, isOpen: Bool = true, manualCommit: Bool? = nil,
                pinned: Bool = false, createdAt: Date? = nil) {
        self.id = id
        self.title = title
        self.text = text
        self.savedQueryID = savedQueryID
        self.order = order
        self.updatedAt = updatedAt
        self.database = database
        self.renamed = renamed
        self.isOpen = isOpen
        self.manualCommit = manualCommit
        self.pinned = pinned
        self.createdAt = createdAt ?? updatedAt
    }

    // Old drafts and scratchpads lack the newer fields.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        savedQueryID = try c.decodeIfPresent(UUID.self, forKey: .savedQueryID)
        order = try c.decodeIfPresent(Int.self, forKey: .order) ?? 0
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        database = try c.decodeIfPresent(String.self, forKey: .database)
        renamed = try c.decodeIfPresent(Bool.self, forKey: .renamed) ?? !ConsoleNaming.isOldDefault(title)
        isOpen = try c.decodeIfPresent(Bool.self, forKey: .isOpen) ?? true
        manualCommit = try c.decodeIfPresent(Bool.self, forKey: .manualCommit)
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? updatedAt
    }

    /// First line of the text, for the dim preview in the tree.
    public var preview: String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let line = trimmed.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? ""
        return line.count > 200 ? String(line.prefix(200)) : line
    }
}

/// DataGrip's console names: `console.sql`, `console_1.sql`, `console_2.sql` …, the lowest free number first.
public enum ConsoleNaming {
    public static func name(_ n: Int) -> String { n == 0 ? "console.sql" : "console_\(n).sql" }

    /// 0 for `console.sql`, 3 for `console_3.sql`, nil for any other name.
    public static func number(of title: String) -> Int? {
        let t = title.lowercased()
        if t == "console.sql" { return 0 }
        guard t.hasPrefix("console_"), t.hasSuffix(".sql") else { return nil }
        let digits = t.dropFirst(8).dropLast(4)
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber), let n = Int(digits), n > 0 else { return nil }
        return n
    }

    /// The lowest free default name among `taken` (compared without case).
    public static func next<S: Sequence>(taken: S) -> String where S.Element == String {
        let used = Set(taken.compactMap(number(of:)))
        var n = 0
        while used.contains(n) { n += 1 }
        return name(n)
    }

    /// A name that is safe as a file name: no `/`, `:` or control characters, no leading dots, not too long.
    /// The `.sql` suffix is not part of it.
    public static func sanitise(_ stem: String) -> String {
        var s = ""
        for ch in stem.unicodeScalars {
            if ch == "/" || ch == ":" { s.unicodeScalars.append("_") }
            else if ch.value < 32 || ch.value == 127 { continue }
            else { s.unicodeScalars.append(ch) }
        }
        s = s.trimmingCharacters(in: .whitespaces)
        while s.hasPrefix(".") { s.removeFirst() }
        s = s.trimmingCharacters(in: .whitespaces)
        if s.count > 120 { s = String(s.prefix(120)).trimmingCharacters(in: .whitespaces) }
        return s
    }

    /// What the user typed as a name, made safe, with the `.sql` suffix added (once). Empty input gives nil.
    public static func withSuffix(_ typed: String) -> String? {
        var t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        while t.lowercased().hasSuffix(".sql") { t = String(t.dropLast(4)).trimmingCharacters(in: .whitespaces) }
        t = sanitise(t)
        return t.isEmpty ? nil : t + ".sql"
    }

    /// `name` unless `taken` already has it (any case); then `stem_1.sql`, `stem_2.sql` …
    public static func unique<S: Sequence>(_ name: String, taken: S) -> String where S.Element == String {
        let used = Set(taken.map { $0.lowercased() })
        if !used.contains(name.lowercased()) { return name }
        let stem = Self.stem(name)
        var n = 1
        while used.contains("\(stem)_\(n).sql".lowercased()) { n += 1 }
        return "\(stem)_\(n).sql"
    }

    /// The name without `.sql`, for the rename field's selection.
    public static func stem(_ title: String) -> String { title.lowercased().hasSuffix(".sql") ? String(title.dropLast(4)) : title }

    /// `console.sql [Local Docker]`
    public static func tabTitle(_ name: String, connection: String) -> String { "\(name) [\(connection)]" }

    /// Before consoles: "Query 3", or a name made from the first statement.
    public static func isOldDefault(_ t: String) -> Bool { t.hasPrefix("Query ") && Int(t.dropFirst(6)) != nil }

    /// Old scratchpads as consoles: names the program made become `console_N.sql` (in tab order), names the user
    /// chose get `.sql`. Text and everything else stay as they were.
    public static func migrate(_ old: [Scratchpad]) -> [Scratchpad] {
        var taken: [String] = []
        var out: [Scratchpad] = []
        let sorted = old.sorted { ($0.order, $0.updatedAt) < ($1.order, $1.updatedAt) }
        // User names first, so a default never takes a name a user already used.
        for p in sorted where p.renamed {
            var q = p
            q.title = unique(withSuffix(p.title) ?? next(taken: taken), taken: taken)
            taken.append(q.title)
            out.append(q)
        }
        for p in sorted where !p.renamed {
            var q = p
            q.title = next(taken: taken)
            taken.append(q.title)
            out.append(q)
        }
        return out.sorted { ($0.order, $0.updatedAt) < ($1.order, $1.updatedAt) }
    }
}

/// The consoles of one connection as files: `<directory>/<name>.sql` plus `<directory>/.index.json`.
///
/// Not thread safe on its own; `ScratchpadStore` (an actor) owns one. Nothing here touches AppKit.
public final class ConsoleFolder {
    public struct Signature: Equatable, Sendable {
        var modified: TimeInterval
        var size: Int
    }

    /// What `rescan()` found.
    public struct Scan: Equatable, Sendable {
        public var added: [UUID] = []
        public var removed: [UUID] = []
        /// The file's text changed outside this store.
        public var changed: [UUID] = []
        public var isEmpty: Bool { added.isEmpty && removed.isEmpty && changed.isEmpty }
    }

    struct IndexEntry: Codable, Equatable {
        var file: String
        var id: UUID
        var database: String?
        var manualCommit: Bool?
        var savedQueryID: UUID?
        var order: Int
        var createdAt: Date
        var renamed: Bool
        var isOpen: Bool
        var pinned: Bool
    }

    struct IndexFile: Codable {
        var version: Int
        var consoles: [IndexEntry]
    }

    public static let indexName = ".index.json"
    public static let historyName = ".history"

    public let directory: URL
    /// Moves a file to the Trash and returns where it went. The self-test swaps this for a folder in /tmp.
    public var trasher: (URL) throws -> URL? = { url in
        var out: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &out)
        return out as URL?
    }
    /// Old files to move over on first load. Consoles files keep their names, scratchpads and drafts are renamed.
    private let legacyConsoles: [URL]
    private let legacyScratchpads: [URL]
    /// Set when a migration step failed: the old data stays and this says why.
    public private(set) var migrationProblem: String?

    private var records: [UUID: Scratchpad] = [:]
    private var signatures: [UUID: Signature] = [:]
    private var loaded = false

    public init(directory: URL, legacyConsoles: [URL] = [], legacyScratchpads: [URL] = []) {
        self.directory = directory
        self.legacyConsoles = legacyConsoles
        self.legacyScratchpads = legacyScratchpads
    }

    public var indexURL: URL { directory.appendingPathComponent(Self.indexName) }
    public func fileURL(for title: String) -> URL { directory.appendingPathComponent(title) }
    public func fileURL(of id: UUID) -> URL? { records[id].map { fileURL(for: $0.title) } }
    public func historyDirectory(of id: UUID) -> URL {
        directory.appendingPathComponent(Self.historyName, isDirectory: true).appendingPathComponent(id.uuidString, isDirectory: true)
    }

    // MARK: Reading

    public func all() -> [Scratchpad] { load(); return Array(records.values) }
    public func get(_ id: UUID) -> Scratchpad? { load(); return records[id] }
    public var names: [String] { load(); return records.values.map(\.title) }
    public var nextOrder: Int { load(); return (records.values.map(\.order).max() ?? -1) + 1 }

    private func load() {
        guard !loaded else { return }
        loaded = true
        migrate()
        _ = rescan()
    }

    // MARK: Writing

    /// Adds or replaces a console. A new name renames the file; text that differs is written. The name is made
    /// safe and unique first; the stored record (with the name it really got) is returned.
    @discardableResult
    public func save(_ pad: Scratchpad) throws -> Scratchpad {
        load()
        var p = pad
        let old = records[p.id]
        let others = records.values.filter { $0.id != p.id }.map(\.title)
        let wanted = ConsoleNaming.withSuffix(p.title) ?? ConsoleNaming.next(taken: others)
        p.title = ConsoleNaming.unique(wanted, taken: others)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let old, old.title != p.title {
            try renameFile(from: old.title, to: p.title)
        }
        let url = fileURL(for: p.title)
        let exists = FileManager.default.fileExists(atPath: url.path)
        let current = exists ? Self.readText(url) : nil
        if current != p.text {
            try Self.writeAtomically(p.text, to: url)
        }
        p.updatedAt = Self.signature(of: url).map { Date(timeIntervalSince1970: $0.modified) } ?? Date()
        if let old, current == p.text { p.updatedAt = old.updatedAt }
        records[p.id] = p
        signatures[p.id] = Self.signature(of: url)
        try writeIndexIfNeeded(previous: old)
        return p
    }

    /// Changes only what `change` touches, keeping the newest stored text.
    @discardableResult
    public func update(_ id: UUID, _ change: (inout Scratchpad) -> Void) throws -> Scratchpad? {
        load()
        guard var p = records[id] else { return nil }
        change(&p)
        p.id = id
        return try save(p)
    }

    /// Moves the file (and its history) to the Trash. Returns the file's place in the Trash.
    @discardableResult
    public func remove(id: UUID) throws -> URL? {
        load()
        guard let p = records[id] else { return nil }
        let url = fileURL(for: p.title)
        var trashed: URL?
        if FileManager.default.fileExists(atPath: url.path) { trashed = try trasher(url) }
        let history = historyDirectory(of: id)
        if FileManager.default.fileExists(atPath: history.path) { _ = try? trasher(history) }
        records[id] = nil
        signatures[id] = nil
        try writeIndexIfNeeded(previous: nil, force: true)
        return trashed
    }

    /// The console moved to another connection: forget it here and delete the file (the text lives on there).
    /// Returns its history folder, still in place, for `adoptHistory` on the other side.
    @discardableResult
    public func removeForMove(id: UUID) throws -> URL? {
        load()
        guard let p = records[id] else { return nil }
        let url = fileURL(for: p.title)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        records[id] = nil
        signatures[id] = nil
        try writeIndexIfNeeded(previous: nil, force: true)
        let history = historyDirectory(of: id)
        return FileManager.default.fileExists(atPath: history.path) ? history : nil
    }

    /// Takes over a console's history folder from another connection (it is keyed by the console id, so it follows).
    public func adoptHistory(from dir: URL, id: UUID) {
        let dest = historyDirectory(of: id)
        let fm = FileManager.default
        try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: dest.path) { try? fm.removeItem(at: dest) }
        try? fm.moveItem(at: dir, to: dest)
    }

    // MARK: Outside changes

    /// Looks at the folder again. Files added by hand become consoles (closed), files deleted by hand go, files
    /// whose date or size moved are read again. Nothing is written except the index, when something was added.
    @discardableResult
    public func rescan() -> Scan {
        var scan = Scan()
        let fm = FileManager.default
        let index = readIndex()
        var byFile: [String: IndexEntry] = [:]
        for e in index { byFile[e.file.lowercased()] = e }
        let onDisk = ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { !$0.hasPrefix(".") && $0.lowercased().hasSuffix(".sql") }
            .filter { var isDir: ObjCBool = false; return fm.fileExists(atPath: directory.appendingPathComponent($0).path, isDirectory: &isDir) && !isDir.boolValue }
            .sorted()
        var seen = Set<UUID>()
        var nextOrder = (index.map(\.order).max() ?? -1) + 1
        var indexChanged = false
        for name in onDisk {
            let url = fileURL(for: name)
            guard let sig = Self.signature(of: url) else { continue }
            let text = Self.readText(url) ?? ""
            let modified = Date(timeIntervalSince1970: sig.modified)
            if let e = byFile[name.lowercased()] {
                seen.insert(e.id)
                if let known = records[e.id] {
                    if known.title.lowercased() != name.lowercased() || known.title != name { var k = known; k.title = name; records[e.id] = k }
                    if signatures[e.id] != sig {
                        var k = records[e.id]!
                        if k.text != text { scan.changed.append(e.id) }
                        k.text = text
                        k.updatedAt = modified
                        records[e.id] = k
                        signatures[e.id] = sig
                    }
                } else {
                    records[e.id] = Scratchpad(id: e.id, title: name, text: text, savedQueryID: e.savedQueryID, order: e.order,
                                               updatedAt: modified, database: e.database, renamed: e.renamed, isOpen: e.isOpen,
                                               manualCommit: e.manualCommit, pinned: e.pinned, createdAt: e.createdAt)
                    signatures[e.id] = sig
                }
            } else {
                let id = UUID()
                seen.insert(id)
                records[id] = Scratchpad(id: id, title: name, text: text, order: nextOrder, updatedAt: modified,
                                         renamed: ConsoleNaming.number(of: name) == nil, isOpen: false, createdAt: modified)
                signatures[id] = sig
                nextOrder += 1
                scan.added.append(id)
                indexChanged = true
            }
        }
        for id in Array(records.keys) where !seen.contains(id) {
            records[id] = nil
            signatures[id] = nil
            scan.removed.append(id)
            indexChanged = true
        }
        if indexChanged { try? writeIndexIfNeeded(previous: nil, force: true) }
        return scan
    }

    // MARK: Index

    private func readIndex() -> [IndexEntry] {
        guard let data = try? Data(contentsOf: indexURL) else { return [] }
        return (try? Self.decoder().decode(IndexFile.self, from: data))?.consoles ?? []
    }

    private func entry(_ p: Scratchpad) -> IndexEntry {
        IndexEntry(file: p.title, id: p.id, database: p.database, manualCommit: p.manualCommit, savedQueryID: p.savedQueryID,
                   order: p.order, createdAt: p.createdAt, renamed: p.renamed, isOpen: p.isOpen, pinned: p.pinned)
    }

    private func writeIndexIfNeeded(previous: Scratchpad?, force: Bool = false) throws {
        if !force, let previous, let now = records[previous.id], entry(previous) == entry(now),
           FileManager.default.fileExists(atPath: indexURL.path) { return }
        let list = records.values.sorted { ($0.order, $0.title) < ($1.order, $1.title) }.map(entry)
        let encoder = Self.encoder()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try encoder.encode(IndexFile(version: 1, consoles: list)).write(to: indexURL, options: .atomic)
    }

    // MARK: Migration

    /// Moves old JSON files over. Every console is written as a file and read back before the old file goes;
    /// if any step fails the old file stays where it is and `migrationProblem` says why.
    private func migrate() {
        let fm = FileManager.default
        var sources: [(URL, [Scratchpad])] = []
        let decoder = Self.decoder()
        for url in legacyConsoles where fm.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url), let list = try? decoder.decode([Scratchpad].self, from: data) else {
                migrationProblem = "Cannot read \(url.lastPathComponent); left in place."
                continue
            }
            sources.append((url, list))
        }
        for url in legacyScratchpads where fm.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url), let list = try? decoder.decode([Scratchpad].self, from: data) else {
                migrationProblem = "Cannot read \(url.lastPathComponent); left in place."
                continue
            }
            sources.append((url, ConsoleNaming.migrate(list)))
        }
        guard !sources.isEmpty else { return }
        // Read what is already there (an earlier, half-finished attempt) so nothing is written twice.
        _ = rescan()
        for (url, list) in sources {
            var failed = false
            for pad in list.sorted(by: { ($0.order, $0.updatedAt) < ($1.order, $1.updatedAt) }) {
                if records[pad.id] != nil { continue }
                var p = pad
                p.order = max(p.order, 0)
                do {
                    let saved = try save(p)
                    keepDate(of: saved.id, pad.updatedAt)
                    // Read it back: the file must hold exactly the text we had.
                    if Self.readText(fileURL(for: saved.title)) != pad.text { failed = true }
                } catch {
                    failed = true
                    migrationProblem = "Could not write \(pad.title): \(error.localizedDescription)"
                }
            }
            let allThere = list.allSatisfy { records[$0.id] != nil && Self.readText(fileURL(for: records[$0.id]!.title)) == $0.text }
            if !failed, allThere {
                try? fm.removeItem(at: url)
            } else if migrationProblem == nil {
                migrationProblem = "Not every console of \(url.lastPathComponent) could be checked; the old file stays."
            }
        }
    }

    // MARK: Helpers

    /// Gives the file the date the console had before the move, so "by last edit" order survives it.
    private func keepDate(of id: UUID, _ date: Date) {
        guard var p = records[id] else { return }
        let url = fileURL(for: p.title)
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        p.updatedAt = date
        records[id] = p
        signatures[id] = Self.signature(of: url)
    }

    private func renameFile(from: String, to: String) throws {
        let a = fileURL(for: from), b = fileURL(for: to)
        guard FileManager.default.fileExists(atPath: a.path) else { return }
        if from.lowercased() == to.lowercased() {
            // A change of case only: go through a temporary name, the volume may ignore case.
            let tmp = directory.appendingPathComponent(".rename-\(UUID().uuidString)")
            try FileManager.default.moveItem(at: a, to: tmp)
            try FileManager.default.moveItem(at: tmp, to: b)
        } else {
            try FileManager.default.moveItem(at: a, to: b)
        }
    }

    public static func signature(of url: URL) -> Signature? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
              let m = a[.modificationDate] as? Date, let s = a[.size] as? NSNumber else { return nil }
        return Signature(modified: m.timeIntervalSince1970, size: s.intValue)
    }

    /// UTF-8; a file in another encoding is read as Latin-1 so nothing is lost on the way in.
    public static func readText(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    /// Temporary file in the same folder, then rename: a crash never leaves half a console.
    public static func writeAtomically(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .prettyPrinted]
        return e
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
