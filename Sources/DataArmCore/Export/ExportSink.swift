import Foundation

/// Where an export goes. Writers hand it chunks of about 64 KB.
public protocol ExportSink: AnyObject {
    func write(_ bytes: [UInt8]) throws
    func close() throws
}

/// Writes to a file. Creates it (and truncates an old one) on `init`.
public final class FileSink: ExportSink {
    private let handle: FileHandle
    private var closed = false

    public init(url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        do {
            handle = try FileHandle(forWritingTo: url)
        } catch {
            throw DataArmError.io("Cannot write \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    public init(handle: FileHandle) {
        self.handle = handle
    }

    public func write(_ bytes: [UInt8]) throws {
        do {
            try handle.write(contentsOf: bytes)
        } catch {
            throw DataArmError.io("Write failed: \(error.localizedDescription)")
        }
    }

    public func close() throws {
        guard !closed else { return }
        closed = true
        try? handle.close()
    }
}

/// Keeps everything in memory. For tests and the clipboard.
public final class MemorySink: ExportSink {
    public private(set) var bytes: [UInt8] = []
    public init() {}
    public func write(_ b: [UInt8]) throws { bytes.append(contentsOf: b) }
    public func close() throws {}
    public var string: String { String(decoding: bytes, as: UTF8.self) }
}

/// Collects small writes and passes them on in big chunks so memory stays flat.
final class BufferedOutput {
    private let sink: ExportSink
    private var buffer: [UInt8] = []
    private let limit: Int

    init(sink: ExportSink, limit: Int = 64 * 1024) {
        self.sink = sink
        self.limit = limit
        buffer.reserveCapacity(limit + 4096)
    }

    @inline(__always) func append(_ s: String) throws {
        buffer.append(contentsOf: s.utf8)
        if buffer.count >= limit { try flush() }
    }

    @inline(__always) func append(bytes: [UInt8]) throws {
        buffer.append(contentsOf: bytes)
        if buffer.count >= limit { try flush() }
    }

    @inline(__always) func append(byte: UInt8) {
        buffer.append(byte)
    }

    func flushIfNeeded() throws {
        if buffer.count >= limit { try flush() }
    }

    func flush() throws {
        guard !buffer.isEmpty else { return }
        try sink.write(buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    func finish() throws {
        try flush()
        try sink.close()
    }
}

/// Writes a result to some format, a batch of rows at a time.
/// Call `begin` once, `write` any number of times, then `finish`.
public protocol ExportWriter: AnyObject {
    func begin(columns: [ResultColumn]) throws
    func write(rows: [Row]) throws
    /// Flushes and closes the sink.
    func finish() throws
}

public enum LineEnding: String, Sendable {
    case lf, crlf
    var text: String { self == .lf ? "\n" : "\r\n" }
}
