import AppKit
import DataArmCore

/// A small card in the corner of a window: "a newer build is available" with a Download button,
/// or a one-line answer to "Check for Updates…". It never blocks anything.
@MainActor
final class UpdateNoticeView: NSView {
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let download = NSButton(title: "Download", target: nil, action: nil)
    private let close = NSButton()
    private var url: URL?
    private var hideTask: Task<Void, Never>?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityRole(.group)
        icon.contentTintColor = ShellTheme.Colors.accent
        title.font = ShellTheme.Fonts.chromeMedium
        title.textColor = ShellTheme.Colors.textPrimary
        title.lineBreakMode = .byTruncatingTail
        detail.font = ShellTheme.Fonts.chromeSmall
        detail.textColor = ShellTheme.Colors.textSecondary
        detail.maximumNumberOfLines = 3
        download.bezelStyle = .rounded
        download.controlSize = .small
        download.target = self
        download.action = #selector(openDownload)
        close.image = ShellTheme.symbol("xmark", size: 11, description: "Dismiss")
        close.isBordered = false
        close.imagePosition = .imageOnly
        close.contentTintColor = ShellTheme.Colors.textSecondary
        close.target = self
        close.action = #selector(dismiss)
        close.toolTip = "Dismiss"
        close.setAccessibilityLabel("Dismiss")

        let text = NSStackView(views: [title, detail])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        let row = NSStackView(views: [icon, text, close])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = ShellTheme.Spacing.s
        let column = NSStackView(views: [row, download])
        column.orientation = .vertical
        column.alignment = .trailing
        column.spacing = ShellTheme.Spacing.s
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        for v in [icon, close] { v.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor, constant: ShellTheme.Spacing.m),
            column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -ShellTheme.Spacing.m),
            column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: ShellTheme.Spacing.m),
            column.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -ShellTheme.Spacing.m),
            row.widthAnchor.constraint(equalTo: column.widthAnchor),
            widthAnchor.constraint(equalToConstant: 340),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),
            close.widthAnchor.constraint(equalToConstant: 20),
            close.heightAnchor.constraint(equalToConstant: 20),
        ])
        layer?.cornerRadius = Theme.Colors.islandCornerRadius
        layer?.borderWidth = 1
        layer?.shadowOpacity = 0.18
        layer?.shadowRadius = 8
        layer?.shadowOffset = CGSize(width: 0, height: -2)
        layer?.masksToBounds = false
    }
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = ShellTheme.Colors.island.cgColor
            layer?.borderColor = ShellTheme.Colors.hairline.cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }

    var titleText: String { title.stringValue }
    var detailText: String { detail.stringValue }
    var hasDownloadButton: Bool { !download.isHidden }

    func show(newer notice: UpdateNotice) {
        hideTask?.cancel()
        url = notice.url
        icon.image = ShellTheme.symbol("arrow.down.circle.fill", size: 16, description: "Update available")
        title.stringValue = "DataArm \(notice.version) (\(notice.build)) is available"
        detail.stringValue = notice.notes.isEmpty ? "You have \(AppInfo.versionLine)." : notice.notes
        download.isHidden = false
        setAccessibilityLabel(title.stringValue)
    }

    /// A plain one-line answer. It goes away by itself after a few seconds.
    func show(message: String, detail text: String = "", symbol: String = "checkmark.circle.fill") {
        hideTask?.cancel()
        url = nil
        icon.image = ShellTheme.symbol(symbol, size: 16, description: message)
        title.stringValue = message
        detail.stringValue = text
        detail.isHidden = text.isEmpty
        download.isHidden = true
        setAccessibilityLabel(message)
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            self?.removeFromSuperview()
        }
    }

    @objc func openDownload(_ sender: Any?) {
        // Only an https link ever gets here (the feed parser rejects the rest).
        if let url, url.scheme == "https" { NSWorkspace.shared.open(url) }
        removeFromSuperview()
    }

    @objc func dismiss(_ sender: Any?) { removeFromSuperview() }

    /// Puts the card in the bottom right corner of `window`, above the status row. One card per window.
    static func place(in window: NSWindow) -> UpdateNoticeView {
        guard let host = window.contentView else { return UpdateNoticeView() }
        for case let old as UpdateNoticeView in host.subviews { old.removeFromSuperview() }
        let card = UpdateNoticeView()
        card.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(card)
        NSLayoutConstraint.activate([
            card.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -ShellTheme.Spacing.l),
            card.bottomAnchor.constraint(equalTo: host.bottomAnchor,
                                         constant: -(ShellTheme.Metrics.statusBarHeight + 44 + ShellTheme.Spacing.m)) // clear of the Consoles footer,
        ])
        return card
    }
}
