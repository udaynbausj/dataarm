import AppKit
import CalmQLCore

/// The first window: app name on the left, saved connections on the right.
@MainActor
final class WelcomeWindowController: NSWindowController, NSWindowDelegate {
    private let welcomeVC: WelcomeViewController

    init(services: AppServices) {
        welcomeVC = WelcomeViewController(services: services)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 520),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.contentViewController = welcomeVC
        window.setContentSize(NSSize(width: 820, height: 520))
        window.minSize = NSSize(width: 700, height: 420)
        window.title = "CalmQL"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        if let size = services.options.welcomeSize {
            window.setContentSize(size) // a look-at-it run: never read or write the saved frame
        } else {
            if !window.setFrameUsingName("CalmQL.Welcome") { window.center() }
            window.setFrameAutosaveName("CalmQL.Welcome")
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        welcomeVC.reload()
    }

    var viewController: WelcomeViewController { welcomeVC }
    func beginNewConnection() { welcomeVC.newConnection() }
    func beginEditFirstConnection() { welcomeVC.editFirstConnection() }
    func beginImport(_ source: ImportSource) { welcomeVC.importFrom(source) }
    /// The Import button's menu, for tests.
    var importMenu: NSMenu { welcomeVC.importMenu() }
    func beginProdConfirmDemo() { welcomeVC.showProdConfirmForDemo() }

    /// ⌘W on this window closes it. The app keeps running.
    @objc func closeTab(_ sender: Any?) { window?.performClose(nil) }
}
