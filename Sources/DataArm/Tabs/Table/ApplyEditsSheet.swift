import AppKit
import DataArmCore

/// The "Apply N changes" sheet: the exact SQL, counts, and Apply / Cancel. It stays open while the
/// transaction runs, and shows the error (with the failing statement) if it fails.
@MainActor
final class ApplyEditsSheet: NSObject {
    private static var live: Set<ApplyEditsSheet> = []

    private let window: NSWindow
    private let titleLabel = NSTextField(labelWithString: "")
    private let countsLabel = TableChrome.label("", size: 12, color: .secondaryLabelColor)
    private let modeControl = NSSegmentedControl(labels: ["SQL", "Summary"], trackingMode: .selectOne, target: nil, action: nil)
    private let textView: NSTextView
    private let scroll: NSScrollView
    private let errorBox = NSView()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let applyButton = AccentButton(title: "Apply", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let spinner = NSProgressIndicator()

    private let edits: PendingEdits
    private let run: () async -> EditRunner.Failure?
    private var continuation: CheckedContinuation<Bool, Never>?
    private weak var parent: NSWindow?
    private var finished = false

    /// Shows the sheet. Returns true when the changes were saved. `run` does the saving and returns nil on success.
    static func present(on parent: NSWindow, tableName: String, edits: PendingEdits,
                        run: @escaping () async -> EditRunner.Failure?) async -> Bool {
        let sheet = ApplyEditsSheet(tableName: tableName, edits: edits, run: run)
        live.insert(sheet)
        return await withCheckedContinuation { continuation in
            sheet.continuation = continuation
            sheet.parent = parent
            parent.beginSheet(sheet.window)
        }
    }

    private init(tableName: String, edits: PendingEdits, run: @escaping () async -> EditRunner.Failure?) {
        self.edits = edits
        self.run = run
        let text = NSTextView.scrollableTextView()
        scroll = text
        textView = text.documentView as! NSTextView
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 460), styleMask: [.titled],
                          backing: .buffered, defer: false)
        super.init()
        build(tableName: tableName)
    }

    private func build(tableName: String) {
        let n = edits.totalCount
        titleLabel.stringValue = "Apply \(n) \(n == 1 ? "change" : "changes") to \(tableName)"
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        var parts: [String] = []
        if edits.updatedRowCount > 0 { parts.append("\(edits.updatedRowCount) \(edits.updatedRowCount == 1 ? "update" : "updates")") }
        if edits.insertedRowCount > 0 { parts.append("\(edits.insertedRowCount) \(edits.insertedRowCount == 1 ? "insert" : "inserts")") }
        if edits.deletedRowCount > 0 { parts.append("\(edits.deletedRowCount) \(edits.deletedRowCount == 1 ? "delete" : "deletes")") }
        countsLabel.stringValue = parts.joined(separator: " · ") + " — run in one transaction; all or nothing"

        modeControl.selectedSegment = 0
        modeControl.segmentStyle = .rounded
        modeControl.controlSize = .small
        modeControl.target = self
        modeControl.action = #selector(modeChanged)

        textView.isEditable = false
        textView.isSelectable = true
        textView.font = Theme.Fonts.cell
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.textColor = .labelColor
        textView.isHorizontallyResizable = true
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.setAccessibilityLabel("SQL to run")
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.borderType = .lineBorder
        showText()

        errorLabel.font = .systemFont(ofSize: 12)
        errorLabel.isSelectable = true
        errorLabel.maximumNumberOfLines = 8
        errorLabel.textColor = .labelColor
        let errorFill = ColorView(Theme.Colors.dynamic(light: NSColor.systemRed.withAlphaComponent(0.12),
                                                       dark: NSColor.systemRed.withAlphaComponent(0.20)))
        errorBox.wantsLayer = true
        errorBox.layer?.cornerRadius = 6
        errorBox.layer?.masksToBounds = true
        for v in [errorFill, errorLabel] {
            v.translatesAutoresizingMaskIntoConstraints = false
            errorBox.addSubview(v)
        }
        NSLayoutConstraint.activate([
            errorFill.leadingAnchor.constraint(equalTo: errorBox.leadingAnchor), errorFill.trailingAnchor.constraint(equalTo: errorBox.trailingAnchor),
            errorFill.topAnchor.constraint(equalTo: errorBox.topAnchor), errorFill.bottomAnchor.constraint(equalTo: errorBox.bottomAnchor),
            errorLabel.leadingAnchor.constraint(equalTo: errorBox.leadingAnchor, constant: 10),
            errorLabel.trailingAnchor.constraint(equalTo: errorBox.trailingAnchor, constant: -10),
            errorLabel.topAnchor.constraint(equalTo: errorBox.topAnchor, constant: 8),
            errorLabel.bottomAnchor.constraint(equalTo: errorBox.bottomAnchor, constant: -8),
        ])
        errorBox.isHidden = true

        applyButton.keyEquivalent = "\r"
        applyButton.target = self
        applyButton.action = #selector(applyTapped)
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false

        let buttons = NSStackView(views: [spinner, TableChrome.spacer(), cancelButton, applyButton])
        buttons.orientation = .horizontal
        buttons.spacing = ShellTheme.Spacing.s
        let header = NSStackView(views: [titleLabel, countsLabel])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 2
        let top = NSStackView(views: [header, TableChrome.spacer(), modeControl])
        top.orientation = .horizontal
        top.alignment = .top

        let stack = NSStackView(views: [top, scroll, errorBox, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = ShellTheme.Spacing.m
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        window.contentView = content
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor), stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor), stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: 680),
            content.heightAnchor.constraint(greaterThanOrEqualToConstant: 380),
        ])
        for v in [top, scroll, errorBox, buttons] { v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true }
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        scroll.setContentHuggingPriority(.init(1), for: .vertical)
        window.initialFirstResponder = applyButton
    }

    private func showText() {
        textView.string = modeControl.selectedSegment == 0 ? edits.script : edits.previewText
    }

    @objc private func modeChanged() { showText() }

    @objc private func cancelTapped() { finish(false) }

    @objc private func applyTapped() {
        applyButton.isEnabled = false
        cancelButton.isEnabled = false
        errorBox.isHidden = true
        spinner.startAnimation(nil)
        Task { [weak self] in
            guard let self else { return }
            let failure = await self.run()
            self.spinner.stopAnimation(nil)
            self.cancelButton.isEnabled = true
            if let failure {
                self.errorLabel.stringValue = failure.text
                self.errorBox.isHidden = false
                self.cancelButton.title = "Close"
            } else {
                self.finish(true)
            }
        }
    }

    private func finish(_ saved: Bool) {
        guard !finished else { return }
        finished = true
        parent?.endSheet(window)
        window.orderOut(nil)
        Self.live.remove(self)
        continuation?.resume(returning: saved)
        continuation = nil
    }
}

/// The three-way question before leaving a page with unsaved edits.
@MainActor
enum TableAlerts {
    enum Choice { case apply, discard, cancel }

    static func askPendingEdits(on window: NSWindow?, count: Int, tableName: String, action: String) async -> Choice {
        let alert = NSAlert()
        alert.messageText = "Apply \(count) unsaved \(count == 1 ? "change" : "changes") to \(tableName)?"
        alert.informativeText = "\(action) would lose them. Nothing has been sent to the database yet."
        alert.addButton(withTitle: "Apply…")
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[2].keyEquivalent = "\u{1b}"
        let response = await show(alert, on: window)
        switch response {
        case .alertFirstButtonReturn: return .apply
        case .alertSecondButtonReturn: return .discard
        default: return .cancel
        }
    }

    static func confirmDiscard(on window: NSWindow?, count: Int) async -> Bool {
        let alert = NSAlert()
        alert.messageText = "Discard \(count) changes?"
        alert.informativeText = "They have not been sent to the database."
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true
        return await show(alert, on: window) == .alertFirstButtonReturn
    }

    private static func show(_ alert: NSAlert, on window: NSWindow?) async -> NSApplication.ModalResponse {
        guard let window else { return alert.runModal() }
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
        }
    }
}

/// Column widths and order, remembered per connection + database + table.
@MainActor
struct TableLayoutStore {
    struct Layout: Codable {
        var widths: [String: Double]
        var order: [String]
    }

    let key: String

    init(profileID: UUID, table: TableSummary) {
        key = "dataarm.tableLayout.\(profileID.uuidString).\(table.database).\(table.name)"
    }

    func load() -> Layout? {
        guard let text = AppServices.shared?.preferences.string(key), let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(Layout.self, from: data)
    }

    func save(_ layout: Layout) {
        guard let data = try? JSONEncoder().encode(layout), let text = String(data: data, encoding: .utf8) else { return }
        AppServices.shared?.preferences.set(text, for: key)
    }
}
