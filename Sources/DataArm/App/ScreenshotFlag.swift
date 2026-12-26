import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Test aid: `--screenshot-dir <dir> [--screenshot-delay <seconds>] [--screenshot-name <prefix>]` writes a PNG
/// of each of this app's own windows (sheets and the palette included) and then quits. It needs no Screen
/// Recording permission, because an app may always read its own windows.
@MainActor
enum ScreenshotFlag {
    static func runIfRequested(arguments: [String] = CommandLine.arguments) {
        func value(_ flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        guard let path = value("--screenshot-dir") else { return }
        let dir = URL(fileURLWithPath: path, isDirectory: true)
        let delay = value("--screenshot-delay").flatMap(Double.init) ?? 3.0
        let prefix = value("--screenshot-name") ?? "shot"
        // `--screenshot-times 0.05,0.2,0.8` writes one set of PNGs per time, measured from launch.
        let times = value("--screenshot-times")?.split(separator: ",").compactMap { Double($0) }
        let keep = arguments.contains("--screenshot-keep")

        // Capture windows sit behind the wallpaper (`QuietRun`), but an open menu is on top of everything. None of
        // them may react to the mouse of whoever is using the Mac: clicks pass through. Windows, sheets and popovers
        // open at different times, so keep applying this for the whole run.
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                for window in NSApp.windows where !window.ignoresMouseEvents {
                    window.ignoresMouseEvents = true
                }
            }
        }

        func capture(label: String) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var windows: [NSWindow] = []
            for w in NSApp.windows where w.isVisible {
                windows.append(w)
                windows.append(contentsOf: w.sheets)
                windows.append(contentsOf: w.childWindows ?? [])
            }
            // A sheet waiting its turn has no window number yet (-1).
            windows = windows.filter { $0.windowNumber > 0 }
            var numbers = windows.map { CGWindowID($0.windowNumber) }
            var titles = windows.map { $0.title.isEmpty ? String(describing: type(of: $0)) : $0.title }
            // Open menus are windows of this process too, but not in NSApp.windows.
            let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            for d in info where (d[kCGWindowOwnerPID as String] as? Int32) == getpid() {
                if let n = d[kCGWindowNumber as String] as? CGWindowID, !numbers.contains(n),
                   let b = d[kCGWindowBounds as String] as? [String: CGFloat], (b["Width"] ?? 0) > 40, (b["Height"] ?? 0) > 40 {
                    numbers.append(n)
                    titles.append("menu or popup")
                }
            }
            var n = 0
            for (number, title) in zip(numbers, titles) {
                guard let image = CGWindowListCreateImage(.null, .optionIncludingWindow, number,
                                                          [.boundsIgnoreFraming, .bestResolution]) else { continue }
                n += 1
                let url = dir.appendingPathComponent("\(prefix)\(label)-\(n).png")
                guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { continue }
                CGImageDestinationAddImage(dest, image, nil)
                CGImageDestinationFinalize(dest)
                print("wrote \(url.path) (\(title))")
            }
            fflush(stdout)
        }

        if let times, !times.isEmpty {
            for t in times {
                DispatchQueue.main.asyncAfter(deadline: .now() + t) { capture(label: "-t\(Int((t * 1000).rounded()))ms") }
            }
            if !keep {
                DispatchQueue.main.asyncAfter(deadline: .now() + (times.max() ?? 0) + 0.5) { NSApp.terminate(nil) }
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            capture(label: "")
            if !keep { NSApp.terminate(nil) }
        }
    }
}
