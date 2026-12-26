import AppKit

extension Notification.Name {
    /// A grid look option (`Theme.Grid` flags) changed in Settings. Grids that cache layout can listen.
    static let dataArmGridOptionsDidChange = Notification.Name("dataarm.gridOptionsDidChange")
}

/// The small settings popover behind the title bar's gear: appearance and the grid's look.
@MainActor
final class SettingsViewController: NSViewController {
    private let appearance = NSSegmentedControl(labels: ["System", "Light", "Dark"], trackingMode: .selectOne, target: nil, action: nil)
    private var boxes: [(NSButton, ReferenceWritableKeyPath<GridOptions, Bool>)] = []

    override func loadView() {
        let title = NSTextField(labelWithString: "Appearance")
        title.font = ShellTheme.Fonts.chromeSemibold
        appearance.target = self
        appearance.action = #selector(appearanceChanged)
        appearance.selectedSegment = ["system", "light", "dark"].firstIndex(of: AppSettings.appearance) ?? 0

        let gridTitle = NSTextField(labelWithString: "Data grid")
        gridTitle.font = ShellTheme.Fonts.chromeSemibold
        var rows: [NSView] = [title, appearance, gridTitle]
        let options: [(String, ReferenceWritableKeyPath<GridOptions, Bool>)] = [
            ("Row numbers", \.rowNumbers), ("Column type icons", \.typeIcons), ("Column types in the header", \.typesInHeader),
            ("Striped rows", \.zebra), ("Show NULL as <null>", \.angleNull),
        ]
        let current = GridOptions.current
        for (label, key) in options {
            let b = NSButton(checkboxWithTitle: label, target: self, action: #selector(gridChanged(_:)))
            b.state = current[keyPath: key] ? .on : .off
            boxes.append((b, key))
            rows.append(b)
        }
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(16, after: appearance)
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        view = stack
    }

    @objc private func appearanceChanged() {
        AppSettings.appearance = ["system", "light", "dark"][max(0, appearance.selectedSegment)]
        AppSettings.applyAppearance()
    }

    @objc private func gridChanged(_ sender: NSButton) {
        let o = GridOptions.current
        for (b, key) in boxes { o[keyPath: key] = b.state == .on }
        o.apply()
        o.save()
        NotificationCenter.default.post(name: .dataArmGridOptionsDidChange, object: nil)
        // Grids draw from these flags; redraw every window so the change shows at once.
        for w in NSApp.windows { w.contentView.map(Self.redraw) }
    }

    private static func redraw(_ v: NSView) {
        v.needsDisplay = true
        v.needsLayout = true
        for s in v.subviews { redraw(s) }
    }
}

/// The grid flags as one value, read from and written to the preferences.
@MainActor
final class GridOptions {
    var rowNumbers = Theme.Grid.showsRowNumbers
    var typeIcons = Theme.Grid.showsTypeIcons
    var typesInHeader = Theme.Grid.showsTypesInHeader
    var zebra = Theme.Grid.zebraStripes
    var angleNull = Theme.Grid.nullStyle == .angleBrackets

    static var current: GridOptions { GridOptions() }

    func apply() {
        Theme.Grid.showsRowNumbers = rowNumbers
        Theme.Grid.showsTypeIcons = typeIcons
        Theme.Grid.showsTypesInHeader = typesInHeader
        Theme.Grid.zebraStripes = zebra
        Theme.Grid.nullStyle = angleNull ? .angleBrackets : .italicWord
    }

    func save() {
        let flags = [rowNumbers, typeIcons, typesInHeader, zebra, angleNull].map { $0 ? "1" : "0" }.joined()
        AppServices.shared?.preferences.set(flags, for: "grid.options")
    }

    /// At launch: the saved flags, if any.
    static func restore() {
        guard let s = AppServices.shared?.preferences.string("grid.options"), s.count == 5 else { return }
        let f = s.map { $0 == "1" }
        let o = GridOptions()
        o.rowNumbers = f[0]; o.typeIcons = f[1]; o.typesInHeader = f[2]; o.zebra = f[3]; o.angleNull = f[4]
        o.apply()
    }
}

/// App-wide settings kept in the preferences.
@MainActor
enum AppSettings {
    /// "system", "light" or "dark".
    static var appearance: String {
        get { AppServices.shared?.preferences.string("appearance") ?? "system" }
        set { AppServices.shared?.preferences.set(newValue, for: "appearance") }
    }

    static func applyAppearance() {
        switch appearance {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }
}
