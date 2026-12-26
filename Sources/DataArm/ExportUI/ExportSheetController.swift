import AppKit
import DataArmCore
import UniformTypeIdentifiers

/// The export sheet: pick a format and its options, the columns and the scope, see a preview of the first
/// rows exactly as they will be written, then save to a file or copy. It opens its own connection, so the
/// tab that asked stays usable.
@MainActor
final class ExportSheetController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate,
                                   NSComboBoxDelegate {
    enum Phase { case options, running, done(ExportSummary) }

    // MARK: Inputs

    let model: ExportModel
    let context: WorkspaceContext
    let database: String?
    let memory: ExportMemory
    weak var sheetWindow: NSWindow?
    var onClose: (() -> Void)?

    // MARK: State

    private(set) var phase: Phase = .options
    private var connectionTask: Task<QueryConnection, Error>?
    private var job: ExportJob?
    private var exportTask: Task<Void, Never>?
    private var previewColumns: [ResultColumn] = []
    private var previewRows: [Row] = []
    private var previewState: PreviewState = .loading
    private var previewGeneration = 0
    private var structureTable: String?
    private var progress = ExportProgress(rows: 0, bytes: 0, elapsed: .zero)
    private var startedAt = ContinuousClock.now
    private var timer: Timer?
    private var closing = false
    private var syncing = false
    private var popover: NSPopover?

    private enum PreviewState { case loading, ready, failed(String) }

    // MARK: Layout constants

    static let optionsWidth: CGFloat = 820
    static let progressWidth: CGFloat = 480
    static let bodyHeight: CGFloat = 474

    // MARK: Views: header

    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let presetPopup = NSPopUpButton(frame: .zero, pullsDown: true)

    // MARK: Views: format list and settings

    private let formatTable = NSTableView()
    private let scopePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let scopeDetail = NSTextField(labelWithString: "")
    private let columnsButton = NSButton(title: "", target: nil, action: nil)
    private let optionsGrid = NSGridView()
    private var gridLines: [GridLine: NSGridRow] = [:]
    private var optionViews: [OptionRow: [NSView]] = [:]
    private let lineMembers: [GridLine: [OptionRow]] = [
        .separators: [.delimiter, .rowSeparator], .quoting: [.quotePolicy, .quoteChar, .quoteEscape],
        .nullBinary: [.nullText, .binary], .encoding: [.encoding], .checks: [.header, .rowNumbers, .trim],
        .jsonChecks: [.pretty, .jsonArrays, .bigNumbers], .statement: [.verb, .rowsPerStatement],
        .sqlChecks: [.columnList, .createTable], .target: [.targetTable], .keys: [.keys], .swap: [.transpose],
        .note: [.note],
    ]
    private let previewText = NSTextView()
    private let previewScroll = BorderedScrollView()
    private let previewCaption = NSTextField(labelWithString: "PREVIEW")
    private let errorLabel = NSTextField(wrappingLabelWithString: "")

    // Option controls
    private let delimiterField = NSTextField()
    private let rowSeparatorPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let rowSeparatorField = NSTextField()
    private let quoteCharPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let quotePolicyPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let quoteEscapePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let nullCombo = NSComboBox()
    private let headerCheck = NSButton(checkboxWithTitle: "Header row", target: nil, action: nil)
    private let rowNumbersCheck = NSButton(checkboxWithTitle: "Row numbers", target: nil, action: nil)
    private let trimCheck = NSButton(checkboxWithTitle: "Trim spaces", target: nil, action: nil)
    private let encodingPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let binaryPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let prettyCheck = NSButton(checkboxWithTitle: "Indent for reading", target: nil, action: nil)
    private let arraysCheck = NSButton(checkboxWithTitle: "Rows as arrays, names listed once", target: nil, action: nil)
    private let bigNumbersCheck = NSButton(checkboxWithTitle: "Write numbers over 15 digits as text", target: nil, action: nil)
    private let verbPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let rowsPerStatementPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let columnListCheck = NSButton(checkboxWithTitle: "Name the columns", target: nil, action: nil)
    private let createTableCheck = NSButton(checkboxWithTitle: "Include CREATE TABLE", target: nil, action: nil)
    private let targetTableField = NSTextField()
    private let keysButton = NSButton(title: "", target: nil, action: nil)
    private let transposeCheck = NSButton(checkboxWithTitle: "Swap rows and columns", target: nil, action: nil)
    private let noteLabel = NSTextField(wrappingLabelWithString: "")

    // MARK: Views: footer

    private let destinationControl = NSSegmentedControl(labels: ["File", "Clipboard"], trackingMode: .selectOne,
                                                        target: nil, action: nil)
    private let destinationNote = NSTextField(labelWithString: "")
    private let dismissButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let stopButton = NSButton(title: "Cancel Export", target: nil, action: nil)
    private let exportButton = NSButton(title: "Export…", target: nil, action: nil)
    private let finderButton = NSButton(title: "Show in Finder", target: nil, action: nil)
    private let openButton = NSButton(title: "Open", target: nil, action: nil)
    private let copyPathButton = NSButton(title: "Copy Path", target: nil, action: nil)
    private let doneButton = NSButton(title: "Done", target: nil, action: nil)

    // MARK: Views: pages

    private let bodyBox = NSStackView()
    private let settingsBox = NSStackView()
    private let progressBar = NSProgressIndicator()
    private let statsLabel = NSTextField(labelWithString: "")
    private let fileLabel = NSTextField(labelWithString: "")
    private let runningPage = NSStackView()
    private let doneIcon = NSImageView()
    private let doneTitle = NSTextField(labelWithString: "")
    private let doneDetail = NSTextField(labelWithString: "")
    private let doneWarning = NSTextField(wrappingLabelWithString: "")
    private let donePage = NSStackView()
    private let footer = NSStackView()
    private var widthConstraint: NSLayoutConstraint!

    /// One line of the options grid. A line holds one or more related controls.
    enum GridLine: CaseIterable {
        case scope, columns, separators, quoting, nullBinary, encoding, checks, jsonChecks, statement, sqlChecks
        case target, keys, swap, note
    }

    /// One control (or a small group) a format can show.
    enum OptionRow: CaseIterable {
        case delimiter, rowSeparator, quoteChar, quotePolicy, quoteEscape, nullText, header, rowNumbers, trim
        case encoding, binary, pretty, jsonArrays, bigNumbers
        case verb, rowsPerStatement, columnList, createTable, targetTable, keys
        case transpose, note
    }

    // The format list: group headings and formats.
    private enum ListItem {
        case group(String)
        case format(ExportFormat, String)
    }

    private let listItems: [ListItem] = [
        .group("Delimited"), .format(.csv, "CSV"), .format(.tsv, "TSV"), .format(.pipe, "Pipe"),
        .format(.semicolon, "Semicolon"), .format(.custom, "Custom…"),
        .group("Structured"), .format(.json, "JSON"), .format(.jsonLines, "JSON Lines"), .format(.xml, "XML"),
        .group("SQL"), .format(.sqlInsert, "INSERT statements"), .format(.sqlUpdate, "UPDATE statements"),
        .group("Documents"), .format(.excel, "Excel"), .format(.html, "HTML table"), .format(.markdown, "Markdown table"),
    ]

    init(choices: [ExportChoice], context: WorkspaceContext, database: String?) {
        self.model = ExportModel(choices: choices)
        self.context = context
        self.database = database
        self.memory = ExportMemory(preferences: AppServices.shared.preferences, profileID: context.profile.id)
        super.init(nibName: nil, bundle: nil)
        // The sheet opens on the toolbar's current format; the options come from the last export in that format.
        let last = memory.last
        if let current = ExportDefaults.currentFormat { model.format = current } else if let last { model.format = last.format }
        if let last, last.format == model.format { model.options = last.options }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: Build

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        view = root

        buildHeader()
        buildFormatList()
        buildSettings()
        buildProgress()
        buildDone()
        buildFooter()

        let formatScroll = NSScrollView()
        formatScroll.documentView = formatTable
        formatScroll.hasVerticalScroller = false
        formatScroll.drawsBackground = false
        formatScroll.borderType = .noBorder
        formatScroll.translatesAutoresizingMaskIntoConstraints = false
        formatScroll.widthAnchor.constraint(equalToConstant: 176).isActive = true

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.widthAnchor.constraint(equalToConstant: 1).isActive = true

        bodyBox.orientation = .horizontal
        bodyBox.alignment = .top
        bodyBox.spacing = 0
        bodyBox.distribution = .fill
        bodyBox.addArrangedSubview(formatScroll)
        bodyBox.addArrangedSubview(divider)
        let settingsWrap = NSView()
        settingsWrap.translatesAutoresizingMaskIntoConstraints = false
        settingsBox.translatesAutoresizingMaskIntoConstraints = false
        settingsWrap.addSubview(settingsBox)
        NSLayoutConstraint.activate([
            settingsBox.topAnchor.constraint(equalTo: settingsWrap.topAnchor, constant: 16),
            settingsBox.leadingAnchor.constraint(equalTo: settingsWrap.leadingAnchor, constant: 20),
            settingsBox.trailingAnchor.constraint(equalTo: settingsWrap.trailingAnchor, constant: -20),
            settingsBox.bottomAnchor.constraint(equalTo: settingsWrap.bottomAnchor, constant: -4),
        ])
        settingsWrap.setContentHuggingPriority(.init(1), for: .horizontal)
        bodyBox.addArrangedSubview(settingsWrap)
        formatScroll.heightAnchor.constraint(equalTo: bodyBox.heightAnchor).isActive = true
        divider.heightAnchor.constraint(equalTo: bodyBox.heightAnchor).isActive = true
        settingsWrap.heightAnchor.constraint(equalTo: bodyBox.heightAnchor).isActive = true

        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        let titles = NSStackView(views: [titleLabel, subtitleLabel])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 2
        titles.translatesAutoresizingMaskIntoConstraints = false
        presetPopup.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(titles)
        header.addSubview(presetPopup)
        NSLayoutConstraint.activate([
            titles.topAnchor.constraint(equalTo: header.topAnchor),
            titles.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            titles.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            titles.trailingAnchor.constraint(lessThanOrEqualTo: presetPopup.leadingAnchor, constant: -12),
            presetPopup.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            presetPopup.topAnchor.constraint(equalTo: header.topAnchor),
        ])

        let headerLine = NSBox()
        headerLine.boxType = .separator
        let footerLine = NSBox()
        footerLine.boxType = .separator

        let stack = NSStackView(views: [header, headerLine, bodyBox, runningPage, donePage, footerLine, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.setCustomSpacing(14, after: header)
        stack.setCustomSpacing(0, after: headerLine)
        stack.setCustomSpacing(0, after: bodyBox)
        stack.setCustomSpacing(14, after: footerLine)
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 0, bottom: 14, right: 0)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        widthConstraint = root.widthAnchor.constraint(equalToConstant: Self.optionsWidth)
        var constraints = [
            widthConstraint!,
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bodyBox.heightAnchor.constraint(equalToConstant: Self.bodyHeight),
        ]
        for v in [headerLine, bodyBox, footerLine] {
            constraints.append(v.widthAnchor.constraint(equalTo: stack.widthAnchor))
        }
        for v in [header, footer, runningPage, donePage] {
            constraints.append(v.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 22))
            constraints.append(v.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -22))
        }
        NSLayoutConstraint.activate(constraints)

        syncToControls()
        applyPhase(animated: false)
        renderPreview()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        selectCurrentFormatRow()
        reloadPreview()
    }

    private func buildHeader() {
        titleLabel.stringValue = "Export \(model.source.suggestedName)"
        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        refreshSubtitle()
        presetPopup.controlSize = .regular
        presetPopup.target = self
        rebuildPresetMenu()
    }

    private func refreshSubtitle() {
        switch model.source {
        case .table(let t, _, _):
            var parts = [t.database]
            if let rows = ShellTheme.estimatedRows(t.estimatedRows) { parts.append("\(rows) rows") }
            subtitleLabel.stringValue = parts.joined(separator: " · ")
        case .query:
            subtitleLabel.stringValue = "Result of a query"
        case .rows(_, let rows, _):
            subtitleLabel.stringValue = "\(rows.count.formatted()) rows in memory"
        }
    }

    private func buildFormatList() {
        let column = NSTableColumn(identifier: .init("format"))
        column.resizingMask = .autoresizingMask
        formatTable.addTableColumn(column)
        formatTable.headerView = nil
        formatTable.style = .sourceList
        formatTable.rowHeight = 24
        formatTable.intercellSpacing = NSSize(width: 0, height: 1)
        formatTable.dataSource = self
        formatTable.delegate = self
        formatTable.allowsEmptySelection = false
        formatTable.focusRingType = .none
    }

    private func buildSettings() {
        // Scope
        for c in model.choices { scopePopup.addItem(withTitle: c.title) }
        scopePopup.target = self
        scopePopup.action = #selector(scopeChanged)
        scopeDetail.font = .systemFont(ofSize: 12)
        scopeDetail.textColor = .secondaryLabelColor
        scopeDetail.lineBreakMode = .byTruncatingTail
        let scopeStack = NSStackView(views: [scopePopup, scopeDetail])
        scopeStack.orientation = .horizontal
        scopeStack.spacing = 10
        scopeStack.alignment = .firstBaseline
        scopeDetail.stringValue = model.choices[0].detail

        // Columns
        columnsButton.bezelStyle = .rounded
        columnsButton.target = self
        columnsButton.action = #selector(showColumns)
        columnsButton.image = ShellTheme.symbol("chevron.down", size: 9, weight: .semibold, description: nil)
        columnsButton.imagePosition = .imageTrailing

        // Option controls
        for e in ExportEncoding.allCases { encodingPopup.addItem(withTitle: e.title) }
        for e in RowSeparator.allCases { rowSeparatorPopup.addItem(withTitle: e.title) }
        quoteCharPopup.addItems(withTitles: ["Double quote  \"", "Single quote  '", "None"])
        for p in QuotePolicy.allCases { quotePolicyPopup.addItem(withTitle: p.title) }
        for e in QuoteEscape.allCases { quoteEscapePopup.addItem(withTitle: e.title) }
        for b in BinaryFormat.allCases { binaryPopup.addItem(withTitle: b.title) }
        for v in SQLInsertVerb.allCases { verbPopup.addItem(withTitle: v.title) }
        for n in [1, 50, 100, 500, 1000] { rowsPerStatementPopup.addItem(withTitle: "\(n)") }
        nullCombo.addItems(withObjectValues: ["NULL", "\\N"])
        nullCombo.placeholderString = "Empty"
        nullCombo.completes = false
        nullCombo.numberOfVisibleItems = 4
        nullCombo.delegate = self
        delimiterField.placeholderString = "e.g. ::"
        rowSeparatorField.placeholderString = "e.g. \\r\\n"
        targetTableField.placeholderString = "Table name"
        for f in [delimiterField, rowSeparatorField, targetTableField] {
            f.delegate = self
            f.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        }
        delimiterField.widthAnchor.constraint(equalToConstant: 90).isActive = true
        rowSeparatorField.widthAnchor.constraint(equalToConstant: 90).isActive = true
        targetTableField.widthAnchor.constraint(equalToConstant: 200).isActive = true
        nullCombo.widthAnchor.constraint(equalToConstant: 110).isActive = true
        keysButton.bezelStyle = .rounded
        keysButton.target = self
        keysButton.action = #selector(showKeys)
        keysButton.image = ShellTheme.symbol("chevron.down", size: 9, weight: .semibold, description: nil)
        keysButton.imagePosition = .imageTrailing
        noteLabel.font = .systemFont(ofSize: 11)
        noteLabel.textColor = .secondaryLabelColor
        noteLabel.preferredMaxLayoutWidth = 520
        noteLabel.maximumNumberOfLines = 3

        for p in [rowSeparatorPopup, quoteCharPopup, quotePolicyPopup, quoteEscapePopup, encodingPopup, binaryPopup,
                  verbPopup, rowsPerStatementPopup] {
            p.target = self
            p.action = #selector(optionChanged)
        }
        for c in [headerCheck, rowNumbersCheck, trimCheck, prettyCheck, arraysCheck, bigNumbersCheck, columnListCheck,
                  createTableCheck, transposeCheck] {
            c.target = self
            c.action = #selector(optionChanged)
        }
        func small(_ text: String) -> NSTextField {
            let l = NSTextField(labelWithString: text)
            l.font = .systemFont(ofSize: 12)
            l.textColor = .secondaryLabelColor
            return l
        }
        func hstack(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
            let st = NSStackView(views: views)
            st.orientation = .horizontal
            st.spacing = spacing
            st.alignment = .firstBaseline
            return st
        }
        func vstack(_ views: [NSView]) -> NSStackView {
            let st = NSStackView(views: views)
            st.orientation = .vertical
            st.alignment = .leading
            st.spacing = 6
            return st
        }
        // Each option keeps the views that belong to it, so a format can hide just those.
        let valuesLabel = small("Values"), rowsLabel = small("Rows"), binaryLabel = small("Binary"), perLabel = small("Rows per INSERT")
        optionViews = [
            .delimiter: [valuesLabel, delimiterField],
            .rowSeparator: [rowsLabel, rowSeparatorPopup, rowSeparatorField],
            .quotePolicy: [quotePolicyPopup], .quoteChar: [quoteCharPopup], .quoteEscape: [quoteEscapePopup],
            .nullText: [nullCombo], .binary: [binaryLabel, binaryPopup], .encoding: [encodingPopup],
            .header: [headerCheck], .rowNumbers: [rowNumbersCheck], .trim: [trimCheck],
            .pretty: [prettyCheck], .jsonArrays: [arraysCheck], .bigNumbers: [bigNumbersCheck],
            .verb: [verbPopup], .rowsPerStatement: [perLabel, rowsPerStatementPopup],
            .columnList: [columnListCheck], .createTable: [createTableCheck], .targetTable: [targetTableField],
            .keys: [keysButton], .transpose: [transposeCheck], .note: [noteLabel],
        ]
        func row(_ label: String, _ control: NSView) -> [NSView] { [fieldLabel(label), control] }
        func lone(_ control: NSView) -> [NSView] { [NSView(), control] }
        let lines: [(GridLine, [NSView])] = [
            (.scope, row("Rows", scopeStack)),
            (.columns, row("Columns", columnsButton)),
            (.separators, row("Separators", hstack([valuesLabel, delimiterField, rowsLabel, rowSeparatorPopup, rowSeparatorField], spacing: 6))),
            (.quoting, row("Quoting", hstack([quotePolicyPopup, quoteCharPopup, quoteEscapePopup]))),
            (.nullBinary, row("NULL as", hstack([nullCombo, binaryLabel, binaryPopup]))),
            (.encoding, row("Encoding", encodingPopup)),
            (.checks, lone(hstack([headerCheck, rowNumbersCheck, trimCheck], spacing: 14))),
            (.jsonChecks, lone(vstack([prettyCheck, arraysCheck, bigNumbersCheck]))),
            (.statement, row("Statement", hstack([verbPopup, perLabel, rowsPerStatementPopup], spacing: 10))),
            (.sqlChecks, lone(hstack([columnListCheck, createTableCheck], spacing: 14))),
            (.target, row("Table name", targetTableField)),
            (.keys, row("Key columns", keysButton)),
            (.swap, lone(transposeCheck)),
            (.note, lone(noteLabel)),
        ]
        for (kind, views) in lines { gridLines[kind] = optionsGrid.addRow(with: views) }
        optionsGrid.column(at: 0).xPlacement = .trailing
        optionsGrid.column(at: 0).width = 100
        optionsGrid.column(at: 1).xPlacement = .leading
        optionsGrid.columnSpacing = 10
        optionsGrid.rowSpacing = 8
        optionsGrid.rowAlignment = .firstBaseline
        optionsGrid.translatesAutoresizingMaskIntoConstraints = false

        // Preview
        previewCaption.font = .systemFont(ofSize: 10, weight: .semibold)
        previewCaption.textColor = .tertiaryLabelColor
        previewText.isEditable = false
        previewText.isSelectable = true
        previewText.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        previewText.textColor = .labelColor
        previewText.drawsBackground = false
        previewText.textContainerInset = NSSize(width: 8, height: 6)
        previewText.isHorizontallyResizable = true
        previewText.isVerticallyResizable = true
        previewText.autoresizingMask = [.width]
        previewText.minSize = .zero
        previewText.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        previewText.textContainer?.widthTracksTextView = false
        previewText.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                          height: CGFloat.greatestFiniteMagnitude)
        previewScroll.documentView = previewText
        previewScroll.hasVerticalScroller = true
        previewScroll.hasHorizontalScroller = true
        previewScroll.autohidesScrollers = true
        previewScroll.borderType = .noBorder
        previewScroll.drawsBackground = true
        previewScroll.backgroundColor = .textBackgroundColor
        previewScroll.wantsLayer = true
        previewScroll.layer?.cornerRadius = 6
        previewScroll.layer?.borderWidth = 1
        previewScroll.layer?.masksToBounds = true
        previewScroll.translatesAutoresizingMaskIntoConstraints = false
        previewScroll.heightAnchor.constraint(equalToConstant: 128).isActive = true

        errorLabel.font = .systemFont(ofSize: 12)
        errorLabel.textColor = .systemRed
        errorLabel.preferredMaxLayoutWidth = Self.optionsWidth - 176 - 41
        errorLabel.isHidden = true

        let previewBox = NSStackView(views: [previewCaption, previewScroll])
        previewBox.orientation = .vertical
        previewBox.alignment = .leading
        previewBox.spacing = 5
        previewScroll.widthAnchor.constraint(equalTo: previewBox.widthAnchor).isActive = true

        settingsBox.orientation = .vertical
        settingsBox.alignment = .leading
        settingsBox.spacing = 12
        for v in [optionsGrid, NSView(), errorLabel, previewBox] {
            settingsBox.addArrangedSubview(v)
        }
        previewBox.widthAnchor.constraint(equalTo: settingsBox.widthAnchor).isActive = true
        // The spacer between the options and the preview takes whatever height is left.
        let spacer = settingsBox.arrangedSubviews[1]
        spacer.setContentHuggingPriority(.init(1), for: .vertical)
        spacer.setContentCompressionResistancePriority(.init(1), for: .vertical)
        settingsBox.distribution = .fill
    }

    private func fieldLabel(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 13)
        l.textColor = .secondaryLabelColor
        l.alignment = .right
        return l
    }

    private func buildProgress() {
        progressBar.style = .bar
        progressBar.isIndeterminate = true
        progressBar.minValue = 0
        progressBar.maxValue = 100
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        statsLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        fileLabel.font = .systemFont(ofSize: 12)
        fileLabel.textColor = .secondaryLabelColor
        fileLabel.lineBreakMode = .byTruncatingMiddle
        runningPage.orientation = .vertical
        runningPage.alignment = .leading
        runningPage.spacing = 10
        runningPage.addArrangedSubview(progressBar)
        runningPage.addArrangedSubview(statsLabel)
        runningPage.addArrangedSubview(fileLabel)
        progressBar.widthAnchor.constraint(equalTo: runningPage.widthAnchor).isActive = true
        fileLabel.widthAnchor.constraint(equalTo: runningPage.widthAnchor).isActive = true
    }

    private func buildDone() {
        doneIcon.image = ShellTheme.symbol("checkmark.circle.fill", size: 34, description: "Done")
        doneIcon.contentTintColor = .systemGreen
        doneIcon.translatesAutoresizingMaskIntoConstraints = false
        doneTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        doneDetail.font = .systemFont(ofSize: 12)
        doneDetail.textColor = .secondaryLabelColor
        doneDetail.lineBreakMode = .byTruncatingMiddle
        doneWarning.font = .systemFont(ofSize: 12)
        doneWarning.textColor = .systemOrange
        doneWarning.preferredMaxLayoutWidth = Self.progressWidth - 44 - 50
        doneWarning.isHidden = true
        let texts = NSStackView(views: [doneTitle, doneDetail, doneWarning])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 3
        donePage.orientation = .horizontal
        donePage.alignment = .centerY
        donePage.spacing = 12
        donePage.addArrangedSubview(doneIcon)
        donePage.addArrangedSubview(texts)
        doneIcon.setContentHuggingPriority(.required, for: .horizontal)
        texts.widthAnchor.constraint(lessThanOrEqualTo: donePage.widthAnchor, constant: -48).isActive = true
    }

    private func buildFooter() {
        destinationControl.target = self
        destinationControl.action = #selector(destinationChanged)
        destinationControl.selectedSegment = 0
        destinationControl.segmentStyle = .rounded
        destinationNote.font = .systemFont(ofSize: 11)
        destinationNote.textColor = .secondaryLabelColor
        destinationNote.lineBreakMode = .byTruncatingTail
        let destLabel = NSTextField(labelWithString: "Save to")
        destLabel.font = .systemFont(ofSize: 13)
        destLabel.textColor = .secondaryLabelColor

        dismissButton.target = self
        dismissButton.action = #selector(dismissTapped)
        stopButton.target = self
        stopButton.action = #selector(stopTapped)
        exportButton.target = self
        exportButton.action = #selector(exportTapped)
        finderButton.target = self
        finderButton.action = #selector(showInFinder)
        openButton.target = self
        openButton.action = #selector(openFile)
        copyPathButton.target = self
        copyPathButton.action = #selector(copyPath)
        doneButton.target = self
        doneButton.action = #selector(dismissTapped)
        for b in [dismissButton, stopButton, exportButton, finderButton, openButton, copyPathButton, doneButton] {
            b.bezelStyle = .rounded
            b.setContentHuggingPriority(.required, for: .horizontal)
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        footer.setViews([destLabel, destinationControl, destinationNote, finderButton, openButton, copyPathButton, spacer,
                         dismissButton, stopButton, exportButton, doneButton], in: .leading)
        footer.orientation = .horizontal
        footer.spacing = 10
        footer.alignment = .centerY
        footer.setCustomSpacing(14, after: destinationControl)
    }

    /// A line longer than the box scrolls sideways; the text view must grow to the longest line, whenever
    /// the text or the box changes.
    private func fitPreviewText() {
        previewText.minSize = previewScroll.contentSize
        previewText.sizeToFit()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        fitPreviewText()
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            previewScroll.layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }

    // MARK: Format list

    func numberOfRows(in tableView: NSTableView) -> Int { listItems.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .group = listItems[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .group = listItems[row] { return 28 }
        return 23
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .format = listItems[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = NSTableCellView()
        let label = NSTextField(labelWithString: "")
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        cell.textField = label
        switch listItems[row] {
        case .group(let name):
            label.stringValue = name.uppercased()
            label.font = .systemFont(ofSize: 10, weight: .semibold)
            label.textColor = .tertiaryLabelColor
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor, constant: 4),
            ])
        case .format(_, let name):
            label.stringValue = name
            label.font = .systemFont(ofSize: 13)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !syncing else { return }
        let row = formatTable.selectedRow
        guard row >= 0, case .format(let f, _) = listItems[row] else { return }
        setFormat(f)
    }

    private func selectCurrentFormatRow() {
        guard let i = listItems.firstIndex(where: { if case .format(let f, _) = $0 { return f == model.format }; return false })
        else { return }
        syncing = true
        formatTable.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
        syncing = false
    }

    private func setFormat(_ f: ExportFormat) {
        syncFromControls()
        model.format = f
        model.applyGeneratedDefault()
        if model.toClipboard, model.clipboardBlockReason != nil { model.toClipboard = false }
        syncToControls()
        renderPreview()
    }

    /// For tests and screenshots.
    func debugSelect(format: ExportFormat) {
        setFormat(format)
        selectCurrentFormatRow()
    }

    // MARK: Controls <-> model

    func syncFromControls() {
        guard !syncing else { return }
        var o = model.options
        o.delimiter = delimiterField.stringValue.isEmpty ? "," : Self.unescape(delimiterField.stringValue)
        o.rowSeparator = RowSeparator.allCases[max(rowSeparatorPopup.indexOfSelectedItem, 0)]
        o.customRowSeparator = Self.unescape(rowSeparatorField.stringValue)
        o.quoteCharacter = ["\"", "'", ""][max(quoteCharPopup.indexOfSelectedItem, 0)]
        o.quotePolicy = QuotePolicy.allCases[max(quotePolicyPopup.indexOfSelectedItem, 0)]
        o.quoteEscape = QuoteEscape.allCases[max(quoteEscapePopup.indexOfSelectedItem, 0)]
        o.nullText = Self.unescape(nullCombo.stringValue)
        o.includeHeader = headerCheck.state == .on
        o.addRowNumbers = rowNumbersCheck.state == .on
        o.trimValues = trimCheck.state == .on
        o.encoding = ExportEncoding.allCases[max(encodingPopup.indexOfSelectedItem, 0)]
        o.binary = BinaryFormat.allCases[max(binaryPopup.indexOfSelectedItem, 0)]
        o.prettyJSON = prettyCheck.state == .on
        o.jsonArrays = arraysCheck.state == .on
        o.bigNumbersAsStrings = bigNumbersCheck.state == .on
        o.insertVerb = SQLInsertVerb.allCases[max(verbPopup.indexOfSelectedItem, 0)]
        o.rowsPerStatement = Int(rowsPerStatementPopup.titleOfSelectedItem ?? "") ?? 500
        o.includeColumnList = columnListCheck.state == .on
        o.includeCreateTable = createTableCheck.state == .on
        o.targetTable = targetTableField.stringValue.trimmingCharacters(in: .whitespaces)
        o.transpose = transposeCheck.state == .on
        model.options = o
    }

    func syncToControls() {
        syncing = true
        defer { syncing = false }
        let o = model.options
        let f = model.format
        delimiterField.stringValue = o.delimiter == "," && f != .custom ? "" : Self.escape(o.delimiter)
        if f == .custom, o.delimiter == "," { delimiterField.stringValue = "," }
        rowSeparatorPopup.selectItem(at: RowSeparator.allCases.firstIndex(of: o.rowSeparator) ?? 0)
        rowSeparatorField.stringValue = Self.escape(o.customRowSeparator)
        quoteCharPopup.selectItem(at: ["\"", "'", ""].firstIndex(of: o.quoteCharacter) ?? 0)
        quotePolicyPopup.selectItem(at: QuotePolicy.allCases.firstIndex(of: o.quotePolicy) ?? 0)
        quoteEscapePopup.selectItem(at: QuoteEscape.allCases.firstIndex(of: o.quoteEscape) ?? 0)
        nullCombo.stringValue = Self.escape(o.nullText)
        headerCheck.state = o.includeHeader ? .on : .off
        rowNumbersCheck.state = o.addRowNumbers ? .on : .off
        trimCheck.state = o.trimValues ? .on : .off
        encodingPopup.selectItem(at: ExportEncoding.allCases.firstIndex(of: o.encoding) ?? 0)
        binaryPopup.selectItem(at: BinaryFormat.allCases.firstIndex(of: o.binary) ?? 0)
        prettyCheck.state = o.prettyJSON ? .on : .off
        arraysCheck.state = o.jsonArrays ? .on : .off
        bigNumbersCheck.state = o.bigNumbersAsStrings ? .on : .off
        verbPopup.selectItem(at: SQLInsertVerb.allCases.firstIndex(of: o.insertVerb) ?? 0)
        rowsPerStatementPopup.selectItem(withTitle: "\(o.rowsPerStatement)")
        if rowsPerStatementPopup.indexOfSelectedItem < 0 { rowsPerStatementPopup.selectItem(withTitle: "500") }
        columnListCheck.state = o.includeColumnList ? .on : .off
        createTableCheck.state = o.includeCreateTable ? .on : .off
        targetTableField.stringValue = o.targetTable
        targetTableField.placeholderString = model.source.suggestedName
        transposeCheck.state = o.transpose ? .on : .off

        var canCreate = false
        if case .table(let t, _, _) = model.source, t.kind == .table { canCreate = true }
        createTableCheck.isEnabled = canCreate
        createTableCheck.toolTip = canCreate ? nil : "Only for a table"
        let why = model.transposeBlockReason
        transposeCheck.isEnabled = why == nil
        transposeCheck.toolTip = why
        if why != nil { transposeCheck.state = .off }

        noteLabel.stringValue = Self.note(for: f)
        var visible = Self.rows(for: f)
        if noteLabel.stringValue.isEmpty { visible.remove(.note) }
        for (option, views) in optionViews { for v in views { v.isHidden = !visible.contains(option) } }
        // The row separator's own text field only shows for a custom separator.
        rowSeparatorField.isHidden = !visible.contains(.rowSeparator) || o.rowSeparator != .custom
        for (line, members) in lineMembers { gridLines[line]?.isHidden = !members.contains(where: visible.contains) }
        gridLines[.scope]?.isHidden = model.choices.count < 2
        gridLines[.columns]?.isHidden = false
        if f == .tsv || f == .pipe || f == .semicolon || f == .csv { /* separators are fixed by the preset */ }

        updateColumnsButton()
        updateKeysButton()
        updateDestination()
        rebuildPresetMenu()
        formatTable.reloadData()
        selectCurrentFormatRow()
    }

    private static func rows(for f: ExportFormat) -> Set<OptionRow> {
        switch f {
        case .csv, .tsv, .pipe, .semicolon:
            return [.nullText, .header, .rowNumbers, .quotePolicy, .encoding, .transpose]
        case .custom:
            return [.delimiter, .rowSeparator, .quoteChar, .quotePolicy, .quoteEscape, .nullText, .header, .rowNumbers,
                    .trim, .encoding, .binary, .transpose]
        case .json: return [.pretty, .jsonArrays, .bigNumbers]
        case .jsonLines: return [.bigNumbers]
        case .xml, .markdown: return f == .markdown ? [.transpose] : [.note]
        case .sqlInsert: return [.verb, .rowsPerStatement, .columnList, .createTable, .targetTable]
        case .sqlUpdate: return [.targetTable, .keys, .note]
        case .excel: return [.header, .note]
        case .html: return [.transpose, .note]
        }
    }

    private static func note(for f: ExportFormat) -> String {
        switch f {
        case .xml: return "NULL is written as null=\"true\". Binary values and text with control characters are base64, marked with encoding=\"base64\"."
        case .excel: return "Dates are written as text. Numbers with more than 15 digits stay text so Excel does not round them. Up to 1,048,576 rows."
        case .html: return "A full page with one table. Values are escaped."
        case .sqlUpdate: return "One UPDATE per row. The key columns go in the WHERE clause."
        default: return ""
        }
    }

    /// `\t`, `\n`, `\r` and `\\` typed in a field become the real characters.
    static func unescape(_ s: String) -> String {
        var out = ""
        var it = s.makeIterator()
        while let c = it.next() {
            guard c == "\\" else { out.append(c); continue }
            guard let n = it.next() else { out.append("\\"); break }
            switch n {
            case "t": out.append("\t")
            case "n": out.append("\n")
            case "r": out.append("\r")
            case "\\": out.append("\\")
            default: out.append("\\"); out.append(n)
            }
        }
        return out
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\t", with: "\\t")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
    }

    @objc private func optionChanged() {
        syncFromControls()
        let custom = model.options.rowSeparator == .custom
        rowSeparatorField.isHidden = !(custom && Self.rows(for: model.format).contains(.rowSeparator))
        renderPreview()
    }

    func controlTextDidChange(_ obj: Notification) { optionChanged() }
    func comboBoxSelectionDidChange(_ notification: Notification) {
        // The combo box text is updated after this notification.
        DispatchQueue.main.async { [weak self] in self?.optionChanged() }
    }

    @objc private func scopeChanged() {
        model.scopeIndex = max(scopePopup.indexOfSelectedItem, 0)
        scopeDetail.stringValue = model.choices[model.scopeIndex].detail
        model.ticksTouched = false
        refreshSubtitle()
        syncToControls()
        reloadPreview()
    }

    @objc private func destinationChanged() {
        model.toClipboard = destinationControl.selectedSegment == 1
        updateDestination()
    }

    private func updateDestination() {
        let why = model.clipboardBlockReason
        destinationControl.setEnabled(why == nil, forSegment: 1)
        if why != nil { model.toClipboard = false }
        destinationControl.selectedSegment = model.toClipboard ? 1 : 0
        destinationNote.stringValue = why ?? ""
        destinationNote.isHidden = why == nil
        exportButton.title = model.toClipboard ? "Copy" : "Export…"
    }

    // MARK: Columns and keys

    private func updateColumnsButton() {
        let total = model.columns.count
        let ticked = model.columns.filter(\.ticked).count
        columnsButton.title = total == 0 ? "All columns" : (ticked == total ? "All \(total) columns" : "\(ticked) of \(total) columns")
        columnsButton.isEnabled = total > 0
    }

    private func updateKeysButton() {
        let keys = model.options.keyColumns
        keysButton.title = keys.isEmpty ? "Choose…" : keys.joined(separator: ", ")
        keysButton.isEnabled = !model.columns.isEmpty
    }

    @objc private func showColumns() {
        let vc = ExportColumnsPopover(items: model.columns, reorderable: true, heading: "Columns to export")
        vc.onChange = { [weak self] items in
            guard let self else { return }
            self.model.columns = items
            self.model.ticksTouched = true
            self.updateColumnsButton()
            self.renderPreview()
        }
        present(vc, from: columnsButton)
    }

    @objc private func showKeys() {
        let keys = Set(model.options.keyColumns)
        let items = model.columns.map { c -> ExportColumnItem in
            var c = c
            c.ticked = keys.contains(c.name)
            return c
        }
        let vc = ExportColumnsPopover(items: items, reorderable: false, heading: "Key columns for WHERE")
        vc.onChange = { [weak self] items in
            guard let self else { return }
            self.model.options.keyColumns = items.filter(\.ticked).map(\.name)
            self.updateKeysButton()
            self.renderPreview()
        }
        present(vc, from: keysButton)
    }

    private func present(_ vc: NSViewController, from button: NSButton) {
        popover?.close()
        let p = NSPopover()
        p.behavior = .transient
        p.contentViewController = vc
        p.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
        popover = p
    }

    // MARK: Presets

    private func rebuildPresetMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Presets", action: nil, keyEquivalent: "")   // the pull-down's own title
        let presets = memory.presets
        if presets.isEmpty {
            let none = menu.addItem(withTitle: "No saved presets", action: nil, keyEquivalent: "")
            none.isEnabled = false
        }
        for p in presets {
            let item = menu.addItem(withTitle: p.name, action: #selector(applyPreset(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = p.id
            item.state = (p.format == model.format && p.options == ExportPresets.portable(model.options.withColumns(nil))) ? .on : .off
        }
        menu.addItem(.separator())
        let save = menu.addItem(withTitle: "Save Current as Preset…", action: #selector(savePreset), keyEquivalent: "")
        save.target = self
        if !presets.isEmpty {
            let manage = NSMenuItem(title: "Manage Presets", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for p in presets {
                let r = sub.addItem(withTitle: "Rename “\(p.name)”…", action: #selector(renamePreset(_:)), keyEquivalent: "")
                r.target = self
                r.representedObject = p.id
            }
            sub.addItem(.separator())
            for p in presets {
                let d = sub.addItem(withTitle: "Delete “\(p.name)”", action: #selector(deletePreset(_:)), keyEquivalent: "")
                d.target = self
                d.representedObject = p.id
            }
            manage.submenu = sub
            menu.addItem(manage)
        }
        presetPopup.menu = menu
    }

    @objc private func applyPreset(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, let p = memory.presets.first(where: { $0.id == id }) else { return }
        var o = p.options
        o.columnNames = nil
        o.targetTable = model.options.targetTable
        o.keyColumns = model.options.keyColumns
        model.options = o
        model.format = p.format
        model.applyGeneratedDefault()
        syncToControls()
        renderPreview()
    }

    @objc private func savePreset() {
        syncFromControls()
        askName(title: "Save Preset", message: "Name for this format and its options.", initial: "") { [weak self] name in
            guard let self else { return }
            self.memory.save(ExportPreset(name: name, format: self.model.format,
                                          options: ExportPresets.portable(self.model.options)))
            self.rebuildPresetMenu()
        }
    }

    @objc private func renamePreset(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, let p = memory.presets.first(where: { $0.id == id }) else { return }
        askName(title: "Rename Preset", message: "New name.", initial: p.name) { [weak self] name in
            self?.memory.rename(id, to: name)
            self?.rebuildPresetMenu()
        }
    }

    @objc private func deletePreset(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        memory.delete(id)
        rebuildPresetMenu()
    }

    private func askName(title: String, message: String, initial: String, done: @escaping (String) -> Void) {
        guard let window = sheetWindow else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = initial
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if response == .alertFirstButtonReturn, !name.isEmpty { done(name) }
        }
        alert.window.makeFirstResponder(field)
    }

    /// For screenshots: saves a preset and applies it.
    func debugSavePreset(named name: String) {
        syncFromControls()
        memory.save(ExportPreset(name: name, format: model.format, options: ExportPresets.portable(model.options)))
        rebuildPresetMenu()
        presetPopup.selectItem(at: 0)
    }

    // MARK: Connection, preview

    private func connection() async throws -> QueryConnection {
        if let connectionTask { return try await connectionTask.value }
        let session = context.session
        let db: String?
        switch model.source {
        case .table(let t, _, _): db = t.database
        default: db = database ?? context.currentDatabase
        }
        let task = Task { try await session.makeQueryConnection(database: db) }
        connectionTask = task
        return try await task.value
    }

    private func reloadPreview() {
        previewGeneration += 1
        let generation = previewGeneration
        previewState = .loading
        renderPreview()
        let source = model.source
        Task { [weak self] in
            guard let self else { return }
            do {
                let columns: [ResultColumn]
                let rows: [Row]
                switch source {
                case .rows(let c, let r, _):
                    columns = c
                    rows = Array(r.prefix(5))
                default:
                    let conn = try await self.connection()
                    let result = try await conn.run(source.input.sql ?? "", rowLimit: 5)
                    columns = result.columns
                    rows = result.rows
                }
                var generated = Set<String>()
                if case .table(let t, _, _) = source {
                    if self.structureTable != t.id || self.model.structure == nil {
                        self.model.structure = try? await self.context.session.schema.structure(database: t.database, table: t.name)
                        self.structureTable = t.id
                    }
                    if let s = self.model.structure {
                        generated = Set(s.columns.filter { $0.extra.uppercased().contains("GENERATED") }.map(\.name))
                        if self.model.options.keyColumns.isEmpty { self.model.options.keyColumns = s.primaryKey }
                    }
                }
                guard generation == self.previewGeneration else { return }
                self.previewColumns = columns
                self.previewRows = rows
                self.model.setColumns(columns, generated: generated)
                self.previewState = .ready
                self.updateColumnsButton()
                self.updateKeysButton()
            } catch is CancellationError {
                return
            } catch DataArmError.cancelled {
                return
            } catch {
                guard generation == self.previewGeneration else { return }
                self.previewState = .failed(error.dataArmMessage)
            }
            self.renderPreview()
        }
    }

    func renderPreview() {
        var text = ""
        var dim = false
        switch previewState {
        case .loading:
            text = "Loading preview…"
            dim = true
        case .failed(let message):
            text = "Preview unavailable: \(message)"
            dim = true
        case .ready:
            let picked = model.columns.filter(\.ticked).map(\.name)
            let indexes = picked.compactMap { name in previewColumns.firstIndex(where: { $0.name == name }) }
            let columns = indexes.map { previewColumns[$0] }
            let rows = previewRows.map { row in indexes.map { $0 < row.count ? row[$0] : .null } }
            if columns.isEmpty {
                text = previewColumns.isEmpty ? "The statement returned no rows." : "No columns ticked."
                dim = true
            } else if model.format == .excel {
                text = Self.grid(columns: columns, rows: rows, header: model.options.includeHeader)
            } else {
                let sink = MemorySink()
                do {
                    var o = model.options
                    o.encoding = .utf8
                    if model.transposeBlockReason != nil { o.transpose = false }
                    let writer = try ExportJob.writer(format: model.format, options: o, sink: sink,
                                                      tableName: model.source.table?.name ?? model.source.suggestedName)
                    try writer.begin(columns: columns)
                    try writer.write(rows: rows)
                    try writer.finish()
                    text = sink.string
                    if text.isEmpty { text = "(no rows)"; dim = true }
                } catch {
                    text = error.dataArmMessage
                    dim = true
                }
            }
            text = Self.clip(text)
        }
        previewText.string = text
        previewText.textColor = dim ? .tertiaryLabelColor : .labelColor
        fitPreviewText()
        previewText.scrollToBeginningOfDocument(nil)
        previewCaption.stringValue = model.format == .excel ? "PREVIEW (as it will look in a sheet)" : "PREVIEW (first rows, exactly as written)"
        if case .ready = previewState, let why = model.validate(), !model.toClipboard || model.clipboardBlockReason == nil {
            errorLabel.stringValue = why
            errorLabel.textColor = .systemOrange
            errorLabel.isHidden = false
        } else if errorLabel.textColor == .systemOrange {
            errorLabel.isHidden = true
        }
        updateColumnsButton()
    }

    /// A small aligned table for the Excel preview.
    private static func grid(columns: [ResultColumn], rows: [Row], header: Bool) -> String {
        func cell(_ v: CellValue) -> String {
            switch v {
            case .null: return ""
            case .text(let s): return s.replacingOccurrences(of: "\n", with: " ")
            case .bytes(let d): return SQLQuote.hex(d)
            }
        }
        var table: [[String]] = []
        if header { table.append(columns.map(\.name)) }
        table += rows.map { $0.map(cell) }
        let widths = columns.indices.map { i in min(28, table.map { i < $0.count ? $0[i].count : 0 }.max() ?? 0) }
        func line(_ r: [String]) -> String {
            columns.indices.map { i in
                var s = i < r.count ? r[i] : ""
                if s.count > 28 { s = String(s.prefix(27)) + "…" }
                return s.padding(toLength: max(widths[i], 1), withPad: " ", startingAt: 0)
            }.joined(separator: " │ ")
        }
        var out: [String] = []
        for (n, r) in table.enumerated() {
            out.append(line(r))
            if n == 0 && header { out.append(widths.map { String(repeating: "─", count: max($0, 1)) }.joined(separator: "─┼─")) }
        }
        return out.joined(separator: "\n")
    }

    private static func clip(_ s: String) -> String {
        s.split(separator: "\n", omittingEmptySubsequences: false).prefix(14).map { line in
            line.count > 600 ? String(line.prefix(600)) + "…" : String(line)
        }.joined(separator: "\n")
    }

    // MARK: Export

    @objc private func exportTapped() {
        syncFromControls()
        if let why = model.validate() {
            errorLabel.stringValue = why
            errorLabel.textColor = .systemRed
            errorLabel.isHidden = false
            return
        }
        errorLabel.isHidden = true
        memory.remember(format: model.format, options: model.options)
        // Test runs (--store-dir) never write the user's real defaults.
        if AppServices.shared.options.storeDirectory == nil { ExportDefaults.currentFormat = model.format }
        if model.toClipboard {
            start(destination: .text, format: model.format)
            return
        }
        guard let window = sheetWindow else { return }
        let format = model.format
        let panel = NSSavePanel()
        panel.nameFieldStringValue = model.source.suggestedName + "." + format.fileExtension
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        if let dir = memory.lastDirectory { panel.directoryURL = dir }
        if let type = UTType(filenameExtension: format.fileExtension) { panel.allowedContentTypes = [type] }
        panel.allowsOtherFileTypes = true
        panel.message = "Choose where to save the \(format.title) file."
        panel.prompt = "Export"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                self?.memory.lastDirectory = url.deletingLastPathComponent()
                self?.start(destination: .file(url), format: format)
            }
        }
    }

    /// Runs the export. Also called by the debug flag.
    func start(destination: URL, format: ExportFormat) {
        if format != model.format { debugSelect(format: format) }
        start(destination: .file(destination), format: format)
    }

    private func start(destination: ExportDestination, format: ExportFormat) {
        guard case .options = phase else { return }
        let source = model.source
        let options = model.jobOptions()
        let schema = context.session.schema
        let input = source.input
        let needsConnection: Bool
        if case .rows = source { needsConnection = false } else { needsConnection = true }
        var expected: UInt64?
        if let known = model.knownRows, !known.exact { expected = known.count }

        phase = .running
        progress = ExportProgress(rows: 0, bytes: 0, elapsed: .zero, expectedRows: expected)
        startedAt = .now
        if case .file(let url) = destination {
            fileLabel.stringValue = "Writing \(url.lastPathComponent)"
        } else {
            fileLabel.stringValue = "Copying to the clipboard"
        }
        progressBar.isIndeterminate = expected == nil
        progressBar.doubleValue = 0
        titleLabel.stringValue = (destination == .text ? "Copying " : "Exporting ") + source.suggestedName + "…"
        updateStats()
        applyPhase(animated: true)
        startTimer()

        exportTask = Task { [weak self] in
            do {
                let connection: QueryConnection? = needsConnection ? try await self?.connection() : nil
                let job = ExportJob(connection: connection, source: input, format: format, options: options,
                                    destination: destination, schema: schema, expectedRows: expected, onProgress: { p in
                    DispatchQueue.main.async { self?.progress = p }
                })
                self?.job = job
                let outcome = try await job.run()
                self?.finish(outcome)
            } catch {
                self?.fail(error)
            }
        }
    }

    private func finish(_ outcome: ExportOutcome) {
        job = nil
        stopTimer()
        guard !closing else { return }
        switch outcome {
        case .finished(let summary):
            let rows = summary.rows.formatted()
            if let text = summary.text {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                doneTitle.stringValue = "Copied \(rows) \(summary.rows == 1 ? "row" : "rows")"
                doneDetail.stringValue = "\(model.format.title) · \(Self.size(summary.bytes)) on the clipboard"
                doneDetail.toolTip = nil
            } else if let url = summary.url {
                doneTitle.stringValue = "Exported \(rows) \(summary.rows == 1 ? "row" : "rows")"
                doneDetail.stringValue = "\(url.lastPathComponent) · \(Self.size(summary.bytes)) · \(Self.seconds(summary.duration))"
                doneDetail.toolTip = url.path
            }
            doneWarning.stringValue = summary.warnings.joined(separator: "\n")
            doneWarning.isHidden = summary.warnings.isEmpty
            phase = .done(summary)
        case .cancelled:
            phase = .options
        }
        applyPhase(animated: true)
    }

    private func fail(_ error: Error) {
        job = nil
        stopTimer()
        guard !closing else { return }
        phase = .options
        applyPhase(animated: true)
        errorLabel.stringValue = error.dataArmMessage
        errorLabel.textColor = .systemRed
        errorLabel.isHidden = false
    }

    @objc private func stopTapped() {
        stopButton.isEnabled = false
        let job = job
        Task { await job?.cancel() }
        if job == nil { exportTask?.cancel() }
    }

    @objc private func dismissTapped() {
        closing = true
        stopTimer()
        popover?.close()
        let job = job
        let task = connectionTask
        exportTask?.cancel()
        previewGeneration += 1
        Task {
            await job?.cancel()
            if let task, let connection = try? await task.value {
                await connection.cancel()
                await connection.close()
            }
        }
        onClose?()
    }

    @objc private func showInFinder() {
        if case .done(let s) = phase, let url = s.url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    @objc private func openFile() {
        if case .done(let s) = phase, let url = s.url { NSWorkspace.shared.open(url) }
    }

    @objc private func copyPath() {
        guard case .done(let s) = phase, let url = s.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path, forType: .string)
        copyPathButton.title = "Copied"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in self?.copyPathButton.title = "Copy Path" }
    }

    override func cancelOperation(_ sender: Any?) {
        switch phase {
        case .running: stopTapped()
        default: dismissTapped()
        }
    }

    // MARK: Phases

    private func applyPhase(animated: Bool) {
        var isOptions = false, isRunning = false, isDone = false
        var wasFile = false
        switch phase {
        case .options: isOptions = true
        case .running: isRunning = true
        case .done(let s): isDone = true; wasFile = s.url != nil
        }
        bodyBox.isHidden = !isOptions
        runningPage.isHidden = !isRunning
        donePage.isHidden = !isDone
        destinationControl.isHidden = !isOptions
        destinationNote.isHidden = !isOptions || model.clipboardBlockReason == nil
        footer.arrangedSubviews.first?.isHidden = !isOptions   // "Save to" label
        dismissButton.isHidden = !isOptions
        exportButton.isHidden = !isOptions
        stopButton.isHidden = !isRunning
        stopButton.isEnabled = true
        finderButton.isHidden = !(isDone && wasFile)
        openButton.isHidden = !(isDone && wasFile)
        copyPathButton.isHidden = !(isDone && wasFile)
        doneButton.isHidden = !isDone
        for b in [dismissButton, stopButton, exportButton, doneButton] { b.keyEquivalent = "" }
        exportButton.keyEquivalent = isOptions ? "\r" : ""
        doneButton.keyEquivalent = isDone ? "\r" : ""
        if isRunning { progressBar.startAnimation(nil) } else { progressBar.stopAnimation(nil) }
        switch phase {
        case .options:
            titleLabel.stringValue = "Export \(model.source.suggestedName)"
        case .running: break
        case .done: titleLabel.stringValue = "Export \(model.source.suggestedName)"
        }
        subtitleLabel.isHidden = !isOptions
        presetPopup.isHidden = !isOptions
        widthConstraint.constant = isOptions ? Self.optionsWidth : Self.progressWidth
        resizeToFit(animated: animated)
    }

    private func resizeToFit(animated: Bool) {
        guard let window = sheetWindow, isViewLoaded else { return }
        view.layoutSubtreeIfNeeded()
        let size = view.fittingSize
        let newFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: NSSize(width: widthConstraint.constant,
                                                                                            height: size.height)))
        var frame = window.frame
        guard abs(frame.height - newFrame.height) > 0.5 || abs(frame.width - newFrame.width) > 0.5 else { return }
        frame.origin.x += (frame.width - newFrame.width) / 2
        frame.origin.y += frame.height - newFrame.height
        frame.size = newFrame.size
        window.setFrame(frame, display: true, animate: animated && window.isVisible)
    }

    // MARK: Progress

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateStats() }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func updateStats() {
        let elapsed = ContinuousClock.now - startedAt
        let p = ExportProgress(rows: progress.rows, bytes: progress.bytes, elapsed: elapsed, expectedRows: progress.expectedRows)
        var rows = p.rows.formatted() + " rows"
        if let total = p.expectedRows, total > 0 {
            let exact: Bool
            if case .rows = model.source { exact = true } else { exact = false }
            rows = "\(p.rows.formatted()) of \(exact ? "" : "~")\(total.formatted()) rows"
            if !progressBar.isIndeterminate { progressBar.doubleValue = min(Double(p.rows) / Double(total), exact ? 1 : 0.99) * 100 }
        }
        var parts = [rows, Self.size(p.bytes), Self.clock(elapsed)]
        if p.rows > 0, p.rowsPerSecond > 0 { parts.append("\(UInt64(p.rowsPerSecond).formatted()) rows/s") }
        statsLabel.stringValue = parts.joined(separator: "  ·  ")
    }

    // MARK: Formatting

    static func size(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    static func clock(_ d: Duration) -> String {
        let s = Int(d.components.seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }

    static func seconds(_ d: Duration) -> String {
        let s = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        return s < 10 ? String(format: "%.1f s", s) : clock(d)
    }

    // MARK: Test hooks

    func debugDismiss() { dismissTapped() }

    func debugUntickColumns(_ names: [String]) {
        for i in model.columns.indices where names.contains(model.columns[i].name) { model.columns[i].ticked = false }
        model.ticksTouched = true
        updateColumnsButton()
        renderPreview()
    }

    func debugOpenColumns() { showColumns() }

    func debugUseClipboard() {
        model.toClipboard = true
        updateDestination()
    }

    func debugApplyPreset(named name: String) {
        guard let p = memory.presets.first(where: { $0.name == name }) else { return }
        model.options = p.options
        model.format = p.format
        syncToControls()
        renderPreview()
        presetPopup.selectItem(at: 0)
    }

    /// The columns are only known once the preview rows have arrived.
    func debugUntickColumnsWhenReady(_ names: [String], attempt: Int = 0) {
        if !model.columns.isEmpty { debugUntickColumns(names); return }
        guard attempt < 40 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.debugUntickColumnsWhenReady(names, attempt: attempt + 1)
        }
    }

    func debugSet(_ change: (inout ExportOptions) -> Void) {
        var o = model.options
        change(&o)
        model.options = o
        syncToControls()
        renderPreview()
    }

    func debugSelectScope(_ index: Int) {
        guard model.choices.indices.contains(index) else { return }
        scopePopup.selectItem(at: index)
        scopeChanged()
    }
}

private extension ExportOptions {
    func withColumns(_ names: [String]?) -> ExportOptions {
        var o = self
        o.columnNames = names
        return o
    }
}

/// Keeps its hairline border in step with light and dark mode.
final class BorderedScrollView: NSScrollView {
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}
