import CoreGraphics
import Foundation

public enum DiagramColumnMode: String, Sendable, Codable, CaseIterable {
    case all, keysOnly, none
}

/// Vertical structure of one table box. The view draws from it and the router reads row positions from it,
/// so lines always meet the right row.
public enum DiagramBox {
    public static let titleHeight: CGFloat = 26
    public static let rowHeight: CGFloat = 21
    /// Space for the divider above the primary-key section.
    public static let sectionGap: CGFloat = 3
    public static let bottomPadding: CGFloat = 2

    public struct Rows: Sendable {
        public var data: [DiagramColumn]
        public var keys: [DiagramColumn]
        public var all: [DiagramColumn] { data + keys }
    }

    /// Rows to show: ordinary columns first, primary-key columns in their own section at the bottom.
    public static func rows(of table: DiagramTable, mode: DiagramColumnMode) -> Rows {
        switch mode {
        case .none:
            return Rows(data: [], keys: [])
        case .all:
            return Rows(data: table.columns.filter { !$0.isPrimaryKey }, keys: table.columns.filter(\.isPrimaryKey))
        case .keysOnly:
            return Rows(data: table.columns.filter { !$0.isPrimaryKey && $0.isForeignKey },
                        keys: table.columns.filter(\.isPrimaryKey))
        }
    }

    public static func height(of table: DiagramTable, mode: DiagramColumnMode) -> CGFloat {
        let r = rows(of: table, mode: mode)
        var h = titleHeight + CGFloat(r.data.count) * rowHeight
        if !r.keys.isEmpty { h += sectionGap + CGFloat(r.keys.count) * rowHeight }
        return h + (r.all.isEmpty ? 0 : bottomPadding)
    }

    /// Centre of a column's row, measured from the top of the box. Without a row, the middle of the title strip.
    public static func rowCenterY(of column: String, in table: DiagramTable, mode: DiagramColumnMode) -> CGFloat {
        let r = rows(of: table, mode: mode)
        if let i = r.data.firstIndex(where: { $0.name == column }) {
            return titleHeight + (CGFloat(i) + 0.5) * rowHeight
        }
        if let i = r.keys.firstIndex(where: { $0.name == column }) {
            return titleHeight + CGFloat(r.data.count) * rowHeight + sectionGap + (CGFloat(i) + 0.5) * rowHeight
        }
        return titleHeight / 2
    }
}
