import AppKit

MainActor.assumeIsolated { QuietRun.prepare() }

// Bundled fonts (Inter, JetBrains Mono) must be known before any view or font is made.
Theme.registerFonts()

if CommandLine.arguments.contains("--grid-demo") {
    MainActor.assumeIsolated { GridDemo.run() }
}
if CommandLine.arguments.contains("--editor-demo") {
    MainActor.assumeIsolated { EditorDemo.run() }
}

if CommandLine.arguments.contains("--selftest-table") {
    MainActor.assumeIsolated { TableSelfTest.run() }
}

if CommandLine.arguments.contains("--selftest-query") {
    MainActor.assumeIsolated { QuerySelfTest.run() }
}

if CommandLine.arguments.contains("--selftest-tools") {
    MainActor.assumeIsolated { ToolsSelfTest.run() }
}

if CommandLine.arguments.contains("--selftest-diagram") {
    MainActor.assumeIsolated { DiagramSelfTest.run() }
}

if CommandLine.arguments.contains("--selftest-modify") {
    MainActor.assumeIsolated { ModifyTableSelfTest.run() }
}

if CommandLine.arguments.contains("--selftest-tooltips") {
    MainActor.assumeIsolated { TooltipAudit.run() }
}

MainActor.assumeIsolated { ToolsDebug.installIfRequested() }
MainActor.assumeIsolated { DiagramDebug.installIfRequested() }
MainActor.assumeIsolated { ModifyTableDebug.installIfRequested() }

MainActor.assumeIsolated { DataArmApp.run() }
