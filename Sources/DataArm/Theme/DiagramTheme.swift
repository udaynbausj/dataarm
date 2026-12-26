import AppKit

/// Colours and fonts for the entity-relationship diagram. Only what `Theme` does not already have.
enum DiagramTheme {
    private static func pair(_ light: UInt32, _ dark: UInt32) -> NSColor { Theme.Colors.pair(light, dark) }

    static let canvas = pair(0xF7F8FA, 0x232427)
    static let gridMinor = pair(0xEBECF0, 0x2F3134)
    static let gridMajor = pair(0xDFE1E5, 0x3A3C40)
    static let boxFill = pair(0xFFFFFF, 0x3C3F41)
    static let titleFill = pair(0xF0F1F4, 0x45484A)
    static let boxBorder = pair(0xB8BCC8, 0x5F6165)
    static let divider = pair(0xC9CCD6, 0x5F6165)
    static let text = pair(0x1F2024, 0xBCBEC4)
    static let dimText = pair(0x8C8F99, 0x7F8288)
    static let glyph = pair(0x6C707E, 0xA3A5AA)
    static let indexGlyph = pair(0x3574F0, 0x548AF7)
    static let keyBadge = pair(0xB58900, 0xDFB65C)
    static let edge = pair(0x8C90A0, 0x7C7F86)
    static let edgeHighlight = Theme.Colors.accent
    static let rowHighlight = Theme.Colors.accent.withAlphaComponent(0.22)
    static let selection = Theme.Colors.accent
    static let minimapBackground = pair(0xFFFFFF, 0x1E1F22)

    static let title = NSFont(name: "Inter-SemiBold", size: 13) ?? .systemFont(ofSize: 13, weight: .semibold)
    static let name = NSFont(name: "Inter-Medium", size: 12.5) ?? .systemFont(ofSize: 12.5, weight: .medium)
    static let type = NSFont(name: "Inter-Regular", size: 12.5) ?? .systemFont(ofSize: 12.5)
    static let comment = NSFont(name: "Inter-Regular", size: 12) ?? .systemFont(ofSize: 12)
}
