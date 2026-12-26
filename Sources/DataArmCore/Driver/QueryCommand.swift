import Foundation
import MySQLNIO

/// Runs one COM_QUERY and reads its response, packet by packet, on the connection's event loop.
///
/// We write our own command instead of using MySQLNIO's `simpleQuery` because that one throws away
/// the OK packet (affected rows, insert id, warnings), cannot stop keeping rows half-way, and
/// cannot hand rows out in batches.
///
/// Every `var` here is touched only on the event loop, except through `onEventLoop` helpers.
final class QueryCommand: MySQLCommand, @unchecked Sendable {
    enum Mode {
        /// Keep rows in memory, at most `limit` of them.
        case collect(limit: Int?)
        /// Hand rows to `pipe` in batches; keep nothing.
        case stream(RowPipe)
    }

    private enum Phase {
        case header
        case columns(remaining: Int)
        case columnsEOF
        case rows
        case done
    }

    let sql: String
    let mode: Mode
    /// Called once, on the event loop, when the row limit is reached and rows are still coming.
    var onLimitReached: (@Sendable () -> Void)?

    private var phase = Phase.header
    private var resultIndex = 0
    private var wireColumns: [WireColumn] = []
    private var binary: [Bool] = []
    private var batch: [Row] = []

    // Results, read after the command's future completes.
    private(set) var columns: [ResultColumn] = []
    private(set) var rows: [Row] = []
    private(set) var rowCount: UInt64 = 0
    private(set) var summary = WireSummary()
    private(set) var hitRowLimit = false

    // Timing, taken on the event loop where packets are actually read.
    private(set) var sentAt: ContinuousClock.Instant?
    private(set) var firstByteAt: ContinuousClock.Instant?
    private(set) var lastByteAt: ContinuousClock.Instant?
    /// Packet bytes (with their 4-byte headers) read for this answer, up to `lastByteAt`.
    private(set) var bytesReceived: UInt64 = 0
    /// Once the row limit is hit we stop the clock and the byte count: what follows is the
    /// drain and kill, which is our clean-up, not the query.
    private var measuring = true

    /// From sending the statement to the first byte of the answer.
    var executionTime: Duration? {
        guard let sentAt, let firstByteAt else { return nil }
        return firstByteAt - sentAt
    }

    /// From the first byte to the last row (or the point the row limit stopped us).
    var fetchTime: Duration? {
        guard let firstByteAt, let lastByteAt else { return nil }
        return lastByteAt - firstByteAt
    }
    /// Stop decoding rows; read and drop the rest so the connection stays usable.
    var discardRest = false

    static let batchSize = 1_000

    init(sql: String, mode: Mode) {
        self.sql = sql
        self.mode = mode
    }

    func activate(capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        let packet = try MySQLPacket.encode(MySQLProtocol.COM_QUERY(query: sql), capabilities: capabilities)
        sentAt = .now
        return .init(response: [packet])
    }

    /// A payload of exactly 16 MB - 1 means the server split one big packet; the rest follows.
    /// MySQLNIO hands us the pieces one by one, so we join them here.
    private static let maxPayload = 0xFF_FFFF
    private var partial: ByteBuffer?

    func handle(packet: inout MySQLPacket, capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        if measuring {
            let now = ContinuousClock.now
            if firstByteAt == nil { firstByteAt = now }
            lastByteAt = now
            bytesReceived += UInt64(packet.payload.readableBytes) + 4
        }
        if partial != nil || packet.payload.readableBytes == Self.maxPayload {
            let pieceIsFull = packet.payload.readableBytes == Self.maxPayload
            if partial == nil {
                partial = packet.payload
            } else {
                partial!.writeBuffer(&packet.payload)
            }
            if pieceIsFull { return .init() }
            packet = MySQLPacket(payload: partial!)
            partial = nil
            return try handleWhole(packet: &packet, capabilities: capabilities, joined: true)
        }
        return try handleWhole(packet: &packet, capabilities: capabilities, joined: false)
    }

    private func handleWhole(packet: inout MySQLPacket, capabilities: MySQLProtocol.CapabilityFlags,
                             joined: Bool) throws -> MySQLCommandState {
        let deprecateEOF = capabilities.contains(.CLIENT_DEPRECATE_EOF)
        let header = packet.payload.getInteger(at: packet.payload.readerIndex, as: UInt8.self)

        switch phase {
        case .header:
            if header == 0xFF { return finish(error: Wire.parseError(packet)) }
            if header == 0x00 {
                let ok = try Wire.parseOK(packet, isOldEOF: false)
                return endOfResult(ok)
            }
            if header == 0xFB {
                // LOCAL INFILE request. We never ask for it; refuse with an empty packet.
                return .init(response: [MySQLPacket()])
            }
            guard let count = packet.payload.dataArmReadLenencInt(), count > 0 else {
                throw Wire.protocolError("column count")
            }
            wireColumns = []
            wireColumns.reserveCapacity(Int(count))
            phase = .columns(remaining: Int(count))
            return .init()

        case .columns(let remaining):
            wireColumns.append(try Wire.parseColumn(&packet))
            if remaining > 1 {
                phase = .columns(remaining: remaining - 1)
            } else {
                startRows()
                phase = deprecateEOF ? .rows : .columnsEOF
            }
            return .init()

        case .columnsEOF:
            phase = .rows
            return .init()

        case .rows:
            if header == 0xFF { return finish(error: Wire.parseError(packet)) }
            // A 0xFE header on a short packet ends the rows. A real row can start with 0xFE only
            // when its first value is 16 MB or more, which needs a packet of at least that size.
            if header == 0xFE && !joined && packet.payload.readableBytes < Self.maxPayload {
                let ok = try Wire.parseOK(packet, isOldEOF: !deprecateEOF)
                flushBatch()
                return endOfResult(ok)
            }
            rowCount += 1
            if resultIndex > 0 || discardRest { return .init() }
            switch mode {
            case .collect(let limit):
                if let limit, rows.count >= limit {
                    if !hitRowLimit {
                        hitRowLimit = true
                        measuring = false // fetch time ends here; the drain is not counted
                        discardRest = true
                        onLimitReached?()
                    }
                    return .init()
                }
                rows.append(try Wire.parseRow(&packet, binary: binary))
            case .stream(let pipe):
                batch.append(try Wire.parseRow(&packet, binary: binary))
                if batch.count >= Self.batchSize {
                    pipe.push(.rows(batch))
                    batch = []
                    batch.reserveCapacity(Self.batchSize)
                }
            }
            return .init()

        case .done:
            throw Wire.protocolError("packet after the end of a result")
        }
    }

    private func startRows() {
        binary = wireColumns.map(\.isBinaryValue)
        // Only the first result set is kept. Later ones (from CALL) are read and dropped.
        guard resultIndex == 0 else { return }
        columns = wireColumns.map(WireType.resultColumn)
        if case .stream(let pipe) = mode {
            pipe.push(.columns(columns))
            batch.reserveCapacity(Self.batchSize)
        }
    }

    private func flushBatch() {
        guard case .stream(let pipe) = mode, !batch.isEmpty else { return }
        if !discardRest { pipe.push(.rows(batch)) }
        batch = []
    }

    private func endOfResult(_ ok: WireSummary) -> MySQLCommandState {
        // The last OK carries the final status; affected rows add up across results.
        let affected = summary.affectedRows + ok.affectedRows
        let lastID = ok.lastInsertID != 0 ? ok.lastInsertID : summary.lastInsertID
        let warnings = summary.warnings + ok.warnings
        summary = WireSummary(affectedRows: affected, lastInsertID: lastID, status: ok.status, warnings: warnings)
        if ok.status & ServerStatus.moreResults != 0 {
            resultIndex += 1
            phase = .header
            return .init()
        }
        phase = .done
        return .init(done: true)
    }

    private func finish(error: DataArmError) -> MySQLCommandState {
        phase = .done
        flushBatch()
        return .init(done: true, error: error)
    }
}

/// A command that sends COM_PING and waits for OK.
final class PingCommand: MySQLCommand, @unchecked Sendable {
    func activate(capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        var packet = MySQLPacket()
        packet.payload.writeInteger(0x0E, as: UInt8.self)
        return .init(response: [packet])
    }

    func handle(packet: inout MySQLPacket, capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        if packet.isError { return .init(done: true, error: Wire.parseError(packet)) }
        return .init(done: true)
    }
}
