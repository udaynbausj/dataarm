import Foundation
import Testing
@testable import DataArmCore

@Suite("Update feed")
struct UpdateFeedTests {
    private func feed(_ json: String) -> Data { Data(json.utf8) }

    @Test func readsAGoodFeed() throws {
        let n = try UpdateFeed.parse(feed(#"{"build": 160, "version": "0.1.0", "url": "https://example.com/DataArm-0.1.0-b160.dmg", "notes": "Faster exports."}"#))
        #expect(n.build == 160)
        #expect(n.version == "0.1.0")
        #expect(n.url.absoluteString == "https://example.com/DataArm-0.1.0-b160.dmg")
        #expect(n.notes == "Faster exports.")
    }

    @Test func notesAreOptional() throws {
        let n = try UpdateFeed.parse(feed(#"{"build": 1, "version": "0.1.0", "url": "https://example.com/a.dmg"}"#))
        #expect(n.notes == "")
    }

    @Test func newerMeansHigherBuild() throws {
        let n = try UpdateFeed.parse(feed(#"{"build": 160, "version": "0.1.0", "url": "https://example.com/a.dmg"}"#))
        #expect(n.isNewer(than: 159))
        #expect(!n.isNewer(than: 160))
        #expect(!n.isNewer(than: 200))
    }

    @Test func rejectsLinksThatAreNotHTTPS() {
        for bad in ["http://example.com/a.dmg", "file:///tmp/a.dmg", "ftp://example.com/a.dmg", "javascript:alert(1)", "https://", "example.com/a.dmg", ""] {
            #expect(throws: UpdateFeedError.insecureLink, "link \(bad)") {
                try UpdateFeed.parse(feed(#"{"build": 2, "version": "0.1.0", "url": "\#(bad)"}"#))
            }
        }
        #expect(throws: UpdateFeedError.insecureLink) {
            try UpdateFeed.parse(feed(#"{"build": 2, "version": "0.1.0"}"#))
        }
    }

    @Test func copesWithJunk() {
        let junk = ["", "not json", "[]", "null", "42", "{}", #"{"build": "160", "version": "0.1.0", "url": "https://e.com/a"}"#,
                    #"{"build": true, "version": "0.1.0", "url": "https://e.com/a"}"#,
                    #"{"build": 1.5, "version": "0.1.0", "url": "https://e.com/a"}"#,
                    #"{"build": -3, "version": "0.1.0", "url": "https://e.com/a"}"#,
                    #"{"build": 3, "version": 7, "url": "https://e.com/a"}"#,
                    #"{"build": 3, "version": "", "url": "https://e.com/a"}"#,
                    "<html>404</html>"]
        for text in junk {
            #expect(throws: UpdateFeedError.self, "junk \(text)") { try UpdateFeed.parse(feed(text)) }
        }
        #expect(throws: UpdateFeedError.unreadable) { try UpdateFeed.parse(Data([0xFF, 0xFE, 0x00])) }
        #expect(throws: UpdateFeedError.unreadable) { try UpdateFeed.parse(Data(repeating: 0x20, count: 70_000)) }
    }

    @Test func longNotesAreCut() throws {
        let long = String(repeating: "a", count: 1000)
        let n = try UpdateFeed.parse(feed(#"{"build": 3, "version": "0.1.0", "url": "https://e.com/a", "notes": "\#(long)"}"#))
        #expect(n.notes.count == 300)
    }

    @Test func feedAddressMustBeHTTPS() {
        #expect(UpdateFeed.validAddress("https://example.com/update.json") != nil)
        #expect(UpdateFeed.validAddress("  https://example.com/update.json\n") != nil)
        #expect(UpdateFeed.validAddress("http://example.com/update.json") == nil)
        #expect(UpdateFeed.validAddress("") == nil)
        #expect(UpdateFeed.validAddress("example.com") == nil)
        #expect(UpdateFeed.validAddress("https://") == nil)
    }

    @Test func fetchRefusesPlainHTTPAndQueryStrings() async {
        await #expect(throws: UpdateFeedError.badFeedAddress) { try await UpdateFeed.fetch(from: URL(string: "http://example.com/u.json")!) }
        await #expect(throws: UpdateFeedError.badFeedAddress) { try await UpdateFeed.fetch(from: URL(string: "https://example.com/u.json?x=1")!) }
    }

    @Test func checksAtMostOnceADay() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(UpdateSchedule.isDue(lastCheck: nil, now: now))
        #expect(!UpdateSchedule.isDue(lastCheck: now.addingTimeInterval(-3600), now: now))
        #expect(UpdateSchedule.isDue(lastCheck: now.addingTimeInterval(-86_400), now: now))
        #expect(UpdateSchedule.isDue(lastCheck: now.addingTimeInterval(3600), now: now))
    }
}
