import AppKit

/// Builds the menu bar in code. Items with no target go down the responder chain, so they are
/// enabled only while something (the workspace, the active tab) can handle them.
@MainActor
enum MainMenu {
    static func install(delegate: NSObject, updatesEnabled: Bool = false) {
        let main = NSMenu()
        main.addItem(submenu(appMenu(delegate: delegate, updatesEnabled: updatesEnabled)))
        main.addItem(submenu(fileMenu(delegate: delegate)))
        main.addItem(submenu(editMenu()))
        main.addItem(submenu(viewMenu()))
        main.addItem(submenu(connectionMenu()))
        main.addItem(submenu(databaseMenu()))
        let tools = NSMenu.makeToolsMenu()
        tools.addItem(.separator())
        add(tools, "Export Table…", #selector(WorkspaceWindowController.exportTable(_:)))
        main.addItem(submenu(tools))
        let window = windowMenu()
        main.addItem(submenu(window))
        let help = helpMenu(delegate: delegate)
        main.addItem(submenu(help))
        NSApp.mainMenu = main
        NSApp.windowsMenu = window
        NSApp.helpMenu = help
    }

    private static func submenu(_ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    @discardableResult
    private static func add(_ menu: NSMenu, _ title: String, _ action: Selector?, _ key: String = "",
                            _ mods: NSEvent.ModifierFlags = .command, target: AnyObject? = nil, tag: Int = 0) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = key.isEmpty ? [] : mods
        item.target = target
        item.tag = tag
        menu.addItem(item)
        return item
    }

    private static func appMenu(delegate: NSObject, updatesEnabled: Bool) -> NSMenu {
        let m = NSMenu(title: "CalmQL")
        add(m, "About CalmQL", #selector(CalmQLAppCommands.showAbout(_:)), target: delegate)
        // Only when the build has an update address. Without one, the feature is not in the app at all.
        if updatesEnabled { add(m, "Check for Updates…", #selector(CalmQLAppCommands.checkForUpdates(_:)), target: delegate) }
        m.addItem(.separator())
        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "Services")
        services.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        m.addItem(services)
        m.addItem(.separator())
        add(m, "Hide CalmQL", #selector(NSApplication.hide(_:)), "h")
        add(m, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option])
        add(m, "Show All", #selector(NSApplication.unhideAllApplications(_:)))
        m.addItem(.separator())
        add(m, "Quit CalmQL", #selector(NSApplication.terminate(_:)), "q")
        return m
    }

    private static func fileMenu(delegate: NSObject) -> NSMenu {
        let m = NSMenu(title: "File")
        add(m, "New Connection…", #selector(CalmQLAppCommands.newConnection(_:)), "n", target: delegate)
        add(m, "Import from DataGrip…", #selector(CalmQLAppCommands.importFromDataGrip(_:)), target: delegate)
        add(m, "Import from MySQL Workbench…", #selector(CalmQLAppCommands.importFromWorkbench(_:)), target: delegate)
        add(m, "Welcome Window", #selector(CalmQLAppCommands.showWelcome(_:)), "0", [.command, .shift], target: delegate)
        m.addItem(.separator())
        add(m, "New Console", #selector(CalmQLWorkspaceCommands.newQueryTab(_:)), "t")
        add(m, "Open Table…", #selector(CalmQLWorkspaceCommands.openTable(_:)), "p")
        m.addItem(.separator())
        add(m, "Close Tab", #selector(CalmQLWorkspaceCommands.closeTab(_:)), "w")
        add(m, "Close Window", #selector(NSWindow.performClose(_:)), "w", [.command, .shift])
        m.addItem(.separator())
        add(m, "Apply Edits", #selector(CalmQLTabCommands.applyEdits(_:)), "s")
        add(m, "Export…", #selector(CalmQLTabCommands.exportResults(_:)), "e", [.command, .shift])
        return m
    }

    private static func editMenu() -> NSMenu {
        let m = NSMenu(title: "Edit")
        add(m, "Undo", Selector(("undo:")), "z")
        add(m, "Redo", Selector(("redo:")), "z", [.command, .shift])
        m.addItem(.separator())
        add(m, "Cut", #selector(NSText.cut(_:)), "x")
        add(m, "Copy", #selector(NSText.copy(_:)), "c")
        add(m, "Paste", #selector(NSText.paste(_:)), "v")
        add(m, "Delete", #selector(NSText.delete(_:)))
        add(m, "Select All", #selector(NSText.selectAll(_:)), "a")
        m.addItem(.separator())
        add(m, "Reformat SQL", #selector(CalmQLTabCommands.reformatSQL(_:)), "l", [.command, .option])
        m.addItem(.separator())
        add(m, "Filter Database Explorer", #selector(WorkspaceWindowController.focusSidebarFilter(_:)), "f", [.command, .shift])
        return m
    }

    private static func viewMenu() -> NSMenu {
        let m = NSMenu(title: "View")
        add(m, "Refresh", #selector(CalmQLTabCommands.refresh(_:)), "r")
        m.addItem(.separator())
        add(m, "Database Explorer", #selector(CalmQLWorkspaceCommands.toggleSidebar(_:)), "s", [.command, .control])
        add(m, "Services", #selector(CalmQLWorkspaceCommands.toggleServices(_:)), "8")
        add(m, "Consoles", #selector(CalmQLWorkspaceCommands.toggleScratchpads(_:)), "0", [.command, .option])
        add(m, "Show History", #selector(CalmQLWorkspaceCommands.showHistory(_:)), "h", [.command, .control])
        m.addItem(.separator())
        add(m, "Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control])
        return m
    }

    private static func connectionMenu() -> NSMenu {
        let m = NSMenu(title: "Connection")
        add(m, "Run", #selector(CalmQLTabCommands.runQuery(_:)), "\r")
        add(m, "Cancel", #selector(CalmQLTabCommands.cancelQuery(_:)), ".")
        add(m, "Explain Plan", #selector(CalmQLTabCommands.explainPlan(_:)), "\r", [.command, .option])
        add(m, "Explain Analyze…", #selector(CalmQLTabCommands.explainAnalyze(_:)))
        m.addItem(.separator())
        add(m, "Reconnect", #selector(CalmQLWorkspaceCommands.reconnect(_:)))
        add(m, "Disconnect", #selector(CalmQLWorkspaceCommands.disconnect(_:)), "d", [.command, .shift])
        return m
    }

    /// The Database Explorer's context menu for the selected row, so every item has a menu-bar home and keys.
    private static func databaseMenu() -> NSMenu {
        let m = NSMenu(title: "Database")
        m.delegate = DatabaseMenuFiller.shared
        DatabaseMenuFiller.shared.menu = m
        return m
    }

    private static func windowMenu() -> NSMenu {
        let m = NSMenu(title: "Window")
        add(m, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        add(m, "Zoom", #selector(NSWindow.performZoom(_:)))
        m.addItem(.separator())
        add(m, "Show Next Tab", #selector(CalmQLWorkspaceCommands.selectNextTab(_:)), "]", [.command, .shift])
        add(m, "Show Previous Tab", #selector(CalmQLWorkspaceCommands.selectPreviousTab(_:)), "[", [.command, .shift])
        for n in 1...9 {
            add(m, "Select Tab \(n)", #selector(CalmQLWorkspaceCommands.selectTab(_:)), n == 8 ? "" : "\(n)", tag: n - 1) // ⌘8 is Services
        }
        m.addItem(.separator())
        add(m, "Bring All to Front", #selector(NSApplication.arrangeInFront(_:)))
        return m
    }

    private static func helpMenu(delegate: NSObject) -> NSMenu {
        let m = NSMenu(title: "Help")
        add(m, "Report a Problem…", #selector(CalmQLAppCommands.reportProblem(_:)), target: delegate)
        return m
    }
}

/// Keeps the Database menu in step with the tree's selection (filled again before it opens, and whenever the
/// selection moves, so its keys work while it is closed).
@MainActor
final class DatabaseMenuFiller: NSObject, NSMenuDelegate {
    static let shared = DatabaseMenuFiller()
    weak var menu: NSMenu?

    func menuNeedsUpdate(_ menu: NSMenu) { refill(menu) }

    func refresh() { if let menu { refill(menu) } }

    private func refill(_ menu: NSMenu) {
        if let wc = AppServices.shared?.mainWindow {
            wc.fillDatabaseMenu(menu)
        } else {
            menu.removeAllItems()
            let none = NSMenuItem(title: "No connection window", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
    }
}
