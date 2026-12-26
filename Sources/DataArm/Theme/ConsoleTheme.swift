import AppKit

/// Sizes and colours of the consoles tree and the console's bar. Built from the shared tokens so the right
/// tree matches the left one.
@MainActor
enum ConsoleTheme {
    // Tree
    static var rowHeight: CGFloat { ShellTheme.Metrics.sidebarRowHeight }
    static let indent: CGFloat = 14
    static let rowFont = Theme.Fonts.chrome
    static let rowIconSize: CGFloat = 13
    static let iconTint = ShellTheme.Colors.textSecondary
    static let pillInset: CGFloat = 6
    static let pillRadius: CGFloat = 5
    /// Selected row while the tree has the keyboard.
    static let selectionFocused = Theme.Colors.tabSelected
    static let panelTitleFont = Theme.Fonts.chromeMedium
    static let headerIconSize: CGFloat = 13

    static func monoFont(_ size: CGFloat) -> NSFont { Theme.Fonts.editor.withSize(size) }

    // Console bar
    static let barHeight: CGFloat = 30
    static let barIconSize: CGFloat = 13
    static let barButtonWidth: CGFloat = 26
    static let barFont = NSFont.systemFont(ofSize: 12)
    /// The faint red wash over a production console's bar.
    static let productionWash = Theme.Colors.dynamic(light: NSColor.systemRed.withAlphaComponent(0.07),
                                                     dark: NSColor.systemRed.withAlphaComponent(0.13))
    static let uncommitted = NSColor.systemOrange
    static let warning = NSColor.systemOrange
}
