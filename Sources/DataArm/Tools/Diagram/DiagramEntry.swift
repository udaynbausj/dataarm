import AppKit
import DataArmCore

extension WorkspaceWindowController {
    /// Show Diagram… from the Database Explorer: a database or connection gives the whole database,
    /// a table gives that table and the tables one foreign key away.
    func showDiagram(for node: TreeNode) {
        switch node {
        case .database(let c, let db), .section(let c, let db, _): showDiagram(connection: c, database: db, focus: nil)
        case .table(let c, let t): showDiagram(connection: c, database: t.database, focus: t.name)
        case .connection(let p): showDiagram(connection: p.id, database: nil, focus: nil)
        default: break
        }
    }
}
