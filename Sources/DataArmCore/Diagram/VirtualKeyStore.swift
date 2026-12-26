import Foundation

/// One link between two tables that is not a declared foreign key.
public struct VirtualLink: Codable, Hashable, Sendable {
    public var fromTable: String
    public var fromColumns: [String]
    public var toTable: String
    public var toColumns: [String]
    public var reason: String
    public init(fromTable: String, fromColumns: [String], toTable: String, toColumns: [String], reason: String = "") {
        self.fromTable = fromTable; self.fromColumns = fromColumns; self.toTable = toTable; self.toColumns = toColumns
        self.reason = reason
    }
    public var key: String { VirtualKeys.key(fromTable, fromColumns, toTable, toColumns) }
}

/// What the "Guessed links" popup chooses.
public enum GuessLevel: String, Codable, CaseIterable, Sendable {
    case off, high, highAndMedium, all
    public func allows(_ c: VirtualConfidence) -> Bool {
        switch self {
        case .off: return false
        case .high: return c >= .high
        case .highAndMedium: return c >= .medium
        case .all: return true
        }
    }
    public var title: String {
        switch self { case .off: "Off"; case .high: "High only"; case .highAndMedium: "High + Medium"; case .all: "All" }
    }
}

public enum VirtualKeys {
    public static func key(_ ft: String, _ fc: [String], _ tt: String, _ tc: [String]) -> String {
        "\(ft).\(fc.joined(separator: ","))>\(tt).\(tc.joined(separator: ","))"
    }

    /// Every virtual link for the diagram: manual and confirmed ones, then guesses that were neither rejected nor
    /// confirmed. All confidences are returned; the view filters by the chosen level. Declared pairs never appear.
    public static func compose(model: DiagramModel, state: DiagramSavedState) -> (relations: [DiagramRelation], ambiguous: [AmbiguousLink]) {
        let names = Set(model.tables.map(\.name))
        let declared = Set(model.relations.map { key($0.fromTable, $0.fromColumns, $0.toTable, $0.toColumns) })
        var out: [DiagramRelation] = []
        var seen = declared
        func add(_ l: VirtualLink, _ source: DiagramRelation.Source) {
            guard names.contains(l.fromTable), names.contains(l.toTable), seen.insert(l.key).inserted else { return }
            out.append(DiagramRelation(constraint: "", fromTable: l.fromTable, fromColumns: l.fromColumns, toTable: l.toTable,
                                       toColumns: l.toColumns, source: source))
        }
        for l in state.manualLinks { add(l, .manual) }
        for l in state.confirmedLinks { add(l, .confirmed(l.reason)) }
        let result = VirtualKeyGuesser.analyse(model: model)
        for g in result.guesses where !state.rejectedLinks.contains(g.key) {
            add(VirtualLink(fromTable: g.fromTable, fromColumns: [g.fromColumn], toTable: g.toTable, toColumns: [g.toColumn], reason: g.reason),
                .guessed(g.confidence, g.reason))
        }
        let amb = result.ambiguous.filter { a in
            !state.manualLinks.contains { $0.fromTable == a.fromTable && $0.fromColumns == [a.fromColumn] }
                && !state.confirmedLinks.contains { $0.fromTable == a.fromTable && $0.fromColumns == [a.fromColumn] }
        }
        return (out, amb)
    }

    /// For other parts of the app (open referenced row, JOIN completion): confirmed, manual and high-confidence links.
    public static func relations(connectionID: UUID, database: String, model: DiagramModel,
                                 store: DiagramStateStore) -> [DiagramRelation] {
        let state = store.load(connection: connectionID, database: database)
        return compose(model: model, state: state).relations.filter {
            if case .guessed(let c, _) = $0.source { return c >= .high }
            return true
        }
    }

    // MARK: Text for the clipboard (never run)

    public static func alterStatement(_ r: DiagramRelation, database: String) -> String {
        let name = "fk_\(r.fromTable)_\(r.fromColumns.joined(separator: "_"))"
        func list(_ c: [String]) -> String { c.map(SQLQuote.identifier).joined(separator: ", ") }
        return "ALTER TABLE \(SQLQuote.qualified(database: database, table: r.fromTable))\n  ADD CONSTRAINT \(SQLQuote.identifier(name)) FOREIGN KEY (\(list(r.fromColumns)))\n  REFERENCES \(SQLQuote.qualified(database: database, table: r.toTable)) (\(list(r.toColumns)));"
    }

    public static func joinStatement(_ r: DiagramRelation) -> String {
        func q(_ t: String, _ c: String) -> String { "\(SQLQuote.identifier(t)).\(SQLQuote.identifier(c))" }
        let on = zip(r.fromColumns, r.toColumns).map { "\(q(r.fromTable, $0)) = \(q(r.toTable, $1))" }.joined(separator: " AND ")
        return "\(SQLQuote.identifier(r.fromTable)) JOIN \(SQLQuote.identifier(r.toTable)) ON \(on)"
    }

    /// Can `from` hold the values of `to`? Used when the user drags a link by hand.
    public static func typesFit(_ from: String, _ to: String) -> Bool {
        guard let a = VirtualKeyGuesser.family(from), let b = VirtualKeyGuesser.family(to) else {
            return from.lowercased().prefix { $0.isLetter } == to.lowercased().prefix { $0.isLetter }
        }
        return VirtualKeyGuesser.compatibility(a, b) != nil
    }
}
