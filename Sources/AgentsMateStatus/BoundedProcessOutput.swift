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
        var data = Data()
        while true {
            let chunk = (try? handle.read(upToCount: chunkSize)) ?? Data()
            if chunk.isEmpty { break }
            data.append(chunk)
            if data.count > limit {
                end(process)
                try? handle.close()
                process.waitUntilExit()
                return nil
            }
        }
        process.waitUntilExit()
        return data
    }

    /// Read `handle` to its end, keeping at most `limit` bytes, and calling
    /// `exceeded` once when there is more. Nothing past the limit is kept.
    public static func drain(_ handle: FileHandle, limit: Int, exceeded: () -> Void) -> Data {
        var data = Data()
        var over = false
        while true {
            let chunk = (try? handle.read(upToCount: chunkSize)) ?? Data()
            if chunk.isEmpty { break }
            if data.count + chunk.count > limit {
                if !over { over = true; exceeded() }
                data.append(chunk.prefix(max(0, limit - data.count)))
                break
            }
            data.append(chunk)
        }
        return data
    }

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
