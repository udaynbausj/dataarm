import AppKit
import DataArmCore

/// What the workspace needs from the content of one tab. The real table, query and structure tabs
/// implement this; the shell does not know anything else about them.
///
/// Menu commands (`runQuery:`, `cancelQuery:`, `exportResults:`, `applyEdits:`, `refresh:`, see `DataArmTabCommands`)
/// are plain `@objc` methods. Implement them on the content object (if it is an `NSObject`), on its `view`,
/// or on a view controller in that view's responder chain.
@MainActor
protocol WorkspaceTabContent: AnyObject {
    var tabTitle: String { get }
    var tabIcon: NSImage? { get }
    var view: NSView { get }
    var hasUnsavedChanges: Bool { get }
    /// Called before the tab closes. Return `false` to keep it open (e.g. the user chose Cancel in a
    /// "save changes?" sheet). Release connections here.
    func tabWillClose() async -> Bool
    /// Called after the user closed this one tab; not when the whole window closes or the app quits.
    func tabDidClose()
}

extension WorkspaceTabContent {
    func tabDidClose() {}
}

/// What the workspace gives a tab so it can talk back. One per workspace window.
@MainActor
final class WorkspaceContext {
    let session: Session
    /// Kept in step with the connection when it is renamed, recoloured or its environment changes.
    var profile: ConnectionProfile {
        didSet { if oldValue.readOnly != profile.readOnly { NotificationCenter.default.post(name: .dataArmConnectionReadOnlyDidChange, object: self) } }
    }
    /// The saved settings allow writes, but this connection is still read-only until it reconnects.
    var writeAfterReconnect = false
    /// The database chosen in the toolbar right now: where new scratchpads start.
    fileprivate(set) var currentDatabase: String?

    /// Left side of the status bar ("1,000 rows · 12 ms"). `nil` clears it.
    func setStatusMessage(_ text: String?) { statusHandler?(text) }
    /// Call when the tab's title, icon or `hasUnsavedChanges` changed so the tab bar redraws.
    func contentDidChange(_ content: WorkspaceTabContent) { changeHandler?(content) }
    func openTable(_ table: TableSummary, inNewTab: Bool = false) { openTableHandler?(table, inNewTab) }
    func openQueryTab(initialSQL: String?) { openQueryHandler?(initialSQL) }
    func showStructure(of table: TableSummary) { structureHandler?(table) }
    /// Makes `name` the workspace's database (toolbar, sidebar), e.g. after a `USE` in a query tab.
    func selectDatabase(_ name: String) { selectDatabaseHandler?(name) }
    /// Brings this tab to the front.
    func showTab(_ content: WorkspaceTabContent) { showTabHandler?(content) }
    /// Closes this tab (asks it first, as ⌘W does).
    func closeTab(_ content: WorkspaceTabContent) { closeTabHandler?(content) }

    /// Right side of the status bar: the selection aggregate ("SUM: 10") and the focused cell ("7:3"). Both nil clears.
    func setSelectionSummary(aggregate: String?, position: String?) { summaryHandler?(aggregate, position) }
    /// Set by the tab that shows a summary; the status bar calls it when the summary is clicked.
    var cycleAggregateHandler: (() -> Void)?

    var summaryHandler: ((String?, String?) -> Void)?
    var statusHandler: ((String?) -> Void)?
    var changeHandler: ((WorkspaceTabContent) -> Void)?
    var openTableHandler: ((TableSummary, Bool) -> Void)?
    var openQueryHandler: ((String?) -> Void)?
    var structureHandler: ((TableSummary) -> Void)?
    var selectDatabaseHandler: ((String) -> Void)?
    var showTabHandler: ((WorkspaceTabContent) -> Void)?
    var closeTabHandler: ((WorkspaceTabContent) -> Void)?

    init(session: Session, profile: ConnectionProfile, currentDatabase: String?) {
        self.session = session
        self.profile = profile
        self.currentDatabase = currentDatabase
    }

    func setCurrentDatabase(_ name: String?) { currentDatabase = name }
}

/// Where tab content comes from. Swap `WorkspaceTabs.factory` to replace the placeholders.
@MainActor
protocol WorkspaceTabFactory: AnyObject {
    func makeTableTab(table: TableSummary, context: WorkspaceContext) -> WorkspaceTabContent
    func makeQueryTab(initialSQL: String?, context: WorkspaceContext) -> WorkspaceTabContent
    func makeStructureTab(table: TableSummary, context: WorkspaceContext) -> WorkspaceTabContent
}

@MainActor
enum WorkspaceTabs {
    /// The one place to change when the real tabs exist.
    static var factory: WorkspaceTabFactory = PlaceholderTabFactory()
}
