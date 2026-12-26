import AppKit
import DataArmCore

/// How links that are not declared foreign keys look: dashed, in a teal that no other part of the diagram uses.
enum DiagramVirtualStyle {
    static let color = Theme.Colors.pair(0x2E8F85, 0x5CC4B8)

    /// Dash lengths for a guess (airy) and for a confirmed or manual link (longer strokes, smaller gaps).
    static func dash(for source: DiagramRelation.Source, unit u: CGFloat) -> [CGFloat] {
        switch source {
        case .guessed: return [3 * u + 1, 5 * u + 1]
        default: return [8 * u, 4 * u]
        }
    }

    static func alpha(for source: DiagramRelation.Source) -> CGFloat {
        if case .guessed = source { return 0.72 }
        return 1
    }

    static func title(_ source: DiagramRelation.Source) -> String {
        switch source {
        case .declared: return "Declared foreign key"
        case .guessed(let c, _): return "Guessed link (\(c.label) confidence)"
        case .confirmed: return "Confirmed link"
        case .manual: return "Manual link"
        }
    }

    /// Text for the hover tooltip.
    static func tooltip(_ r: DiagramRelation) -> String {
        guard r.isVirtual else { return r.summary }
        var s = "\(r.fromTable).\(r.fromColumns.joined(separator: ", ")) → \(r.toTable).\(r.toColumns.joined(separator: ", "))\n\(title(r.source))"
        switch r.source {
        case .guessed(_, let why), .confirmed(let why): if !why.isEmpty { s += "\n\(why)" }
        default: break
        }
        return s + "\nSaved in DataArm only"
    }
}
