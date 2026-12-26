import Foundation

/// The user's metrics boards, one JSON file per board in a folder.
///
/// Same rules as `ConnectionStore`: writes are atomic, unknown fields are ignored, and a file that cannot be
/// read is moved aside as `<name>.corrupt-<time>` instead of being overwritten.
public actor MetricsBoardStore {
    public struct LoadResult: Sendable {
        public var boards: [MetricsBoard]
        /// Files that could not be read. They were moved here and are not in `boards`.
        public var corruptFilesMovedTo: [URL]
    }

    public static var defaultDirectory: URL {
        ConnectionStore.defaultDirectory.appendingPathComponent("boards", isDirectory: true)
    }

    public nonisolated let directory: URL
    public private(set) var boards: [MetricsBoard] = []
    public private(set) var corruptFiles: [URL] = []
    private var loaded = false

    public init(directory: URL = MetricsBoardStore.defaultDirectory) {
        self.directory = directory
    }

    // MARK: Reading

    @discardableResult
    public func load() throws -> LoadResult {
        loaded = true
        corruptFiles = []
        boards = []
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return LoadResult(boards: [], corruptFilesMovedTo: []) }
        let files: [URL]
        do {
            files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }
        } catch {
            throw DataArmError.io("Cannot read the boards folder: \(error.localizedDescription)")
        }
        for url in files {
            if let board = Self.read(url) {
                boards.append(board)
            } else {
                // An empty file is not worth keeping aside.
                if let data = try? Data(contentsOf: url), data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) {
                    try? fm.removeItem(at: url)
                    continue
                }
                if let moved = moveAside(url) { corruptFiles.append(moved) }
            }
        }
        sortBoards()
        return LoadResult(boards: boards, corruptFilesMovedTo: corruptFiles)
    }

    public func all() throws -> [MetricsBoard] {
        try ensureLoaded()
        return boards
    }

    public func board(id: UUID) -> MetricsBoard? { boards.first { $0.id == id } }

    /// That connection's boards plus the ones that work on every connection.
    public func boards(for connectionID: UUID) throws -> [MetricsBoard] {
        try ensureLoaded()
        return boards.filter { $0.connectionID == nil || $0.connectionID == connectionID }
    }

    // MARK: Changing

    @discardableResult
    public func add(_ board: MetricsBoard) throws -> MetricsBoard {
        try ensureLoaded()
        guard !boards.contains(where: { $0.id == board.id }) else {
            throw DataArmError.invalid("A board with this id already exists.")
        }
        try write(board)
        boards.append(board)
        sortBoards()
        return board
    }

    /// Replaces the stored board (widgets, inputs, name, connection) and sets `updatedAt`.
    @discardableResult
    public func update(_ board: MetricsBoard, now: Date = Date()) throws -> MetricsBoard {
        try ensureLoaded()
        guard let i = boards.firstIndex(where: { $0.id == board.id }) else { throw Self.gone }
        var b = board
        b.createdAt = boards[i].createdAt
        b.updatedAt = now
        try write(b)
        boards[i] = b
        return b
    }

    public func rename(id: UUID, to name: String, now: Date = Date()) throws {
        try ensureLoaded()
        guard let i = boards.firstIndex(where: { $0.id == id }) else { throw Self.gone }
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { throw DataArmError.invalid("A board needs a name.") }
        var b = boards[i]
        b.name = n
        b.updatedAt = now
        try write(b)
        boards[i] = b
        sortBoards()
    }

    /// A copy with a new id, new widget ids and "copy" in the name.
    @discardableResult
    public func duplicate(id: UUID, now: Date = Date()) throws -> MetricsBoard {
        try ensureLoaded()
        guard let original = boards.first(where: { $0.id == id }) else { throw Self.gone }
        var copy = original
        copy.id = UUID()
        copy.name = uniqueName(original.name + " copy")
        copy.createdAt = now
        copy.updatedAt = now
        copy.widgets = copy.widgets.map { var w = $0; w.id = UUID(); return w }
        return try add(copy)
    }

    public func delete(id: UUID) throws {
        try ensureLoaded()
        let url = fileURL(id)
        if FileManager.default.fileExists(atPath: url.path) {
            do { try FileManager.default.removeItem(at: url) } catch {
                throw DataArmError.io("Cannot delete the board: \(error.localizedDescription)")
            }
        }
        boards.removeAll { $0.id == id }
    }

    /// Deletes every board that belongs to this connection. Boards for every connection are left alone.
    @discardableResult
    public func deleteBoards(for connectionID: UUID) throws -> Int {
        try ensureLoaded()
        let ids = boards.filter { $0.connectionID == connectionID }.map(\.id)
        for id in ids { try delete(id: id) }
        return ids.count
    }

    // MARK: Sharing

    /// Writes one board to `url`. The file has the board and nothing else: no connection id.
    public func exportBoard(id: UUID, to url: URL) throws {
        try ensureLoaded()
        guard var board = boards.first(where: { $0.id == id }) else { throw Self.gone }
        board.connectionID = nil
        do {
            try Self.encode(board).write(to: url, options: .atomic)
        } catch {
            throw DataArmError.io("Cannot write the board file: \(error.localizedDescription)")
        }
    }

    /// Reads a board file and adds it as a new board: new id, no connection, name made unique.
    @discardableResult
    public func importBoard(from url: URL, now: Date = Date()) throws -> MetricsBoard {
        try ensureLoaded()
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            throw DataArmError.io("Cannot read the board file: \(error.localizedDescription)")
        }
        guard var board = Self.decode(data) else {
            throw DataArmError.invalid("This is not a DataArm board file.")
        }
        board.id = UUID()
        board.connectionID = nil
        board.name = uniqueName(board.name)
        board.createdAt = now
        board.updatedAt = now
        return try add(board)
    }

    // MARK: Disk

    private func fileURL(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString.lowercased() + ".json")
    }

    private func write(_ board: MetricsBoard) throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Self.encode(board).write(to: fileURL(board.id), options: .atomic)
        } catch {
            throw DataArmError.io("Cannot save the board: \(error.localizedDescription)")
        }
    }

    private static func encode(_ board: MetricsBoard) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return try e.encode(BoardFile(version: MetricsBoard.currentVersion, board: board))
    }

    private static func decode(_ data: Data) -> MetricsBoard? {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return (try? d.decode(BoardFile.self, from: data))?.board
    }

    private static func read(_ url: URL) -> MetricsBoard? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return decode(data)
    }

    private func moveAside(_ url: URL) -> URL? {
        let fm = FileManager.default
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        var target = url.appendingPathExtension("corrupt-\(stamp)")
        var n = 2
        while fm.fileExists(atPath: target.path) {
            target = url.appendingPathExtension("corrupt-\(stamp)-\(n)")
            n += 1
        }
        do { try fm.moveItem(at: url, to: target) } catch { return nil }
        return target
    }

    private func uniqueName(_ base: String) -> String {
        var name = base
        var n = 2
        while boards.contains(where: { $0.name == name }) {
            name = "\(base) \(n)"
            n += 1
        }
        return name
    }

    private func sortBoards() {
        boards.sort {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private func ensureLoaded() throws { if !loaded { try load() } }

    private static var gone: DataArmError { DataArmError.invalid("This board no longer exists.") }
}
