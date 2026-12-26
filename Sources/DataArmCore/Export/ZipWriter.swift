import Compression
import Foundation

/// CRC-32 as ZIP uses it.
enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func update(_ crc: UInt32, _ bytes: [UInt8]) -> UInt32 {
        var c = ~crc
        table.withUnsafeBufferPointer { t in
            bytes.withUnsafeBufferPointer { b in
                for byte in b { c = t[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8) }
            }
        }
        return ~c
    }

    static func checksum(_ bytes: [UInt8]) -> UInt32 { update(0, bytes) }
}

/// Raw DEFLATE, a chunk at a time.
final class Deflater {
    private var stream: compression_stream
    private let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 64 * 1024)
    private let dummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)

    init() {
        stream = compression_stream(dst_ptr: dummy, dst_size: 0, src_ptr: UnsafePointer(dummy), src_size: 0, state: nil)
        compression_stream_init(&stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB)
    }

    deinit {
        compression_stream_destroy(&stream)
        scratch.deallocate()
        dummy.deallocate()
    }

    /// Compresses `input` (or finishes the stream when `finish`) and hands each piece of output to `emit`.
    func process(_ input: [UInt8], finish: Bool, emit: ([UInt8]) throws -> Void) throws {
        try input.withUnsafeBufferPointer { buffer in
            stream.src_ptr = buffer.baseAddress.map { UnsafePointer($0) } ?? UnsafePointer(dummy)
            stream.src_size = buffer.count
            let flags: Int32 = finish ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            while true {
                stream.dst_ptr = scratch
                stream.dst_size = 64 * 1024
                let status = compression_stream_process(&stream, flags)
                let produced = 64 * 1024 - stream.dst_size
                if produced > 0 { try emit(Array(UnsafeBufferPointer(start: scratch, count: produced))) }
                if status == COMPRESSION_STATUS_ERROR { throw DataArmError.io("Could not compress the file.") }
                if status == COMPRESSION_STATUS_END { break }
                if !finish && stream.src_size == 0 && stream.dst_size > 0 { break }
            }
        }
    }
}

/// A ZIP file written front to back, so nothing is held in memory. Entries are either stored
/// (small, known up front) or deflated with a data descriptor (streamed, size unknown until the end).
/// Sizes are 32 bit: an entry of 4 GB or more is refused instead of written as a broken file.
final class ZipWriter {
    private struct Entry {
        var name: [UInt8]
        var crc: UInt32
        var compressedSize: UInt32
        var size: UInt32
        var method: UInt16
        var flags: UInt16
        var offset: UInt32
    }

    static let maxEntryBytes: UInt64 = 0xFFFF_FFFF

    private let out: BufferedOutput
    private var entries: [Entry] = []
    private var offset: UInt64 = 0
    private let dosTime: UInt16
    private let dosDate: UInt16

    // The entry being streamed.
    private var deflater: Deflater?
    private var currentName: [UInt8] = []
    private var currentOffset: UInt32 = 0
    private var crc: UInt32 = 0
    private var rawSize: UInt64 = 0
    private var compressedSize: UInt64 = 0

    init(sink: ExportSink) {
        out = BufferedOutput(sink: sink)
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date())
        let year = max((c.year ?? 1980) - 1980, 0)
        dosDate = UInt16((year << 9) | ((c.month ?? 1) << 5) | (c.day ?? 1))
        dosTime = UInt16(((c.hour ?? 0) << 11) | ((c.minute ?? 0) << 5) | ((c.second ?? 0) / 2))
    }

    func addStored(name: String, data: [UInt8]) throws {
        let nameBytes = Array(name.utf8)
        let crc = CRC32.checksum(data)
        let entry = Entry(name: nameBytes, crc: crc, compressedSize: UInt32(data.count), size: UInt32(data.count),
                          method: 0, flags: 0x800, offset: try offset32())
        try header(entry, crc: crc, compressed: UInt32(data.count), size: UInt32(data.count))
        try raw(data)
        entries.append(entry)
    }

    func beginDeflated(name: String) throws {
        currentName = Array(name.utf8)
        currentOffset = try offset32()
        var e = Entry(name: currentName, crc: 0, compressedSize: 0, size: 0, method: 8, flags: 0x808, offset: currentOffset)
        e.flags = 0x808
        try header(e, crc: 0, compressed: 0, size: 0)
        deflater = Deflater()
        crc = 0
        rawSize = 0
        compressedSize = 0
    }

    func write(_ bytes: [UInt8]) throws {
        guard let deflater, !bytes.isEmpty else { return }
        rawSize += UInt64(bytes.count)
        if rawSize > Self.maxEntryBytes { throw Self.tooBig }
        crc = CRC32.update(crc, bytes)
        try deflater.process(bytes, finish: false) { chunk in
            compressedSize += UInt64(chunk.count)
            try raw(chunk)
        }
    }

    func endDeflated() throws {
        guard let deflater else { return }
        try deflater.process([], finish: true) { chunk in
            compressedSize += UInt64(chunk.count)
            try raw(chunk)
        }
        self.deflater = nil
        guard rawSize <= Self.maxEntryBytes, compressedSize <= Self.maxEntryBytes else { throw Self.tooBig }
        var d: [UInt8] = []
        d += le32(0x0807_4B50)
        d += le32(crc)
        d += le32(UInt32(compressedSize))
        d += le32(UInt32(rawSize))
        try raw(d)
        entries.append(Entry(name: currentName, crc: crc, compressedSize: UInt32(compressedSize), size: UInt32(rawSize),
                             method: 8, flags: 0x808, offset: currentOffset))
    }

    func finish() throws {
        let start = try offset32()
        for e in entries {
            var c: [UInt8] = []
            c += le32(0x0201_4B50)
            c += le16(20) + le16(20) + le16(e.flags) + le16(e.method) + le16(dosTime) + le16(dosDate)
            c += le32(e.crc) + le32(e.compressedSize) + le32(e.size)
            c += le16(UInt16(e.name.count)) + le16(0) + le16(0) + le16(0) + le16(0) + le32(0) + le32(e.offset)
            c += e.name
            try raw(c)
        }
        let size = UInt32(offset - UInt64(start))
        var end: [UInt8] = []
        end += le32(0x0605_4B50) + le16(0) + le16(0)
        end += le16(UInt16(entries.count)) + le16(UInt16(entries.count))
        end += le32(size) + le32(start) + le16(0)
        try raw(end)
        try out.finish()
    }

    static var tooBig: DataArmError {
        DataArmError.invalid("The spreadsheet data is larger than 4 GB, which the .xlsx file format used here cannot hold. "
            + "Export to CSV, or filter the data first.")
    }

    // MARK: Bytes

    private func offset32() throws -> UInt32 {
        guard offset <= Self.maxEntryBytes else { throw Self.tooBig }
        return UInt32(offset)
    }

    private func header(_ e: Entry, crc: UInt32, compressed: UInt32, size: UInt32) throws {
        var h: [UInt8] = []
        h += le32(0x0403_4B50)
        h += le16(20) + le16(e.flags) + le16(e.method) + le16(dosTime) + le16(dosDate)
        h += le32(crc) + le32(compressed) + le32(size)
        h += le16(UInt16(e.name.count)) + le16(0)
        h += e.name
        try raw(h)
    }

    private func raw(_ bytes: [UInt8]) throws {
        offset += UInt64(bytes.count)
        try out.append(bytes: bytes)
    }

    private func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
    private func le32(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)]
    }
}
