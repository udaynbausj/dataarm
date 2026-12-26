import Foundation

/// Text rules shared by the HTML and XML writers.
enum MarkupText {
    /// XML 1.0 allows tab, line feed, carriage return and the characters from space up, minus two non-characters.
    static func isXMLSafe(_ s: String) -> Bool {
        for u in s.unicodeScalars {
            let v = u.value
            if v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D { return false }
            if v == 0xFFFE || v == 0xFFFF { return false }
        }
        return true
    }

    static func escape(_ s: String, attribute: Bool = false, lineBreaks: Bool = false) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count + 8)
        for u in s.unicodeScalars {
            switch u {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += attribute ? "&quot;" : "\""
            case "\n": out += attribute ? "&#10;" : (lineBreaks ? "<br/>" : "\n")
            case "\r": if !lineBreaks { out += "&#13;" }
            case "\t": out += attribute ? "&#9;" : "\t"
            default:
                let v = u.value
                if (v < 0x20) || v == 0xFFFE || v == 0xFFFF { out += "\u{FFFD}" } else { out.unicodeScalars.append(u) }
            }
        }
        return out
    }
}

/// An HTML page with one table. Values are escaped; the style is small and inline so the table
/// also pastes well into mail and wikis.
public final class HTMLWriter: ExportWriter {
    private let out: BufferedOutput
    private let title: String
    private var kinds: [ColumnKind] = []
    private let cell = "border:1px solid #ccc;padding:4px 8px;vertical-align:top"

    public init(sink: ExportSink, title: String = "Export") {
        out = BufferedOutput(sink: sink)
        self.title = title
    }

    public func begin(columns: [ResultColumn]) throws {
        kinds = columns.map(\.kind)
        try out.append("<!DOCTYPE html>\n<html>\n<head>\n<meta charset=\"utf-8\"/>\n<title>"
            + MarkupText.escape(title) + "</title>\n</head>\n<body>\n")
        try out.append("<table style=\"border-collapse:collapse;font-family:-apple-system,Helvetica,Arial,sans-serif;font-size:13px\">\n")
        try out.append("<thead>\n<tr>")
        for c in columns {
            try out.append("<th style=\"\(cell);background:#f2f2f2;text-align:left\">" + MarkupText.escape(c.name) + "</th>")
        }
        try out.append("</tr>\n</thead>\n<tbody>\n")
    }

    public func write(rows: [Row]) throws {
        for row in rows {
            try out.append("<tr>")
            for (i, value) in row.enumerated() {
                let kind = i < kinds.count ? kinds[i] : .other
                let align = kind.isNumeric ? ";text-align:right" : ""
                switch value {
                case .null:
                    try out.append("<td style=\"\(cell);color:#888;font-style:italic\(align)\">NULL</td>")
                case .text(let s):
                    try out.append("<td style=\"\(cell)\(align)\">" + MarkupText.escape(s, lineBreaks: true) + "</td>")
                case .bytes(let d):
                    try out.append("<td style=\"\(cell);font-family:monospace\">" + SQLQuote.hex(d) + "</td>")
                }
            }
            try out.append("</tr>\n")
        }
    }

    public func finish() throws {
        try out.append("</tbody>\n</table>\n</body>\n</html>\n")
        try out.finish()
    }
}

/// `<rows><row><col name="id">1</col>…</row></rows>`. A NULL is `<col name="x" null="true"/>`.
/// Text XML cannot hold (control characters) and binary values are base64 with `encoding="base64"`.
public final class XMLWriter: ExportWriter {
    private let out: BufferedOutput
    private var names: [String] = []

    public init(sink: ExportSink) { out = BufferedOutput(sink: sink) }

    public func begin(columns: [ResultColumn]) throws {
        names = columns.map { MarkupText.escape($0.name, attribute: true) }
        try out.append("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<rows>\n")
    }

    public func write(rows: [Row]) throws {
        for row in rows {
            var line = "  <row>"
            for (i, value) in row.enumerated() where i < names.count {
                let open = "<col name=\"\(names[i])\""
                switch value {
                case .null:
                    line += open + " null=\"true\"/>"
                case .text(let s):
                    if MarkupText.isXMLSafe(s) {
                        line += open + ">" + MarkupText.escape(s) + "</col>"
                    } else {
                        line += open + " encoding=\"base64\">" + Data(s.utf8).base64EncodedString() + "</col>"
                    }
                case .bytes(let d):
                    line += open + " encoding=\"base64\">" + d.base64EncodedString() + "</col>"
                }
            }
            line += "</row>\n"
            try out.append(line)
        }
    }

    public func finish() throws {
        try out.append("</rows>\n")
        try out.finish()
    }
}
