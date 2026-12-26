import Foundation

/// Local History of one connection's consoles: plain `.sql` files in `<console folder>/.history/<console-id>/`,
/// named by time (`20261118-091500-123.sql`, UTC). Labels live in `labels.json` next to them.
public final class ConsoleHistory {
    public enum Reason: Sendable {
        /// A statement run starts: always kept (unless nothing changed).
        case run
        /// The text is changing: kept at most once every `interval` seconds.
        case edit
        /// Before a restore replaces the text.
        case restore
        /// The user asked.
        case manual
    }

    public struct Snapshot: Hashable, Sendable {
        public let file: String
        public let date: Date
        public let size: Int
        public let label: String?
        public let firstLine: String
    }

    /// Newest unlabelled snapshots kept per console. Labelled ones are never pruned.
    public static let keep = 50
    /// Seconds between two snapshots taken only because the text is changing.
    public static let interval: TimeInterval = 300

    private let folder: ConsoleFolder

    public init(folder: ConsoleFolder) { self.folder = folder }

    private func dir(_ id: UUID) -> URL { folder.historyDirectory(of: id) }

    private static func stamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return f.string(from: d)
    }

    private static func date(of file: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return f.date(from: String(file.prefix(19)))
    }

    private func labels(_ id: UUID) -> [String: String] {
        guard let data = try? Data(contentsOf: dir(id).appendingPathComponent("labels.json")) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    private func writeLabels(_ id: UUID, _ l: [String: String]) {
        let url = dir(id).appendingPathComponent("labels.json")
        if l.isEmpty { try? FileManager.default.removeItem(at: url); return }
        try? JSONEncoder().encode(l).write(to: url, options: .atomic)
    }

    /// Newest first.
    public func list(_ id: UUID) -> [Snapshot] {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: dir(id).path)) ?? []).filter { $0.hasSuffix(".sql") }
        let labs = labels(id)
        var out: [Snapshot] = []
        for n in names {
            let url = dir(id).appendingPathComponent(n)
            guard let d = Self.date(of: n), let text = ConsoleFolder.readText(url) else { continue }
            let first = text.split(whereSeparator: \.isNewline).first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
                .map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
            out.append(Snapshot(file: n, date: d, size: text.utf8.count, label: labs[n], firstLine: String(first.prefix(160))))
        }
        return out.sorted { ($0.date, $0.file) > ($1.date, $1.file) }
    }

    public func text(_ id: UUID, _ s: Snapshot) -> String? { ConsoleFolder.readText(dir(id).appendingPathComponent(s.file)) }

    /// Keeps `text` if it differs from the newest snapshot (and, for `.edit`, enough time has passed).
    @discardableResult
    public func snapshot(_ id: UUID, text: String, reason: Reason, now: Date = Date()) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let existing = list(id)
        if let newest = existing.first {
            if self.text(id, newest) == text { return false }
            if case .edit = reason, now.timeIntervalSince(newest.date) < Self.interval { return false }
        }
        do { try FileManager.default.createDirectory(at: dir(id), withIntermediateDirectories: true) } catch { return false }
        var name = Self.stamp(now) + ".sql"
        var n = 1
        while FileManager.default.fileExists(atPath: dir(id).appendingPathComponent(name).path) {
            name = Self.stamp(now) + "-\(n).sql"
            n += 1
        }
        do { try ConsoleFolder.writeAtomically(text, to: dir(id).appendingPathComponent(name)) } catch { return false }
        prune(id)
        return true
    }

    private func prune(_ id: UUID) {
        let labelled = labels(id)
        let plain = list(id).filter { labelled[$0.file] == nil }
        for s in plain.dropFirst(Self.keep) { try? FileManager.default.removeItem(at: dir(id).appendingPathComponent(s.file)) }
    }

    public func setLabel(_ id: UUID, _ s: Snapshot, _ label: String?) {
        var l = labels(id)
        let t = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        l[s.file] = t.isEmpty ? nil : t
        writeLabels(id, l)
    }

    public func delete(_ id: UUID, _ s: Snapshot) {
        try? FileManager.default.removeItem(at: dir(id).appendingPathComponent(s.file))
        var l = labels(id)
        if l.removeValue(forKey: s.file) != nil { writeLabels(id, l) }
    }
}
