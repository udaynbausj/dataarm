import AppKit
import Darwin
import Foundation
import DataArmCore

/// Version, build and commit of this app, read from Info.plist. The rest of the app asks here.
/// `make app` writes the values; a plain `swift run` has none, so it says "dev".
enum AppInfo {
    private static let info = Bundle.main.infoDictionary ?? [:]

    /// The version people read, like "0.1.0".
    static let version: String = (info["CFBundleShortVersionString"] as? String) ?? "dev"
    /// The build number: how many commits the source had when this was built.
    static let build: String = (info["CFBundleVersion"] as? String) ?? "0"
    static var buildNumber: Int { Int(build) ?? 0 }
    /// The short commit hash, with "-dirty" when the source had uncommitted changes.
    static let commit: String = (info["DataArmCommit"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "unknown"

    /// Where to look for a newer build. Nil (the default) means the update feature is not in this app.
    static let updateAddress: URL? = (info["DataArmUpdateURL"] as? String).flatMap(UpdateFeed.validAddress)

    /// "0.1.0 (153)"
    static var versionLine: String { "\(version) (\(build))" }

    /// When this run began, for "how long the app has been open".
    static let launchedAt = Date()

    /// Options for the standard About panel: "Version 0.1.0 (153)" and the commit under it.
    static func aboutOptions() -> [NSApplication.AboutPanelOptionKey: Any] {
        let credits = NSAttributedString(
            string: "Commit \(commit)",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor,
                         .paragraphStyle: { let p = NSMutableParagraphStyle(); p.alignment = .center; return p }()])
        return [.applicationName: "DataArm", .applicationVersion: version, .version: build, .credits: credits]
    }
}

/// What the Report a Problem window needs to know about this process.
enum ProcessFacts {
    /// "arm64", "x86_64", or "x86_64 (running under Rosetta)".
    static var chip: String {
        #if arch(arm64)
        return "arm64"
        #else
        var translated: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let rosetta = sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0 && translated == 1
        return rosetta ? "x86_64 (running under Rosetta)" : "x86_64"
        #endif
    }

    static var macOS: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        var text = "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        var size = 0
        if sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 0 {
            var buffer = [CChar](repeating: 0, count: size)
            if sysctlbyname("kern.osversion", &buffer, &size, nil, 0) == 0 { text += " (\(String(cString: buffer)))" }
        }
        return text
    }

    /// Memory this app is charged for (`phys_footprint`), the number Activity Monitor shows as "Memory".
    static var footprintBytes: UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }
}
