import AppKit

/// Why a tool is not refreshing right now.
enum ToolPauseReason: Equatable {
    /// The tab is not the one on screen.
    case tabHidden
    /// The window is covered, minimised, or the app has been in the background for over a minute.
    case windowInBackground
}

/// A root view that tells its owner when the tool inside it can be seen. Tools pause their refreshing when it
/// cannot: another tab is selected, the window is covered or minimised, or the app has been inactive for
/// more than a minute.
///
/// Screenshot and self-test runs never come to the front, so they ignore covering and inactivity.
@MainActor
class VisibilityView: NSView {
    /// Called when the pause reason changes. `nil` means visible.
    var onVisibilityChange: ((ToolPauseReason?) -> Void)?
    private(set) var pauseReason: ToolPauseReason? = .tabHidden

    /// How long the app may be in the background before tools pause.
    static var inactiveGrace: TimeInterval = 60

    static let ignoresWindowState: Bool = {
        let a = CommandLine.arguments
        return a.contains("--screenshot-dir") || a.contains("--selftest-tools")
    }()

    private var inactiveSince: Date?
    private var graceTimer: Timer?
    private var observers: [NSObjectProtocol] = []

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        graceTimer?.invalidate()
        graceTimer = nil
        if let window {
            let center = NotificationCenter.default
            let names: [(Notification.Name, AnyObject?)] = [
                (NSWindow.didChangeOcclusionStateNotification, window),
                (NSWindow.didMiniaturizeNotification, window),
                (NSWindow.didDeminiaturizeNotification, window),
                (NSApplication.didBecomeActiveNotification, nil),
                (NSApplication.didResignActiveNotification, nil),
            ]
            for (name, object) in names {
                observers.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] note in
                    MainActor.assumeIsolated { self?.stateChanged(note.name) }
                })
            }
            inactiveSince = NSApp.isActive ? nil : Date()
        }
        recompute()
    }

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    private func stateChanged(_ name: Notification.Name) {
        if name == NSApplication.didResignActiveNotification {
            inactiveSince = Date()
            graceTimer?.invalidate()
            graceTimer = Timer.scheduledTimer(withTimeInterval: Self.inactiveGrace + 0.5, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.recompute() }
            }
        } else if name == NSApplication.didBecomeActiveNotification {
            inactiveSince = nil
            graceTimer?.invalidate()
            graceTimer = nil
        }
        recompute()
    }

    private func recompute() {
        let reason: ToolPauseReason?
        if window == nil {
            reason = .tabHidden
        } else if Self.ignoresWindowState {
            reason = nil
        } else if let w = window, w.isMiniaturized || !w.occlusionState.contains(.visible) {
            reason = .windowInBackground
        } else if let since = inactiveSince, Date().timeIntervalSince(since) >= Self.inactiveGrace {
            reason = .windowInBackground
        } else {
            reason = nil
        }
        guard reason != pauseReason else { return }
        pauseReason = reason
        onVisibilityChange?(reason)
    }
}
