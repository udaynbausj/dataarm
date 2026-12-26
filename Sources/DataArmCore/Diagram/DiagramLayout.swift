import CoreGraphics
import Foundation

/// Places table boxes so they never overlap and related tables sit close together.
///
/// Layered layout: a table that is referenced sits in a layer left of the tables that reference it. Cycles are
/// broken first, then each layer is ordered by a few barycentre sweeps to cut crossings. Components are packed
/// side by side; tables without any relation go in a compact grid below. Same input, same output.
public enum DiagramLayout {
    public struct Result: Sendable {
        /// Top-left corner of each box, in canvas coordinates (origin at the top-left of `bounds`).
        public var positions: [String: CGPoint]
        /// Layer of each connected table (0 = referenced by others only). Unrelated tables are absent.
        public var layers: [String: Int]
        /// Edges (referencing → referenced) that were turned around to break a cycle.
        public var brokenEdges: Set<Edge>
        public var bounds: CGRect
    }

    public struct Edge: Hashable, Sendable {
        public var from: String
        public var to: String
    }

    public static let layerGap: CGFloat = 110
    public static let rowGap: CGFloat = 36
    public static let componentGap: CGFloat = 90
    public static let margin: CGFloat = 60

    public static func layout(sizes: [String: CGSize], relations: [DiagramRelation]) -> Result {
        let names = sizes.keys.sorted()
        let index = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, $0) })

        // Edges point from the referenced table to the referencing one, so layers grow along them.
        var outs = [[Int]](repeating: [], count: names.count)
        var seen = Set<[Int]>()
        for r in relations {
            guard let f = index[r.fromTable], let t = index[r.toTable], f != t, seen.insert([t, f]).inserted else { continue }
            outs[t].append(f)
        }
        for i in outs.indices { outs[i].sort() }
        var ins = [[Int]](repeating: [], count: names.count)
        for (u, vs) in outs.enumerated() { for v in vs { ins[v].append(u) } }

        // Components over the undirected edges.
        var comp = [Int](repeating: -1, count: names.count)
        var components: [[Int]] = []
        for s in names.indices where comp[s] < 0 && !(outs[s].isEmpty && ins[s].isEmpty) {
            var stack = [s], members: [Int] = []
            comp[s] = components.count
            while let u = stack.popLast() {
                members.append(u)
                for v in outs[u] + ins[u] where comp[v] < 0 { comp[v] = components.count; stack.append(v) }
            }
            components.append(members.sorted())
        }
        let loose = names.indices.filter { comp[$0] < 0 }

        var positions: [String: CGPoint] = [:]
        var layers: [String: Int] = [:]
        var broken = Set<Edge>()

        // Lay out each component on its own, then pack the results.
        var blocks: [(size: CGSize, place: (CGPoint) -> Void)] = []
        let order = components.indices.sorted {
            components[$0].count != components[$1].count ? components[$0].count > components[$1].count : components[$0][0] < components[$1][0]
        }
        for ci in order {
            let r = layoutComponent(components[ci], outs: outs, ins: ins, names: names, sizes: sizes)
            for (i, l) in r.layer { layers[names[i]] = l }
            for e in r.broken { broken.insert(Edge(from: names[e.1], to: names[e.0])) }
            blocks.append((r.size, { origin in
                for (i, p) in r.origins { positions[names[i]] = CGPoint(x: origin.x + p.x, y: origin.y + p.y) }
            }))
        }

        // Pack: rows of blocks no wider than about the square root of the total area.
        let area = blocks.reduce(0) { $0 + ($1.size.width + componentGap) * ($1.size.height + componentGap) }
            + loose.reduce(0) { $0 + (sizes[names[$1]]!.width + rowGap) * (sizes[names[$1]]!.height + rowGap) }
        let widest = max(blocks.map(\.size.width).max() ?? 0, loose.map { sizes[names[$0]]!.width }.max() ?? 0)
        let target = max(widest, (area.squareRoot() * 1.5).rounded())
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, usedWidth: CGFloat = 0
        for b in blocks {
            if x > 0 && x + b.size.width > target { x = 0; y += rowHeight + componentGap; rowHeight = 0 }
            b.place(CGPoint(x: x, y: y))
            x += b.size.width + componentGap
            rowHeight = max(rowHeight, b.size.height)
            usedWidth = max(usedWidth, x - componentGap)
        }
        if !loose.isEmpty {
            if !blocks.isEmpty { y += rowHeight + componentGap }
            let width = max(target, usedWidth)
            var gx: CGFloat = 0, gy = y, rowH: CGFloat = 0
            for i in loose {
                let s = sizes[names[i]]!
                if gx > 0 && gx + s.width > width { gx = 0; gy += rowH + rowGap; rowH = 0 }
                positions[names[i]] = CGPoint(x: gx, y: gy)
                gx += s.width + rowGap
                rowH = max(rowH, s.height)
            }
        }

        // Move everything so the canvas starts at (0, 0) with a margin.
        var bounds = CGRect.null
        for (n, p) in positions { bounds = bounds.union(CGRect(origin: p, size: sizes[n]!)) }
        if bounds.isNull { return Result(positions: [:], layers: [:], brokenEdges: [], bounds: CGRect(x: 0, y: 0, width: 0, height: 0)) }
        let dx = margin - bounds.minX, dy = margin - bounds.minY
        for n in positions.keys { positions[n]!.x += dx; positions[n]!.y += dy }
        let canvas = CGRect(x: 0, y: 0, width: bounds.width + margin * 2, height: bounds.height + margin * 2)
        return Result(positions: positions, layers: layers, brokenEdges: broken, bounds: canvas)
    }

    // MARK: One connected component

    private struct ComponentResult {
        var origins: [Int: CGPoint]
        var layer: [Int: Int]
        var broken: [(Int, Int)]
        var size: CGSize
    }

    private static func layoutComponent(_ members: [Int], outs: [[Int]], ins: [[Int]], names: [String],
                                        sizes: [String: CGSize]) -> ComponentResult {
        let memberSet = Set(members)
        // 1. Break cycles: depth-first walk, any edge back to a table still on the stack is turned around.
        var state = [Int: Int]()   // 1 = on stack, 2 = done
        var flipped = Set<[Int]>()
        for root in members where state[root] == nil {
            var stack: [(node: Int, next: Int)] = [(root, 0)]
            state[root] = 1
            while !stack.isEmpty {
                let top = stack.count - 1
                let (u, k) = stack[top]
                if k < outs[u].count {
                    stack[top].next += 1
                    let v = outs[u][k]
                    if state[v] == nil { state[v] = 1; stack.append((v, 0)) }
                    else if state[v] == 1 { flipped.insert([u, v]) }
                } else {
                    state[u] = 2
                    stack.removeLast()
                }
            }
        }
        var dagOut = [Int: [Int]](), dagIn = [Int: [Int]]()
        for u in members {
            for v in outs[u] {
                let (a, b) = flipped.contains([u, v]) ? (v, u) : (u, v)
                dagOut[a, default: []].append(b)
                dagIn[b, default: []].append(a)
            }
        }
        // 2. Longest-path layers, then pull tables with no parents next to their first child.
        var layer = [Int: Int]()
        var indeg = Dictionary(uniqueKeysWithValues: members.map { ($0, dagIn[$0]?.count ?? 0) })
        var queue = members.filter { indeg[$0] == 0 }
        var head = 0
        var topo: [Int] = []
        for m in queue { layer[m] = 0 }
        while head < queue.count {
            let u = queue[head]; head += 1
            topo.append(u)
            for v in dagOut[u] ?? [] {
                layer[v] = max(layer[v] ?? 0, layer[u]! + 1)
                indeg[v]! -= 1
                if indeg[v] == 0 { queue.append(v) }
            }
        }
        for u in members where layer[u] == nil { layer[u] = 0 }   // unreachable only if the walk above missed a cycle
        for u in topo.reversed() where (dagIn[u] ?? []).isEmpty {
            if let m = (dagOut[u] ?? []).map({ layer[$0]! }).min() { layer[u] = m - 1 }
        }
        let minLayer = layer.values.min() ?? 0
        for u in members { layer[u]! -= minLayer }
        let layerCount = (layer.values.max() ?? 0) + 1

        // 3. Order inside layers: barycentre sweeps.
        var columns = [[Int]](repeating: [], count: layerCount)
        for u in members { columns[layer[u]!].append(u) }   // members are sorted, so the start is deterministic
        var rank = [Int: Double]()
        func refreshRanks() {
            for col in columns { for (i, u) in col.enumerated() { rank[u] = (Double(i) + 0.5) / Double(col.count) } }
        }
        refreshRanks()
        let neighbours: [Int: [Int]] = Dictionary(uniqueKeysWithValues: members.map {
            ($0, (outs[$0] + ins[$0]).filter { memberSet.contains($0) })
        })
        for sweep in 0..<6 {
            let down = sweep % 2 == 0
            let range = down ? Array(0..<layerCount) : Array((0..<layerCount).reversed())
            for l in range {
                var keyed: [(Int, Double, Int)] = []
                for (pos, u) in columns[l].enumerated() {
                    let side = neighbours[u]!.filter { down ? layer[$0]! < l : layer[$0]! > l }
                    let b = side.isEmpty ? rank[u]! : side.reduce(0.0) { $0 + rank[$1]! } / Double(side.count)
                    keyed.append((u, b, pos))
                }
                keyed.sort { $0.1 != $1.1 ? $0.1 < $1.1 : $0.2 < $1.2 }
                columns[l] = keyed.map(\.0)
                for (i, u) in columns[l].enumerated() { rank[u] = (Double(i) + 0.5) / Double(columns[l].count) }
            }
        }

        // 4. Coordinates. Layers left to right; inside a layer, boxes sit near their neighbours' centres.
        var x: CGFloat = 0
        var colX = [CGFloat](), colWidth = [CGFloat]()
        for col in columns {
            let w = col.map { sizes[names[$0]]!.width }.max() ?? 0
            colX.append(x); colWidth.append(w)
            x += w + layerGap
        }
        var top = [Int: CGFloat]()
        func height(_ u: Int) -> CGFloat { sizes[names[u]]!.height }
        // Start stacked from the top.
        for col in columns {
            var y: CGFloat = 0
            for u in col { top[u] = y; y += height(u) + rowGap }
        }
        func settle(_ l: Int, towards side: (Int) -> Bool) {
            let col = columns[l]
            var wanted: [CGFloat] = []
            for u in col {
                let ns = neighbours[u]!.filter(side)
                wanted.append(ns.isEmpty ? top[u]! + height(u) / 2
                              : ns.reduce(0) { $0 + top[$1]! + height($1) / 2 } / CGFloat(ns.count))
            }
            var y = -CGFloat.greatestFiniteMagnitude
            var placed: [CGFloat] = []
            for (i, u) in col.enumerated() {
                let t = max(wanted[i] - height(u) / 2, y)
                placed.append(t)
                y = t + height(u) + rowGap
            }
            // Slide the layer as a whole to where its boxes wanted to be.
            var shift: CGFloat = 0
            for (i, u) in col.enumerated() { shift += wanted[i] - (placed[i] + height(u) / 2) }
            shift /= CGFloat(max(col.count, 1))
            for (i, u) in col.enumerated() { top[u] = placed[i] + shift }
        }
        for _ in 0..<3 {
            for l in 1..<max(layerCount, 1) { settle(l) { layer[$0]! < l } }
            for l in stride(from: layerCount - 2, through: 0, by: -1) { settle(l) { layer[$0]! > l } }
        }
        for l in 1..<max(layerCount, 1) { settle(l) { layer[$0]! < l } }

        let minY = members.map { top[$0]! }.min() ?? 0
        var origins = [Int: CGPoint]()
        var maxY: CGFloat = 0
        for u in members {
            let y = top[u]! - minY
            origins[u] = CGPoint(x: colX[layer[u]!], y: y)
            maxY = max(maxY, y + height(u))
        }
        let broken = flipped.map { ($0[0], $0[1]) }
        return ComponentResult(origins: origins, layer: layer, broken: broken,
                               size: CGSize(width: max(x - layerGap, 0), height: maxY))
    }

    // MARK: Adding tables to an existing arrangement

    /// Keeps `fixed` positions and puts every other box in the nearest free spot beside a related fixed box
    /// (or at its layout position when it has none). Nothing overlaps afterwards.
    public static func place(sizes: [String: CGSize], relations: [DiagramRelation],
                             fixed: [String: CGPoint]) -> Result {
        var result = layout(sizes: sizes, relations: relations)
        let kept = fixed.filter { sizes[$0.key] != nil }
        if kept.isEmpty { return result }
        var taken: [CGRect] = kept.map { CGRect(origin: $0.value, size: sizes[$0.key]!) }
        var positions = kept
        let gap: CGFloat = 24
        func free(_ r: CGRect) -> Bool { !taken.contains { $0.insetBy(dx: -gap, dy: -gap).intersects(r) } }
        for name in sizes.keys.sorted() where kept[name] == nil {
            let size = sizes[name]!
            var anchor = result.positions[name] ?? .zero
            for r in relations {
                let other = r.fromTable == name ? r.toTable : (r.toTable == name ? r.fromTable : nil)
                if let other, let p = positions[other] {
                    // Referenced tables go left of what refers to them.
                    let toRight = r.toTable == name
                    anchor = toRight ? CGPoint(x: p.x - size.width - layerGap, y: p.y)
                                     : CGPoint(x: p.x + sizes[other]!.width + layerGap, y: p.y)
                    break
                }
            }
            var spot = anchor
            search: for ring in 0..<400 {
                let step = CGFloat(ring) * 40
                let tries = ring == 0 ? 1 : 16
                for k in 0..<tries {
                    let angle = Double(k) / Double(tries) * 2 * .pi
                    let c = CGPoint(x: anchor.x + step * CGFloat(cos(angle)), y: anchor.y + step * CGFloat(sin(angle)))
                    if free(CGRect(origin: c, size: size)) { spot = c; break search }
                }
            }
            positions[name] = spot
            taken.append(CGRect(origin: spot, size: size))
        }
        var bounds = CGRect.null
        for (n, p) in positions { bounds = bounds.union(CGRect(origin: p, size: sizes[n]!)) }
        // Positions are not moved: the ones the user placed stay exactly where they were.
        result.positions = positions
        result.bounds = bounds.insetBy(dx: -margin, dy: -margin)
        return result
    }
}
