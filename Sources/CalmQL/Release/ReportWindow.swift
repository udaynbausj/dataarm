import AppKit
import CalmQLCore

/// Builds the report from this process and the open connections.
@MainActor
enum ProblemReportSource {
    static func facts(connections: [LiveConnection]) -> ProblemReportFacts {
        ProblemReportFacts(version: AppInfo.version, build: AppInfo.build, commit: AppInfo.commit,
                           macOS: ProcessFacts.macOS, chip: ProcessFacts.chip, memoryBytes: ProcessFacts.footprintBytes,
                           secondsOpen: Date().timeIntervalSince(AppInfo.launchedAt),
                           serverVersions: connections.map(\.serverVersion).sorted(),
                           problems: ProblemLog.shared.recent)
    }

    static func currentText() -> String {
        let live = AppServices.shared?.mainWindow.map { Array($0.live.values) } ?? []
        return ProblemReport.text(facts(connections: live))
    }
}

/// Help ▸ Report a Problem…: shows the exact text that Copy copies. Nothing is sent anywhere.
@MainActor
final class ReportWindowController: NSWindowController {
    static let shared = ReportWindowController()
    /// Where macOS keeps crash reports. A test can point this somewhere else.
    nonisolated(unsafe) static var crashDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)

    let textView = NSTextView()
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)
    private let crashButton = NSButton(title: "Show Crash Reports in Finder", target: nil, action: nil)
    private let status = NSTextField(labelWithString: "")
    private(set) var crashFiles: [URL] = []

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 420),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        window.title = "Report a Problem"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 460, height: 300)
        window.setFrameAutosaveName("")
        super.init(window: window)
        build(in: window)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build(in window: NSWindow) {
        let intro = NSTextField(wrappingLabelWithString:
            "This is exactly what Copy copies. It has versions, counts and error numbers only: no SQL, no messages, no names. Paste it into your bug report.")
        intro.font = ShellTheme.Fonts.chromeSmall
        intro.textColor = ShellTheme.Colors.textSecondary

        textView.isEditable = false
        textView.isSelectable = true
        textView.font = Theme.Fonts.cell
        textView.textColor = ShellTheme.Colors.textPrimary
        textView.drawsBackground = true
        textView.backgroundColor = ShellTheme.Colors.island
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.setAccessibilityLabel("Problem report")
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.borderType = .lineBorder
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.textContainer?.widthTracksTextView = true

        copyButton.bezelStyle = .rounded
        copyButton.keyEquivalent = "\r"
        copyButton.target = self
        copyButton.action = #selector(copyText)
        copyButton.setAccessibilityLabel("Copy the report")
        crashButton.bezelStyle = .rounded
        crashButton.target = self
        crashButton.action = #selector(showCrashReports)
        status.font = ShellTheme.Fonts.chromeSmall
        status.textColor = ShellTheme.Colors.textSecondary

        let buttons = NSStackView(views: [crashButton, status, NSView(), copyButton])
        buttons.orientation = .horizontal
        buttons.spacing = ShellTheme.Spacing.s
        let stack = NSStackView(views: [intro, scroll, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = ShellTheme.Spacing.m
        stack.edgeInsets = NSEdgeInsets(top: ShellTheme.Spacing.l, left: ShellTheme.Spacing.l,
                                        bottom: ShellTheme.Spacing.l, right: ShellTheme.Spacing.l)
        stack.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = NSView()
        window.contentView?.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: window.contentView!.topAnchor),
            stack.bottomAnchor.constraint(equalTo: window.contentView!.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor),
            intro.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -2 * ShellTheme.Spacing.l),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -2 * ShellTheme.Spacing.l),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -2 * ShellTheme.Spacing.l),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160),
        ])
    }

    /// Refreshes the text and the crash button, then shows the window.
    func present() {
        refresh()
        window?.center()
        showWindow(nil)
        if CalmQLApp.isScreenshotRun { window?.orderFront(nil) } else { window?.makeKeyAndOrderFront(nil) }
    }

    func refresh() {
        textView.string = ProblemReportSource.currentText()
        crashFiles = Self.findCrashFiles(in: Self.crashDirectory)
        crashButton.isHidden = crashFiles.isEmpty
        status.stringValue = ""
    }

    /// Files named `CalmQL*`. Only the names are listed; nothing is opened.
    static func findCrashFiles(in directory: URL) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.lastPathComponent.hasPrefix("CalmQL") }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    @objc func copyText(_ sender: Any?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(textView.string, forType: .string)
        status.stringValue = "Copied."
    }

    @objc func showCrashReports(_ sender: Any?) {
        guard !crashFiles.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(crashFiles)
    }
}
