import Foundation

/// Everything that goes into the problem report. Only numbers, versions and kinds: no SQL, no message text,
/// no host, user, database, table or connection names, no paths, no passwords.
public struct ProblemReportFacts: Sendable {
    public var version: String
    public var build: String
    public var commit: String
    public var macOS: String
    public var chip: String
    public var memoryBytes: UInt64?
    public var secondsOpen: TimeInterval
    /// The MySQL version string of each open connection.
    public var serverVersions: [String]
    public var problems: [ProblemEntry]
    public var now: Date

    public init(version: String, build: String, commit: String, macOS: String, chip: String, memoryBytes: UInt64?,
                secondsOpen: TimeInterval, serverVersions: [String], problems: [ProblemEntry], now: Date = Date()) {
        self.version = version
        self.build = build
        self.commit = commit
        self.macOS = macOS
        self.chip = chip
        self.memoryBytes = memoryBytes
        self.secondsOpen = secondsOpen
        self.serverVersions = serverVersions
        self.problems = problems
        self.now = now
    }
}

public enum ProblemReport {
    /// The exact text the window shows and Copy copies.
    public static func text(_ f: ProblemReportFacts) -> String {
        var lines: [String] = []
        lines.append("DataArm \(clean(f.version)) (build \(clean(f.build)), commit \(clean(f.commit)))")
        lines.append("macOS: \(clean(f.macOS))")
        lines.append("Chip: \(clean(f.chip))")
        lines.append("Memory in use: " + (f.memoryBytes.map(megabytes) ?? "unknown"))
        lines.append("Open for: \(duration(f.secondsOpen))")
        lines.append("Connections open: \(f.serverVersions.count)")
        for (i, v) in f.serverVersions.enumerated() { lines.append("  \(i + 1). MySQL \(clean(v))") }
        lines.append("")
        if f.problems.isEmpty {
            lines.append("Problems since DataArm opened: none")
        } else {
            lines.append("Last \(f.problems.count) problem\(f.problems.count == 1 ? "" : "s") (time, kind, MySQL error number):")
            let stamp = ISO8601DateFormatter()
            stamp.timeZone = .current
            for p in f.problems {
                lines.append("  \(stamp.string(from: p.time))  \(p.kind)  " + (p.code.map { "error \($0)" } ?? "no number"))
            }
        }
        lines.append("")
        lines.append("This report has no SQL, messages, names, hosts, users or passwords.")
        return lines.joined(separator: "\n")
    }

    /// Keeps only characters a version string needs, and cuts it short. A server could put anything in its
    /// version text, and this report must not carry a name by accident.
    public static func clean(_ s: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_+~() ")
        let kept = String(s.filter { allowed.contains($0) }.prefix(48)).trimmingCharacters(in: .whitespaces)
        return kept.isEmpty ? "unknown" : kept
    }

    static func megabytes(_ bytes: UInt64) -> String { "\(bytes / 1_048_576) MB" }

    static func duration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s < 60 { return "\(s) s" }
        if s < 3600 { return "\(s / 60) min" }
        return "\(s / 3600) h \((s % 3600) / 60) min"
    }
}
