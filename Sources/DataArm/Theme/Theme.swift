import AppKit
import CoreText
import DataArmCore

/// The app's fonts, sizes and the colours the system does not provide.
/// Every colour here is dynamic: it resolves differently in light and dark mode.
///
/// The data grid has roomy rows, soft text, faint lines, no zebra stripes, and a quiet header.
enum Theme {
    // MARK: Fonts

    /// Registers the fonts that ship with the app (Inter, JetBrains Mono) for this process.
    /// Call once at launch, before any view is made. Missing files are fine: every font has a system fallback.
    static func registerFonts() {
        guard !fontsRegistered else { return }
        fontsRegistered = true
        for directory in fontDirectories() {
            guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            else { continue }
            let fonts = files.filter { ["ttf", "otf"].contains($0.pathExtension.lowercased()) }
            guard !fonts.isEmpty else { continue }
            for url in fonts {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
            return
        }
    }

    private nonisolated(unsafe) static var fontsRegistered = false

    /// The app bundle's `Resources/Fonts`, else `dev/fonts` near the executable (for `swift run` and demos).
    private static func fontDirectories() -> [URL] {
        var dirs: [URL] = []
        if let resources = Bundle.main.resourceURL { dirs.append(resources.appendingPathComponent("Fonts")) }
        var dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<5 {
            dirs.append(dir.appendingPathComponent("dev/fonts"))
            dir.deleteLastPathComponent()
        }
        dirs.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("dev/fonts"))
        return dirs
    }

    enum Fonts {
        static let ui = NSFont.systemFont(ofSize: 13)
        /// Chrome text (tree, tabs, toolbar labels): Inter when bundled, else the system face.
        static let chrome = named("Inter-Regular", 13) ?? NSFont.systemFont(ofSize: 13)
        static let chromeMedium = named("Inter-Medium", 13) ?? NSFont.systemFont(ofSize: 13, weight: .medium)

        // The grid is monospaced: JetBrains Mono 13 pt, SF Mono if missing.
        static let gridCell = mono(13)
        /// Monospaced already, so figures line up; kept separate in case the face ever changes.
        static let gridCellNumeric = gridCell
        static let gridCellItalic = named("JetBrainsMono-Italic", 13) ?? italic(of: gridCell)
        static let gridHeader = mono(13)
        static let gridHeaderType = NSFont.systemFont(ofSize: 10.5)
        static let gridGutter = mono(12)

        // Code.
        static let editor = mono(13)
        /// Smaller code: SQL in sheets and lists, values in the value viewer.
        static let cell = mono(12)
        static let cellItalic = named("JetBrainsMono-Italic", 12) ?? italic(of: cell)
        /// Editor line numbers.
        static let gutter = mono(12)
        /// The WHERE / ORDER BY fields above a table grid.
        static let queryField = mono(13)

        // Older names, kept for views outside the grid.
        static var headerName: NSFont { gridHeader }
        static var headerType: NSFont { gridHeaderType }

        /// True when the bundled JetBrains Mono loaded.
        static var usesBundledFonts: Bool { gridCell.familyName == "JetBrains Mono" }

        private static func mono(_ size: CGFloat) -> NSFont {
            guard let font = named("JetBrainsMono-Regular", size) else {
                return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
            }
            return withoutLigatures(font)
        }

        /// JetBrains Mono joins `!=`, `->`, `>=` into ligatures. In data they would hide what the server sent,
        /// and shaping them costs time on every new row, so they are off in the grid and the fields.
        private static func withoutLigatures(_ font: NSFont) -> NSFont {
            let settings: [[NSFontDescriptor.FeatureKey: Int]] = [
                [.typeIdentifier: kLigaturesType, .selectorIdentifier: kCommonLigaturesOffSelector],
                [.typeIdentifier: kContextualAlternatesType, .selectorIdentifier: kContextualAlternatesOffSelector],
            ]
            let descriptor = font.fontDescriptor.addingAttributes([.featureSettings: settings])
            return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
        }

        private static func named(_ postScriptName: String, _ size: CGFloat) -> NSFont? {
            NSFont(name: postScriptName, size: size)
        }

        private static func italic(of font: NSFont) -> NSFont {
            NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(.italic), size: font.pointSize) ?? font
        }
    }

    // MARK: Grid sizes and switches

    enum Grid {
        // In multiples of the 13 pt font: rows are 2.1× the font size, the header a little taller,
        // and text sits about 0.7 em from the cell edge.
        static let rowHeight: CGFloat = 26
        static let headerHeight: CGFloat = 30
        /// Space between a cell's edge and its text.
        static let cellPadding: CGFloat = 9
        /// Only this many characters of a value are ever laid out in a cell.
        static let maxCellCharacters = 300
        static let minColumnWidth: CGFloat = 40
        /// Double-click-to-fit never makes a column wider than this.
        static let maxFitWidth: CGFloat = 480
        static let defaultColumnWidth: CGFloat = 140
        static let gutterMinWidth: CGFloat = 36

        /// Show the column type beside its name in the header. Off: DataGrip shows a type icon, the name, then
        /// the filter and sort buttons; the type is in the tooltip and the column popover.
        nonisolated(unsafe) static var showsTypesInHeader = false
        /// The small kind icon before each column name.
        nonisolated(unsafe) static var showsTypeIcons = true
        /// The row-number gutter.
        nonisolated(unsafe) static var showsRowNumbers = true
        /// Every other row faintly tinted. Off by default, as in DataGrip.
        nonisolated(unsafe) static var zebraStripes = false
        /// How NULL reads in a cell.
        nonisolated(unsafe) static var nullStyle: NullStyle = .angleBrackets

        enum NullStyle {
            /// `<null>`, regular weight, dim. DataGrip's way.
            case angleBrackets
            /// `NULL` in dim italics.
            case italicWord
        }

        /// The baseline of one line of `font` in a box `height` tall, so its capital letters sit exactly in the
        /// middle (not the line box, which has more room below than above). Snapped to the pixel grid.
        static func baseline(for font: NSFont, in height: CGFloat, scale: CGFloat) -> CGFloat {
            let raw = (height + font.capHeight) / 2
            return (raw * scale).rounded() / scale
        }
    }

    // MARK: Colours

    enum Colors {
        /// sRGB from a hex number, e.g. `hex(0x1E1F22)`.
        static func hex(_ value: UInt32, alpha: CGFloat = 1) -> NSColor {
            NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                    blue: CGFloat(value & 0xFF) / 255, alpha: alpha)
        }

        static func pair(_ light: UInt32, _ dark: UInt32) -> NSColor {
            dynamic(light: hex(light), dark: hex(dark))
        }

        /// The accent used across the grid and the editor (blue), the same in both modes.
        static let accent = hex(0x3574F0)

        // Islands: rounded panels on a backdrop, as in the New UI.
        static let backdrop = pair(0xEBECF0, 0x25282C)
        /// Panel ground: tool windows, tab strips, toolbars.
        static let islandBackground = pair(0xF7F8FA, 0x191A1D)
        static let islandCornerRadius: CGFloat = 10
        static let islandGap: CGFloat = 6
        /// A selected tab.
        static let tabSelected = pair(0xD4E2FF, 0x2B3D5F)
        /// A selected row in a tree or list.
        static let treeSelection = pair(0xDFE1E5, 0x393B41)
        /// The floating pager pill.
        static let pagerBackground = pair(0xFFFFFF, 0x292B30)
        static let pagerBorder = pair(0xDFE1E5, 0x45474C)

        // Grid surfaces
        static let gridBackground = pair(0xFFFFFF, 0x1E1F22)
        /// The WHERE / ORDER BY row above a table grid.
        static let queryFieldBackground = gridBackground
        static let headerBackground = pair(0xF2F3F5, 0x323437)
        /// Row-number gutter: the grid's own ground, as in DataGrip.
        static let gutterBackground = gridBackground
        static let headerPressed = pair(0xE4E6EB, 0x45474C)

        // Text. Secondary text keeps about 4:1 contrast on the grid ground.
        static let gridText = pair(0x1F2024, 0xDFE1E5)
        static let headerText = pair(0x1F2024, 0xD7D8DD)
        static let secondaryText = pair(0x6C707E, 0x8C9099)
        static let gutterText = pair(0x8C8F99, 0x666A73)
        static let gutterCurrentText = pair(0x1F2024, 0xB4B8BF)
        /// The type beside a column name, when shown, and the type icon.
        static let headerType = pair(0x8C8F99, 0x7E828A)
        /// `<null>` and other value markers (binary previews, ⏎ / ⇥, the truncation ellipsis).
        static let nullText = pair(0x9A9EAA, 0x6F737A)
        static let dimGlyph = secondaryText

        // Lines
        static let gridLine = pair(0xEBECF0, 0x393B40)
        static let gridLineVertical = pair(0xEBECF0, 0x333539)
        static let headerLine = pair(0xDFE1E5, 0x45474C)

        // Rows
        /// The row of the focused cell.
        static let currentRow = pair(0xF5F8FE, 0x2F3034)
        /// Every other row, when `Grid.zebraStripes` is on. Barely there.
        static let alternateRow = pair(0xFAFBFC, 0x2C2D31)

        // Selection
        static let selectionFill = pair(0xD4E2FF, 0x2E436E)
        static let selectionFillInactive = pair(0xE4E6EB, 0x3A3C40)
        static let focusRing = accent
        static let focusRingInactive = pair(0xA8ADBD, 0x5A5D63)
        static let gutterSelected = pair(0xD4E2FF, 0x2E436E)

        // Cell states (opaque, so the grid can draw them without blending)
        static let editedCell = pair(0xFFF7D6, 0x3F3D2B)
        /// Left edge mark on an edited cell.
        static let editedMark = pair(0xE5B000, 0xC9A26D)
        static let insertedRow = pair(0xE9F7EC, 0x2C3D31)
        static let deletedRow = pair(0xFDECEC, 0x452B2E)
        static let deletedText = secondaryText

        // Toolbars over a grid (icons and labels are near-white in dark)
        static let toolbarIcon = pair(0x6C707E, 0xCED0D6)
        static let toolbarText = pair(0x1F2024, 0xDFE1E5)
        /// Labels inside empty fields ("WHERE", "ORDER BY").
        static let placeholderText = pair(0x8C8F99, 0x9A9EA6)

        // Header icons
        static let keyIcon = pair(0xB58900, 0xC9A26D)
        static let headerIcon = pair(0x8C8F99, 0x7E828A)

        /// Active-filter chips above a grid.
        static let chipBackground = dynamic(light: hex(0x3574F0, alpha: 0.10), dark: hex(0x3574F0, alpha: 0.22))
        static let chipBorder = dynamic(light: hex(0x3574F0, alpha: 0.30), dark: hex(0x3574F0, alpha: 0.45))

        static func connection(_ tag: ColorTag) -> NSColor {
            switch tag {
            case .gray: return .systemGray
            case .blue: return .systemBlue
            case .green: return .systemGreen
            case .yellow: return .systemYellow
            case .orange: return .systemOrange
            case .red: return .systemRed
            case .purple: return .systemPurple
            }
        }

        static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
            NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            }
        }
    }
}
