import Foundation
import DataArmCore

/// Small remembered settings (the environment pick, collapsed folders). Normally `UserDefaults`.
/// With `--store-dir` they live in a file in that folder, so test runs never touch the user's defaults.
final class AppPreferences {
    private let fileURL: URL?
    private var values: [String: Any] = [:]

    init(directory: URL?) {
        if let directory {
            fileURL = directory.appendingPathComponent("preferences.json")
            if let url = fileURL, let data = try? Data(contentsOf: url),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                values = dict
            }
        } else {
            fileURL = nil
        }
    }

    func string(_ key: String) -> String? {
        fileURL == nil ? UserDefaults.standard.string(forKey: key) : values[key] as? String
    }

    func strings(_ key: String) -> [String] {
        fileURL == nil ? (UserDefaults.standard.stringArray(forKey: key) ?? []) : (values[key] as? [String] ?? [])
    }

    func set(_ value: Any, for key: String) {
        guard let url = fileURL else {
            UserDefaults.standard.set(value, forKey: key)
            return
        }
        values[key] = value
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: values) { try? data.write(to: url, options: .atomic) }
    }

    /// Removes every remembered setting that belongs to one connection (see `ConnectionData.scrub`).
    func forget(connection id: UUID) {
        if let url = fileURL {
            values = ConnectionData.scrub(values, id: id)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONSerialization.data(withJSONObject: values) { try? data.write(to: url, options: .atomic) }
            return
        }
        // Only this app's own keys, not the system-wide ones every app sees.
        guard let domain = Bundle.main.bundleIdentifier,
              let stored = UserDefaults.standard.persistentDomain(forName: domain) else { return }
        let kept = ConnectionData.scrub(stored, id: id)
        for (key, old) in stored {
            guard let new = kept[key] else { UserDefaults.standard.removeObject(forKey: key); continue }
            if !(new as AnyObject).isEqual(old) { UserDefaults.standard.set(new, forKey: key) }
        }
    }
}
