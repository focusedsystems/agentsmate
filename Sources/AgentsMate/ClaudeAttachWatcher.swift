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

/// Ends the sessions screen Claude Code shows under `claude attach`, without polling and without starting a process, and
/// tells which session the pane attached.
///
/// When its session detaches (`/exit`, the left arrow), `claude attach` shows the sessions screen. Claude Code 2.1.337 does
/// that by running `claude agents` in the same process, through `exec`, so the process id stays and its command line becomes
/// `claude agents`; an older build started it as a child. The pane's own process is watched with a kernel process event for
/// forks, execs and exits, and so is every descendant it is seen to have, so a wrapper that starts `claude attach` several
/// levels down is covered as well as a login shell that becomes it through `exec`. On a fork or exec the command lines of the
/// process tree are read in this process; a forked child runs its program a moment later, so each is looked at again a few
/// times. A process with the word `agents` among its first four words is ended (with its own children). A pane that had a
/// `claude attach` in its tree and loses it that way is ended whole after a moment, since the person left the session. It
/// costs nothing while the pane idles.
final class ClaudeAttachWatcher: @unchecked Sendable {
    /// Seconds after a fork at which the process tree is read again.
    static let defaultDelays: [TimeInterval] = [0, 0.1, 0.3, 1, 3]
    /// How deep and how wide the tree is followed.
    static let maxDepth = 8
    static let maxProcesses = 64

    /// Whether a command line is the sessions screen: the word `agents` among its first four words.
    static func isSessionsScreen(_ arguments: [String]) -> Bool {
        let words = words(arguments)
        // `claude agents --json` prints the list and exits: what an attach line asks before it attaches, not the screen.
        return words.contains("agents") && !words.contains("--json")
    }

    /// The session id a command line attaches, when it is `claude attach <id>`: the word `attach` among the first four
    /// words, `claude` in the line, and a valid id after it. Nil for anything else, so a pane learns an id only from
    /// the process itself.
    static func attachedID(_ arguments: [String]) -> String? {
        let all = words(arguments, limit: 6)
        guard let index = all.prefix(4).firstIndex(of: "attach"), all.prefix(index).contains(where: { $0.contains("claude") }),
              all.indices.contains(index + 1), HostSessions.isValidAgentID(all[index + 1]) else { return nil }
        return all[index + 1]
    }

    private static func words(_ arguments: [String], limit: Int = 4) -> [String] {
        Array(arguments.joined(separator: " ").split(separator: " ", omittingEmptySubsequences: true).prefix(limit).map(String.init))
    }

    private let pid: pid_t
    private let delays: [TimeInterval]
    private let queue = DispatchQueue(label: "agentsmate.attach-watcher", qos: .utility)
    private var source: DispatchSourceProcess?
    private var tracked: [pid_t: DispatchSourceProcess] = [:]
    private var attachedIDs: Set<String> = []
    private var sawAttach = false
    private var stopped = false
    private let lock = NSLock()
    private let ended: (@Sendable (pid_t) -> Void)?
    private let attached: (@Sendable (String) -> Void)?

    /// Watches `pid` until it exits or ``stop()``. `ended` is told the pid of each screen it ended, and `attached` the id of
    /// each `claude attach` it saw in the tree, once.
    init(pid: pid_t, delays: [TimeInterval] = ClaudeAttachWatcher.defaultDelays, ended: (@Sendable (pid_t) -> Void)? = nil,
         attached: (@Sendable (String) -> Void)? = nil) {
        self.pid = pid
        self.delays = delays
        self.ended = ended
        self.attached = attached
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: [.fork, .exec, .exit], queue: queue)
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
        queue.async { [weak self] in
            guard let self else { return }
            for source in self.tracked.values { source.cancel() }
            self.tracked.removeAll()
        }
    }

    private func handle(_ data: DispatchSource.ProcessEvent) {
        if data.contains(.exit) { stop(); return }
        if data.contains(.fork) || data.contains(.exec) { scheduleChecks() }
    }

    private func scheduleChecks() {
        for delay in delays {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.check() }
        }
    }

    /// Every descendant of the pane's process, nearest first.
    private func tree() -> [pid_t] {
        var found: [pid_t] = []
        var level = [pid]
        for _ in 0..<Self.maxDepth {
            var next: [pid_t] = []
            for parent in level {
                for child in ProcessInspector.children(of: parent) where !found.contains(child) && found.count < Self.maxProcesses {
                    found.append(child)
                    next.append(child)
                }
            }
            if next.isEmpty { break }
            level = next
        }
        return found
    }

    private func track(_ child: pid_t) {
        guard tracked[child] == nil, isWatching else { return }
        let source = DispatchSource.makeProcessSource(identifier: child, eventMask: [.fork, .exec, .exit], queue: queue)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            if source.data.contains(.exit) {
                self.tracked.removeValue(forKey: child)
                source.cancel()
            }
            if source.data.contains(.fork) || source.data.contains(.exec) { self.scheduleChecks() }
        }
        tracked[child] = source
        source.activate()
    }

    private func check() {
        guard isWatching else { return }
        let descendants = tree()
        for process in [pid] + descendants {
            let arguments = ProcessInspector.arguments(of: process)
            if let id = Self.attachedID(arguments) {
                sawAttach = true
                if attachedIDs.insert(id).inserted { attached?(id) }
            }
            if Self.isSessionsScreen(arguments) { endScreen(process) }
        }
        for child in descendants { track(child) }
    }

    private func endScreen(_ process: pid_t) {
        for child in ProcessInspector.children(of: process) { kill(child, SIGTERM) }
        // Told before the signal, so the pane learns why its process ends before it sees it end.
        ended?(process)
        kill(process, SIGTERM)
        // A screen that ignores the signal is ended for good, if it is still the same one.
        queue.asyncAfter(deadline: .now() + 2) {
            if Self.isSessionsScreen(ProcessInspector.arguments(of: process)) { kill(process, SIGKILL) }
        }
        // The person left the session, so a wrapper that outlives its `claude attach` has nothing more to show.
        if process != pid, sawAttach {
            queue.asyncAfter(deadline: .now() + 1.5) { [pid] in
                guard !ProcessInspector.arguments(of: pid).isEmpty else { return }
                kill(pid, SIGHUP)
                kill(pid, SIGTERM)
            }
        }
    }
}
