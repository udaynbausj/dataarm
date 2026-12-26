import Foundation
import Testing
@testable import DataArmCore

@Suite struct LineDiffTests {
    private func kinds(_ a: String, _ b: String) -> [LineDiff.Kind] { LineDiff.rows(a, b).map(\.kind) }

    @Test func sameTextIsAllSame() {
        let r = LineDiff.rows("a\nb\nc\n", "a\nb\nc")
        #expect(r.map(\.kind) == [.same, .same, .same])
        #expect(r.map(\.leftLine) == [1, 2, 3] && r.map(\.rightLine) == [1, 2, 3])
    }

    @Test func addedAndRemovedLines() {
        #expect(kinds("a\nc", "a\nb\nc") == [.same, .added, .same])
        #expect(kinds("a\nb\nc", "a\nc") == [.same, .removed, .same])
        let r = LineDiff.rows("a\nb\nc", "a\nc")
        #expect(r[1].left == "b" && r[1].right == nil && r[1].rightLine == nil && r[1].leftLine == 2)
    }

    @Test func aChangedLineIsOneRow() {
        let r = LineDiff.rows("a\nold\nc", "a\nnew\nc")
        #expect(r.map(\.kind) == [.same, .changed, .same])
        #expect(r[1].left == "old" && r[1].right == "new")
    }

    @Test func mixedBlocksPairUp() {
        let r = LineDiff.rows("1\n2\n3\n4\n5", "1\nX\nY\nZ\n5")
        #expect(r.map(\.kind) == [.same, .changed, .changed, .changed, .same])
        let r2 = LineDiff.rows("1\n2\n3\n5", "1\nX\n5")
        #expect(r2.map(\.kind) == [.same, .changed, .removed, .same])
    }

    @Test func emptySides() {
        #expect(LineDiff.rows("", "").isEmpty)
        #expect(kinds("", "a\nb") == [.added, .added])
        #expect(kinds("a\nb", "") == [.removed, .removed])
    }

    @Test func windowsLineEndingsDoNotCountAsChanges() {
        #expect(kinds("a\r\nb\r\n", "a\nb\n") == [.same, .same])
    }

    @Test func everyLineIsAccountedFor() {
        let a = (0..<200).map { "line \($0 % 17)" }.joined(separator: "\n")
        let b = (0..<180).map { "line \(($0 * 3) % 19)" }.joined(separator: "\n")
        let r = LineDiff.rows(a, b)
        #expect(r.compactMap(\.left) == LineDiff.lines(a))
        #expect(r.compactMap(\.right) == LineDiff.lines(b))
    }

    @Test func hugeInputsFallBackToOneBlock() {
        let a = (0..<6000).map { "a\($0)" }, b = (0..<6000).map { "b\($0)" }
        let r = LineDiff.rows(a, b)
        #expect(r.count == 6000 && r.allSatisfy { $0.kind == .changed })
    }
}
