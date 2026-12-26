import Foundation

/// What the diagram remembers per connection and database: where the user put boxes, what they hid, how it is shown.
public struct DiagramSavedState: Codable, Equatable, Sendable {
    public var positions: [String: Point] = [:]
    public var hidden: Set<String> = []
    public var columnMode: DiagramColumnMode = .all
    public var showComments = true
    public var showViews = true
    public var showUnrelated = true
    public var showMinimap = true
    public var showDeclared = true
    public var showManual = true
    public var guessLevel: GuessLevel = .highAndMedium
    /// Links the user drew by hand.
    public var manualLinks: [VirtualLink] = []
    /// Guesses the user accepted.
    public var confirmedLinks: [VirtualLink] = []
    /// Guesses the user refused; `VirtualLink.key` values. They never come back.
    public var rejectedLinks: Set<String> = []

    public struct Point: Codable, Equatable, Sendable {
        public var x: Double, y: Double
        public init(x: Double, y: Double) { self.x = x; self.y = y }
    }

    public init() {}

    // Older files lack the link fields; every field falls back to its default.
    private enum Keys: String, CodingKey {
        case positions, hidden, columnMode, showComments, showViews, showUnrelated, showMinimap, showDeclared, showManual,
             guessLevel, manualLinks, confirmedLinks, rejectedLinks
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        positions = try c.decodeIfPresent([String: Point].self, forKey: .positions) ?? [:]
        hidden = try c.decodeIfPresent(Set<String>.self, forKey: .hidden) ?? []
        columnMode = try c.decodeIfPresent(DiagramColumnMode.self, forKey: .columnMode) ?? .all
        showComments = try c.decodeIfPresent(Bool.self, forKey: .showComments) ?? true
        showViews = try c.decodeIfPresent(Bool.self, forKey: .showViews) ?? true
        showUnrelated = try c.decodeIfPresent(Bool.self, forKey: .showUnrelated) ?? true
        showMinimap = try c.decodeIfPresent(Bool.self, forKey: .showMinimap) ?? true
        showDeclared = try c.decodeIfPresent(Bool.self, forKey: .showDeclared) ?? true
        showManual = try c.decodeIfPresent(Bool.self, forKey: .showManual) ?? true
        guessLevel = try c.decodeIfPresent(GuessLevel.self, forKey: .guessLevel) ?? .highAndMedium
        manualLinks = try c.decodeIfPresent([VirtualLink].self, forKey: .manualLinks) ?? []
        confirmedLinks = try c.decodeIfPresent([VirtualLink].self, forKey: .confirmedLinks) ?? []
        rejectedLinks = try c.decodeIfPresent(Set<String>.self, forKey: .rejectedLinks) ?? []
    }
}

/// One small JSON file per connection and database in `directory`. Follows `--store-dir` when the app passes it.
public struct DiagramStateStore: Sendable {
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    public func load(connection: UUID, database: String) -> DiagramSavedState {
        guard let data = try? Data(contentsOf: url(connection, database)),
              let state = try? JSONDecoder().decode(DiagramSavedState.self, from: data) else { return DiagramSavedState() }
        return state
    }

    public func save(_ state: DiagramSavedState, connection: UUID, database: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(state) { try? data.write(to: url(connection, database), options: .atomic) }
    }

    private func url(_ connection: UUID, _ database: String) -> URL {
        // Database names can hold any character; keep the file name safe.
        let safe = database.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "_" ? String($0) : "%\(String($0.value, radix: 16))" }.joined()
        return directory.appendingPathComponent("\(connection.uuidString)-\(safe).json")
    }
}
