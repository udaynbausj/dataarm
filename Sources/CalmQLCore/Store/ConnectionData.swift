import Foundation

/// Deleting a saved connection must leave nothing of it on disk: its consoles, their history, query history,
/// favourites, boards, diagram layouts, remembered settings and password can all hold real SQL and table names.
///
/// Each store removes its own files. After that a sweep walks the whole store folder for anything that still
/// has the connection's id in its name or its text, so a file added later by some new feature is found too.
/// Files are deleted for real, not moved to the Trash.
public enum ConnectionData {
    public struct Report: Sendable {
        /// What was removed, in plain words.
        public var removed: [String] = []
        /// Things that could not be removed (the reason is in the text).
        public var problems: [String] = []
        /// Files that still mention the connection after everything was removed.
        public var leftovers: [URL] = []

        public var isClean: Bool { problems.isEmpty && leftovers.isEmpty }
    }

    /// Removes everything saved for connection `id` under `directory` (the store folder), plus its password.
    /// Favourites and boards that belong to every connection stay.
    /// Settings kept outside the folder (the app's preferences) are removed by the caller first, with `scrub`.
    public static func removeEverything(for id: UUID, in directory: URL, saved: SavedQueries,
                                        boards: MetricsBoardStore, secrets: SecretStore) async -> Report {
        var report = Report()
        let fm = FileManager.default

        func attempt(_ what: String, _ work: () async throws -> Int) async {
            do {
                let n = try await work()
                if n > 0 { report.removed.append(what) }
            } catch {
                report.problems.append("\(what): \(error.localizedDescription)")
            }
        }
        func removeItem(_ url: URL, _ what: String) {
            guard fm.fileExists(atPath: url.path) else { return }
            do { try fm.removeItem(at: url); report.removed.append(what) } catch {
                report.problems.append("\(what): \(error.localizedDescription)")
            }
        }

        let name = id.uuidString
        await attempt("favourites") { try await saved.deleteAll(for: id) }
        await attempt("boards") { try await boards.deleteBoards(for: id) }

        // The consoles folder holds the .sql files, the index and every console's local history.
        removeItem(directory.appendingPathComponent("consoles", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true), "consoles and their local history")
        removeItem(directory.appendingPathComponent("History", isDirectory: true)
            .appendingPathComponent("history-\(name).jsonl"), "query history")
        // Older versions kept consoles in these. They are only read once, to move them over.
        removeItem(directory.appendingPathComponent("Consoles", isDirectory: true)
            .appendingPathComponent("consoles-\(name).json"), "old console file")
        removeItem(directory.appendingPathComponent("Scratchpads", isDirectory: true)
            .appendingPathComponent("scratchpads-\(name).json"), "old scratchpad file")
        removeItem(directory.appendingPathComponent("Drafts", isDirectory: true)
            .appendingPathComponent("drafts-\(name).json"), "old draft file")
        let diagrams = directory.appendingPathComponent("diagrams", isDirectory: true)
        for file in (try? fm.contentsOfDirectory(atPath: diagrams.path)) ?? [] where file.lowercased().hasPrefix(name.lowercased() + "-") {
            removeItem(diagrams.appendingPathComponent(file), "diagram layout")
        }

        do { try secrets.deletePassword(for: id) } catch {
            report.problems.append("password: \(error.localizedDescription)")
        }

        sweep(for: id, in: directory, report: &report)
        return report
    }

    /// Deletes anything left whose name has the id, then lists files whose text still has it.
    private static func sweep(for id: UUID, in directory: URL, report: inout Report) {
        let fm = FileManager.default
        let needle = id.uuidString.lowercased()
        let needleData = Data(needle.utf8)
        // Two passes: names first (a folder removal takes its files with it), then text.
        for _ in 0..<2 {
            guard let walker = fm.enumerator(at: directory, includingPropertiesForKeys: nil, options: []) else { return }
            var byName: [URL] = []
            for case let url as URL in walker where url.lastPathComponent.lowercased().contains(needle) {
                byName.append(url)
                walker.skipDescendants()
            }
            for url in byName {
                do { try fm.removeItem(at: url); report.removed.append("leftover \(url.lastPathComponent)") } catch {
                    report.problems.append("\(url.lastPathComponent): \(error.localizedDescription)")
                }
            }
            if byName.isEmpty { break }
        }
        guard let walker = fm.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
        for case let url as URL in walker {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
            if Self.contains(data, needleData) { report.leftovers.append(url) }
        }
    }

    /// Case-insensitive search for ASCII `needle` (lower case) in `data`.
    private static func contains(_ data: Data, _ needle: Data) -> Bool {
        if data.range(of: needle) != nil { return true }
        return data.range(of: Data(String(decoding: needle, as: UTF8.self).uppercased().utf8)) != nil
    }

    // MARK: Remembered settings

    /// `values` without anything that belongs to connection `id`:
    /// keys with the id in them, the id as an item of a list, and lines that mention it in a multi-line text.
    /// Returns what is left.
    public static func scrub(_ values: [String: Any], id: UUID) -> [String: Any] {
        let needle = id.uuidString.lowercased()
        func has(_ s: String) -> Bool { s.lowercased().contains(needle) }
        var out: [String: Any] = [:]
        for (key, value) in values {
            if has(key) { continue }
            switch value {
            case let list as [String]:
                out[key] = list.filter { !has($0) }
            case let text as String where text.contains("\n"):
                out[key] = text.split(separator: "\n", omittingEmptySubsequences: false)
                    .filter { !has(String($0)) }.joined(separator: "\n")
            case let text as String where text.lowercased() == needle:
                continue
            default:
                out[key] = value
            }
        }
        return out
    }
}
