import Foundation
import SwiftTerm

/// What an ``AgentProcess`` tells its owner.
public protocol AgentProcessDelegate: AnyObject {
    /// The child has exited. `exitCode` is the raw wait status.
    func processTerminated(_ source: AgentProcess, exitCode: Int32?)
    /// Output from the child, on the process's dispatch queue.
    func dataReceived(slice: ArraySlice<UInt8>)
    /// The window size to give the child's terminal.
    func getWindowSize() -> winsize
}

/// A child running in a pseudo-terminal, read through a dispatch channel.
///
/// This replaces SwiftTerm's `LocalProcess` (kept below 1.12), which can trap
/// ("Resurrection of an object") when a child exits as its terminal closes: its
/// end-of-file path runs on the read queue and its exit-source handler runs on
/// the main queue, and both read and clear the same unlocked `childMonitor`
/// property, so one retains the source while the other releases it. No outside
/// reference can close that window.
///
/// Here every field the two paths share lives behind one lock, and stopping is
/// idempotent: the exit source is taken out under the lock by exactly one
/// caller, which cancels it. The channel's read handler and the exit source's
/// handler each hold the process strongly, so nothing they touch can be freed
/// while either can still run; both are released when the channel delivers its
/// final read and when the source is cancelled.
public final class AgentProcess: @unchecked Sendable {
    private let readSize = 128 * 1024
    private let lock = NSLock()
    private var _running = false
    private var _childfd: Int32 = -1
    private var _shellPid: pid_t = 0
    private var _io: DispatchIO?
    private var _monitor: DispatchSourceProcess?
    private var _reaped = false

    public weak var delegate: AgentProcessDelegate?
    private let dispatchQueue: DispatchQueue
    private let readQueue = DispatchQueue(label: "agentsmate.process.read")

    /// `dispatchQueue` receives output and exit events; main by default.
    public init(delegate: AgentProcessDelegate, dispatchQueue: DispatchQueue? = nil) {
        self.delegate = delegate
        self.dispatchQueue = dispatchQueue ?? .main
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// The primary side of the child's terminal, or -1 once it is gone.
    public var childfd: Int32 { locked { _childfd } }
    /// The child's process id, or 0 before it starts.
    public var shellPid: pid_t { locked { _shellPid } }
    /// Whether the child is running and its terminal is open.
    public var running: Bool { locked { _running } }

    /// Writes to the child through the channel that owns the terminal, so a
    /// descriptor that has been closed is never written to.
    public func send(data: ArraySlice<UInt8>) {
        let io: DispatchIO? = locked { _running ? _io : nil }
        guard let io else { return }
        let bytes = data.withUnsafeBytes { DispatchData(bytes: $0) }
        io.write(offset: 0, data: bytes, queue: .global(qos: .userInitiated)) { _, _, _ in }
    }

    public func startProcess(executable: String = "/bin/bash", args: [String] = [], environment: [String]? = nil,
                             execName: String? = nil, currentDirectory: String? = nil) {
        if running { return }
        var size = delegate?.getWindowSize() ?? winsize()
        var argv = args
        argv.insert(execName ?? executable, at: 0)
        let env = environment ?? Terminal.getEnvironmentVariables(termName: "xterm-256color")
        guard let (pid, fd) = PseudoTerminalHelpers.fork(andExec: executable, args: argv, env: env,
                                                         currentDirectory: currentDirectory, desiredWindowSize: &size)
        else { return }

        let monitor = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: dispatchQueue)
        monitor.setEventHandler { [self] in processExited() }
        let io = DispatchIO(type: .stream, fileDescriptor: fd, queue: dispatchQueue, cleanupHandler: { _ in close(fd) })
        io.setLimit(lowWater: 1)
        io.setLimit(highWater: readSize)
        locked {
            _running = true
            _childfd = fd
            _shellPid = pid
            _reaped = false
            _io = io
            _monitor = monitor
        }
        monitor.activate()
        read(io)
    }

    private func read(_ io: DispatchIO) {
        io.read(offset: 0, length: readSize, queue: readQueue) { [self] done, data, error in
            received(io, done: done, data: data, error: error)
        }
    }

    /// A channel read delivers a request in pieces and ends it with `done`;
    /// the next request is made only then, so there is one read in flight.
    private func received(_ io: DispatchIO, done: Bool, data: DispatchData?, error: Int32) {
        if let data, data.count > 0 {
            var bytes = [UInt8](repeating: 0, count: data.count)
            bytes.withUnsafeMutableBufferPointer { _ = data.copyBytes(to: $0) }
            dispatchQueue.sync { delegate?.dataReceived(slice: bytes[...]) }
        }
        guard done else { return }
        let more = data.map { $0.count > 0 } ?? false
        if more, locked({ _io === io }) {
            read(io)
        } else {
            // End of file, an error or a closed channel: the terminal is gone.
            locked { if _io === io { _childfd = -1 } }
            childStopped()
        }
    }

    private func processExited() {
        let pid = shellPid
        var status: Int32 = 0
        if pid > 0, waitpid(pid, &status, WNOHANG) == pid { locked { _reaped = true } }
        delegate?.processTerminated(self, exitCode: status)
        childStopped()
    }

    /// Marks the child stopped and cancels its exit source. Whichever caller
    /// takes the source out cancels it; the rest find none.
    private func childStopped() {
        let monitor: DispatchSourceProcess? = locked {
            _running = false
            let taken = _monitor
            _monitor = nil
            return taken
        }
        monitor?.cancel()
    }

    /// Signals the child and marks it stopped. The channel is left open: closing
    /// it would hand a child that is still reading its terminal an end of file
    /// before the signal lands, and a program reading input can act on that. The
    /// read in flight ends when the child's end of the terminal closes, which
    /// releases the process, and the channel closes the descriptor when it is
    /// released.
    public func terminate() {
        let pid: pid_t = locked {
            _childfd = -1
            return _reaped ? 0 : _shellPid
        }
        if pid > 0 { kill(pid, SIGTERM) }
        childStopped()
    }
}
