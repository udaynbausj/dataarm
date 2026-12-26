import Foundation

/// How sure a guess is. Used to decide what is drawn and what takes part in the layout.
public enum VirtualConfidence: Int, Codable, Comparable, Sendable, CaseIterable {
    case low = 0, medium, high
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    public var label: String { ["low", "medium", "high"][rawValue] }
}

public struct GuessedRelation: Hashable, Sendable {
    public var fromTable: String
    public var fromColumn: String
    public var toTable: String
    public var toColumn: String
    public var confidence: VirtualConfidence
    public var reason: String

    /// Same text for the same pair, used to remember "rejected".
    public var key: String { VirtualKeys.key(fromTable, [fromColumn], toTable, [toColumn]) }
}

/// A column that fits more than one table equally well. Nothing is drawn for it; the review sheet lets the user pick.
public struct AmbiguousLink: Hashable, Sendable {
    public var fromTable: String
    public var fromColumn: String
    public var candidates: [Candidate]
    public struct Candidate: Hashable, Sendable {
        public var table: String
        public var column: String
    }
}

public struct VirtualGuessResult: Sendable {
    public var guesses: [GuessedRelation]
    public var ambiguous: [AmbiguousLink]
}

/// Guesses foreign keys from names, for databases that declare none (DataGrip's "virtual foreign keys").
/// Pure and deterministic: dictionaries only, so 10,000 columns take a few milliseconds.
public enum VirtualKeyGuesser {
    public static func guess(model: DiagramModel) -> [GuessedRelation] { analyse(model: model).guesses }

    // MARK: Types

    enum Family: Equatable { case int(String), text(String, Int), binary(Int) }

    static func family(_ type: String) -> Family? {
        let t = type.lowercased().trimmingCharacters(in: .whitespaces)
        let base = String(t.prefix { $0.isLetter })
        let length = t.firstIndex(of: "(").flatMap { Int(t[t.index(after: $0)...].prefix { $0.isNumber }) } ?? 0
        switch base {
        case "tinyint", "smallint", "mediumint", "int", "integer", "bigint": return .int(base == "integer" ? "int" : base)
        case "char", "varchar": return length > 0 && length <= 64 ? .text(base, length) : nil
        case "binary", "varbinary": return length > 0 && length <= 64 ? .binary(length) : nil
        default: return nil
        }
    }

    /// `.high` when the two columns are the same kind of key, `.medium` when only roughly, `nil` when they cannot match.
    static func compatibility(_ a: Family, _ b: Family) -> VirtualConfidence? {
        switch (a, b) {
        case let (.int(x), .int(y)): return x == y ? .high : .medium
        case let (.text(x, m), .text(y, n)): return x == y && m == n ? .high : .medium
        case let (.binary(m), .binary(n)): return m == n ? .high : nil
        default: return nil
        }
    }

    // MARK: Names

    static let irregular: [String: String] = ["people": "person", "children": "child", "men": "man", "women": "woman",
                                              "feet": "foot", "teeth": "tooth", "mice": "mouse", "geese": "goose"]

    static func squash(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }

    /// Other spellings a table name may be reached by (singular forms).
    static func singulars(_ n: String) -> [String] {
        var out: [String] = []
        if let i = irregular[n] { out.append(i) }
        for (plural, one) in irregular where n.hasSuffix(plural) && n != plural { out.append(String(n.dropLast(plural.count)) + one) }
        if n.hasSuffix("ies"), n.count > 3 { out.append(String(n.dropLast(3)) + "y") }
        if n.hasSuffix("es"), n.count > 2 { out.append(String(n.dropLast(2))) }
        if n.hasSuffix("s"), n.count > 1, !n.hasSuffix("ss") { out.append(String(n.dropLast())) }
        return out
    }

    /// Spellings a column stem may stand for (plural forms).
    static func plurals(_ s: String) -> [String] {
        var out = [s + "s", s + "es"]
        if s.hasSuffix("y"), s.count > 1 { out.append(String(s.dropLast()) + "ies") }
        for (plural, one) in irregular where s.hasSuffix(one) { out.append(String(s.dropLast(one.count)) + plural) }
        return out
    }

    static let roleWords: Set<String> = ["parent", "from", "to", "created", "updated", "modified", "deleted", "owner", "source",
                                        "target", "src", "dst", "dest", "old", "new", "prev", "previous", "next", "primary",
                                        "secondary", "assigned", "approved", "referred", "root", "origin", "main", "default"]
    static let genericKeyNames: Set<String> = ["id", "uuid", "guid", "key", "code", "pk", "name", "ref", "number", "no"]

    // MARK: Analysis

    private struct Target { var table: Int; var column: String; var type: String }

    public static func analyse(model: DiagramModel) -> VirtualGuessResult {
        let tables = model.tables
        var declared = Set<String>()
        for r in model.relations { for c in r.fromColumns { declared.insert(r.fromTable + "\u{1}" + c) } }

        // Tables that can be pointed at: one-column primary key.
        var pk: [Int: DiagramColumn] = [:]
        for (i, t) in tables.enumerated() where t.kind == .table {
            let keys = t.columns.filter(\.isPrimaryKey)
            if keys.count == 1 { pk[i] = keys[0] }
        }
        // Prefixes shared by most tables (`tbl_`) and the schema's own name.
        var prefixCount: [String: Int] = [:]
        for t in tables { if let p = t.name.lowercased().split(separator: "_", maxSplits: 1).first, p.count < t.name.count { prefixCount[String(p), default: 0] += 1 } }
        var prefixes = Set(prefixCount.filter { $0.value >= 2 && $0.value * 2 >= tables.count }.keys.map(squash))
        if !model.database.isEmpty { prefixes.insert(squash(model.database)) }

        var exact: [String: [Int]] = [:], variant: [String: [Int]] = [:]
        func add(_ d: inout [String: [Int]], _ k: String, _ i: Int) { if !k.isEmpty, d[k]?.contains(i) != true { d[k, default: []].append(i) } }
        for i in pk.keys.sorted() {
            let n = squash(tables[i].name)
            add(&exact, n, i)
            var names = [n]
            for p in prefixes where n.hasPrefix(p) && n.count > p.count { let s = String(n.dropFirst(p.count)); add(&exact, s, i); names.append(s) }
            for x in names { for s in singulars(x) { add(&variant, s, i) } }
        }
        // `<table>_id` as another table's key name; the same name in two tables is not distinctive.
        var pkNames: [String: [Int]] = [:]
        for (i, c) in pk where !genericKeyNames.contains(c.name.lowercased()) { pkNames[c.name.lowercased(), default: []].append(i) }
        // Proper suffixes of table names, for the weak rule.
        var suffixes: [String: [Int]] = [:]
        for i in pk.keys.sorted() {
            let parts = tables[i].name.lowercased().split(separator: "_").map(String.init)
            for k in 1..<max(parts.count, 1) { add(&suffixes, squash(parts[k...].joined()), i) }
        }

        func lookup(_ stem: String) -> [Int] {
            let s = squash(stem)
            if let hit = exact[s] { return hit }
            var found: [Int] = []
            for c in [s] + plurals(s) + (s.hasSuffix("s") ? [String(s.dropLast())] : []) {
                for i in (exact[c] ?? []) + (variant[c] ?? []) where !found.contains(i) { found.append(i) }
            }
            return found
        }

        // A column named like another table's distinctive key (`user_uuid`, `order_no`).
        func distinctive(_ c: DiagramColumn, _ from: Family, in t: DiagramTable, _ ti: Int) -> GuessedRelation? {
            guard let hs = pkNames[c.name.lowercased()], hs.count == 1, hs[0] != ti, let key = pk[hs[0]],
                  let to = family(key.type), let compat = compatibility(from, to), compat == .high else { return nil }
            return GuessedRelation(fromTable: t.name, fromColumn: c.name, toTable: tables[hs[0]].name, toColumn: key.name, confidence: .high,
                                   reason: "`\(c.name)` is the key name of table `\(tables[hs[0]].name)`, same type")
        }

        // `/* references users.id */`, `-> users`, `FK users`.
        func commentGuess(_ c: DiagramColumn, _ from: Family, _ t: DiagramTable, _ ti: Int) -> GuessedRelation? {
            guard !c.comment.isEmpty,
                  let m = c.comment.range(of: #"(?i)(?:references?|->|→|\bfk\b|foreign key(?: to)?)\s*:?\s*`?([A-Za-z0-9_]+)`?(?:\.`?([A-Za-z0-9_]+)`?)?"#, options: .regularExpression)
            else { return nil }
            let words = c.comment[m].replacingOccurrences(of: "`", with: "").split(whereSeparator: { " .:>→".contains($0) }).map(String.init)
            guard let name = words.last(where: { $0.lowercased() != "id" }) ?? words.last else { return nil }
            let hits = lookup(name).filter { $0 != ti }
            guard hits.count == 1, let key = pk[hits[0]], let to = family(key.type), compatibility(from, to) != nil else { return nil }
            return GuessedRelation(fromTable: t.name, fromColumn: c.name, toTable: tables[hits[0]].name, toColumn: key.name, confidence: .medium,
                                   reason: "the comment of `\(c.name)` names table `\(tables[hits[0]].name)`")
        }

        var guesses: [GuessedRelation] = [], ambiguous: [AmbiguousLink] = []
        for (ti, t) in tables.enumerated() where t.kind == .table {
            for c in t.columns {
                if declared.contains(t.name + "\u{1}" + c.name) { continue }
                if c.isPrimaryKey && c.name.lowercased() == "id" && pk[ti]?.name == c.name { continue }
                guard let from = family(c.type) else { continue }
                let l = c.name.lowercased()
                var stem: String?
                // `order_id`, `orderId`, `order_ID`, `id_order`, `fk_order`, `order_id_2`
                if l.hasSuffix("_id") { stem = String(l.dropLast(3)) }
                else if c.name.hasSuffix("Id"), c.name.count > 2, c.name.dropLast(2).last?.isLowercase == true { stem = String(l.dropLast(2)) }
                else if l.hasPrefix("id_") { stem = String(l.dropFirst(3)) }
                else if l.hasPrefix("fk_") { stem = String(l.dropFirst(3)); if stem!.hasSuffix("_id") { stem = String(stem!.dropLast(3)) } }
                else if let r = l.range(of: #"_id_?\d+$"#, options: .regularExpression) { stem = String(l[..<r.lowerBound]) }
                guard let st = stem?.trimmingCharacters(in: CharacterSet(charactersIn: "_")), !st.isEmpty else {
                    if let g = distinctive(c, from, in: t, ti) { guesses.append(g) }
                    else if let g = commentGuess(c, from, t, ti) { guesses.append(g) }
                    continue
                }
                var hits = lookup(st)
                var confidence = VirtualConfidence.high
                var why = "`\(c.name)` matches table"
                let suffixForm = l.range(of: #"_id_?\d+$"#, options: .regularExpression) != nil
                if suffixForm { confidence = .medium }
                if hits.contains(ti) && st != "parent" { hits.removeAll { $0 == ti } }
                if hits.isEmpty {
                    // Role names: `parent_item_id`, `created_by_user_id`, `from_account_id`.
                    let parts = st.split(separator: "_").map(String.init)
                    if parts.count == 1 && st == "parent" && pk[ti]?.name == "id" {
                        hits = [ti]; confidence = .medium; why = "`\(c.name)` points at its own table"
                    } else if parts.count > 1 {
                        for k in 1..<parts.count where roleWords.contains(parts[k - 1]) || parts[k - 1] == "by" || k == 1 {
                            let h = lookup(parts[k...].joined(separator: "_"))
                            if !h.isEmpty { hits = h; confidence = min(confidence, .medium); why = "`\(c.name)` is a role name for table"; break }
                        }
                    }
                }
                if hits.isEmpty, let g = commentGuess(c, from, t, ti) { guesses.append(g); continue }
                if hits.isEmpty, l.hasSuffix("_id"), let hs = suffixes[squash(st)], hs.count == 1, hs[0] != ti, pk[hs[0]] != nil {
                    hits = hs; confidence = .low; why = "`\(c.name)` is the tail of table name"
                }
                if hits.isEmpty { continue }
                if hits.count > 1 {
                    ambiguous.append(AmbiguousLink(fromTable: t.name, fromColumn: c.name, candidates: hits.sorted().map { .init(table: tables[$0].name, column: pk[$0]!.name) }))
                    continue
                }
                let target = hits[0], key = pk[target]!
                guard let to = family(key.type), let compat = compatibility(from, to) else { continue }
                let conf = min(confidence, compat)
                let typeNote = compat == .high ? "same type as its primary key" : "type is close to its primary key"
                guesses.append(GuessedRelation(fromTable: t.name, fromColumn: c.name, toTable: tables[target].name, toColumn: key.name,
                                               confidence: conf, reason: "\(why) `\(tables[target].name)`, \(typeNote)"))
            }
        }

        guesses.sort { ($0.fromTable, $0.fromColumn) < ($1.fromTable, $1.fromColumn) }
        ambiguous.sort { ($0.fromTable, $0.fromColumn) < ($1.fromTable, $1.fromColumn) }
        return VirtualGuessResult(guesses: guesses, ambiguous: ambiguous)
    }
}
