import Foundation
import MySQLNIO

/// Carries streamed rows from the event loop to the reader, with back-pressure.
///
/// When the reader falls behind by `highWater` batches we stop reading from the socket
/// (`autoRead` off). TCP then fills up and the server waits. When the reader catches up to
/// `lowWater` we start reading again. So memory stays at a few batches however big the result.
///
/// All state lives on the channel's event loop; the reader only schedules work there.
final class RowPipe: @unchecked Sendable {
    enum Event: Sendable {
        case columns([ResultColumn])
        case rows([Row])
    }

    let highWater = 4
    let lowWater = 1

    private let channel: any Channel
    private let continuation: AsyncThrowingStream<Event, Error>.Continuation
    let events: AsyncThrowingStream<Event, Error>

    // Event-loop state.
    private var pending = 0
    private var paused = false
    private var stopped = false
    /// Most batches ever waiting at once. Tests use it to check the back-pressure.
    private(set) var maxPending = 0

    init(channel: any Channel) {
        self.channel = channel
        (events, continuation) = AsyncThrowingStream.makeStream(of: Event.self)
    }

    /// Event loop only.
    func push(_ event: Event) {
        guard !stopped else { return }
        if case .rows = event {
            pending += 1
            maxPending = max(maxPending, pending)
            if pending >= highWater && !paused {
                paused = true
                channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
            }
        }
        continuation.yield(event)
    }

    /// The reader finished one batch.
    func consumed() {
        channel.eventLoop.execute {
            self.pending -= 1
            if self.paused && self.pending <= self.lowWater { self.resume() }
        }
    }

    /// The reader gave up: drop whatever comes next and let the socket drain.
    func stop() {
        channel.eventLoop.execute {
            self.stopped = true
            if self.paused { self.resume() }
        }
    }

    func finish(_ error: Error?) {
        if let error { continuation.finish(throwing: error) } else { continuation.finish() }
    }

    private func resume() {
        paused = false
        channel.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
    }

    /// Read `maxPending` from any thread.
    func readMaxPending() async -> Int {
        (try? await channel.eventLoop.submit { self.maxPending }.get()) ?? 0
    }
}
