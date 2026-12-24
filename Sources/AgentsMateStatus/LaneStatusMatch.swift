import Foundation

/// How an app finds the record that belongs to one of its lanes.
public enum LaneStatusMatch: Hashable, Sendable {
    /// The record whose tmux session has this name.
    case lane(String)
    /// The newest lane record started in this folder, optionally by one agent.
    case directory(String, agent: String?)
    /// The record of one agent session, by its id or the start of it.
    case session(String)
    /// The first of these that finds a record.
    case firstOf([LaneStatusMatch])
    /// The lane reports no status (a plain shell, say).
    case none

    /// Whether the match names one session (a tmux name or an agent session id) and not a folder or nothing, so a
    /// record it finds belongs to that session and no other.
    public var isExact: Bool {
        switch self {
        case .lane, .session: true
        case .firstOf(let matches): !matches.isEmpty && matches.allSatisfy(\.isExact)
        case .directory, .none: false
        }
    }

    /// The newest record in `records` that belongs to this lane. Records
    /// outside any tmux session match only by name, so a conversation
    /// someone runs by hand in the same folder never colours a lane.
    public func find(in records: [LaneStatus]) -> LaneStatus? {
        switch self {
        case .none:
            return nil
        case .session(let id):
            guard !id.isEmpty else { return nil }
            return records.filter { ($0.sessionID.map { $0 == id || $0.hasPrefix(id) } ?? false) || $0.agentID == id }
                .laneStatusPick()
        case .firstOf(let matches):
            for match in matches { if let found = match.find(in: records) { return found } }
            return nil
        case .lane(let name):
            return records.filter { $0.lane == name }.laneStatusPick()
        case .directory(let path, let agent):
            let want = Self.normalize(path)
            return records.filter { record in
                guard record.lane != nil, let dir = record.directory else { return false }
                if let agent, record.agent != agent { return false }
                return Self.normalize(dir) == want
            }.laneStatusPick()
        }
    }

    public static func normalizedPath(_ path: String) -> String { normalize(path) }

    static func normalize(_ path: String) -> String { ResolvedPaths.shared.path(for: path, resolve: resolve) }

    private static func resolve(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        var out = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL.path
        while out.count > 1, out.hasSuffix("/") { out.removeLast() }
        return out
    }
}

extension Array where Element == LaneStatus {
    /// One lane's status from every record that matched it. A poll is stamped
    /// now, so the newest record would always be the poll; instead a poll that
    /// says the agent is working wins, and otherwise an event that says why it
    /// stopped (a permission prompt, a question, a finished turn) is kept over
    /// the poll's plain "idle".
    func laneStatusPick() -> LaneStatus? {
        let newest = { (a: LaneStatus, b: LaneStatus) in a.updatedAt < b.updatedAt }
        let polled = filter(\.isPolled).max(by: newest)
        let event = filter { !$0.isPolled }.max(by: newest)
        guard let polled else { return event }
        guard let event else { return polled }
        if polled.state == .running { return polled }
        if event.state.wantsAttention { return event }
        return polled
    }
}

extension LaneStatus {
    /// The lane name a wrapper gives an agent's status when it keys the lane by the app's own lane id
    /// (`$AGENTSMATE_LANE`) rather than by its tmux session: `al-` and the id. A record under it belongs to
    /// that row and no other, whatever its tmux session is called.
    public static func appLaneKey(_ laneID: String) -> String { "al-" + laneID }
}

/// Whether a Codex `notify` comes from a Codex run started inside another Codex (a `codex exec` a lane's
/// agent ran as a tool). Such a run inherits the lane's environment, so it would report under the lane's
/// name with its own thread id and overwrite the record of the lane's own conversation.
public enum NestedCodexRun {
    /// One process above the notifying one: its program name and its parent.
    public struct Process: Equatable, Sendable {
        public var pid: Int32
        public var parent: Int32
        public var name: String
        public init(pid: Int32, parent: Int32, name: String) { self.pid = pid; self.parent = parent; self.name = name }
    }

    /// Whether two Codex processes are above the notify program: the one that ran it (directly, or through a
    /// notify wrapper of its own) and another that started that one. `notifier` is the notify program's parent;
    /// `lookup` reads a process by pid. A chain that cannot be read is not nested.
    public static func isNested(notifier: Int32, lookup: (Int32) -> Process?, limit: Int = 64) -> Bool {
        var pid = notifier
        var seen: Set<Int32> = []
        var codexes = 0
        for _ in 0..<limit {
            guard pid > 1, seen.insert(pid).inserted, let process = lookup(pid) else { return false }
            if isCodex(process.name) {
                codexes += 1
                if codexes == 2 { return true }
            }
            pid = process.parent
        }
        return false
    }

    /// Whether the Codex that ran the notify program is an app server: Codex's shared background daemon, or another
    /// app's. It holds the chats of many lanes but has the environment of whichever lane started it, so the lane
    /// named there says nothing about the chat. Only the Codex nearest the notify program counts: a `codex exec`
    /// that a chat in the daemon ran as a tool is a nested run, not the daemon.
    public static func isFromAppServer(notifier: Int32, lookup: (Int32) -> Process?, arguments: (Int32) -> [String],
                                       limit: Int = 64) -> Bool {
        var pid = notifier
        var seen: Set<Int32> = []
        for _ in 0..<limit {
            guard pid > 1, seen.insert(pid).inserted, let process = lookup(pid) else { return false }
            if isCodex(process.name) { return arguments(pid).dropFirst().first { !$0.hasPrefix("-") } == "app-server" }
            pid = process.parent
        }
        return false
    }

    /// A Codex program by its process name, as the kernel keeps it (cut to 16 characters).
    static func isCodex(_ name: String) -> Bool {
        let base = (name as NSString).lastPathComponent.lowercased()
        return base == "codex" || base == "codex-exec"
    }

    #if canImport(Darwin)
    /// This Mac's process table, one process at a time.
    public static func systemProcess(_ pid: Int32) -> Process? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let name = withUnsafeBytes(of: info.kp_proc.p_comm) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return Process(pid: pid, parent: info.kp_eproc.e_ppid, name: name)
    }

    /// The argument vector of one of this user's processes, program first. Empty when it cannot be read.
    public static func systemArguments(_ pid: Int32) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        let count = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        // The count, the executable's path, padding, then the arguments, each ended by a zero byte.
        var rest = buffer[MemoryLayout<Int32>.size..<size]
        rest = rest.drop { $0 != 0 }.drop { $0 == 0 }
        return rest.split(separator: 0, maxSplits: max(count, 0), omittingEmptySubsequences: false).prefix(max(count, 0))
            .map { String(decoding: $0, as: UTF8.self) }
    }
    #endif
}
