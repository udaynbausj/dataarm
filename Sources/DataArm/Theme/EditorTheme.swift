import AppKit
import DataArmCore

/// Colours for the SQL editor. Every colour is dynamic (light and dark).
/// The editor ground matches the data grid.
enum EditorTheme {
    enum Colors {
        private static func pair(_ light: UInt32, _ dark: UInt32) -> NSColor { Theme.Colors.pair(light, dark) }

        static let keyword = pair(0x0033B3, 0xCF8E6D)
        static let function = pair(0x00627A, 0x56A8F5)
        static let string = pair(0x067D17, 0x6AAB73)
        static let number = pair(0x1750EB, 0x2AACB8)
        static let comment = pair(0x8C8C8C, 0x7A7E85)
        static let quotedIdentifier = pair(0x871094, 0xC77DBB)
        static let variable = pair(0x871094, 0xC77DBB)

        /// Colour for a token, or nil to leave it in the normal text colour.
        static func syntax(for kind: SQLTokenKind) -> NSColor? {
            switch kind {
            case .keyword: return keyword
            case .function: return function
            case .string: return string
            case .number: return number
            case .comment: return comment
            case .quotedIdentifier: return quotedIdentifier
            case .variable, .placeholder: return variable
            case .identifier, .operator, .punctuation: return nil
            }
        }

        static let background = pair(0xFFFFFF, 0x1E1F22)
        static let text = pair(0x080808, 0xBCBEC4)

        /// The line the caret is on.
        static let currentLine = pair(0xFCFAED, 0x2F3034)
        /// The statement ⌘↩ would run. Fainter than the current line.
        static let statementFill = pair(0xF7F8FA, 0x2B2D30)
        static let statementBar = Theme.Colors.accent
        static let bracketMatch = pair(0xD5DCF0, 0x43454A)
        static let errorUnderline = pair(0xE55757, 0xF75464)
        static let warningUnderline = pair(0xD9A00F, 0xF2C55C)
        static let selection = pair(0xA6D2FF, 0x214283)

        static let gutterBackground = background
        static let gutterBorder = pair(0xEBECF0, 0x393B40)
        static let gutterText = pair(0xAEB3C2, 0x4B5059)
        static let gutterCurrentText = pair(0x767A8A, 0xA1A3AB)

        static let popupSelection = Theme.Colors.accent
        static let popupDetail = pair(0x818594, 0x6F737A)
        static let popupMatch = Theme.Colors.accent

        static func completionKind(_ kind: String) -> NSColor {
            switch kind {
            case "table": return pair(0x0033B3, 0x56A8F5)
            case "view": return pair(0x871094, 0xC77DBB)
            case "column": return pair(0x067D17, 0x6AAB73)
            case "function": return function
            case "database": return pair(0x9E880D, 0xCF8E6D)
            default: return keyword
            }
        }
    }

    /// Extra space under each editor line. With JetBrains Mono 13 this gives a 22 pt line pitch.
    static let lineSpacing: CGFloat = 5

    /// Attributes that give read-only log text (Services, Output) the same airy line pitch as the editor,
    /// with the text centred in its line.
    static func logLineAttributes(for font: NSFont) -> [NSAttributedString.Key: Any] {
        let natural = (font.ascender - font.descender + font.leading).rounded(.up)
        let height = natural + lineSpacing
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = height
        style.maximumLineHeight = height
        return [.paragraphStyle: style, .baselineOffset: (lineSpacing / 2).rounded(.down)]
    }
    static let tabWidth = 4
}
