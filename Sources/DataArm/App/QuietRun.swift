import AppKit

/// Self-test, screenshot and benchmark runs. Somebody is working on this Mac while they run, so such a run
/// must never take the keyboard, show a Dock icon or put a window over other apps. An open menu is the exception:
/// macOS always draws it on top, so `--shell-menu` and `--console-ui menu` still show one, for two seconds or more.
@MainActor
enum QuietRun {
    static let isOn = CommandLine.arguments.contains {
        $0.hasPrefix("--selftest") || ["--screenshot-dir", "--snapshot", "--bench", "--bench-only"].contains($0)
    }

    /// Call before `NSApplication.shared` exists. The app tells macOS what kind of app it is the moment that object is
    /// made; `setActivationPolicy` comes too late, after it was already announced as a normal app with a Dock icon.
    static func prepare() {
        guard isOn else { return }
        if let info = CFBundleGetInfoDictionary(CFBundleGetMainBundle()) {
            (info as NSDictionary as? NSMutableDictionary)?["LSUIElement"] = "1"
        }
        // Nobody can see such a run to close it, so it always ends by itself.
        DispatchQueue.main.asyncAfter(deadline: .now() + 180) { print("timed out after 180 s"); fflush(stdout); exit(2) }
        // A sheet pulls its window onto the screen, even one that was never shown.
        NotificationCenter.default.addObserver(forName: NSWindow.willBeginSheetNotification, object: nil, queue: nil) { note in
            MainActor.assumeIsolated {
                guard let parent = note.object as? NSWindow else { return }
                hide(parent)
                parent.sheets.forEach(hide)
                DispatchQueue.main.async { parent.sheets.forEach(hide) }
            }
        }
    }

    /// Behind the wallpaper: still drawn, so it can be captured, but never seen.
    static func hide(_ window: NSWindow) {
        guard isOn else { return }
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
    }
}

extension NSWindow {
    /// Shows the window in front, ready for typing. In a quiet run nobody sees it.
    func present() {
        guard QuietRun.isOn else { return makeKeyAndOrderFront(nil) }
        QuietRun.hide(self)
        orderBack(nil)
    }
}
