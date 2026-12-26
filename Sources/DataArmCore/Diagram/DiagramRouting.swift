import CoreGraphics
import Foundation

/// One relation drawn as a horizontal/vertical polyline from the foreign key's row to the referenced key's row.
public struct DiagramRoute: Sendable {
    public enum Side: Sendable { case left, right }
    /// Index into the relation list given to `route`.
    public var relation: Int
    /// First point is on the referencing box's edge, last on the referenced box's edge.
    public var points: [CGPoint]
    public var fromSide: Side
    public var toSide: Side

    public var bounds: CGRect {
        points.dropFirst().reduce(CGRect(origin: points[0], size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    /// Shortest distance from `p` to the line.
    public func distance(to p: CGPoint) -> CGFloat {
        var best = CGFloat.greatestFiniteMagnitude
        for i in 1..<points.count {
            let a = points[i - 1], b = points[i]
            let dx = b.x - a.x, dy = b.y - a.y
            let len2 = dx * dx + dy * dy
            let t = len2 == 0 ? 0 : max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2))
            best = min(best, hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy)))
        }
        return best
    }

    /// The line with rounded corners.
    public func path(cornerRadius: CGFloat = 8) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        for i in 1..<points.count {
            let cur = points[i]
            if i == points.count - 1 { path.addLine(to: cur); break }
            let prev = points[i - 1], next = points[i + 1]
            let r = min(cornerRadius, hypot(cur.x - prev.x, cur.y - prev.y) / 2, hypot(next.x - cur.x, next.y - cur.y) / 2)
            path.addArc(tangent1End: cur, tangent2End: next, radius: r)
        }
        return path
    }
}

public enum DiagramRouter {
    public static let stub: CGFloat = 26
    public static let laneSpacing: CGFloat = 8

    /// Routes every relation whose two boxes are in `boxes`. Result keys are indexes into `relations`.
    /// Parallel relations between the same two tables get their own vertical lane; a self-reference loops on the right.
    public static func route(relations: [DiagramRelation], boxes: [String: CGRect], tables: [String: DiagramTable],
                             mode: DiagramColumnMode) -> [Int: DiagramRoute] {
        func rowY(_ box: CGRect, _ table: String, _ column: String?) -> CGFloat {
            guard let t = tables[table], let column else { return box.minY + DiagramBox.titleHeight / 2 }
            return box.minY + DiagramBox.rowCenterY(of: column, in: t, mode: mode)
        }
        // Lane index for relations sharing a pair of tables.
        var groups: [[String]: [Int]] = [:]
        for (i, r) in relations.enumerated() where boxes[r.fromTable] != nil && boxes[r.toTable] != nil {
            groups[[min(r.fromTable, r.toTable), max(r.fromTable, r.toTable)], default: []].append(i)
        }
        var out: [Int: DiagramRoute] = [:]
        for (_, members) in groups {
            for (lane, i) in members.enumerated() {
                let r = relations[i]
                let a = boxes[r.fromTable]!, b = boxes[r.toTable]!
                var fy = rowY(a, r.fromTable, r.fromColumns.first)
                var ty = rowY(b, r.toTable, r.toColumns.first)
                let shift = (CGFloat(lane) - CGFloat(members.count - 1) / 2) * laneSpacing
                if r.fromTable == r.toTable {
                    if abs(fy - ty) < 1 { ty += DiagramBox.rowHeight / 2 }
                    let x = a.maxX + stub + CGFloat(lane) * laneSpacing
                    out[i] = DiagramRoute(relation: i, points: [CGPoint(x: a.maxX, y: fy), CGPoint(x: x, y: fy),
                                                                CGPoint(x: x, y: ty), CGPoint(x: b.maxX, y: ty)],
                                          fromSide: .right, toSide: .right)
                    continue
                }
                if abs(fy - ty) < 0.5 && lane > 0 { fy += shift; ty += shift }
                let route: DiagramRoute
                if b.maxX + 2 * stub <= a.minX {            // referenced box is on the left
                    let mx = (b.maxX + a.minX) / 2 + shift
                    route = DiagramRoute(relation: i, points: simplified([CGPoint(x: a.minX, y: fy), CGPoint(x: mx, y: fy),
                                                                          CGPoint(x: mx, y: ty), CGPoint(x: b.maxX, y: ty)]),
                                         fromSide: .left, toSide: .right)
                } else if a.maxX + 2 * stub <= b.minX {     // referenced box is on the right
                    let mx = (a.maxX + b.minX) / 2 + shift
                    route = DiagramRoute(relation: i, points: simplified([CGPoint(x: a.maxX, y: fy), CGPoint(x: mx, y: fy),
                                                                          CGPoint(x: mx, y: ty), CGPoint(x: b.minX, y: ty)]),
                                         fromSide: .right, toSide: .left)
                } else {                                    // columns overlap: go round the right side
                    let x = max(a.maxX, b.maxX) + stub + CGFloat(lane) * laneSpacing
                    route = DiagramRoute(relation: i, points: [CGPoint(x: a.maxX, y: fy), CGPoint(x: x, y: fy),
                                                               CGPoint(x: x, y: ty), CGPoint(x: b.maxX, y: ty)],
                                         fromSide: .right, toSide: .right)
                }
                out[i] = route
            }
        }
        return out
    }

    /// Drops the middle of a line that would run straight.
    private static func simplified(_ p: [CGPoint]) -> [CGPoint] {
        abs(p[0].y - p[3].y) < 0.5 ? [p[0], p[3]] : p
    }
}
