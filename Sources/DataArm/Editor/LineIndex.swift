import AppKit

/// Where each line starts. Rebuilt on demand after an edit: one pass over the text, about a millisecond per megabyte.
final class LineIndex {
    private(set) var starts: [Int] = [0]
    private var dirty = true

    func invalidate() { dirty = true }

    func refresh(_ storage: NSTextStorage) {
        guard dirty else { return }
        dirty = false
        let ns = storage.mutableString
        let length = ns.length
        var out: [Int] = [0]
        out.reserveCapacity(starts.count + 16)
        var buffer = [unichar](repeating: 0, count: 16_384)
        var offset = 0
        while offset < length {
            let n = min(buffer.count, length - offset)
            buffer.withUnsafeMutableBufferPointer { p in
                ns.getCharacters(p.baseAddress!, range: NSRange(location: offset, length: n))
                for i in 0..<n where p[i] == 0x0A { out.append(offset + i + 1) }
            }
            offset += n
        }
        starts = out
    }

    var lineCount: Int { starts.count }

    /// 0-based line holding the UTF-16 offset.
    func line(containing offset: Int) -> Int {
        var lo = 0, hi = starts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if starts[mid] <= offset { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }
}
