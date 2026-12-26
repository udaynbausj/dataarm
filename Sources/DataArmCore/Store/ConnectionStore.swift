import Foundation

/// Saved connections, kept as JSON in one folder. Passwords are never stored here (see `SecretStore`).
///
/// The file keeps the order the user chose. Unknown fields in the file are ignored on load, so a newer
/// version of the app can add fields without breaking an older one. A file that cannot be read is moved
/// aside as `connections.json.corrupt-<time>` instead of being overwritten.
public actor ConnectionStore {
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DataArm", isDirectory: true)
    }

    /// What `load()` found.
    public struct LoadResult: Sendable {
        public var profiles: [ConnectionProfile]
        /// Set when the file could not be read. It was moved here and the list starts empty.
        public var corruptFileMovedTo: URL?
    }

    private struct FileFormat: Codable {
        var version: Int
        var profiles: [ConnectionProfile]
    }

    public nonisolated let fileURL: URL
    public private(set) var profiles: [ConnectionProfile] = []
    public private(set) var lastLoadIssue: URL?
    private var loaded = false

    public init(directory: URL = ConnectionStore.defaultDirectory) {
        fileURL = directory.appendingPathComponent("connections.json")
    }

    // MARK: Reading

    @discardableResult
    public func load() throws -> LoadResult {
        loaded = true
        lastLoadIssue = nil
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else {
            profiles = []
            return LoadResult(profiles: [], corruptFileMovedTo: nil)
        }
        let data: Data
        do { data = try Data(contentsOf: fileURL) } catch {
            throw DataArmError.io("Cannot read connections: \(error.localizedDescription)")
        }
        let decoder = JSONDecoder()
        if let f = try? decoder.decode(FileFormat.self, from: data) {
            profiles = f.profiles
        } else if let list = try? decoder.decode([ConnectionProfile].self, from: data) {
            profiles = list
        } else if data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) {
            profiles = []
        } else {
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
            var target = fileURL.appendingPathExtension("corrupt-\(stamp)")
            var n = 2
            while fm.fileExists(atPath: target.path) {
                target = fileURL.appendingPathExtension("corrupt-\(stamp)-\(n)")
                n += 1
            }
            do { try fm.moveItem(at: fileURL, to: target) } catch {
                throw DataArmError.io("connections.json is damaged and could not be moved aside: \(error.localizedDescription)")
            }
            profiles = []
            lastLoadIssue = target
            return LoadResult(profiles: [], corruptFileMovedTo: target)
        }
        return LoadResult(profiles: profiles, corruptFileMovedTo: nil)
    }

    /// Folder names in the order they first appear.
    public var groups: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for g in profiles.compactMap(\.group) where !g.isEmpty && seen.insert(g).inserted { out.append(g) }
        return out
    }

    public func profile(id: UUID) -> ConnectionProfile? {
        profiles.first { $0.id == id }
    }

    // MARK: Changing

    public func add(_ profile: ConnectionProfile) throws {
        try ensureLoaded()
        guard !profiles.contains(where: { $0.id == profile.id }) else {
            throw DataArmError.invalid("A connection with this id already exists.")
        }
        profiles.append(profile)
        try save()
    }

    public func update(_ profile: ConnectionProfile) throws {
        try ensureLoaded()
        guard let i = profiles.firstIndex(where: { $0.id == profile.id }) else {
            throw DataArmError.invalid("This connection no longer exists.")
        }
        profiles[i] = profile
        try save()
    }

    public func delete(id: UUID) throws {
        try ensureLoaded()
        profiles.removeAll { $0.id == id }
        try save()
    }

    /// Adds a copy right after the original, with a new id and "copy" in the name.
    /// The password is not copied; the caller does that through the `SecretStore`.
    @discardableResult
    public func duplicate(id: UUID) throws -> ConnectionProfile {
        try ensureLoaded()
        guard let i = profiles.firstIndex(where: { $0.id == id }) else {
            throw DataArmError.invalid("This connection no longer exists.")
        }
        var copy = profiles[i]
        copy.id = UUID()
        let base = copy.name + " copy"
        var name = base
        var n = 2
        while profiles.contains(where: { $0.name == name }) {
            name = "\(base) \(n)"
            n += 1
        }
        copy.name = name
        profiles.insert(copy, at: i + 1)
        try save()
        return copy
    }

    /// Moves one connection so it ends at `index` in the new order (0 is first).
    public func move(id: UUID, to index: Int) throws {
        try ensureLoaded()
        guard let from = profiles.firstIndex(where: { $0.id == id }) else { return }
        let p = profiles.remove(at: from)
        profiles.insert(p, at: min(max(index, 0), profiles.count))
        try save()
    }

    /// Replaces the whole list, e.g. after drag and drop in the sidebar or an import.
    public func replaceAll(_ list: [ConnectionProfile]) throws {
        loaded = true
        profiles = list
        try save()
    }

    /// Adds profiles that are not there yet (by id). Returns how many were added.
    @discardableResult
    public func addIfMissing(_ list: [ConnectionProfile]) throws -> Int {
        try ensureLoaded()
        var added = 0
        for p in list where !profiles.contains(where: { $0.id == p.id }) {
            profiles.append(p)
            added += 1
        }
        if added > 0 { try save() }
        return added
    }

    /// Posted on the main thread after the saved connections change on disk.
    public static let didChange = Notification.Name("DataArmConnectionStoreDidChange")

    // MARK: Disk

    private func ensureLoaded() throws {
        if !loaded { try load() }
    }

    private func save() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoder.encode(FileFormat(version: 1, profiles: profiles))
            try data.write(to: fileURL, options: .atomic)
        } catch {
            throw DataArmError.io("Cannot save connections: \(error.localizedDescription)")
        }
        // Every window that lists connections reloads on this, whichever window made the change.
        let name = Self.didChange
        DispatchQueue.main.async { NotificationCenter.default.post(name: name, object: nil) }
    }
}
