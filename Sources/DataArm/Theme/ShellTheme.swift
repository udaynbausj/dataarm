import AppKit
import DataArmCore

/// Spacing, colours and small helpers for the app shell (welcome window, workspace window).
/// `Theme` has the grid and editor values; this file only adds what the shell needs.
enum ShellTheme {
    /// Motion is off when the system asks for reduced motion (or `--reduce-motion` is given).
    enum Motion {
        nonisolated(unsafe) static var forceReduced = false
        static var enabled: Bool {
            !forceReduced && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
    }

    /// Colours of the drawn logo tile (same as the app icon).
    enum Logo {
        static let tileTop = NSColor(srgbRed: 0.42, green: 0.50, blue: 0.62, alpha: 1)
        static let tileBottom = NSColor(srgbRed: 0.14, green: 0.17, blue: 0.24, alpha: 1)
    }

    enum Spacing {
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 24
    }

    /// Sizes of the main window.
    enum Metrics {
        static let colorStripHeight: CGFloat = 3
        /// The row in the title bar (traffic lights, connection switcher, panel buttons). Its controls are centred
        /// where the system puts the traffic lights under an empty compact toolbar (21 pt down).
        static let headerHeight: CGFloat = 44
        /// Backdrop between the window edge and the islands.
        static let windowMargin: CGFloat = 6
        static let tabBarHeight: CGFloat = 40
        /// The bottom row (breadcrumb and connection state), on the backdrop under the islands.
        static let statusBarHeight: CGFloat = 32
        static let sidebarMinWidth: CGFloat = 200
        static let sidebarMaxWidth: CGFloat = 420
        static let sidebarRowHeight: CGFloat = 24
        /// "Database Explorer" title row and the icon row under it.
        static let explorerTitleHeight: CGFloat = 40
        static let explorerToolbarHeight: CGFloat = 33
        /// One tree level.
        static let treeIndent: CGFloat = 17
        /// The selected tab's pill.
        static let tabPillHeight: CGFloat = 28
        /// Vertical centre of the header controls, matching the traffic lights.
        static let headerControlsCenter: CGFloat = 21
    }

    enum Fonts {
        /// Tree, tabs, breadcrumb: Inter 13 when bundled, else the system face.
        static var chrome: NSFont { Theme.Fonts.chrome }
        static var chromeMedium: NSFont { Theme.Fonts.chromeMedium }
        static var chromeSemibold: NSFont { NSFont(name: "Inter-SemiBold", size: 13) ?? .systemFont(ofSize: 13, weight: .semibold) }
        /// Counts and dim notes in the tree (`3`, `1 of 3`, column types).
        static var chromeSmall: NSFont { NSFont(name: "Inter-Regular", size: 12) ?? .systemFont(ofSize: 12) }
    }

    enum Colors {
        // Neutral surfaces in the same family as the grid.
        static let tabBarBackground = Theme.Colors.islandBackground
        static let tabSelected = Theme.Colors.tabSelected
        static let tabHover = Theme.Colors.pair(0xEBECF0, 0x2E3034)
        static let hairline = Theme.Colors.pair(0xDFE1E5, 0x393B40)
        static let statusBarBackground = Theme.Colors.backdrop
        static let bannerBackground = Theme.Colors.dynamic(light: NSColor.systemOrange.withAlphaComponent(0.16),
                                                           dark: NSColor.systemOrange.withAlphaComponent(0.22))
        static let rowHover = Theme.Colors.pair(0xEBECF0, 0x2E3034)
        static let rowSelected = Theme.Colors.treeSelection
        static let textPrimary = Theme.Colors.pair(0x1F2024, 0xDFE1E5)
        static let textSecondary = Theme.Colors.pair(0x6C707E, 0x9DA0A8)
        static let textTertiary = Theme.Colors.pair(0x818594, 0x6F737A)
        static let accent = Theme.Colors.accent
        static let backdrop = Theme.Colors.backdrop
        static let island = Theme.Colors.islandBackground

        // Shell chrome.
        /// Monochrome icons in the title bar, the explorer's icon row and the tree.
        static let iconTint = Theme.Colors.pair(0x6C707E, 0xCED0D6)
        /// A title-bar button under the pointer, and one that is on (its panel is showing).
        static let buttonHover = Theme.Colors.pair(0xDFE1E5, 0x34363B)
        static let buttonOn = Theme.Colors.pair(0xD3D5DB, 0x3B3C40)
        /// The selected tab's outline (its fill is `Theme.Colors.tabSelected`).
        static let tabSelectedBorder = Theme.Colors.pair(0x8DB0F5, 0x305296)
        /// Inactive tab titles.
        static let tabText = Theme.Colors.pair(0x494B57, 0xBDBFC4)
        /// Tree selection while the tree does not have the keyboard.
        static let rowSelectedInactive = Theme.Colors.pair(0xE4E6EB, 0x2E3034)
        /// Outlined count badge on a connection row (`3`, `1 of 3`).
        static let badgeBorder = Theme.Colors.pair(0xDFE1E5, 0x34363A)
        static let badgeText = Theme.Colors.pair(0x8C8F99, 0x6F737A)
        /// Glyphs: connections and folders in the accent blue, schemas and tables in the icon grey.
        static let connectionGlyph = Theme.Colors.pair(0x3574F0, 0x548AF7)
        static let folderGlyph = Theme.Colors.pair(0x3574F0, 0x5B99FF)
        static let viewsGlyph = Theme.Colors.pair(0x8150D9, 0xA571E6)
        static let objectGlyph = Theme.Colors.pair(0x6C707E, 0xCBCDD3)
        /// Breadcrumb segments under the islands.
        static let breadcrumbText = Theme.Colors.pair(0x6C707E, 0xAAAEB3)

        static func environment(_ env: ConnectionEnvironment) -> NSColor {
            switch env {
            case .local: return .systemGray
            case .development: return .systemTeal
            case .staging: return .systemOrange
            case .production: return .systemRed
            }
        }

        static let connected = NSColor.systemGreen
        static let reconnecting = NSColor.systemOrange
        static let lost = NSColor.systemRed
    }

    static func environmentLabel(_ env: ConnectionEnvironment) -> String {
        switch env {
        case .local: return "LOCAL"
        case .development: return "DEV"
        case .staging: return "STAGING"
        case .production: return "PRODUCTION"
        }
    }

    static func symbol(_ name: String, size: CGFloat = 13, weight: NSFont.Weight = .regular,
                       description: String? = nil) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: description)
        return image?.withSymbolConfiguration(.init(pointSize: size, weight: weight))
    }

    /// "~842", "~4.9K", "~299K", "~1.2M", "~3.4B". `nil` for no estimate or zero.
    static func estimatedRows(_ n: UInt64?) -> String? {
        guard let n, n > 0 else { return nil }
        switch n {
        case 0..<1_000: return "~\(n)"
        case 1_000..<1_000_000: return "~" + compact(Double(n) / 1_000) + "K"
        case 1_000_000..<1_000_000_000: return "~" + compact(Double(n) / 1_000_000) + "M"
        default: return "~" + compact(Double(n) / 1_000_000_000) + "B"
        }
    }

    /// One decimal below 10 (cut, not rounded, so 4,990 never reads as 5.0K), whole numbers above.
    private static func compact(_ v: Double) -> String {
        if v < 10 {
            let t = (v * 10).rounded(.down) / 10
            return t == t.rounded() ? String(Int(t)) : String(format: "%.1f", t)
        }
        return String(Int(v.rounded(.down)))
    }
}

extension DataArmError {
    /// The text we show the user.
    var message: String {
        ProblemLog.shared.record(self) // the one place every shown error passes (feeds Report a Problem)
        switch self {
        case .server(let code, _, let message): return "\(message) (error \(code))"
        case .connectionFailed(let m), .authenticationFailed(let m), .tunnelFailed(let m),
             .connectionLost(let m), .io(let m), .invalid(let m):
            return m
        case .cancelled: return "Cancelled."
        case .blockedReadOnly: return "This connection is read-only."
        }
    }
}

extension Error {
    var dataArmMessage: String {
        if let e = self as? DataArmError { return e.message }
        ProblemLog.shared.record(self)
        return localizedDescription
    }
}
