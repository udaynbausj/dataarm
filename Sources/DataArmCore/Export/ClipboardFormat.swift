import Foundation

/// Renders a small selection of a grid to text for the clipboard.
public enum ClipboardFormat: Hashable, Sendable {
    /// Tab separated. The default for copy.
    case tsv
    case csv
    case json
    case jsonLines
    case sql(table: String)
    case markdown

    /// `includeHeader` only matters for TSV and CSV; the other formats always carry column names.
    public func render(columns: [ResultColumn], rows: [Row], includeHeader: Bool = false) -> String {
        let sink = MemorySink()
        let writer: ExportWriter
        switch self {
        case .tsv:
            var o = DelimitedOptions.tsv
            o.includeHeader = includeHeader
            writer = DelimitedWriter(sink: sink, options: o)
        case .csv:
            var o = DelimitedOptions.csv
            o.includeHeader = includeHeader
            writer = DelimitedWriter(sink: sink, options: o)
        case .json:
            writer = JSONWriter(sink: sink)
        case .jsonLines:
            writer = JSONWriter(sink: sink, options: JSONExportOptions(lines: true))
        case .sql(let table):
            writer = SQLInsertWriter(sink: sink, options: SQLExportOptions(table: table))
        case .markdown:
            writer = MarkdownWriter(sink: sink)
        }
        // A memory sink cannot fail.
        try? writer.begin(columns: columns)
        try? writer.write(rows: rows)
        try? writer.finish()
        var text = sink.string
        // Copy-paste of one line should not end in a line break.
        if self == .tsv || self == .csv || self == .markdown, text.hasSuffix("\n") { text.removeLast() }
        return text
    }
}
