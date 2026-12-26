import Foundation

/// A Markdown table. Meant for the clipboard, so it is not tuned for huge results.
public final class MarkdownWriter: ExportWriter {
    private let out: BufferedOutput
    public let nullText: String

    /// DataGrip's Markdown extractor writes SQL NULL as `null`.
    public init(sink: ExportSink, nullText: String = "null") {
        out = BufferedOutput(sink: sink)
        self.nullText = nullText
    }

    public func begin(columns: [ResultColumn]) throws {
        try out.append("| " + columns.map { MarkdownWriter.escape($0.name) }.joined(separator: " | ") + " |\n")
        try out.append("|" + columns.map { _ in " :--- |" }.joined() + "\n")
    }

    public func write(rows: [Row]) throws {
        for row in rows {
            let cells = row.map { cell -> String in
                switch cell {
                case .null: return nullText
                case .text(let s): return MarkdownWriter.escape(s)
                case .bytes(let d): return SQLQuote.hex(d)
                }
            }
            try out.append("| " + cells.joined(separator: " | ") + " |\n")
        }
    }

    public func finish() throws { try out.finish() }

    /// As DataGrip escapes names and values: a backslash before `\` `|` `_` `*` and backtick, so Markdown shows
    /// them as typed; line breaks become `<br>` so a value stays in its cell.
    public static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        for ch in s {
            switch ch {
            case "\\", "|", "_", "*", "`": out.append("\\"); out.append(ch)
            default: out.append(ch)
            }
        }
        return out
            .replacingOccurrences(of: "\r\n", with: "<br>")
            .replacingOccurrences(of: "\n", with: "<br>")
            .replacingOccurrences(of: "\r", with: "<br>")
    }
}
