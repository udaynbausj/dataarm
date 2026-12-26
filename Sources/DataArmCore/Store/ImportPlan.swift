import Foundation

/// What one program's import found.
public struct ImportCandidates: Sendable {
    public var profiles: [ConnectionProfile]
    public var skipped: [WorkbenchImport.Skipped]
    /// Passwords an old Workbench file held as plain text. Saved into DataArm's own Keychain item at import.
    public var filePasswords: [UUID: String]

    public init(profiles: [ConnectionProfile], skipped: [WorkbenchImport.Skipped] = [], filePasswords: [UUID: String] = [:]) {
        self.profiles = profiles; self.skipped = skipped; self.filePasswords = filePasswords
    }
}

/// The program we import from: its name, where we look, and how to find its connections.
/// The import dialogs and steps are the same for every source; only this description differs.
public struct ImportSource: Sendable {
    public var name: String
    /// Where we look when no file was chosen, in words.
    public var lookedIn: String
    /// True when a person can point us at a file (a teammate's export).
    public var canChooseFile: Bool
    public var find: @Sendable (_ file: URL?) -> ImportCandidates

    public init(name: String, lookedIn: String, canChooseFile: Bool,
                find: @escaping @Sendable (URL?) -> ImportCandidates) {
        self.name = name; self.lookedIn = lookedIn
        self.canChooseFile = canChooseFile; self.find = find
    }

    public static let dataGrip = ImportSource(
        name: "DataGrip",
        lookedIn: "~/DataGripProjects and ~/Library/Application Support/JetBrains",
        canChooseFile: false
    ) { _ in
        var found = DataGripImport.profiles(fromFiles: DataGripImport.findDataSourceFiles(),
                                            sshConfigFiles: DataGripImport.findSSHConfigFiles())
        for i in found.indices {
            found[i].importedPassword = KeychainItem(service: DataGripPasswords.service(for: found[i].id), account: nil)
        }
        return ImportCandidates(profiles: found)
    }

    /// `defaultFile` is where we look when no file was chosen; a test points it away from the real one.
    public static func workbench(defaultFile: URL = WorkbenchImport.defaultFile) -> ImportSource {
        ImportSource(
            name: "MySQL Workbench",
            lookedIn: WorkbenchImport.defaultLookedIn,
            canChooseFile: true
        ) { file in
            let r = WorkbenchImport.profiles(fromFile: file ?? defaultFile)
            var plain: [UUID: String] = [:]
            for e in r.entries { if let pw = e.filePassword, !pw.isEmpty { plain[e.profile.id] = pw } }
            return ImportCandidates(profiles: r.profiles, skipped: r.skipped, filePasswords: plain)
        }
    }
}

extension WorkbenchImport {
    /// The default file as shown to people.
    public static let defaultLookedIn = "~/Library/Application Support/MySQL/Workbench/connections.xml"
}

/// What the import sheet shows, decided without any window.
public struct ImportPrompt: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case close, chooseFile, importConnections
    }
    public struct Button: Equatable, Sendable {
        public var title: String
        public var action: Action
    }
    public var title: String
    public var text: String
    /// The first button is the default one.
    public var buttons: [Button]
}

public enum ImportPlan {
    /// "2 skipped: local socket connections are not supported." One sentence per reason, most first.
    public static func skippedText(_ skipped: [WorkbenchImport.Skipped]) -> String {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for s in skipped {
            if counts[s.reason] == nil { order.append(s.reason) }
            counts[s.reason, default: 0] += 1
        }
        let sorted = order.enumerated().sorted { (counts[$0.element]!, -$0.offset) > (counts[$1.element]!, -$1.offset) }.map(\.element)
        return sorted.map { "\(counts[$0]!) skipped: \($0)." }.joined(separator: " ")
    }

    private static func plural(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }

    /// `existing`: ids already saved. `chosenFile`: the file the person picked, if any.
    public static func decide(source: ImportSource, found: ImportCandidates, existing: Set<UUID>, chosenFile: URL? = nil) -> ImportPrompt {
        let name = source.name
        let skippedLine = found.skipped.isEmpty ? "" : skippedText(found.skipped)
        let fresh = found.profiles.filter { !existing.contains($0.id) }

        if found.profiles.isEmpty {
            let place = chosenFile.map { $0.path } ?? source.lookedIn
            var text = "DataArm looked in \(place)."
            let title: String
            if found.skipped.isEmpty {
                title = "No \(name) connections found"
                if source.canChooseFile { text += " If someone sent you a connections file, choose it." }
            } else {
                title = "Nothing to import from \(name)"
                text += " " + skippedLine
            }
            let buttons = source.canChooseFile
                ? [ImportPrompt.Button(title: "Choose File…", action: .chooseFile), .init(title: "Cancel", action: .close)]
                : [ImportPrompt.Button(title: "OK", action: .close)]
            return ImportPrompt(title: title, text: text, buttons: buttons)
        }

        let foundText = "Found \(plural(found.profiles.count, "MySQL connection")) in \(name)"
        if fresh.isEmpty {
            var text = "\(foundText), and all of them are already in DataArm."
            if !skippedLine.isEmpty { text += " " + skippedLine }
            return ImportPrompt(title: "Everything is already imported", text: text, buttons: [.init(title: "OK", action: .close)])
        }

        let prod = fresh.filter { $0.environment == .production }.count
        var text = "Found \(plural(found.profiles.count, "MySQL connection")); \(fresh.count) \(fresh.count == 1 ? "is" : "are") new."
        if prod > 0 { text += " \(plural(prod, "production connection")) will be read-only." }
        if !skippedLine.isEmpty { text += " " + skippedLine }
        // A blank line, so the counts and the password note read as two things.
        text += "\n\nDataArm does not read any password now. The first time you open a connection, macOS asks you once to let DataArm read that connection's password from \(name). Choose Allow, and DataArm keeps its own copy."
        return ImportPrompt(title: "Import \(plural(fresh.count, "connection")) from \(name)?", text: text, buttons: [
            .init(title: "Import", action: .importConnections),
            .init(title: "Cancel", action: .close)])
    }

    public struct Outcome: Equatable, Sendable {
        /// New connections saved by this step.
        public var added: Int
        /// The line to show afterwards.
        public var message: String
    }

    /// Does what a button of the prompt means. `.close` and `.chooseFile` do nothing here.
    /// No password is read from another program; only plain-text file passwords go into DataArm's own store.
    public static func perform(_ action: ImportPrompt.Action, source: ImportSource, found: ImportCandidates,
                               store: ConnectionStore, secrets: SecretStore) async throws -> Outcome? {
        switch action {
        case .close, .chooseFile:
            return nil
        case .importConnections:
            _ = try? await store.load()
            let existing = Set(await store.profiles.map(\.id))
            let fresh = found.profiles.filter { !existing.contains($0.id) }
            // A production connection is read-only from the start.
            let safe = fresh.map { p -> ConnectionProfile in
                var c = p
                if c.environment == .production { c.readOnly = true }
                return c
            }
            let added = try await store.addIfMissing(safe)
            // Only for connections just added: writing DataArm's own item never asks, and an existing one keeps its password.
            let kept = Set(await store.profiles.map(\.id))
            for p in fresh where kept.contains(p.id) {
                if let pw = found.filePasswords[p.id] { try? secrets.setPassword(pw, for: p.id) }
            }
            if added == 0 { return Outcome(added: 0, message: "Imported 0 connections.") }
            return Outcome(added: added, message: "Imported \(plural(added, "connection")). Each password is read the first time you open that connection.")
        }
    }
}
