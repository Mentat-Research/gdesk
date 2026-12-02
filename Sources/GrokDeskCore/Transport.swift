import Foundation

/// Writes to the agent's input without ever making the caller wait.
///
/// A pipe holds about 64 KB. Past that a write waits for the other end to
/// read, and an agent that has stopped reading would hold the writer for
/// ever. If the writer were the main thread, the window would freeze with it,
/// Stop included. So every message is queued and written on this object's own
/// queue, in pieces, looking between pieces at whether it has been told to
/// give up.
final class PipeWriter: @unchecked Sendable {
    /// More than this waiting to be written means the agent is not reading.
    static let defaultLimit = 96 * 1_048_576

    private let limit: Int
    private let handle: FileHandle
    private let descriptor: Int32
    private let queue = DispatchQueue(label: "llc.mentatresearch.gdesk.acp.stdin")
    private let lock = NSLock()
    private var waiting = 0
    private var closed = false
    /// Called on the writer's queue after a message has been written and
    /// before that is reported. Tests use it to act in that moment.
    var beforeReport: (@Sendable () -> Void)?

    init(_ handle: FileHandle, limit: Int = PipeWriter.defaultLimit) {
        self.handle = handle
        self.limit = limit
        descriptor = handle.fileDescriptor
        // A full pipe must say so at once rather than wait, and a pipe whose
        // reader has gone must fail the write rather than raise the signal
        // that would end this app.
        let flags = fcntl(descriptor, F_GETFL)
        if flags >= 0 { _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) }
        _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
    }

    /// Queues one whole message. Returns at once. `done` is called from the
    /// writer's queue with what went wrong, or nil, and with whether any of
    /// the message was written. A message none of which was written never
    /// left: that is the only case in which it is certain the agent has
    /// nothing of it.
    func send(_ data: Data, done: @escaping @Sendable (_ failure: Error?, _ started: Bool) -> Void) {
        lock.lock()
        if closed {
            lock.unlock()
            done(ACPError.notRunning, false)
            return
        }
        if waiting + data.count > limit {
            lock.unlock()
            done(ACPError.stalled, false)
            return
        }
        waiting += data.count
        lock.unlock()
        queue.async {
            let (failure, sent) = self.write(data)
            self.lock.lock()
            self.waiting -= data.count
            self.lock.unlock()
            self.beforeReport?()
            done(failure, sent > 0)
        }
    }

    /// Gives up on anything not yet written and ends the agent's input. A
    /// write in progress notices within a fraction of a second.
    func close() {
        lock.lock()
        let already = closed
        closed = true
        lock.unlock()
        guard !already else { return }
        // Behind whatever is being written, so the descriptor is not closed under it.
        queue.async { try? self.handle.close() }
    }

    private var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    /// Writes one message. Returns what went wrong, if anything, and how many
    /// of its bytes were written.
    private func write(_ data: Data) -> (Error?, Int) {
        data.withUnsafeBytes { bytes -> (Error?, Int) in
            guard let base = bytes.baseAddress else { return (nil, 0) }
            var sent = 0
            while sent < bytes.count {
                if isClosed { return (ACPError.notRunning, sent) }
                let count = Darwin.write(descriptor, base + sent, bytes.count - sent)
                if count > 0 {
                    sent += count
                } else if count < 0, errno == EAGAIN || errno == EINTR {
                    // The pipe is full. Wait a moment for room, then look again
                    // at whether to carry on.
                    var room = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&room, 1, 200)
                } else {
                    // The reader has gone.
                    return (ACPError.notRunning, sent)
                }
            }
            return (nil, sent)
        }
    }
}

enum PipeReader {
    /// Reads until the pipe ends or `stopped` says to give up. It looks at
    /// `stopped` a few times a second, so a pipe kept open by something the
    /// agent left behind cannot hold the reading thread for ever.
    static func drain(_ handle: FileHandle, stopped: () -> Bool, into take: (UnsafeRawBufferPointer) -> Void) {
        let descriptor = handle.fileDescriptor
        let size = 65_536
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 1)
        defer { buffer.deallocate() }
        while !stopped() {
            var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let outcome = poll(&ready, 1, 250)
            if outcome == 0 { continue }
            if outcome < 0 {
                if errno == EINTR { continue }
                return
            }
            let count = Darwin.read(descriptor, buffer, size)
            if count > 0 {
                take(UnsafeRawBufferPointer(start: buffer, count: count))
            } else if count == 0 {
                return
            } else if errno != EINTR, errno != EAGAIN {
                return
            }
        }
    }
}

/// Collects what the agent writes and hands back whole lines.
struct LineBuffer {
    /// The longest single line that will be kept.
    let limit: Int
    private var bytes = Data()
    /// How much of the front of `bytes` is already known to hold no line end.
    /// A long line arrives in many pieces; each piece is looked through once.
    private var searched = 0

    init(limit: Int) {
        self.limit = limit
    }

    /// Adds what was read and returns the lines it completed. Returns nil when
    /// a line has run past the limit with no end in sight.
    mutating func take(_ more: UnsafeRawBufferPointer) -> [Data]? {
        bytes.append(contentsOf: more)
        var lines: [Data] = []
        var start = 0
        while let end = bytes[max(start, searched)...].firstIndex(of: 0x0A) {
            if end > start { lines.append(bytes.subdata(in: start..<end)) }
            start = end + 1
            searched = start
        }
        if start > 0 {
            bytes.removeSubrange(0..<start)
        }
        searched = bytes.count
        return bytes.count > limit ? nil : lines
    }
}
