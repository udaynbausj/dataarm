import AppKit

/// Menu commands that tab content can handle. The menu sends them to the first responder (target nil),
/// so a tab only has to implement the method on its view, its view controller or the content object itself.
/// The workspace also forwards them to the active tab when focus is somewhere else (e.g. the sidebar).
/// A menu item is greyed out when nothing in the chain implements its method.
@objc protocol DataArmTabCommands {
    @objc optional func runQuery(_ sender: Any?)
    @objc optional func explainPlan(_ sender: Any?)
    @objc optional func explainAnalyze(_ sender: Any?)
    @objc optional func cancelQuery(_ sender: Any?)
    @objc optional func exportResults(_ sender: Any?)
    @objc optional func applyEdits(_ sender: Any?)
    /// ⌥⌘L: lay out the selection, or the whole console.
    @objc optional func reformatSQL(_ sender: Any?)
    /// Also sent to the tab; the workspace falls back to reloading the schema when the tab does not handle it.
    @objc optional func refresh(_ sender: Any?)
}

/// Commands the workspace window controller handles itself.
@objc protocol DataArmWorkspaceCommands {
    @objc optional func newQueryTab(_ sender: Any?)
    @objc optional func closeTab(_ sender: Any?)
    @objc optional func openTable(_ sender: Any?)
    @objc optional func reloadSchema(_ sender: Any?)
    @objc optional func selectTab(_ sender: Any?)
    @objc optional func selectNextTab(_ sender: Any?)
    @objc optional func selectPreviousTab(_ sender: Any?)
    @objc optional func toggleSidebar(_ sender: Any?)
    @objc optional func toggleServices(_ sender: Any?)
    /// The right island: Consoles (with Favourites and History).
    @objc optional func toggleScratchpads(_ sender: Any?)
    @objc optional func showHistory(_ sender: Any?)
    @objc optional func disconnect(_ sender: Any?)
    @objc optional func reconnect(_ sender: Any?)
}

/// Commands the app delegate handles.
@objc protocol DataArmAppCommands {
    @objc optional func newConnection(_ sender: Any?)
    @objc optional func importFromDataGrip(_ sender: Any?)
    @objc optional func importFromWorkbench(_ sender: Any?)
    @objc optional func showWelcome(_ sender: Any?)
    @objc optional func showAbout(_ sender: Any?)
    @objc optional func checkForUpdates(_ sender: Any?)
    @objc optional func reportProblem(_ sender: Any?)
}

extension Notification.Name {
    /// Posted after the session was reopened (Reconnect). Tabs should open fresh database connections.
    /// `object` is the `Session`.
    static let dataArmSessionReconnected = Notification.Name("dataarm.sessionReconnected")
}
