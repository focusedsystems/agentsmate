import Foundation

/// Opening a lane because another Mac has it open must only ever attach to a
/// session that is already running, and never start, resume, respawn, wake or
/// fork one. This builds the one command that does that, from fixed text with
/// validated words, and says which kinds of session it is proven for.
///
/// Proven by experiment on a throwaway tmux server:
/// - `tmux attach-session -t =name` with no such session creates nothing and
///   exits 1, but a plain `tmux` first starts a server that reads the person's
///   configuration, and a configuration that creates sessions would create
///   one. `-f /dev/null` makes a server that has to be started read nothing;
///   a server already running ignores it.
/// - `tmux has-session -t =name` starts no server.
/// - A second client of a different size resizes the window for the first
///   (`window-size latest`). `-f ignore-size` on the attaching client does not.
///
/// Not proven: `claude attach <id>` on a stopped session starts it again
/// (`claude stop` documents that `claude attach <id>` opens it again), so a
/// check beforehand always leaves a gap, and that kind is never attached
/// automatically.
public enum AttachOnly {
    /// The kinds whose attach is proven never to start a session.
    public static let provenKinds: Set<String> = ["tmux"]

    public enum Sizing: Sendable {
        /// The attaching client's size is ignored, so another Mac's view of
        /// the window keeps its size. What an automatic attach uses.
        case ignoreSize
        /// The client counts toward the window's size, as a person's own
        /// attach does.
        case shared
    }

    public enum Plan: Equatable, Sendable {
        /// Run this line in a login shell; it attaches or ends having done nothing else.
        case attach(line: String)
        /// The kind is not proven attach-only: show the row, "Click to connect".
        case clickToConnect(reason: String)
        /// Nothing can be said safely (host or session unknown, mismatched, invalid).
        case refused(reason: String)
    }

    /// What a fresh look at one tmux session found: its name, the id tmux
    /// gave it (`$12`, never reused while that server runs) and when it was
    /// created. Attaching is by id, and only while all three still match.
    public struct TmuxIdentity: Equatable, Sendable {
        public var name: String
        public var id: String
        public var created: Int64
        public init?(name: String, id: String, created: Int64) {
            guard AttachOnly.isSafeWord(name), id.hasPrefix("$"), id.count > 1, id.count <= 12,
                  id.dropFirst().allSatisfy(\.isASCII), id.dropFirst().allSatisfy(\.isNumber), created > 0 else { return nil }
            self.name = name; self.id = id; self.created = created
        }
    }

    /// The command for a tmux session on `host`: here when `host` is one of
    /// `thisMac`'s names, else over ssh in batch mode.
    ///
    /// What the line does, in the host's shell:
    /// 1. asks the server (with `-f /dev/null`, so a server that has to be
    ///    started reads no configuration) for the name and creation time of
    ///    the session with that exact id, and goes on only if they match
    ///    `identity`;
    /// 2. attaches by that id, never by name, with the same `-f /dev/null`.
    ///
    /// If the session or server is gone at either step nothing is created:
    /// `display-message` and `attach-session` only name an existing session,
    /// and a server started for the question reads no configuration and
    /// exits with no session. The one gap is a server restarted in between
    /// that reuses the id and name within the same creation second.
    /// `socket` is for tests: the socket's name, passed as `-L`.
    public static func plan(kind: String, host: String, identity: TmuxIdentity?, thisMac: Set<String>,
                            tmux: String = "tmux", ssh: String = "/usr/bin/ssh", sizing: Sizing = .ignoreSize,
                            socket: String? = nil) -> Plan {
        guard provenKinds.contains(kind) else {
            return .clickToConnect(reason: "Attaching a \(kind) session can start it again, so it is not connected automatically.")
        }
        guard let identity else { return .clickToConnect(reason: "The session was not confirmed running on that host, so it was not connected.") }
        guard isSafeWord(host), isSafeProgram(tmux), isSafeProgram(ssh), socket.map(isSafeWord) ?? true else {
            return .refused(reason: "The host, program or socket is not one that can be used safely.")
        }
        let program = ShellQuote.quote(tmux) + " -f /dev/null" + (socket.map { " -L " + ShellQuote.quote($0) } ?? "")
        let target = ShellQuote.quote(identity.id)
        let expected = ShellQuote.quote("\(identity.name)|\(identity.created)")
        let flags = sizing == .ignoreSize ? " -f ignore-size" : ""
        let check = "[ \"$(\(program) display-message -p -t \(target) '#{session_name}|#{session_created}' 2>/dev/null)\" = \(expected) ]"
        let gone = "printf '%s\\n' 'The session is not running as before, so nothing was started.'; exit 1"
        let remote = "if \(check); then exec \(program) attach-session\(flags) -t \(target); else \(gone); fi"
        if thisMac.map({ $0.lowercased() }).contains(host.lowercased()) { return .attach(line: remote) }
        return .attach(line: "exec " + ShellQuote.quote(ssh) + " -t -o BatchMode=yes -o ConnectTimeout=5 -- "
                       + ShellQuote.quote(host) + " " + ShellQuote.quote(remote))
    }

    /// The read-only question that finds a tmux session's identity by exact
    /// name: one line, `id<TAB>created`, or nothing. Asked fresh, here or over
    /// ssh with the same quoting as the attach.
    public static func identityQuery(name: String, host: String, thisMac: Set<String>, tmux: String = "tmux",
                                     ssh: String = "/usr/bin/ssh", socket: String? = nil) -> (executable: String, arguments: [String])? {
        guard isSafeWord(name), isSafeWord(host), isSafeProgram(tmux), isSafeProgram(ssh), socket.map(isSafeWord) ?? true else { return nil }
        let base = ["-u", "-f", "/dev/null"] + (socket.map { ["-L", $0] } ?? [])
        let args = base + ["list-sessions", "-F", "#{session_name}\t#{session_id}\t#{session_created}"]
        if thisMac.map({ $0.lowercased() }).contains(host.lowercased()) { return (tmux, args) }
        let remote = ([ShellQuote.quote(tmux)] + args.map(ShellQuote.quote)).joined(separator: " ")
        return (ssh, ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "--", host, remote])
    }

    /// The identity of the session named exactly `name` in `list-sessions`
    /// output (`name<TAB>id<TAB>created` per line). Nil when none matches or
    /// more than one does.
    public static func identity(named name: String, in output: String) -> TmuxIdentity? {
        let found = output.split(separator: "\n").compactMap { line -> TmuxIdentity? in
            let f = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard f.count == 3, String(f[0]) == name, let created = Int64(f[2]) else { return nil }
            return TmuxIdentity(name: name, id: String(f[1]), created: created)
        }
        return found.count == 1 ? found[0] : nil
    }

    /// A host alias or session name: letters, digits, dot, underscore and
    /// dash, not starting with a dash or dot, at most 100 bytes.
    static func isSafeWord(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 100 && !s.hasPrefix("-") && !s.hasPrefix(".") && s.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2E || $0 == 0x5F || $0 == 0x2D
        }
    }

    static func isSafeProgram(_ path: String) -> Bool {
        !path.isEmpty && path.utf8.count <= 200 && path.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2F || $0 == 0x2E || $0 == 0x5F || $0 == 0x2D
        } && !path.hasPrefix("-")
    }
}

/// Whether a session is running on its host, asked just before attaching.
public enum SessionLiveness: Equatable, Sendable {
    /// Found, with the identity it had when asked.
    case live(AttachOnly.TmuxIdentity)
    case absent
    case unknown
}

public protocol SessionProbe: Sendable {
    /// Fresh, never cached: connect to the host's alias and ask its tmux for
    /// the session of that exact name. It proves that alias answered and holds
    /// one session of that name now; it does not prove where a person's
    /// terminal program runs, and it relies on `~/.ssh/config` mapping the
    /// alias to the intended Mac.
    func liveness(kind: String, host: String, session: String) async -> SessionLiveness
}

/// What one attach attempt came to.
public enum AttachResult: Equatable, Sendable {
    case attached
    /// The session ended between the check and the attach; nothing was started.
    case sessionGone
    case failed
}

public protocol AttachLauncher: Sendable {
    /// Run an attach-only `line` in the row's terminal.
    func launch(line: String, laneID: String) async -> AttachResult
}

/// Decides which rows to connect, in what order and when, without ever
/// connecting a row twice: the selected lane first, the rest in a stable
/// order, at most `limit` at once, a failed one again after a growing wait,
/// and one that is not running left alone.
public struct AttachScheduler: Sendable {
    public enum State: Equatable, Sendable {
        case waiting
        case connecting
        case connected
        case notRunning
        case retrying(attempts: Int, notBefore: Date)
        case gaveUp
    }

    public var limit: Int
    public var baseDelay: TimeInterval
    public var maximumAttempts: Int
    public private(set) var states: [String: State] = [:]
    private var order: [String] = []
    private var tries: [String: Int] = [:]

    public init(limit: Int = 2, baseDelay: TimeInterval = 5, maximumAttempts: Int = 3) {
        self.limit = limit; self.baseDelay = baseDelay; self.maximumAttempts = maximumAttempts
    }

    /// Add rows to connect (a row already known is not added again).
    public mutating func want(_ ids: [String], selected: String?) {
        for id in ids where states[id] == nil {
            states[id] = .waiting
            order.append(id)
        }
        if let selected, states[selected] == .waiting {
            order.removeAll { $0 == selected }
            order.insert(selected, at: 0)
        }
    }

    /// The rows to start now, marked connecting.
    public mutating func next(now: Date) -> [String] {
        var running = states.values.filter { $0 == .connecting }.count
        var out: [String] = []
        for id in order where running < limit {
            switch states[id] {
            case .waiting?: break
            case .retrying(_, let notBefore)? where now >= notBefore: break
            default: continue
            }
            states[id] = .connecting
            out.append(id)
            running += 1
        }
        return out
    }

    public mutating func finish(_ id: String, _ result: AttachResult, now: Date) {
        guard states[id] == .connecting else { return }
        switch result {
        case .attached: states[id] = .connected
        case .sessionGone: states[id] = .notRunning
        case .failed:
            let tried = (tries[id] ?? 0) + 1
            tries[id] = tried
            states[id] = tried >= maximumAttempts ? .gaveUp
                : .retrying(attempts: tried, notBefore: now.addingTimeInterval(baseDelay * pow(2, Double(tried - 1))))
        }
    }

    /// Rod closed a lane's view, or it left the set: it may be attached again later.
    public mutating func forget(_ id: String) {
        states.removeValue(forKey: id)
        order.removeAll { $0 == id }
        tries.removeValue(forKey: id)
    }
}

/// Connects the rows an ``AttachScheduler`` hands out: probes each one's
/// session fresh, and only a live one is attached.
public struct AttachRunner: Sendable {
    public var probe: any SessionProbe
    public var launcher: any AttachLauncher
    public init(probe: any SessionProbe, launcher: any AttachLauncher) {
        self.probe = probe; self.launcher = launcher
    }

    public struct Target: Sendable {
        public var laneID: String, kind: String, host: String, session: String
        /// The identity this lane's session had when last attached, if known.
        public var known: AttachOnly.TmuxIdentity?
        public init(laneID: String, kind: String, host: String, session: String, known: AttachOnly.TmuxIdentity? = nil) {
            self.laneID = laneID; self.kind = kind; self.host = host; self.session = session; self.known = known
        }
    }

    /// Probe, then attach. Anything but live is not attached; an unknown
    /// answer is a failure to retry, never a reason to start anything.
    public func connect(_ target: Target, thisMac: Set<String>) async -> AttachResult {
        guard AttachOnly.provenKinds.contains(target.kind) else { return .failed }
        switch await probe.liveness(kind: target.kind, host: target.host, session: target.session) {
        case .absent: return .sessionGone
        case .unknown: return .failed
        case .live(let identity):
            // A session the lane was last attached as must still be that one.
            if let known = target.known, known != identity { return .failed }
            guard case .attach(let line) = AttachOnly.plan(kind: target.kind, host: target.host, identity: identity, thisMac: thisMac) else { return .failed }
            return await launcher.launch(line: line, laneID: target.laneID)
        }
    }
}
