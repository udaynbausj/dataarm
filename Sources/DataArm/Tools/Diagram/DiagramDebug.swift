import AppKit
import DataArmCore

/// Hidden flags for screenshot runs (they need `--open-test-connection`):
/// `--open-diagram [database]`, `--diagram-focus <table>`, `--diagram-zoom <percent>`, `--diagram-hover-relation <n>`,
/// `--diagram-hover <table.column>`, `--diagram-select <table>`, `--diagram-search <text>`, `--diagram-nominimap`, `--diagram-review` (opens the guessed-links sheet).
@MainActor
enum DiagramDebug {
    static func installIfRequested(arguments args: [String] = CommandLine.arguments) {
        guard let i = args.firstIndex(of: "--open-diagram") else { return }
        func value(_ f: String) -> String? { args.firstIndex(of: f).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        let db = (i + 1 < args.count && !args[i + 1].hasPrefix("--")) ? args[i + 1] : "dataarm_shop"
        Task {
            var workspace: WorkspaceWindowController?
            for _ in 0..<100 {
                workspace = AppServices.shared?.workspaces.values.first
                if workspace?.connectedConnections.isEmpty == false { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let workspace, let tab = workspace.showDiagram(database: db, focus: value("--diagram-focus")) else { return }
            for _ in 0..<100 where !tab.isLoaded { try? await Task.sleep(for: .milliseconds(100)) }
            try? await Task.sleep(for: .milliseconds(300))
            guard let scene = tab.testScene else { return }
            let canvas = tab.testCanvas
            if args.contains("--diagram-nominimap") { canvas.showsMinimap = false }
            if let z = value("--diagram-zoom").flatMap(Double.init) {
                canvas.zoomTo(CGFloat(z / 100), animated: false)
                if let name = value("--diagram-center") ?? scene.tables.first?.name, let r = scene.rect(of: name) {
                    canvas.center(on: r, scale: CGFloat(z / 100), animated: false)
                }
            }
            if let s = value("--diagram-select") { scene.selection = [s] }
            if let q = value("--diagram-search") { tab.findTable(q) }
            if let n = value("--diagram-hover-relation").flatMap(Int.init), let route = scene.routes[n] {
                let p = route.points[route.points.count / 2]
                let mid = CGPoint(x: (route.points[1].x + route.points[route.points.count - 2].x) / 2,
                                  y: (route.points[1].y + route.points[route.points.count - 2].y) / 2)
                canvas.updateHover(canvas.viewPoint(route.points.count > 2 ? mid : p))
            }
            if let h = value("--diagram-hover") {
                let parts = h.split(separator: ".").map(String.init)
                if parts.count == 2, let t = scene.tableByName[parts[0]], let r = scene.rect(of: parts[0]) {
                    let y = r.minY + DiagramBox.rowCenterY(of: parts[1], in: t, mode: scene.state.columnMode)
                    canvas.updateHover(canvas.viewPoint(CGPoint(x: r.midX, y: y)))
                }
            }
            if args.contains("--diagram-review") { tab.reviewLinks() }
            canvas.needsDisplay = true
        }
    }
}
