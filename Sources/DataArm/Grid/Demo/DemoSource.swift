import AppKit
import DataArmCore

/// Synthetic rows for `--grid-demo`. Values are made on demand from (row, column), so a million rows cost
/// no memory, while the grid still has to format every cell it draws, exactly as with a real result.
@MainActor
final class DemoSource: GridDataSource {
    enum Shape: String, CaseIterable {
        case wide, tall, columns, empty

        var title: String {
            switch self {
            case .wide: return "200,000 × 30"
            case .tall: return "1,000,000 × 8"
            case .columns: return "3 × 200"
            case .empty: return "Empty"
            }
        }
    }

    private enum Maker {
        case id, int(Int), decimal(Int), float, name, email, enumeration([String]), country, longText, json, smallJSON
        case blob, datetime, date, time, boolean, bit, year, uuid, ip, set, sentence
    }

    private struct Key: Hashable {
        let row: Int
        let column: Int
    }

    private(set) var shape: Shape
    private(set) var gridColumns: [ResultColumn] = []
    private(set) var gridRowCount = 0
    private var makers: [Maker] = []
    private var edits: [Key: CellValue] = [:]
    private var deletedRows = IndexSet()
    var showsSampleStates = false
    /// Reversed row order, to show the sort arrow doing something.
    var reversed = false

    init(shape: Shape) {
        self.shape = shape
        load(shape)
    }

    func load(_ shape: Shape) {
        self.shape = shape
        edits = [:]
        deletedRows = IndexSet()
        reversed = false
        switch shape {
        case .wide:
            let spec: [(String, String, ColumnKind, Maker)] = [
                ("id", "BIGINT UNSIGNED", .integer, .id),
                ("user_id", "INT", .integer, .int(90_000)),
                ("order_no", "INT UNSIGNED", .integer, .int(9_999_999)),
                ("amount", "DECIMAL(12,2)", .decimal, .decimal(100_000)),
                ("tax", "DECIMAL(8,2)", .decimal, .decimal(900)),
                ("ratio", "DOUBLE", .float, .float),
                ("name", "VARCHAR(64)", .text, .name),
                ("email", "VARCHAR(255)", .text, .email),
                ("status", "ENUM", .enumeration, .enumeration(["pending", "paid", "shipped", "refunded", "cancelled"])),
                ("country", "CHAR(2)", .text, .country),
                ("notes", "TEXT", .text, .longText),
                ("payload", "JSON", .json, .json),
                ("avatar", "BLOB", .binary, .blob),
                ("created_at", "DATETIME", .datetime, .datetime),
                ("updated_at", "TIMESTAMP", .datetime, .datetime),
                ("birth_date", "DATE", .date, .date),
                ("login_time", "TIME", .time, .time),
                ("is_active", "TINYINT(1)", .boolean, .boolean),
                ("flags", "BIT(8)", .bit, .bit),
                ("since", "YEAR", .year, .year),
                ("uuid", "CHAR(36)", .text, .uuid),
                ("ip", "VARCHAR(45)", .text, .ip),
                ("tags", "SET", .set, .set),
                ("description", "VARCHAR(500)", .text, .sentence),
                ("price", "DECIMAL(10,2)", .decimal, .decimal(5_000)),
                ("quantity", "SMALLINT", .integer, .int(500)),
                ("weight", "FLOAT", .float, .float),
                ("meta", "JSON", .json, .smallJSON),
                ("score", "MEDIUMINT", .integer, .int(1_000_000)),
                ("referrer", "VARCHAR(255)", .text, .email),
            ]
            setColumns(spec)
            gridRowCount = 200_000
        case .tall:
            setColumns([
                ("id", "BIGINT UNSIGNED", .integer, .id),
                ("user_id", "INT", .integer, .int(90_000)),
                ("amount", "DECIMAL(12,2)", .decimal, .decimal(100_000)),
                ("status", "ENUM", .enumeration, .enumeration(["pending", "paid", "shipped", "refunded"])),
                ("created_at", "DATETIME", .datetime, .datetime),
                ("email", "VARCHAR(255)", .text, .email),
                ("note", "VARCHAR(500)", .text, .sentence),
                ("score", "DOUBLE", .float, .float),
            ])
            gridRowCount = 1_000_000
        case .columns:
            let cycle: [(String, ColumnKind, Maker)] = [
                ("INT", .integer, .int(100_000)), ("VARCHAR(64)", .text, .name), ("DECIMAL(10,2)", .decimal, .decimal(9_000)),
                ("DATETIME", .datetime, .datetime), ("JSON", .json, .smallJSON), ("TEXT", .text, .sentence),
                ("DOUBLE", .float, .float), ("VARCHAR(255)", .text, .email),
            ]
            var spec: [(String, String, ColumnKind, Maker)] = [("id", "INT", .integer, .id)]
            for index in 1..<200 {
                let item = cycle[index % cycle.count]
                spec.append((String(format: "col_%03d", index), item.0, item.1, item.2))
            }
            setColumns(spec)
            gridRowCount = 3
        case .empty:
            setColumns([("id", "INT", .integer, .id), ("name", "VARCHAR(64)", .text, .name)])
            gridRowCount = 0
        }
    }

    private func setColumns(_ spec: [(String, String, ColumnKind, Maker)]) {
        gridColumns = spec.enumerated().map { index, item in
            ResultColumn(name: item.0, sourceTable: "demo", sourceColumn: item.0, typeName: item.1, kind: item.2,
                         isPrimaryKey: index == 0, isNullable: index != 0, isAutoIncrement: index == 0)
        }
        makers = spec.map(\.3)
    }

    func appendRows(_ count: Int) {
        gridRowCount += count
    }

    // MARK: GridDataSource

    func gridCell(row: Int, column: Int) -> CellValue {
        let row = reversed ? gridRowCount - 1 - row : row
        if !edits.isEmpty, let edited = edits[Key(row: row, column: column)] { return edited }
        return make(row: row, column: column)
    }

    func gridCellState(row: Int, column: Int) -> GridCellState {
        let row = reversed ? gridRowCount - 1 - row : row
        if deletedRows.contains(row) { return .deletedRow }
        if !edits.isEmpty, edits[Key(row: row, column: column)] != nil { return .edited }
        guard showsSampleStates else { return .normal }
        switch row % 50 {
        case 7: return .deletedRow
        case 12, 13: return .insertedRow
        default: return (row % 10 == 3 && column % 7 == 2) ? .edited : .normal
        }
    }

    func gridCanEdit(row: Int, column: Int) -> Bool {
        guard column < makers.count else { return false }
        if case .blob = makers[column] { return false }
        return gridCellState(row: row, column: column) != .deletedRow
    }

    // MARK: Changes from the demo's delegate

    func setValue(_ value: CellValue, row: Int, column: Int) {
        let row = reversed ? gridRowCount - 1 - row : row
        edits[Key(row: row, column: column)] = value
    }

    func markDeleted(_ rows: IndexSet) {
        for row in rows { deletedRows.insert(reversed ? gridRowCount - 1 - row : row) }
    }

    // MARK: Making values

    private static func hash(_ row: Int, _ column: Int) -> UInt64 {
        var h = UInt64(truncatingIfNeeded: row) &* 0x9E37_79B9_7F4A_7C15
        h ^= UInt64(truncatingIfNeeded: column) &* 0xC2B2_AE3D_27D4_EB4F
        h ^= h >> 29
        h &*= 0xBF58_476D_1CE4_E5B9
        h ^= h >> 32
        return h
    }

    private func make(row: Int, column: Int) -> CellValue {
        let h = Self.hash(row, column)
        let maker = makers[column]
        // The three 5 MB values sit on fixed rows and are never NULL, so the viewer can be tried on them.
        switch (maker, row) {
        case (.json, 1): return .text(Pools.hugeJSON)
        case (.blob, 2): return .bytes(Pools.hugeBlob)
        case (.longText, 4): return .text(Pools.hugeText)
        default: break
        }
        if column > 0, h % 17 == 0 { return .null }
        switch maker {
        case .id:
            return .text(String(row + 1))
        case .int(let max):
            return .text(String(Int(h % UInt64(max))))
        case .decimal(let max):
            let cents = Int(h % 100)
            return .text(String(Int((h >> 8) % UInt64(max))) + (cents < 10 ? ".0" : ".") + String(cents))
        case .float:
            let value = Double(h % 10_000_000) / 997.0
            return .text(String(value))
        case .name:
            return .text(Pools.names[Int(h % UInt64(Pools.names.count))])
        case .email:
            return .text(Pools.emails[Int(h % UInt64(Pools.emails.count))])
        case .enumeration(let values):
            return .text(values[Int(h % UInt64(values.count))])
        case .country:
            return .text(Pools.countries[Int(h % UInt64(Pools.countries.count))])
        case .longText:
            return .text(Pools.longTexts[Int(h % UInt64(Pools.longTexts.count))])
        case .json:
            return .text(Pools.jsonDocs[Int(h % UInt64(Pools.jsonDocs.count))])
        case .smallJSON:
            return .text(Pools.smallJSON[Int(h % UInt64(Pools.smallJSON.count))])
        case .blob:
            return .bytes(Pools.blobs[Int(h % UInt64(Pools.blobs.count))])
        case .datetime:
            return .text(Pools.datetimes[Int(h % UInt64(Pools.datetimes.count))])
        case .date:
            return .text(String(Pools.datetimes[Int(h % UInt64(Pools.datetimes.count))].prefix(10)))
        case .time:
            return .text(String(Pools.datetimes[Int(h % UInt64(Pools.datetimes.count))].suffix(8)))
        case .boolean:
            return .text(h % 2 == 0 ? "1" : "0")
        case .bit:
            return .bytes(Data([UInt8(truncatingIfNeeded: h)]))
        case .year:
            return .text(String(1990 + Int(h % 36)))
        case .uuid:
            return .text(Pools.uuids[Int(h % UInt64(Pools.uuids.count))])
        case .ip:
            return .text("10.\(h % 256).\((h >> 8) % 256).\((h >> 16) % 256)")
        case .set:
            return .text(Pools.sets[Int(h % UInt64(Pools.sets.count))])
        case .sentence:
            return .text(Pools.sentences[Int(h % UInt64(Pools.sentences.count))])
        }
    }
}

/// Pre-made values the generator picks from. Built once.
@MainActor
private enum Pools {
    static let first = ["Asha", "Ravi", "Meera", "Arjun", "Li", "Sofia", "Kenji", "Amara", "Lukas", "Zara",
                        "Mateo", "Ines", "Omar", "Priya", "Noah", "Freya", "Hiro", "Leila", "Tomás", "Nadia"]
    static let last = ["Kapoor", "Nair", "Okafor", "Müller", "Rossi", "Tanaka", "Silva", "Haddad", "Novak",
                       "Fernández", "Kowalski", "O’Brien", "Andersson", "Dubois", "Chen", "Ivanova"]
    static let names: [String] = first.flatMap { f in last.map { "\(f) \($0)" } }
    static let emails: [String] = names.enumerated().map { index, name in
        name.lowercased().replacingOccurrences(of: " ", with: ".")
            .folding(options: .diacriticInsensitive, locale: nil)
            .replacingOccurrences(of: "’", with: "") + "\(index % 7 == 0 ? "+orders" : "")@example.com"
    }
    static let countries = ["IN", "US", "GB", "DE", "JP", "BR", "NG", "FR", "SE", "AU"]
    static let sentences = [
        "Delivered to the front desk.",
        "Customer asked for a gift wrap and a handwritten note — please don't forget the card this time.",
        "Short",
        "Refund issued after the courier lost the parcel somewhere between Pune and Mumbai.",
        "日本語のテキストも表示できます。",
        "Émoji test 🎉 and ümlauts.",
        "",
        "A rather long description that keeps going well past what a normal column width can show, so it should end with an ellipsis in the grid.",
    ]
    static let longTexts: [String] = (0..<24).map { index in
        var text = "Line one of note \(index)\nSecond line\twith a tab\n"
        for paragraph in 0..<(index % 6 + 1) {
            text += "Paragraph \(paragraph): " + String(repeating: "lorem ipsum dolor sit amet ", count: 4 + index * 3) + "\n"
        }
        return text
    }
    static let jsonDocs: [String] = (0..<24).map { index in
        """
        {"id":\(index),"items":[{"sku":"SKU-\(index * 7)","qty":\(index % 5 + 1),"price":\(Double(index) * 3.5)}],\
        "shipping":{"method":"\(index % 2 == 0 ? "express" : "standard")","address":{"city":"Bengaluru","zip":"5600\(index % 10)"}},\
        "tags":["a","b","c"],"gift":\(index % 3 == 0)}
        """
    }
    static let smallJSON = ["{}", "[]", "{\"v\":1}", "{\"theme\":\"dark\",\"beta\":true}", "[1,2,3]", "{\"a\":{\"b\":null}}"]
    static let blobs: [Data] = (0..<16).map { index in
        Data((0..<(index * 97 + 3)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ index) })
    }
    static let datetimes: [String] = (0..<500).map { index in
        let month = index % 12 + 1, day = index % 28 + 1, hour = index % 24, minute = (index * 7) % 60, second = (index * 13) % 60
        return String(format: "2026-%02d-%02d %02d:%02d:%02d", month, day, hour, minute, second)
    }
    static let uuids: [String] = (0..<200).map { _ in UUID().uuidString.lowercased() }
    static let sets = ["red", "red,green", "blue", "", "green,blue", "red,green,blue"]

    /// About 5 MB of JSON on one line, to prove the viewer and the cell never lay it all out.
    static let hugeJSON: String = {
        var parts: [String] = []
        parts.reserveCapacity(40_000)
        for index in 0..<40_000 {
            parts.append("{\"index\":\(index),\"name\":\"item number \(index)\",\"values\":[\(index),\(index * 2),\(index * 3)],\"ok\":true,\"note\":\"padding padding\"}")
        }
        return "[" + parts.joined(separator: ",") + "]"
    }()
    /// About 5 MB of plain text with no line breaks at all.
    static let hugeText: String = String(repeating: "This is one very long line of text without any breaks. ", count: 95_000)
    static let hugeBlob = Data((0..<(5 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 7) })
}
