import Foundation
import Testing
@testable import DataArmCore

private func exportTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-export-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func finished(_ outcome: ExportOutcome) throws -> ExportSummary {
    guard case .finished(let s) = outcome else { throw DataArmError.invalid("export did not finish: \(outcome)") }
    return s
}

/// Reads a CSV (RFC 4180) fully into rows of fields. Test data only, so it is simple and slow.
private func parseCSV(_ text: String, delimiter: Character = ",") -> [[String]] {
    var rows: [[String]] = []
    var row: [String] = []
    var field = ""
    var inQuotes = false
    var chars = Array(text.unicodeScalars)[...]
    while let c = chars.popFirst() {
        let ch = Character(c)
        if inQuotes {
            if ch == "\"" {
                if chars.first == "\"" { field.append("\""); chars.removeFirst() } else { inQuotes = false }
            } else { field.append(ch) }
        } else if ch == "\"" { inQuotes = true }
        else if ch == delimiter { row.append(field); field = "" }
        else if ch == "\n" { row.append(field); rows.append(row); row = []; field = "" }
        else { field.append(ch) }
    }
    if !field.isEmpty || !row.isEmpty { row.append(field); rows.append(row) }
    return rows
}

private func lastLine(of url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let size = try handle.seekToEnd()
    let take = min(size, 2_000)
    try handle.seek(toOffset: size - take)
    let tail = String(decoding: try handle.readToEnd() ?? Data(), as: UTF8.self)
    return tail.split(separator: "\n", omittingEmptySubsequences: true).last.map(String.init) ?? ""
}

private func countLines(_ url: URL) throws -> Int {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var n = 0
    while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
        n += chunk.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
    }
    return n
}

private final class Progress: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ExportProgress] = []
    func add(_ p: ExportProgress) { lock.withLock { items.append(p) } }
    var all: [ExportProgress] { lock.withLock { items } }
}

@Suite(.enabled(if: TestDB.available), .serialized)
struct ExportJobTests {
    /// Off by default: LongQueryTests measures the memory of the whole process, and a second 300k-row
    /// stream beside it shows up there. Run with DATAARM_EXPORT_BENCH=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DATAARM_EXPORT_BENCH"] == "1"))
    func allOrdersToCSVStreamsWithFlatMemory() async throws {
        let dir = try exportTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("orders.csv")
        let progress = Progress()
        try await TestDB.withTab { _, tab in
            let before = physicalFootprint()
            let job = ExportJob(connection: tab, source: .table(database: "dataarm_shop", table: "orders"),
                                format: .csv, destination: url, onProgress: { progress.add($0) })
            let summary = try finished(try await job.run())
            let after = physicalFootprint()
            #expect(summary.rows == 300_000)
            #expect(summary.bytes == UInt64(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as! Int))
            // The file is about 20 MB; holding rows would cost several times that.
            #expect(after < before + 100_000_000, "grew by \((Int(after) - Int(before)) / 1_000_000) MB")
        }
        #expect(try countLines(url) == 300_001)
        let head = try FileHandle(forReadingFrom: url)
        let first = String(decoding: try head.read(upToCount: 200) ?? Data(), as: UTF8.self).prefix(while: { $0 != "\n" })
        try head.close()
        #expect(first == "id,customer_id,product_id,quantity,status,note,placed_at")
        #expect(try lastLine(of: url).hasPrefix("300000,"))
        // Temp file is gone.
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["orders.csv"])
        // Progress is throttled and ends at the total.
        let items = progress.all
        #expect(items.count >= 2 && items.count < 400, "\(items.count) progress calls")
        #expect(items.last?.rows == 300_000)
        #expect(zip(items, items.dropFirst()).allSatisfy { $0.rows <= $1.rows })
    }

    @Test func allTypesToCSVAndTSV() async throws {
        let dir = try exportTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await TestDB.withTab { _, tab in
            var options = ExportOptions()
            options.nullText = "\\N"
            let url = dir.appendingPathComponent("t.csv")
            _ = try finished(try await ExportJob(connection: tab, source: .table(database: "dataarm_shop", table: "all_types"),
                                                 format: .csv, options: options, destination: url).run())
            let rows = parseCSV(try String(contentsOf: url, encoding: .utf8))
            #expect(rows.count == 4)
            let header = rows[0]
            func cell(_ r: Int, _ name: String) -> String { rows[r][header.firstIndex(of: name)!] }
            #expect(cell(1, "c_varchar") == "héllo wörld")
            #expect(cell(1, "c_json") == "{\"k\": [1, 2, {\"n\": null}], \"s\": \"日本語 🙂\"}")
            #expect(cell(1, "c_blob") == "0x89504E470D0A1A0A")
            #expect(cell(1, "c_ubigint") == "18446744073709551615")
            #expect(header.allSatisfy { !$0.isEmpty })
            for name in header.dropFirst() { #expect(cell(2, name) == "\\N", "\(name)") }
            #expect(cell(3, "c_text") == "line one\nline two\ttabbed, with \"quotes\" and a comma")
            #expect(cell(3, "c_varbinary") == "" && cell(3, "c_binary") == "0x00000000")

            options.nullText = ""
            options.includeHeader = false
            options.encoding = .utf8BOM
            let tsv = dir.appendingPathComponent("t.tsv")
            _ = try finished(try await ExportJob(connection: tab, source: .query(sql: "SELECT id, c_text, c_char FROM all_types ORDER BY id", tableName: nil),
                                                 format: .tsv, options: options, destination: tsv).run())
            let data = try Data(contentsOf: tsv)
            #expect(Array(data.prefix(3)) == [0xEF, 0xBB, 0xBF])
            let text = String(decoding: data.dropFirst(3), as: UTF8.self)
            #expect(text.hasPrefix("1\tplain text\tchar\n2\t\t\n3\t\"line one\nline two\ttabbed"))
        }
    }

    @Test func allTypesToJSONAndJSONLines() async throws {
        let dir = try exportTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await TestDB.withTab { _, tab in
            let url = dir.appendingPathComponent("t.json")
            _ = try finished(try await ExportJob(connection: tab, source: .table(database: "dataarm_shop", table: "all_types"),
                                                 format: .json, destination: url).run())
            let parsed = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [[String: Any]]
            #expect(parsed.count == 3)
            #expect(parsed[0]["c_varchar"] as? String == "héllo wörld")
            #expect(parsed[0]["c_int"] as? Int == -2147483648)
            #expect((parsed[0]["c_json"] as? [String: Any])?["s"] as? String == "日本語 🙂")
            #expect(parsed[0]["c_blob"] as? String == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).base64EncodedString())
            #expect(parsed[1].filter { $0.key != "id" }.allSatisfy { $0.value is NSNull })
            #expect(parsed[2]["c_text"] as? String == "line one\nline two\ttabbed, with \"quotes\" and a comma")

            let lines = dir.appendingPathComponent("t.jsonl")
            _ = try finished(try await ExportJob(connection: tab, source: .table(database: "dataarm_shop", table: "all_types"),
                                                 format: .jsonLines, destination: lines).run())
            let objects = try String(contentsOf: lines, encoding: .utf8).split(separator: "\n").map {
                try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
            }
            #expect(objects.count == 3)
            #expect(objects[0]["c_varchar"] as? String == "héllo wörld")
            #expect(objects[1]["c_text"] is NSNull)
        }
    }

    @Test func sqlExportLoadsBackIdentically() async throws {
        let dir = try exportTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let scratch = "dataarm_exp_" + UUID().uuidString.prefix(8).lowercased()
        try await TestDB.withTab { session, tab in
            _ = try await tab.run("CREATE TABLE `\(scratch)` LIKE all_types", askedBy: .person)
            do {
                _ = try await tab.run("INSERT INTO `\(scratch)` SELECT * FROM all_types", askedBy: .person)
                var options = ExportOptions()
                options.includeCreateTable = true
                options.rowsPerStatement = 2
                let url = dir.appendingPathComponent("dump.sql")
                _ = try finished(try await ExportJob(
                    connection: tab, source: .table(database: "dataarm_shop", table: scratch), format: .sqlInsert,
                    options: options, destination: url, schema: session.schema).run())

                let script = try String(contentsOf: url, encoding: .utf8)
                #expect(script.hasPrefix("CREATE TABLE `\(scratch)`"))
                let original = try await tab.run("SELECT * FROM all_types ORDER BY id").rows

                _ = try await tab.run("DROP TABLE `\(scratch)`", askedBy: .person)
                for statement in StatementSplitter.split(script) { _ = try await tab.run(statement.text, askedBy: .person) }
                let restored = try await tab.run("SELECT * FROM `\(scratch)` ORDER BY id").rows
                #expect(restored.count == 3)
                #expect(restored == original)
            } catch {
                _ = try? await tab.run("DROP TABLE IF EXISTS `\(scratch)`", askedBy: .person)
                throw error
            }
            _ = try await tab.run("DROP TABLE IF EXISTS `\(scratch)`", askedBy: .person)
        }
    }

    @Test func sqlExportFromAQueryUsesTheGivenTableName() async throws {
        let dir = try exportTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await TestDB.withTab { _, tab in
            let url = dir.appendingPathComponent("q.sql")
            _ = try finished(try await ExportJob(
                connection: tab, source: .query(sql: "SELECT id, sku FROM products ORDER BY id LIMIT 3", tableName: "picked"),
                format: .sqlInsert, destination: url).run())
            let text = try String(contentsOf: url, encoding: .utf8)
            #expect(text == "INSERT INTO `picked` (`id`,`sku`) VALUES\n(1,'SKU-00001'),\n(2,'SKU-00002'),\n(3,'SKU-00003');\n")
        }
    }

    @Test func cancelMidExportLeavesNoFileAndTheConnectionWorks() async throws {
        let dir = try exportTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("never.csv")
        try await TestDB.withTab { _, tab in
            // A sort over a join keeps the server busy long enough to cancel while it is still working
            // or while rows are flowing. Either way the outcome must be the same.
            let job = ExportJob(
                connection: tab,
                source: .query(sql: "SELECT a.*, b.id AS other FROM orders a JOIN orders b ON b.id % 7 = a.id % 7 LIMIT 50000000",
                               tableName: nil),
                format: .csv, destination: url)
            let running = Task { try await job.run() }
            try await Task.sleep(for: .milliseconds(600))
            await job.cancel()
            let outcome = try await running.value
            #expect(outcome == .cancelled)
            #expect(!FileManager.default.fileExists(atPath: url.path))
            let leftover = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(leftover.isEmpty)
            let r = try await tab.run("SELECT 1")
            #expect(r.rows == [[.text("1")]])
        }
    }

    @Test func cancelBeforeRowsFlowStillCancels() async throws {
        let dir = try exportTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("early.csv")
        try await TestDB.withTab { _, tab in
            let job = ExportJob(connection: tab, source: .table(database: "dataarm_shop", table: "orders"),
                                format: .csv, destination: url)
            await job.cancel()
            #expect(try await job.run() == .cancelled)
            let leftover = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(leftover.isEmpty)
        }
    }

    @Test func unwritableDestinationIsAnIOError() async throws {
        try await TestDB.withTab { _, tab in
            let url = URL(fileURLWithPath: "/nonexistent-dataarm-dir/out.csv")
            let job = ExportJob(connection: tab, source: .table(database: "dataarm_shop", table: "products"),
                                format: .csv, destination: url)
            await expectDataArmError({ try await job.run() }) { if case .io = $0 { return true } else { return false } }
            let r = try await tab.run("SELECT 1")
            #expect(r.rows == [[.text("1")]])
        }
    }

    @Test func aStatementWithoutRowsIsRejectedAndLeavesNoFile() async throws {
        let dir = try exportTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("none.json")
        try await TestDB.withTab { _, tab in
            let job = ExportJob(connection: tab, source: .query(sql: "SET @x = 1", tableName: nil), format: .json, destination: url)
            await expectDataArmError({ try await job.run() }) { if case .invalid = $0 { return true } else { return false } }
            let leftover = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(leftover.isEmpty)
        }
    }

    @Test func aWriteStatementIsRefusedAndNeverSent() async throws {
        let dir = try exportTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("write.csv")
        let table = "dataarm_export_guard_\(UUID().uuidString.prefix(8))"
        try await TestDB.withTab { _, tab in
            _ = try await tab.run("CREATE TABLE `\(table)` (id INT PRIMARY KEY)", askedBy: .person)
            _ = try await tab.run("INSERT INTO `\(table)` VALUES (1)", askedBy: .person)
            let job = ExportJob(connection: tab, source: .query(sql: "DELETE FROM `\(table)`", tableName: nil),
                                format: .csv, destination: url)
            await expectDataArmError({ try await job.run() }) { if case .invalid = $0 { return true } else { return false } }
            let left = try await tab.run("SELECT COUNT(*) FROM `\(table)`")
            #expect(left.rows.first?.first == .text("1"))
            _ = try await tab.run("DROP TABLE `\(table)`", askedBy: .person)
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        }
    }

    @Test func aServerErrorLeavesNoFile() async throws {
        let dir = try exportTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("bad.csv")
        try await TestDB.withTab { _, tab in
            let job = ExportJob(connection: tab, source: .table(database: "dataarm_shop", table: "no_such_table"),
                                format: .csv, destination: url)
            await expectDataArmError({ try await job.run() }) { if case .server = $0 { return true } else { return false } }
            let leftover = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(leftover.isEmpty)
        }
    }

    @Test func overwritingAnExistingFileReplacesIt() async throws {
        let dir = try exportTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("again.csv")
        try "old".write(to: url, atomically: true, encoding: .utf8)
        try await TestDB.withTab { _, tab in
            _ = try finished(try await ExportJob(connection: tab, source: .query(sql: "SELECT 1 AS n", tableName: nil),
                                                 format: .csv, destination: url).run())
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == "n\n1\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["again.csv"])
    }
}
