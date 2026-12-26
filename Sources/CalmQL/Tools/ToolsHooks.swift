import AppKit
import CalmQLCore

/// Menu commands for the tools. Sent down the responder chain, so they work in any workspace window.
@objc protocol CalmQLToolsCommands {
    @objc optional func openProcessList(_ sender: Any?)
    @objc optional func openMetricsBoard(_ sender: Any?)
    @objc optional func openDiagram(_ sender: Any?)
    /// Handled by the Metrics tab only.
    @objc optional func toggleBoardEditing(_ sender: Any?)
}

/// Where the workspace gets the tools' tabs.
@MainActor
enum ToolsTabs {
    static func makeProcessList(context: WorkspaceContext) -> ProcessListTab {
        ProcessListTab(context: context)
    }

    static func makeMetrics(context: WorkspaceContext) -> MetricsTab {
        MetricsTab(context: context)
    }
}

extension NSMenu {
    /// The Tools menu. One place so `MainMenu` needs a single line.
    @MainActor
    static func makeToolsMenu() -> NSMenu {
        let m = NSMenu(title: "Tools")
        let p = NSMenuItem(title: "Process List", action: #selector(CalmQLToolsCommands.openProcessList(_:)), keyEquivalent: "p")
        p.keyEquivalentModifierMask = [.command, .option]
        m.addItem(p)
        let b = NSMenuItem(title: "Metrics Board", action: #selector(CalmQLToolsCommands.openMetricsBoard(_:)), keyEquivalent: "m")
        b.keyEquivalentModifierMask = [.command, .option]
        m.addItem(b)
        let d = NSMenuItem(title: "Show Diagram…", action: #selector(CalmQLToolsCommands.openDiagram(_:)), keyEquivalent: "u")
        d.keyEquivalentModifierMask = [.command, .option, .shift]
        m.addItem(d)
        m.addItem(.separator())
        let e = NSMenuItem(title: "Edit Metrics Board", action: #selector(CalmQLToolsCommands.toggleBoardEditing(_:)), keyEquivalent: "e")
        e.keyEquivalentModifierMask = [.command]
        m.addItem(e)
        return m
    }
}
