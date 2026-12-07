import Foundation
import Darwin

/// Reading a process's children and command line in this process, so that watching a lane starts nothing.
enum ProcessInspector {
    /// The direct children of `pid`.
    static func children(of pid: pid_t) -> [pid_t] {
        guard pid > 0 else { return [] }
        var buffer = [pid_t](repeating: 0, count: 512)
        let bytes = proc_listchildpids(pid, &buffer, Int32(buffer.count * MemoryLayout<pid_t>.size))
        guard bytes > 0 else { return [] }
        // The call reports a count of pids on current systems and a byte count on older ones.
        let count = min(buffer.count, bytes <= Int32(buffer.count) ? Int(bytes) : Int(bytes) / MemoryLayout<pid_t>.size)
        return buffer.prefix(count).filter { $0 > 0 }
    }

    /// The argument vector of `pid`, from `KERN_PROCARGS2`. Empty when the process is gone or not ours.
    static func arguments(of pid: pid_t) -> [String] {
        guard pid > 0 else { return [] }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        var data = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &data, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        return parse(Array(data.prefix(size)))
    }

    /// `argc`, the executable path, padding NULs, then `argc` NUL-terminated arguments.
    static func parse(_ data: [UInt8]) -> [String] {
        guard data.count > 4 else { return [] }
        let argc = Int(data[0]) | Int(data[1]) << 8 | Int(data[2]) << 16 | Int(data[3]) << 24
        var index = 4
        while index < data.count, data[index] != 0 { index += 1 }
        while index < data.count, data[index] == 0 { index += 1 }
        var words: [String] = []
        var start = index
        while index < data.count, words.count < argc {
            if data[index] == 0 {
                words.append(String(decoding: data[start..<index], as: UTF8.self))
                start = index + 1
            }
            index += 1
        }
        return words
    }
}

/// Ends the sessions screen Claude Code relaunches under `claude attach`, without polling and without starting a process.
///
/// `claude attach` starts `claude agents` as a child when its session detaches, and waits for it. This watches the
/// terminal's own process (the login shell, which becomes `claude attach` through `exec`) with a kernel process event for
/// forks and exits, and on a fork reads the children's command lines in this process. A forked child runs its program a
/// moment later, so it is looked at again a few times. A child with the word `agents` among its first four words is ended
/// with its own children, which ends `claude attach` and so the pane's process. It costs nothing while the pane idles.
final class ClaudeAttachWatcher: @unchecked Sendable {
    /// Seconds after a fork at which the children are read again.
    static let defaultDelays: [TimeInterval] = [0, 0.1, 0.3, 1, 3]

    /// Whether a command line is the sessions screen: the word `agents` among its first four words.
    static func isSessionsScreen(_ arguments: [String]) -> Bool {
        let words = arguments.joined(separator: " ").split(separator: " ", omittingEmptySubsequences: true).prefix(4)
        return words.contains("agents")
    }

    private let pid: pid_t
    private let delays: [TimeInterval]
    private let queue = DispatchQueue(label: "agentsmate.attach-watcher", qos: .utility)
    private var source: DispatchSourceProcess?
    private var stopped = false
    private let lock = NSLock()
    private let ended: (@Sendable (pid_t) -> Void)?

    /// Watches `pid` until it exits or ``stop()``. `ended` is told the pid of each screen it ended.
    init(pid: pid_t, delays: [TimeInterval] = ClaudeAttachWatcher.defaultDelays, ended: (@Sendable (pid_t) -> Void)? = nil) {
        self.pid = pid
        self.delays = delays
        self.ended = ended
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: [.fork, .exit], queue: queue)
        source.setEventHandler { [weak self] in self?.handle(source.data) }
        self.source = source
        source.activate()
        // A fork that happened before the source was active gives no event.
        queue.async { [weak self] in self?.scheduleChecks() }
    }

    deinit { stop() }

    var isWatching: Bool { lock.withLock { !stopped } }

    func stop() {
        lock.lock()
        let current = source
        source = nil
        stopped = true
        lock.unlock()
        current?.cancel()
    }

    private func handle(_ data: DispatchSource.ProcessEvent) {
        if data.contains(.exit) { stop(); return }
        if data.contains(.fork) { scheduleChecks() }
    }

    private func scheduleChecks() {
        for delay in delays {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.check() }
        }
    }

    private func check() {
        guard isWatching else { return }
        for child in ProcessInspector.children(of: pid) where Self.isSessionsScreen(ProcessInspector.arguments(of: child)) {
            for grandchild in ProcessInspector.children(of: child) { kill(grandchild, SIGTERM) }
            kill(child, SIGTERM)
            ended?(child)
        }
    }
}
