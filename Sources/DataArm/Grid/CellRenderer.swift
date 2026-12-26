import AppKit
import CoreText
import DataArmCore

/// Turns cell values into Core Text lines and draws them.
///
/// Building a line (cleaning the text, styling it, shaping glyphs) is the expensive part of drawing a cell,
/// so finished lines are kept in a small cache keyed by cell. The cache is bounded: when the newer half fills
/// up, the older half is dropped. Lines depend only on the value and the appearance, never on selection or
/// cell state, so selection changes redraw from the cache.
@MainActor
final class CellRenderer {
    final class Entry {
        let line: CTLine
        let width: CGFloat
        /// A copy cut down to `fittedWidth` with an ellipsis. Most cells never need one.
        var fitted: CTLine?
        var fittedWidth: CGFloat = -1

        init(line: CTLine) {
            self.line = line
            self.width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        }
    }

    private struct Key: Hashable {
        let row: Int
        let column: Int
    }

    private struct Style {
        var text: [NSAttributedString.Key: Any]
        /// Same colour, tabular figures, for number columns.
        var textNumeric: [NSAttributedString.Key: Any]
        var strike: CGColor
        var dim: [NSAttributedString.Key: Any]
        var null: [NSAttributedString.Key: Any]
        var nullItalic: [NSAttributedString.Key: Any]
        var ellipsis: CTLine
        var nullLine: CTLine
    }

    /// Lines per cache half. Two halves of 6k cover several screens of a wide grid.
    private let halfLimit: Int
    private var newer: [Key: Entry] = [:]
    private var older: [Key: Entry] = [:]
    private var style: Style?
    /// Lines are styled for this appearance. Set from the grid; changing it empties the cache.
    private var appearanceName: NSAppearance.Name?
    private var appearance: NSAppearance = NSApp.effectiveAppearance

    let font = Theme.Fonts.gridCell
    let numericFont = Theme.Fonts.gridCellNumeric
    let ascent: CGFloat
    let descent: CGFloat
    let xHeight: CGFloat
    let capHeight: CGFloat

    init(cacheLimit: Int = 12_000) {
        halfLimit = max(cacheLimit / 2, 64)
        ascent = CTFontGetAscent(font)
        descent = CTFontGetDescent(font)
        xHeight = CTFontGetXHeight(font)
        capHeight = CTFontGetCapHeight(font)
        newer.reserveCapacity(halfLimit)
    }

    var cachedCount: Int { newer.count + older.count }

    // MARK: Cache

    func invalidateAll() {
        newer.removeAll(keepingCapacity: true)
        older.removeAll()
    }

    /// Colours are baked into the lines, so a light/dark switch throws everything away.
    /// Cheap to call on every draw: it compares one name.
    func use(_ appearance: NSAppearance) {
        let name = appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua,
                                               .accessibilityHighContrastDarkAqua]) ?? appearance.name
        guard name != appearanceName else { return }
        appearanceName = name
        self.appearance = appearance
        style = nil
        invalidateAll()
    }

    /// A Theme switch that changes how values read (the NULL style) was flipped.
    func styleChanged() {
        style = nil
        invalidateAll()
    }

    func invalidate(row: Int, column: Int) {
        let key = Key(row: row, column: column)
        newer[key] = nil
        older[key] = nil
    }

    func entry(row: Int, column: Int, value: () -> CellValue, kind: ColumnKind) -> Entry {
        let key = Key(row: row, column: column)
        if let hit = newer[key] { return hit }
        if let hit = older[key] {
            store(hit, for: key)
            return hit
        }
        let made = makeEntry(value(), kind: kind)
        store(made, for: key)
        return made
    }

    private func store(_ entry: Entry, for key: Key) {
        if newer.count >= halfLimit {
            older = newer
            newer = Dictionary(minimumCapacity: halfLimit)
        }
        newer[key] = entry
    }

    // MARK: Building lines

    /// A dim italic word in the style of NULL, for cells that have no value yet. Not cached.
    func placeholderEntry(_ text: String) -> Entry {
        Entry(line: CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: currentStyle().nullItalic)))
    }

    /// Width the value needs, for fit-to-content. Uses the cache, so call it only for visible rows.
    func makeEntry(_ value: CellValue, kind: ColumnKind) -> Entry {
        let style = currentStyle()
        switch value {
        case .null:
            return Entry(line: style.nullLine)
        case .bytes(let data):
            return Entry(line: CTLineCreateWithAttributedString(
                NSAttributedString(string: Self.binaryPreview(data), attributes: style.null)))
        case .text(let string):
            return Entry(line: CTLineCreateWithAttributedString(styled(string, style, numeric: GridFilterOperator.isNumeric(kind))))
        }
    }

    private func styled(_ string: String, _ style: Style, numeric: Bool) -> NSAttributedString {
        let base = numeric ? style.textNumeric : style.text
        let limit = Theme.Grid.maxCellCharacters
        // Fast path: short text with no control characters goes straight in.
        // `utf8.count` is O(1) for native strings, so a 5 MB value costs nothing here.
        let utf8 = string.utf8
        if utf8.count <= limit, !utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }) {
            return NSAttributedString(string: string, attributes: base)
        }

        // Slow path: copy at most `limit` characters, swapping line breaks and tabs for dim marks
        // so every row stays one line.
        var out = String()
        out.reserveCapacity(min(utf8.count, limit * 2))
        var dimRanges: [NSRange] = []
        var shown = 0
        var outLength = 0 // in UTF-16 units, for NSRange
        var cut = false
        var lastWasCR = false

        func addDim(_ mark: String) {
            let length = mark.utf16.count
            if let last = dimRanges.last, last.location + last.length == outLength {
                dimRanges[dimRanges.count - 1].length += length
            } else {
                dimRanges.append(NSRange(location: outLength, length: length))
            }
            out += mark
            outLength += length
        }

        for scalar in string.unicodeScalars {
            if shown >= limit { cut = true; break }
            switch scalar.value {
            case 0x0A:
                if lastWasCR { lastWasCR = false; continue }
                addDim("⏎")
            case 0x0D:
                addDim("⏎")
                lastWasCR = true
                shown += 1
                continue
            case 0x09:
                addDim("⇥")
            case 0x00..<0x20, 0x7F:
                addDim("·")
            default:
                out.unicodeScalars.append(scalar)
                outLength += scalar.utf16.count
            }
            lastWasCR = false
            shown += 1
        }
        if cut { addDim("…") }

        let result = NSMutableAttributedString(string: out, attributes: base)
        for range in dimRanges {
            result.addAttributes(style.dim, range: range)
        }
        return result
    }

    static func binaryPreview(_ data: Data) -> String {
        if data.isEmpty { return "0x (0 bytes)" }
        let shown = data.prefix(12)
        var hex = "0x"
        hex.reserveCapacity(2 + shown.count * 2 + 16)
        for byte in shown {
            hex += String(byte, radix: 16, uppercase: true).leftPadded(to: 2)
        }
        if data.count > shown.count { hex += "…" }
        return hex + " (" + byteCount(data.count) + ")"
    }

    static func byteCount(_ count: Int) -> String {
        if count == 1 { return "1 byte" }
        if count < 1024 { return "\(count) bytes" }
        return ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .binary)
    }

    /// Colours resolved for `appearance`, not whatever appearance happens to be current:
    /// lines are also built outside drawing, e.g. when fitting column widths.
    private func currentStyle() -> Style {
        if let style { return style }
        var label = Theme.Colors.gridText.cgColor
        var dimColor = Theme.Colors.dimGlyph.cgColor
        var nullColor = Theme.Colors.nullText.cgColor
        var ellipsisColor = Theme.Colors.secondaryText.cgColor
        var strike = Theme.Colors.deletedText.cgColor
        appearance.performAsCurrentDrawingAppearance {
            label = Theme.Colors.gridText.cgColor
            dimColor = Theme.Colors.dimGlyph.cgColor
            nullColor = Theme.Colors.nullText.cgColor
            ellipsisColor = Theme.Colors.secondaryText.cgColor
            strike = Theme.Colors.deletedText.cgColor
        }
        let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
        let text: [NSAttributedString.Key: Any] = [.font: font, colorKey: label]
        let textNumeric: [NSAttributedString.Key: Any] = [.font: numericFont, colorKey: label]
        let dim: [NSAttributedString.Key: Any] = [colorKey: dimColor]
        let null: [NSAttributedString.Key: Any] = [.font: font, colorKey: nullColor]
        let nullItalic: [NSAttributedString.Key: Any] = [.font: Theme.Fonts.gridCellItalic, colorKey: nullColor]
        let nullWord: NSAttributedString
        switch Theme.Grid.nullStyle {
        case .angleBrackets: nullWord = NSAttributedString(string: "<null>", attributes: null)
        case .italicWord: nullWord = NSAttributedString(string: "NULL", attributes: nullItalic)
        }
        let made = Style(
            text: text,
            textNumeric: textNumeric,
            strike: strike,
            dim: dim,
            null: null,
            nullItalic: nullItalic,
            ellipsis: CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: [.font: font, colorKey: ellipsisColor])),
            nullLine: CTLineCreateWithAttributedString(nullWord)
        )
        style = made
        return made
    }

    // MARK: Drawing

    /// Draw one cell's text inside `rect` (the whole cell, in a flipped context).
    func draw(_ entry: Entry, in rect: CGRect, baseline: CGFloat, alignRight: Bool,
              strikeThrough: Bool, context: CGContext) {
        let padding = Theme.Grid.cellPadding
        let available = rect.width - padding * 2
        guard available > 3 else { return }

        var line = entry.line
        var width = entry.width
        if width > available {
            if entry.fittedWidth != available {
                entry.fitted = CTLineCreateTruncatedLine(entry.line, Double(available), .end, currentStyle().ellipsis)
                entry.fittedWidth = available
            }
            guard let fitted = entry.fitted else { return }
            line = fitted
            width = CGFloat(CTLineGetTypographicBounds(fitted, nil, nil, nil))
        }

        let x = alignRight ? rect.maxX - padding - width : rect.minX + padding
        context.textPosition = CGPoint(x: x, y: rect.minY + baseline)
        CTLineDraw(line, context)

        if strikeThrough, width > 0 {
            let y = rect.minY + baseline - (xHeight / 2).rounded()
            context.setFillColor(currentStyle().strike)
            context.fill(CGRect(x: x, y: y, width: width, height: 1))
        }
    }
}

private extension String {
    func leftPadded(to length: Int) -> String {
        count >= length ? self : String(repeating: "0", count: length - count) + self
    }
}
