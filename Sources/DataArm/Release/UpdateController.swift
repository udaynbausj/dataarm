import AppKit
import DataArmCore

/// Tells the person that a newer build exists. It never downloads or installs anything.
/// With no feed address in Info.plist the whole feature is off: no menu item, no network.
@MainActor
final class UpdateController {
    static let lastCheckKey = "updateLastCheck"

    /// A canned answer for tests (`--update-feed-json '<json>'`). It also turns the feature on.
    let fakeFeed: Data?
    let address: URL?

    var isEnabled: Bool { address != nil || fakeFeed != nil }

    init(arguments: [String] = CommandLine.arguments, address: URL? = AppInfo.updateAddress) {
        if let i = arguments.firstIndex(of: "--update-feed-json"), i + 1 < arguments.count {
            fakeFeed = Data(arguments[i + 1].utf8)
        } else {
            fakeFeed = nil
        }
        self.address = address
    }

    /// The quiet check at launch: at most once a day, and never in a test or demo run
    /// (any `--` flag: `--store-dir`, `--screenshot-dir`, `--selftest-*`, ...).
    static func launchCheckAllowed(arguments: [String], address: URL?, lastCheck: Date?, now: Date = Date()) -> Bool {
        guard address != nil else { return false }
        if arguments.dropFirst().contains(where: { $0.hasPrefix("--") }) { return false }
        return UpdateSchedule.isDue(lastCheck: lastCheck, now: now)
    }

    func checkAtLaunch(arguments: [String] = CommandLine.arguments) {
        if fakeFeed != nil { Task { await run(manual: false) }; return }
        let last = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date
        guard Self.launchCheckAllowed(arguments: arguments, address: address, lastCheck: last) else { return }
        Task { await run(manual: false) }
    }

    /// App menu ▸ Check for Updates…
    func checkNow() { Task { await run(manual: true) } }

    private func run(manual: Bool) async {
        let result: Result<UpdateNotice, UpdateFeedError>
        if let fakeFeed {
            result = Result { try UpdateFeed.parse(fakeFeed) }.mapError { ($0 as? UpdateFeedError) ?? .unreadable }
        } else if let address {
            // The request runs on URLSession's own queue, not on the main thread.
            result = await Task.detached { () -> Result<UpdateNotice, UpdateFeedError> in
                do { return .success(try await UpdateFeed.fetch(from: address)) } catch {
                    return .failure((error as? UpdateFeedError) ?? .unreadable)
                }
            }.value
            if case .success = result { UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey) }
        } else {
            return
        }
        report(result, manual: manual)
    }

    /// What the person sees. The quiet check says nothing unless a newer build exists.
    func report(_ result: Result<UpdateNotice, UpdateFeedError>, manual: Bool, retries: Int = 0) {
        // At launch no window may be on screen yet (a connection can still be opening): try again for a while.
        guard let window = Self.targetWindow() else {
            guard retries < 50 else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                self.report(result, manual: manual, retries: retries + 1)
            }
            return
        }
        switch result {
        case .success(let notice) where notice.isNewer(than: AppInfo.buildNumber):
            UpdateNoticeView.place(in: window).show(newer: notice)
        case .success:
            if manual { UpdateNoticeView.place(in: window).show(message: "DataArm is up to date", detail: "You have \(AppInfo.versionLine).") }
        case .failure(let error):
            if manual {
                UpdateNoticeView.place(in: window).show(message: "Could not check for updates", detail: error.plainMessage,
                                                        symbol: "exclamationmark.triangle.fill")
            }
        }
    }

    /// The main window when it is on screen, else the welcome window if that is. Nil when neither is showing.
    static func targetWindow() -> NSWindow? {
        guard let services = AppServices.shared else { return nil }
        if let w = services.mainWindow?.window, w.isVisible { return w }
        if let w = services.welcome?.window, w.isVisible { return w }
        return nil
    }
}
