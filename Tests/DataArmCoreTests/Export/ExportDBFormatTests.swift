import Foundation
import Testing
@testable import DataArmCore

private func dir() throws -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("dataarm-dbfmt-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

private func unzip(_ args: [String]) throws -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

@Suite(.enabled(if: TestDB.available), .serialized)
struct ExportDBFormatTests {
    @Test func allTypesInEveryTextFormat() async throws {
        let d = try dir()
        defer { try? FileManager.default.removeItem(at: d) }
        try await TestDB.withTab { _, tab in
            for format in ExportFormat.allCases where format != .sqlUpdate {
                let url = d.appendingPathComponent("t.\(format.fileExtension)")
                var o = ExportOptions()
                o.nullText = "NULL"
                let job = ExportJob(connection: tab, source: .table(database: "dataarm_shop", table: "all_types"),
                                    format: format, options: o, destination: url)
                guard case .finished(let s) = try await job.run() else { Issue.record("\(format) not finished"); continue }
                #expect(s.rows == 3, "\(format)")
                let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as! Int
                #expect(size > 500, "\(format)")
                if format == .xml || format == .html {
                    #expect(XMLParser(data: try Data(contentsOf: url)).parse(), "\(format) is not well-formed")
                }
                if format == .excel {
                    let (status, out) = try unzip(["-t", url.path])
                    #expect(status == 0, "\(out)")
                }
            }
        }
    }

    @Test func pipeAndCustomOnRealValues() async throws {
        let d = try dir()
        defer { try? FileManager.default.removeItem(at: d) }
        try await TestDB.withTab { _, tab in
            var o = ExportOptions()
            o.nullText = "\\N"
            o.columnNames = ["id", "c_varchar", "c_text", "c_json"]
            let url = d.appendingPathComponent("p.psv")
            _ = try await ExportJob(connection: tab, source: .query(sql: "SELECT * FROM all_types ORDER BY id", tableName: nil),
                                    format: .pipe, options: o, destination: url).run()
            let text = try String(contentsOf: url, encoding: .utf8)
            #expect(text.hasPrefix("id|c_varchar|c_text|c_json\n1|héllo wörld|plain text|"))
            #expect(text.contains("\n2|\\N|\\N|\\N\n"))
            #expect(text.contains("3||\"line one\nline two\ttabbed, with \"\"quotes\"\" and a comma\"|[]"))
        }
    }

    @Test func tableWithFilterAndOrder() async throws {
        try await TestDB.withTab { _, tab in
            let job = ExportJob(connection: tab,
                                source: .table(database: "dataarm_shop", table: "orders", filterSQL: "id <= 5 -- note", orderSQL: "id DESC"),
                                format: .csv, destination: .text)
            guard case .finished(let s) = try await job.run(), let text = s.text else { Issue.record("no"); return }
            let lines = text.split(separator: "\n")
            #expect(lines.count == 6)
            #expect(lines[1].hasPrefix("5,"))
            #expect(lines[5].hasPrefix("1,"))
        }
    }

    @Test func updateStatementsFromThePrimaryKeyApplyBack() async throws {
        let scratch = "dataarm_exp_upd_" + UUID().uuidString.prefix(8).lowercased()
        try await TestDB.withTab { session, tab in
            _ = try await tab.run("CREATE TABLE `\(scratch)` LIKE order_tags", askedBy: .person)
            do {
                _ = try await tab.run("INSERT INTO `\(scratch)` SELECT * FROM order_tags", askedBy: .person)
                let original = try await tab.run("SELECT * FROM `\(scratch)` ORDER BY 1, 2").rows
                // Exporting the copy as UPDATEs: the key (two columns) comes from the primary key.
                var o = ExportOptions()
                o.targetTable = scratch
                let job = ExportJob(connection: tab, source: .table(database: "dataarm_shop", table: scratch),
                                    format: .sqlUpdate, options: o, destination: .text, schema: session.schema)
                guard case .finished(let s) = try await job.run(), let script = s.text else { Issue.record("no"); return }
                #expect(script.contains("WHERE `order_id` = 1 AND `tag` = 'gift'"))
                _ = try await tab.run("UPDATE `\(scratch)` SET added_by = 'changed'", askedBy: .person)
                for st in StatementSplitter.split(script) { _ = try await tab.run(st.text, askedBy: .person) }
                let restored = try await tab.run("SELECT * FROM `\(scratch)` ORDER BY 1, 2").rows
                #expect(restored == original)
            } catch {
                _ = try? await tab.run("DROP TABLE IF EXISTS `\(scratch)`", askedBy: .person)
                throw error
            }
            _ = try await tab.run("DROP TABLE IF EXISTS `\(scratch)`", askedBy: .person)
        }
    }

    @Test func updateWithoutAKeyIsRefused() async throws {
        try await TestDB.withTab { session, tab in
            let job = ExportJob(connection: tab, source: .table(database: "dataarm_shop", table: "audit_log"),
                                format: .sqlUpdate, destination: .text, schema: session.schema)
            await expectDataArmError({ try await job.run() }) { if case .invalid(let m) = $0 { return m.contains("key columns") } else { return false } }
        }
    }

    /// Big export timings. Printed so the report can quote them; the asserts only guard against a leak.
    /// Off by default: the memory test in LongQueryTests measures the whole process, and four big exports at the
    /// same time would show up in it. Run with DATAARM_EXPORT_BENCH=1 and `--filter threeHundredThousandOrders`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DATAARM_EXPORT_BENCH"] == "1"),
          arguments: [ExportFormat.csv, .pipe, .excel, .json])
    func threeHundredThousandOrders(format: ExportFormat) async throws {
        let d = try dir()
        defer { try? FileManager.default.removeItem(at: d) }
        let url = d.appendingPathComponent("orders.\(format.fileExtension)")
        try await TestDB.withTab { _, tab in
            let before = physicalFootprint()
            let job = ExportJob(connection: tab, source: .table(database: "dataarm_shop", table: "orders"),
                                format: format, destination: url)
            let t0 = ContinuousClock.now
            guard case .finished(let s) = try await job.run() else { Issue.record("not finished"); return }
            let elapsed = ContinuousClock.now - t0
            let growth = (Int(physicalFootprint()) - Int(before)) / 1_000_000
            print("EXPORT-TIMING \(format.rawValue): \(s.rows) rows, \(s.bytes / 1_000_000) MB, \(elapsed), footprint +\(growth) MB")
            #expect(s.rows == 300_000)
            #expect(growth < 120, "grew by \(growth) MB")
            if format == .excel {
                let (status, out) = try unzip(["-t", url.path])
                #expect(status == 0, "\(out)")
            }
        }
    }
}
