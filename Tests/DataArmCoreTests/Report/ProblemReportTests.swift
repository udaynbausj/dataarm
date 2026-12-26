import Foundation
import Testing
@testable import DataArmCore

@Suite("Problem report")
struct ProblemReportTests {
    @Test func keepsOnlyTwentyAndDropsCancel() {
        let log = ProblemLog()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        for i in 0..<30 { log.record(DataArmError.server(code: 1000 + i, sqlState: "HY000", message: "x"), now: t0.addingTimeInterval(Double(i) * 5)) }
        log.record(DataArmError.cancelled, now: t0.addingTimeInterval(500))
        #expect(log.recent.count == 20)
        #expect(log.recent.first?.code == 1010)
        #expect(log.recent.last?.code == 1029)
    }

    @Test func sameErrorWithinASecondIsOne() {
        let log = ProblemLog()
        let t = Date(timeIntervalSince1970: 1_000_000)
        let e = DataArmError.server(code: 1064, sqlState: "42000", message: "m")
        log.record(e, now: t)
        log.record(e, now: t.addingTimeInterval(0.2))
        log.record(e, now: t.addingTimeInterval(3))
        #expect(log.recent.count == 2)
    }

    @Test func entryHasNoMessageText() {
        let log = ProblemLog()
        log.record(DataArmError.server(code: 1146, sqlState: "42S02", message: "Table 'shop.secret_table' doesn't exist"))
        log.record(DataArmError.connectionFailed("could not reach db.internal.example.com"))
        log.record(NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "path /Users/someone/file"]))
        #expect(String(describing: log.recent).contains("secret_table") == false)
        #expect(String(describing: log.recent).contains("example.com") == false)
        #expect(log.recent.map(\.kind) == ["server", "connection-failed", "other"])
    }

    @Test func reportNeverCarriesNames() {
        let log = ProblemLog()
        log.record(DataArmError.server(code: 1146, sqlState: "42S02", message: "Table 'shop.secret_table' doesn't exist"))
        let facts = ProblemReportFacts(version: "0.1.0", build: "153", commit: "abc1234-dirty", macOS: "26.0.1",
                                       chip: "arm64", memoryBytes: 300 * 1_048_576, secondsOpen: 4000,
                                       serverVersions: ["8.0.36", "5.7.44-log secret-host.example.com/db"], problems: log.recent)
        let text = ProblemReport.text(facts)
        #expect(text.contains("DataArm 0.1.0 (build 153, commit abc1234-dirty)"))
        #expect(text.contains("Memory in use: 300 MB"))
        #expect(text.contains("Open for: 1 h 6 min"))
        #expect(text.contains("Connections open: 2"))
        #expect(text.contains("error 1146"))
        #expect(!text.contains("secret_table"))
        #expect(!text.contains("/"))
    }

    @Test func versionTextIsCleaned() {
        #expect(ProblemReport.clean("8.0.36-0ubuntu0.22.04.1") == "8.0.36-0ubuntu0.22.04.1")
        #expect(ProblemReport.clean("host:3306/db?user=x") == "host3306dbuserx")
        #expect(ProblemReport.clean("") == "unknown")
        #expect(ProblemReport.clean(String(repeating: "a", count: 200)).count == 48)
    }
}
