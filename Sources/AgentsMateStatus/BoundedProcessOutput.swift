import Foundation

/// Reading what a child process prints without ever holding more than a
/// limit plus one chunk, for output that comes from another Mac and is not
/// to be trusted with memory.
public enum BoundedProcessOutput {
    public static let chunkSize = 64 * 1024

    /// Read `pipe` to its end while `process` runs, at most `limit` bytes.
    /// Past the limit the child this code started is ended (SIGTERM, then
    /// SIGKILL if it is still running two seconds later, that exact child
    /// and no other), the pipe is closed and nil is returned: no partial
    /// answer. A child still running after `timeout` seconds is ended the
    /// same way, and what it printed so far is returned. Call after
    /// `process.run()`, off the main thread.
    public static func read(_ process: Process, from pipe: Pipe, limit: Int, timeout: TimeInterval) -> Data? {
        let handle = pipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { end(process) }
        var over = false
        let data = drain(handle, limit: limit, process: process, deadline: Date().addingTimeInterval(timeout + 3)) {
            over = true
            end(process)
        }
        process.waitUntilExit()
        return over ? nil : data
    }

    /// Read `handle` to its end, keeping at most `limit` bytes, and calling
    /// `exceeded` once when there is more. Nothing past the limit is kept.
    ///
    /// With a `process`, reading also stops a moment after that process has exited, and with a `deadline`, once it has
    /// passed, even when no end of file came. Another process can hold the pipe's write end open for hours (a terminal
    /// started while the pipe was open inherits it), and a read that waits for end of file then never returns.
    public static func drain(_ handle: FileHandle, limit: Int, process: Process? = nil, deadline: Date? = nil,
                             exceeded: () -> Void) -> Data {
        var data = Data()
        var over = false
        let fd = handle.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var exitedAt: Date?
        while true {
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, 200)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 {
                let now = Date()
                if let deadline, now >= deadline { break }
                if let process, !process.isRunning {
                    if let exitedAt, now.timeIntervalSince(exitedAt) >= exitGrace { break }
                    if exitedAt == nil { exitedAt = now }
                }
                continue
            }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, chunkSize) }
            if count < 0, errno == EINTR || errno == EAGAIN { continue }
            if count <= 0 { break }
            let chunk = Data(buffer[0..<count])
            if data.count + chunk.count > limit {
                if !over { over = true; exceeded() }
                data.append(chunk.prefix(max(0, limit - data.count)))
                break
            }
            data.append(chunk)
        }
        return data
    }

    /// How long reading goes on after the process has exited, for what it printed last.
    static let exitGrace: TimeInterval = 1

    /// Ask the child to end, and make sure it does: SIGKILL to the same
    /// `Process` if it is still running two seconds later.
    public static func end(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
}
