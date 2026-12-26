import AppKit
import DataArmCore

/// One column the user can tick.
struct ExportColumnItem: Equatable {
    var name: String
    var typeName: String
    /// A generated column cannot be inserted into; SQL output leaves it out by default.
    var isGenerated: Bool
    var ticked: Bool
}

/// What the sheet has chosen so far. The controller reads and writes it; the views never keep their own copy.
@MainActor
final class ExportModel {
    var choices: [ExportChoice]
    var scopeIndex = 0
    var format: ExportFormat = .csv
    var options = ExportOptions()
    var toClipboard = false
    var columns: [ExportColumnItem] = []
    /// The user ticked or unticked something, so a format change should not re-decide the ticks.
    var ticksTouched = false
    var structure: TableStructure?

    init(choices: [ExportChoice]) { self.choices = choices }

    var source: ExportSource { choices[scopeIndex].source }

    var tickedNames: [String] { columns.filter(\.ticked).map(\.name) }

    /// `nil` when every column is ticked in its own order, so the job does not need to project anything.
    var columnSelection: [String]? {
        columns.allSatisfy(\.ticked) ? nil : tickedNames
    }

    /// Rows we know about without asking the server: exact for rows in memory, an estimate for a whole table.
    var knownRows: (count: UInt64, exact: Bool)? {
        switch source {
        case .rows(_, let rows, _): return (UInt64(rows.count), true)
        case .table(let t, let filter, _):
            guard filter == nil || filter?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true,
                  let n = t.estimatedRows else { return nil }
            return (n, false)
        case .query: return nil
        }
    }

    /// Why the clipboard is not offered, or `nil` when it is.
    var clipboardBlockReason: String? {
        if !format.isText { return "Excel files can only be saved to a file." }
        if let known = knownRows, known.count > ExportJob.clipboardRowLimit {
            return "Too many rows for the clipboard (over \(ExportJob.clipboardRowLimit.formatted())). Save to a file."
        }
        return nil
    }

    /// Swapping rows and columns is for small results only.
    var transposeBlockReason: String? {
        guard let known = knownRows else { return "Only offered when the result is known to be small." }
        if known.count > UInt64(ExportOptions.transposeRowLimit) { return "Only for \(ExportOptions.transposeRowLimit) rows or fewer." }
        return nil
    }

    func setColumns(_ resultColumns: [ResultColumn], generated: Set<String>) {
        let old = Dictionary(uniqueKeysWithValues: columns.map { ($0.name, $0.ticked) })
        columns = resultColumns.map {
            ExportColumnItem(name: $0.name, typeName: $0.typeName, isGenerated: generated.contains($0.name),
                             ticked: old[$0.name] ?? true)
        }
        applyGeneratedDefault()
    }

    /// For SQL output, generated columns start unticked; for anything else every column starts ticked.
    func applyGeneratedDefault() {
        guard !ticksTouched else { return }
        for i in columns.indices { columns[i].ticked = !(format.isSQL && columns[i].isGenerated) }
    }

    /// The options a job should run with.
    func jobOptions() -> ExportOptions {
        var o = options
        o.columnNames = columnSelection
        if !format.canTranspose || transposeBlockReason != nil { o.transpose = false }
        return o
    }

    /// SQL UPDATE needs its key columns written too; returns what is wrong, if anything.
    func validate() -> String? {
        if tickedNames.isEmpty { return "Tick at least one column." }
        if format == .sqlUpdate {
            if options.keyColumns.isEmpty { return "SQL UPDATE needs key columns. Pick the columns that identify a row." }
            let missing = options.keyColumns.filter { !tickedNames.contains($0) }
            if !missing.isEmpty { return "Key column \(missing.joined(separator: ", ")) must be ticked in Columns." }
        }
        if toClipboard, let why = clipboardBlockReason { return why }
        return nil
    }
}

/// Presets and the last used format, kept in the app's preferences (a file under `--store-dir` in test runs).
@MainActor
struct ExportMemory {
    private let preferences: AppPreferences
    private let profileKey: String

    private static let presetsKey = "export.presets"
    private static let directoryKey = "export.lastDirectory"

    init(preferences: AppPreferences, profileID: UUID) {
        self.preferences = preferences
        profileKey = "export.last." + profileID.uuidString
    }

    var presets: [ExportPreset] {
        get { ExportPresets.decode(preferences.string(Self.presetsKey)) }
        nonmutating set { preferences.set(ExportPresets.encode(newValue), for: Self.presetsKey) }
    }

    var last: (format: ExportFormat, options: ExportOptions)? {
        guard let p = ExportPresets.decode(preferences.string(profileKey)).first else { return nil }
        return (p.format, p.options)
    }

    func remember(format: ExportFormat, options: ExportOptions) {
        let p = ExportPreset(name: "", format: format, options: ExportPresets.portable(options))
        preferences.set(ExportPresets.encode([p]), for: profileKey)
    }

    var lastDirectory: URL? {
        get { preferences.string(Self.directoryKey).map { URL(fileURLWithPath: $0, isDirectory: true) } }
        nonmutating set { if let newValue { preferences.set(newValue.path, for: Self.directoryKey) } }
    }

    func save(_ preset: ExportPreset) {
        var list = presets
        if let i = list.firstIndex(where: { $0.name == preset.name }) {
            var p = preset
            p.id = list[i].id
            list[i] = p
        } else {
            list.append(preset)
        }
        presets = list
    }

    func delete(_ id: UUID) { presets = presets.filter { $0.id != id } }

    func rename(_ id: UUID, to name: String) {
        var list = presets
        if let i = list.firstIndex(where: { $0.id == id }) { list[i].name = name }
        presets = list
    }
}

/// The format the table toolbar's dropdown shows as "current". The sheet opens on it, and exporting in one of
/// these formats moves the dropdown too. It is the same stored value as the toolbar's `TableCopyFormat.saved`
/// (UserDefaults, key `dataarm.table.copyFormat`), so the two stay in step without knowing each other.
enum ExportDefaults {
    private static let key = "dataarm.table.copyFormat"

    private static let names: [ExportFormat: String] = [
        .tsv: "TSV", .csv: "CSV", .pipe: "Pipe", .json: "JSON", .sqlInsert: "SQL INSERT", .markdown: "Markdown",
    ]

    /// `nil` when nothing is stored yet.
    static var currentFormat: ExportFormat? {
        get {
            guard let name = UserDefaults.standard.string(forKey: key) else { return nil }
            return names.first(where: { $0.value == name })?.key
        }
        set {
            // Formats the dropdown does not have (Excel, XML, …) leave it as it was.
            if let newValue, let name = names[newValue] { UserDefaults.standard.set(name, forKey: key) }
        }
    }
}
