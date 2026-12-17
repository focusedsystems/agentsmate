import Foundation

/// Names, ids and lines that come from tmux, from ssh output or from the hub file are compared and cut by their UTF-8
/// bytes, never as Swift Strings: String equality treats canonically equivalent text as equal (a Kelvin sign and a K, a
/// precomposed accent and a decomposed one), and a Character split can join a newline or a tab to a following mark.
enum OpenLaneBytes {
    static func equal(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

    /// `bytes` cut at every `separator` byte; empty pieces are kept only when asked.
    static func split(_ bytes: [UInt8], on separator: UInt8, keepingEmpty: Bool) -> [[UInt8]] {
        var pieces: [[UInt8]] = [], current: [UInt8] = []
        for b in bytes {
            if b == separator { if keepingEmpty || !current.isEmpty { pieces.append(current) }; current = [] } else { current.append(b) }
        }
        if keepingEmpty || !current.isEmpty { pieces.append(current) }
        return pieces
    }

    static func text(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }
}

/// Everything this feature puts in a shell line or an ssh command goes through here. A value is checked against an explicit
/// ASCII allow-list for its kind, scalar by scalar, and quoted scalar by scalar; each line is then checked as a whole
/// before it is used (printable ASCII and tabs only), and a line that does not pass is not used.
enum OpenLaneShell {
    /// `s` in single quotes, each apostrophe closed, escaped and reopened.
    static func quote(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        out.append("'")
        for scalar in s.unicodeScalars {
            if scalar == "'" { out.append(contentsOf: "'\\''".unicodeScalars) } else { out.append(scalar) }
        }
        out.append("'")
        return String(out)
    }

    /// Whether every scalar is printable ASCII, or a tab.
    static func isPrintableASCII(_ s: String) -> Bool {
        s.unicodeScalars.allSatisfy { ($0.value >= 0x20 && $0.value <= 0x7E) || $0.value == 0x09 }
    }

    /// Whether every scalar is a digit 0-9: a tmux id's number, an epoch's digits.
    static func isASCIIDigits(_ s: Substring) -> Bool { !s.isEmpty && s.unicodeScalars.allSatisfy { $0.value >= 0x30 && $0.value <= 0x39 } }
    static func isHex(_ s: String) -> Bool {
        s.unicodeScalars.allSatisfy { ($0.value >= 0x30 && $0.value <= 0x39) || ($0.value >= 0x61 && $0.value <= 0x66) || ($0.value >= 0x41 && $0.value <= 0x46) }
    }
    /// `$` and digits, at most 12 scalars: a tmux session id.
    static func isSessionID(_ s: String) -> Bool {
        let scalars = Array(s.unicodeScalars)
        return scalars.count > 1 && scalars.count <= 12 && scalars[0] == "$" && isASCIIDigits(Substring(String(String.UnicodeScalarView(scalars.dropFirst()))))
    }
}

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
    /// The tmux versions the attach line was tested on (every condition in it
    /// made the whole test fail, and the failure status reached the caller). Another
    /// version is not connected automatically. The version checked is the
    /// server's: 3.8a was also tested as a client of a 3.8 server, which is
    /// what runs after an upgrade until the old server ends.
    public static let testedTmuxVersions: [String] = ["3.8", "3.8a"]

    static func isSafeVersion(_ v: String) -> Bool {
        !v.isEmpty && v.utf8.count <= 16 && v.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2E }
    }

    /// `#{&&:a,b}` nested in twos: a tmux that read `&&` as taking two
    /// operands would otherwise ignore the third.
    static func all(_ conditions: [String]) -> String {
        conditions.dropFirst().reduce(conditions[0]) { "#{&&:\($0),\($1)}" }
    }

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
    /// gave it (`$12`, never reused while that server runs), when it was
    /// created, which server holds it (process id, start time and socket,
    /// all of which change when the server restarts) and how many clients
    /// were attached. Attaching is by id, and only while all of it matches.
    public struct TmuxIdentity: Equatable, Sendable {
        /// The window's size when asked, to size the terminal before an attach. Not part of what must match.
        public var columns: Int?
        public var rows: Int?
        /// This session's identity as the board records it.
        public var record: OpenLaneBoard.SessionRecord? {
            OpenLaneBoard.SessionRecord(id: id, created: created, serverPID: serverPID, serverStart: serverStart, columns: columns, rows: rows)
        }

        public static func == (a: TmuxIdentity, b: TmuxIdentity) -> Bool {
            OpenLaneBytes.equal(a.name, b.name) && OpenLaneBytes.equal(a.id, b.id) && a.created == b.created && a.serverPID == b.serverPID
                && a.serverStart == b.serverStart && OpenLaneBytes.equal(a.socket, b.socket) && OpenLaneBytes.equal(a.version, b.version)
        }
        public var name: String
        public var id: String
        public var created: Int64
        public var serverPID: Int64
        public var serverStart: Int64
        public var socket: String
        public var attached: Int
        /// The tmux version, which must be one this was tested against.
        public var version: String
        public init?(name: String, id: String, created: Int64, serverPID: Int64 = 1, serverStart: Int64 = 1,
                     socket: String = "/tmp/tmux/default", attached: Int = 1, version: String = AttachOnly.testedTmuxVersions.first!,
                     columns: Int? = nil, rows: Int? = nil) {
            guard AttachOnly.isSafeWord(name), OpenLaneShell.isSessionID(id), created > 0,
                  serverPID > 0, serverStart > 0, attached >= 0, AttachOnly.isSafePath(socket),
                  AttachOnly.isSafeVersion(version) else { return nil }
            self.name = name; self.id = id; self.created = created
            self.serverPID = serverPID; self.serverStart = serverStart; self.socket = socket; self.attached = attached; self.version = version
            self.columns = columns; self.rows = rows
        }
    }

    /// The command for a tmux session on `host`: here when `host` is one of
    /// `thisMac`'s names, else over ssh in batch mode.
    ///
    /// For another Mac the line first checks that the machine's own record
    /// (`~/.config/agent-hosts/self`) names the alias it was reached by, so an
    /// alias that `~/.ssh/config` points at the wrong Mac is refused. That is
    /// a claim the machine makes about itself, and ssh's host key check is what
    /// ties the alias to that machine; it is not a proof of either.
    ///
    /// The attach is one tmux command: `if-shell` tests, inside the server and
    /// in the same step as the attach, that the session with that exact id
    /// has the name and creation time seen, that the server is the one seen
    /// (process id, start time and socket) and that a client is attached
    /// already. If any of it differs, or the session or server is gone,
    /// nothing is attached and nothing is created: the server (started with
    /// `-f /dev/null` if it had to be) reads no configuration, and no command
    /// here creates a session. A session nobody has attached is not connected
    /// automatically, because the first client sizes its window.
    /// `socket` is for tests: the socket's name, passed as `-L`.
    public static func plan(kind: String, host: String, identity: TmuxIdentity?, thisMac: Set<String>, registryNames: Set<String> = [],
                            tmux: String = TmuxBinary.local, remoteTmux: String = TmuxBinary.remote, ssh: String = "/usr/bin/ssh",
                            sizing: Sizing = .ignoreSize, socket: String? = nil,
                            recorded: OpenLaneBoard.SessionRecord? = nil, clientToken: String? = nil) -> Plan {
        guard provenKinds.contains(kind) else {
            return .clickToConnect(reason: "Attaching a \(kind) session can start it again, so it is not connected automatically.")
        }
        guard let identity else { return .clickToConnect(reason: "The session was not confirmed running on that host, so it was not connected.") }
        // Every automatic attach, with a client or without one, connects only the very session this app recorded when the
        // person had the lane open: its id, creation time, and the server's pid and start must all still match. A name
        // alone can be another session that took it; no record, or any difference, is a click.
        guard matches(recorded, identity) else {
            return .clickToConnect(reason: "This is not the session recorded for this lane (or none was recorded), so it is not connected.")
        }
        guard isSafeWord(host), isSafeProgram(tmux), isSafeProgram(remoteTmux), isSafeProgram(ssh), socket.map(isSafeWord) ?? true,
              clientToken.map(isSafeWord) ?? true else {
            return .refused(reason: "The host, program or socket is not one that can be used safely.")
        }
        let isLocal = isThisMac(host, thisMac, registryNames: registryNames)
        // A remote shell's PATH is not the login shell's, so the program there is an absolute path.
        let program = OpenLaneShell.quote(isLocal ? tmux : remoteTmux) + " -f /dev/null" + (socket.map { " -L " + OpenLaneShell.quote($0) } ?? "")
        let id = identity.id
        let flags = sizing == .ignoreSize ? " -f ignore-size" : ""
        guard testedTmuxVersions.contains(identity.version) else {
            return .clickToConnect(reason: "This tmux version has not been tested for connecting automatically.")
        }
        let condition = all([
            "#{==:#{session_name},\(identity.name)}", "#{==:#{session_created},\(identity.created)}",
            "#{==:#{pid},\(identity.serverPID)}", "#{==:#{start_time},\(identity.serverStart)}",
            "#{==:#{socket_path},\(identity.socket)}", "#{==:#{version},\(identity.version)}",
        ])
        let attach = "attach-session -E\(flags) -t '\(id)'"
        let gone = "printf '%s\\n' 'The session is not running as before, so nothing was started.'"
        // The client's terminal, where tmux runs, is written down so a later ``releaseSize`` can find this one client.
        let remember = clientToken.map { "mkdir -p \"$HOME/\(clientDirectory)\" && tty > \"$HOME/\(clientDirectory)/\($0)\" 2>/dev/null; " } ?? ""
        let run = "\(remember)\(program) if-shell -F -t \(OpenLaneShell.quote(id)) \(OpenLaneShell.quote(condition)) \(OpenLaneShell.quote(attach)) "
            + OpenLaneShell.quote("run-shell 'exit 3'") + "; rc=$?; if [ $rc -ne 0 ]; then \(gone); fi; exit $rc"
        func checked(_ line: String) -> Plan {
            OpenLaneShell.isPrintableASCII(line) ? .attach(line: line) : .refused(reason: "The line holds a character outside the allowed set, so it was not used.")
        }
        if isLocal { return checked(run) }
        let me = OpenLaneShell.quote(host)
        let remote = "if [ \"$(cat \"$HOME/.config/agent-hosts/self\" 2>/dev/null)\" = \(me) ]; then \(run); "
            + "else printf '%s\\n' 'This is not the Mac the alias is meant for, so nothing was started.'; exit 1; fi"
        return checked("exec " + OpenLaneShell.quote(ssh) + " -t " + AutomaticSSH.options.map(OpenLaneShell.quote).joined(separator: " ")
                       + " -- " + OpenLaneShell.quote(host) + " " + OpenLaneShell.quote(remote))
    }

    /// Where, under the home directory of the Mac that runs tmux, an attach with a `clientToken` writes its terminal.
    static let clientDirectory = ".cache/agentsmate/clients"

    /// A word for one lane's client that is safe in a file name and a shell line.
    public static func clientToken(laneID: String) -> String {
        let mapped = String(String.UnicodeScalarView(laneID.unicodeScalars.prefix(80).map {
            ($0.value >= 0x30 && $0.value <= 0x39) || ($0.value >= 0x41 && $0.value <= 0x5A) || ($0.value >= 0x61 && $0.value <= 0x7A) || $0 == "-" ? $0 : "_"
        }))
        return "lane-" + mapped
    }

    /// The command that makes an automatic attach count toward the window's size, for the person who is now looking at it.
    ///
    /// An automatic attach is an `ignore-size` client, so that a view nobody is looking at cannot resize another Mac's
    /// window. Such a client never sizes the window, even once the person selects the row: with `window-size latest` the
    /// window stays at whatever the other client made it (often about 100 by 30) and tmux draws that in a corner of a
    /// much larger pane until something else resizes it. `refresh-client -f '!ignore-size'` on that one client makes it
    /// count at once. Measured on tmux 3.8 and 3.8a: the window goes from the other client's size to this client's size.
    ///
    /// It only ever clears the flag, and only on the client whose terminal the attach wrote down and that still has the
    /// flag, so a terminal number that was reused by another client is left alone.
    public static func releaseSize(clientToken: String, host: String, thisMac: Set<String>, registryNames: Set<String> = [],
                                   tmux: String = TmuxBinary.local, remoteTmux: String = TmuxBinary.remote,
                                   ssh: String = "/usr/bin/ssh", socket: String? = nil) -> (executable: String, arguments: [String])? {
        guard isSafeWord(clientToken), isSafeWord(host), isSafeProgram(tmux), isSafeProgram(remoteTmux), isSafeProgram(ssh),
              socket.map(isSafeWord) ?? true else { return nil }
        func script(_ program: String) -> String {
            let t = OpenLaneShell.quote(program) + " -f /dev/null" + (socket.map { " -L " + OpenLaneShell.quote($0) } ?? "")
            return "t=$(cat \"$HOME/\(clientDirectory)/\(clientToken)\" 2>/dev/null) || exit 0; [ -n \"$t\" ] || exit 0; "
                + "case \"$(\(t) list-clients -F '#{client_tty} #{client_flags}' 2>/dev/null | grep -F \"$t \")\" in "
                + "*ignore-size*) \(t) refresh-client -t \"$t\" -f '!ignore-size';; esac"
        }
        if isThisMac(host, thisMac, registryNames: registryNames) { return ("/bin/sh", ["-c", script(tmux)]) }
        let remote = script(remoteTmux)
        guard OpenLaneShell.isPrintableASCII(remote) else { return nil }
        return (ssh, AutomaticSSH.options + ["--", host, remote])
    }

    /// The read-only question that finds a tmux session's identity by exact
    /// name: one line of fields, or nothing. Asked fresh, here or over ssh
    /// with the same quoting as the attach. `-u` is only for this query: it
    /// makes tmux print the tab between fields, and the attach does not use it.
    public static func identityQuery(name: String, host: String, thisMac: Set<String>, registryNames: Set<String> = [], tmux: String = TmuxBinary.local,
                                     remoteTmux: String = TmuxBinary.remote, ssh: String = "/usr/bin/ssh",
                                     socket: String? = nil) -> (executable: String, arguments: [String])? {
        guard isSafeWord(name), isSafeWord(host), isSafeProgram(tmux), isSafeProgram(remoteTmux), isSafeProgram(ssh),
              socket.map(isSafeWord) ?? true else { return nil }
        let base = ["-u", "-f", "/dev/null"] + (socket.map { ["-L", $0] } ?? [])
        let args = base + ["list-sessions", "-F", queryFormat]
        if isThisMac(host, thisMac, registryNames: registryNames) { return (tmux, args) }
        let remote = ([OpenLaneShell.quote(remoteTmux)] + args.map(OpenLaneShell.quote)).joined(separator: " ")
        guard OpenLaneShell.isPrintableASCII(remote) else { return nil }
        return (ssh, AutomaticSSH.options + ["--", host, remote])
    }

    static let queryFormat = "#{session_name}\t#{session_id}\t#{session_created}\t#{pid}\t#{start_time}\t#{socket_path}\t#{session_attached}\t#{version}\t#{window_width}\t#{window_height}"

    /// The identity of the session named exactly `name` in `list-sessions`
    /// output. Nil when none matches or more than one does.
    public static func identity(named name: String, in output: String) -> TmuxIdentity? {
        let wanted = Array(name.utf8)
        let found = OpenLaneBytes.split(Array(output.utf8), on: 0x0A, keepingEmpty: false).compactMap { line -> TmuxIdentity? in
            let f = OpenLaneBytes.split(line, on: 0x09, keepingEmpty: true)
            guard f.count == 10, f[0] == wanted, let created = Int64(OpenLaneBytes.text(f[2])), let pid = Int64(OpenLaneBytes.text(f[3])),
                  let start = Int64(OpenLaneBytes.text(f[4])), let attached = Int(OpenLaneBytes.text(f[6])) else { return nil }
            return TmuxIdentity(name: name, id: OpenLaneBytes.text(f[1]), created: created, serverPID: pid, serverStart: start,
                                socket: OpenLaneBytes.text(f[5]), attached: attached, version: OpenLaneBytes.text(f[7]),
                                columns: OpenLaneBoard.SessionRecord.dimension(Int(OpenLaneBytes.text(f[8]))),
                                rows: OpenLaneBoard.SessionRecord.dimension(Int(OpenLaneBytes.text(f[9]))))
        }
        return found.count == 1 ? found[0] : nil
    }

    /// The lines of `list-sessions` output whose first field is exactly `name`, byte for byte.
    static func lines(named name: String, in output: String) -> [String] {
        let wanted = Array(name.utf8)
        return OpenLaneBytes.split(Array(output.utf8), on: 0x0A, keepingEmpty: false).filter {
            OpenLaneBytes.split($0, on: 0x09, keepingEmpty: true).first == wanted
        }.map(OpenLaneBytes.text)
    }

    /// Whether the session found is the very one recorded for the lane: id, creation time, and the server's pid and start.
    static func matches(_ recorded: OpenLaneBoard.SessionRecord?, _ identity: TmuxIdentity) -> Bool {
        guard let r = recorded else { return false }
        return OpenLaneBytes.equal(r.id, identity.id) && r.created == identity.created && r.serverPID == identity.serverPID && r.serverStart == identity.serverStart
    }

    /// The window's size to give the terminal before an attach, from what was recorded or just seen.
    public static func windowSize(identity: TmuxIdentity, recorded: OpenLaneBoard.SessionRecord?) -> (columns: Int, rows: Int)? {
        // Both are read again here: the properties are mutable, and a value out of range is no size, not a guess.
        guard let c = OpenLaneBoard.SessionRecord.dimension(identity.columns ?? recorded?.columns),
              let r = OpenLaneBoard.SessionRecord.dimension(identity.rows ?? recorded?.rows) else { return nil }
        return (c, r + 1)
    }

    static func isSafePath(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 200 && s.hasPrefix("/") && s.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2F || $0 == 0x2E || $0 == 0x5F || $0 == 0x2D
        }
    }

    /// A host alias or session name: letters, digits, dot, underscore and
    /// dash, not starting with a dash or dot, at most 100 bytes.
    static func isSafeWord(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 100 && !s.hasPrefix("-") && !s.hasPrefix(".") && s.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2E || $0 == 0x5F || $0 == 0x2D
        }
    }

    /// A command name or path for the Claude attach, which runs in the person's login shell and is found there. Unlike tmux
    /// it is not probed by a process with another PATH, and it is off in this chain, so a bare name is allowed here only.
    static func isSafeCommandName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 200 && !name.hasPrefix("-") && name.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2F || $0 == 0x2E || $0 == 0x5F || $0 == 0x2D
        }
    }

    /// Whether `host` names this Mac, by the app's one rule (`AgentHosts.namesThisMac`): this Mac's own names exactly, and
    /// the registry's name for it also under `.local` or a tailnet. The registry's names are passed in by the store, which has the registry already; nothing is read here.
    static func isThisMac(_ host: String, _ thisMac: Set<String>, registryNames: Set<String> = []) -> Bool {
        AgentHosts.namesThisMac(host, names: thisMac, registryNames: registryNames)
    }

    /// An absolute path only, and only characters that need no quoting. A bare name would be looked up in whatever PATH
    /// the process has, which is not the PATH the other half of an attach uses.
    static func isSafeProgram(_ path: String) -> Bool {
        path.hasPrefix("/") && path.utf8.count > 1 && path.utf8.count <= 200 && path.utf8.allSatisfy {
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

/// What one question to the hub answered: the session's identity and the hub's board, from one reply.
public struct CombinedAnswer: Sendable {
    public var liveness: SessionLiveness
    public var board: OpenLaneBoard
    public init(liveness: SessionLiveness, board: OpenLaneBoard) { self.liveness = liveness; self.board = board }
}

public protocol SessionProbe: Sendable {
    /// Fresh, never cached: connect to the host's alias and ask its tmux for
    /// the session of that exact name. It proves that alias answered and holds
    /// one session of that name now; it does not prove where a person's
    /// terminal program runs, and it relies on `~/.ssh/config` mapping the
    /// alias to the intended Mac.
    func liveness(kind: String, host: String, session: String) async -> SessionLiveness
    /// The same question and a fresh read of the hub's board in one bounded reply, when the session's host is
    /// the hub. Nil when this probe cannot, or the reply was missing, partial or malformed: the caller then
    /// asks the two separately, or does not attach.
    func livenessAndBoard(kind: String, host: String, session: String) async -> CombinedAnswer?
}

public extension SessionProbe {
    func livenessAndBoard(kind: String, host: String, session: String) async -> CombinedAnswer? { nil }
}

/// What one attach attempt came to.
public enum AttachResult: Equatable, Sendable {
    case attached
    /// The session ended between the check and the attach; nothing was started.
    case sessionGone
    /// Authorisation was lost before the line ran; nothing was launched.
    case cancelled
    case failed
}

public protocol AttachLauncher: Sendable {
    /// Run an attach-only `line` in the row's terminal.
    func launch(line: String, laneID: String) async -> AttachResult
}

/// One attempt to connect one row. The token is unique, so a result that
/// arrives late for an attempt that was cancelled or replaced is ignored.
public struct AttachAttempt: Hashable, Sendable {
    public var id: String
    public var token: UInt64
}

/// Decides which rows to connect, in what order and when, without ever
/// connecting a row twice: the selected lane first, the rest in a stable
/// order, at most `limit` at once, a failed one again after a growing wait,
/// and one that is not running left alone. Each start has its own token; only
/// the current token's result changes anything, and it frees its slot once.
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
    private var current: [String: UInt64] = [:]
    private var counter: UInt64 = 0

    public init(limit: Int = 2, baseDelay: TimeInterval = 5, maximumAttempts: Int = 3) {
        self.limit = limit; self.baseDelay = baseDelay; self.maximumAttempts = maximumAttempts
    }

    public var connectingCount: Int { states.values.filter { $0 == .connecting }.count }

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

    /// The rows to start now, marked connecting, each with a new token.
    public mutating func next(now: Date) -> [AttachAttempt] {
        var running = connectingCount
        var out: [AttachAttempt] = []
        for id in order where running < limit {
            switch states[id] {
            case .waiting?: break
            case .retrying(_, let notBefore)? where now >= notBefore: break
            default: continue
            }
            counter &+= 1
            current[id] = counter
            states[id] = .connecting
            out.append(AttachAttempt(id: id, token: counter))
            running += 1
        }
        return out
    }

    public func isCurrent(_ attempt: AttachAttempt) -> Bool {
        states[attempt.id] == .connecting && current[attempt.id] == attempt.token
    }

    /// The result of an attempt. Ignored unless it is the row's current attempt.
    public mutating func finish(_ attempt: AttachAttempt, _ result: AttachResult, now: Date) {
        guard isCurrent(attempt) else { return }
        current.removeValue(forKey: attempt.id)
        switch result {
        case .attached: states[attempt.id] = .connected
        case .sessionGone: states[attempt.id] = .notRunning
        case .cancelled: states[attempt.id] = .waiting
        case .failed:
            let tried = (tries[attempt.id] ?? 0) + 1
            tries[attempt.id] = tried
            states[attempt.id] = tried >= maximumAttempts ? .gaveUp
                : .retrying(attempts: tried, notBefore: now.addingTimeInterval(baseDelay * pow(2, Double(tried - 1))))
        }
    }

    /// The person closed a lane's view, or it left the set, or authorisation was
    /// lost: any attempt in flight is void and the row may be wanted again later.
    public mutating func forget(_ id: String) {
        states.removeValue(forKey: id)
        order.removeAll { $0 == id }
        tries.removeValue(forKey: id)
        current.removeValue(forKey: id)
    }

    /// Void every attempt and every wait (sleep, quit, a switch turned off).
    public mutating func forgetAll() {
        states = [:]; order = []; tries = [:]; current = [:]
    }
}

/// Connects the rows an ``AttachScheduler`` hands out: probes each one's
/// session fresh, and only a live one is attached, after `stillAuthorised`
/// is asked once more, just before the line would run.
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
        /// The identity the board recorded for the lane. Without it, or if anything differs, nothing is attached.
        public var recorded: OpenLaneBoard.SessionRecord?
        public init(laneID: String, kind: String, host: String, session: String, known: AttachOnly.TmuxIdentity? = nil,
                    recorded: OpenLaneBoard.SessionRecord? = nil) {
            self.laneID = laneID; self.kind = kind; self.host = host; self.session = session; self.known = known; self.recorded = recorded
        }
    }

    /// What a fresh probe and the plan made of it: the line to run, or why none.
    public enum Prepared: Equatable, Sendable {
        case ready(line: String, identity: AttachOnly.TmuxIdentity)
        case sessionGone
        case failed
        case cancelled
    }

    /// The probe and the plan, and nothing else: it launches nothing and asks
    /// nothing of the app. The caller makes its last authorisation check and
    /// starts the line in one step with no suspension between them, which is
    /// why this is separate from ``connect(_:thisMac:stillAuthorised:)``.
    public func prepare(_ target: Target, thisMac: Set<String>, registryNames: Set<String> = [], answer prefetched: SessionLiveness? = nil,
                        recorded: OpenLaneBoard.SessionRecord? = nil) async -> Prepared {
        guard AttachOnly.provenKinds.contains(target.kind), !Task.isCancelled else { return .cancelled }
        let answer: SessionLiveness
        if let prefetched { answer = prefetched } else { answer = await probe.liveness(kind: target.kind, host: target.host, session: target.session) }
        guard !Task.isCancelled else { return .cancelled }
        switch answer {
        case .absent: return .sessionGone
        case .unknown: return .failed
        case .live(let identity):
            if let known = target.known, known != identity { return .failed }
            guard case .attach(let line) = AttachOnly.plan(kind: target.kind, host: target.host, identity: identity, thisMac: thisMac, registryNames: registryNames, recorded: recorded,
                                                 clientToken: AttachOnly.clientToken(laneID: target.laneID)) else { return .failed }
            return .ready(line: line, identity: identity)
        }
    }

    /// Probe, ask `stillAuthorised`, then attach. The launcher must start the
    /// launch before its first suspension (it is called straight after the
    /// last check); a launcher that suspends first reopens the gap, and the
    /// coordinator therefore uses ``prepare(_:thisMac:)`` and starts the line itself. Anything but a live answer
    /// is not attached; an unknown answer is a failure to retry, never a
    /// reason to start anything. A cancelled task launches nothing.
    public func connect(_ target: Target, thisMac: Set<String>, registryNames: Set<String> = [],
                        stillAuthorised: @Sendable () async -> Bool = { true }) async -> AttachResult {
        guard AttachOnly.provenKinds.contains(target.kind), !Task.isCancelled else { return .cancelled }
        guard await stillAuthorised() else { return .cancelled }
        let answer = await probe.liveness(kind: target.kind, host: target.host, session: target.session)
        guard !Task.isCancelled, await stillAuthorised() else { return .cancelled }
        switch answer {
        case .absent: return .sessionGone
        case .unknown: return .failed
        case .live(let identity):
            // A session the lane was last attached as must still be that one.
            if let known = target.known, known != identity { return .failed }
            guard case .attach(let line) = AttachOnly.plan(kind: target.kind, host: target.host, identity: identity, thisMac: thisMac, registryNames: registryNames, recorded: target.recorded,
                                                 clientToken: AttachOnly.clientToken(laneID: target.laneID)) else { return .failed }
            return await launcher.launch(line: line, laneID: target.laneID)
        }
    }
}

/// The one tmux every automatic probe and attach uses, found once as an absolute path. A GUI app starts with launchd's
/// PATH (`/usr/bin:/bin:/usr/sbin:/sbin`, no Homebrew), while the attach runs in a login shell with the person's own
/// PATH, so a bare `tmux` would make the probe and the attach look at different binaries, or the probe at none.
public enum TmuxBinary {
    public static let candidates = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]

    public static func resolve(candidates: [String] = TmuxBinary.candidates, fileManager: FileManager = .default) -> String? {
        candidates.first { fileManager.isExecutableFile(atPath: $0) && AttachOnly.isSafeProgram($0) }
    }

    /// Resolved once. When none exists this is a path that does not exist, so a probe or attach fails closed.
    public static let local: String = resolve() ?? candidates[0]
    /// The path on the other Mac: the Homebrew path, where tmux is on both Macs.
    public static let remote: String = candidates[0]
}
