import Foundation

/// The tmux session a lane's terminal was attached to, as tmux itself reported it while that terminal's own client was
/// attached: the session's name and id, when it was created, and the server that holds it (process id, start time and
/// socket). The terminal is tied to the session by the pseudo terminal: tmux names the client's terminal
/// (`#{client_tty}`), and the app knows its own pseudo terminal's name, so the one client that is on that terminal is this
/// lane's, and the session that client is in is the lane's session. tmux ids (`$12`) are only unique while one server
/// runs, so the server's identity is part of what has to match.
struct AttachedTmuxSession: Equatable, Sendable {
    var name: String
    var id: String
    var created: Int64
    var serverPID: Int64
    var serverStart: Int64
    var socket: String

    var record: OpenLaneBoard.SessionRecord? {
        OpenLaneBoard.SessionRecord(id: id, created: created, serverPID: serverPID, serverStart: serverStart)
    }

    static func == (a: AttachedTmuxSession, b: AttachedTmuxSession) -> Bool {
        OpenLaneBytes.equal(a.name, b.name) && OpenLaneBytes.equal(a.id, b.id) && a.created == b.created
            && a.serverPID == b.serverPID && a.serverStart == b.serverStart && OpenLaneBytes.equal(a.socket, b.socket)
    }

    /// What `list-clients` is asked: the client's terminal, then the session it is in and the server.
    static let clientsFormat = "#{client_tty}\t#{session_name}\t#{session_id}\t#{session_created}\t#{pid}\t#{start_time}\t#{socket_path}"
    /// `-u` so the tabs between fields are printed as tabs without a UTF-8 locale. `-f /dev/null` so a server that had to
    /// be started would read no configuration; these commands start no server.
    static let clientsArguments = ["-u", "-f", "/dev/null", "list-clients", "-F", clientsFormat]

    /// The session the client on `tty` is in, from the whole of `list-clients` output. Nil unless every line is complete and
    /// valid, exactly one client is on `tty`, and the session it is in has the name the lane is expected to attach (compared
    /// byte for byte). Nothing about any other client is used.
    static func attached(toTTY tty: String, expectedName: String, in output: Data) -> AttachedTmuxSession? {
        guard AttachOnly.isSafePath(tty), AttachOnly.isSafeWord(expectedName), let text = String(data: output, encoding: .utf8) else { return nil }
        var found: AttachedTmuxSession?
        let wantedTTY = Array(tty.utf8)
        for line in OpenLaneBytes.split(Array(text.utf8), on: 0x0A, keepingEmpty: false) {
            let f = OpenLaneBytes.split(line, on: 0x09, keepingEmpty: true)
            guard f.count == 7, let created = Int64(OpenLaneBytes.text(f[3])), let pid = Int64(OpenLaneBytes.text(f[4])),
                  let start = Int64(OpenLaneBytes.text(f[5])) else { return nil }
            let name = OpenLaneBytes.text(f[1]), id = OpenLaneBytes.text(f[2]), socket = OpenLaneBytes.text(f[6])
            guard OpenLaneShell.isSessionID(id), created > 0, pid > 1, start > 0, AttachOnly.isSafePath(socket) else { return nil }
            guard f[0] == wantedTTY else { continue }
            guard found == nil, OpenLaneBytes.equal(name, expectedName), AttachOnly.isSafeWord(name) else { return nil }
            found = AttachedTmuxSession(name: name, id: id, created: created, serverPID: pid, serverStart: start, socket: socket)
        }
        return found
    }
}

/// What a check of a recorded tmux session came to. Only ``ended`` lets anything be closed.
enum TmuxSessionVerdict: Equatable, Sendable {
    /// Both mean the very session recorded is no longer there.
    enum Proof: Equatable, Sendable {
        /// The operating system says no process has the recorded server's process id, so that server exited and a session
        /// cannot outlive it; and the recorded socket either has no server (tmux says so in its own words) or a server
        /// whose complete listing has no session of the lane's name.
        case serverProcessGone
        /// The same server (process id, start time and socket) answered a complete listing, and no session has the recorded
        /// id or the recorded name.
        case sessionAbsentOnSameServer
    }
    enum Reason: Equatable, Sendable {
        case noAnswer, invalidAnswer, differentServer, sameNameReturned, inconsistent
    }
    case ended(Proof)
    /// The recorded session is there, with the recorded name and creation time, on the recorded server.
    case running
    case unconfirmed(Reason)
}

enum TmuxSessionEnd {
    static let listFormat = "#{session_id}\t#{session_name}\t#{session_created}\t#{pid}\t#{start_time}\t#{socket_path}"

    /// What `list-sessions` on the recorded socket came to.
    enum Answer: Equatable, Sendable {
        /// The command succeeded: its whole output.
        case sessions(Data)
        /// tmux said, in its own words, that no server is running on that socket.
        case noServer
        /// Anything else: an error, a time-out, a missing tmux, a lost connection, output too long, or words that are not tmux's.
        case failed
    }

    /// The command that lists the sessions of the server on `socket`, through `/bin/sh` so that tmux's own error text and exit
    /// status can be read: stderr goes to the output, and the exit status is printed last as `AMRC=<n>`, so that a failure is
    /// told from a success. The shell itself always exits 0.
    static func listScript(tmux: String, socket: String, format: String) -> String {
        "exec 2>&1; " + OpenLaneShell.quote(tmux) + " -u -f /dev/null -S " + OpenLaneShell.quote(socket)
            + " list-sessions -F " + OpenLaneShell.quote(format) + "; rc=$?; printf '\\nAMRC=%s\\n' \"$rc\"; exit 0"
    }

    /// tmux's own wording, from `client.c` (`client_main`): `no server running on <socket>` when the socket is there but
    /// nothing answers (ECONNREFUSED), and `error connecting to <socket> (No such file or directory)` when the socket file is
    /// not there (ENOENT). Any other text, or another socket in the text, is no answer.
    static func answer(fromScriptOutput output: Data?, socket: String) -> Answer {
        guard let output, let text = String(data: output, encoding: .utf8), let marker = text.range(of: "\nAMRC=", options: .backwards) else { return .failed }
        let status = text[marker.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let code = Int(status) else { return .failed }
        let body = String(text[..<marker.lowerBound])
        if code == 0 { return .sessions(Data(body.utf8)) }
        let said = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if said == "no server running on " + socket || said == "error connecting to " + socket + " (No such file or directory)" { return .noServer }
        return .failed
    }

    /// Whether `bound` is gone, from what was found. `answer` is what `list-sessions` on the recorded socket came to;
    /// `serverProcessExists` is the operating system's answer for the recorded server's process id (nil when it could not say).
    ///
    /// The session is called ended only when one of these holds, and in no other case:
    /// 1. the operating system says the recorded server's process does not exist, and the recorded socket either has no server
    ///    (in tmux's own words) or answers a complete, valid listing with no session of the recorded name. A listing with that
    ///    name, even from a server that started since, is a session that came back, and keeps the row; or
    /// 2. the server's process exists, and a complete, valid listing from a server with the recorded process id, start time and
    ///    socket has no session with the recorded id and none with the recorded name.
    /// A server that is merely unreachable, a different server (which may reuse every id), a listing that is partial or
    /// invalid, a same-named session with another id, or any command failure keeps the row.
    static func judge(_ bound: AttachedTmuxSession, answer: Answer, serverProcessExists: Bool?) -> TmuxSessionVerdict {
        let gone = serverProcessExists == false
        let listing: Data
        switch answer {
        case .failed: return .unconfirmed(.noAnswer)
        case .noServer: return gone ? .ended(.serverProcessGone) : .unconfirmed(serverProcessExists == nil ? .noAnswer : .inconsistent)
        case .sessions(let data): listing = data
        }
        guard let text = String(data: listing, encoding: .utf8) else { return .unconfirmed(.invalidAnswer) }
        struct Row { var id: String; var name: String; var created: Int64; var pid: Int64; var start: Int64; var socket: String }
        var rows: [Row] = []
        for line in OpenLaneBytes.split(Array(text.utf8), on: 0x0A, keepingEmpty: false) {
            let f = OpenLaneBytes.split(line, on: 0x09, keepingEmpty: true)
            guard f.count == 6, let created = Int64(OpenLaneBytes.text(f[2])), let pid = Int64(OpenLaneBytes.text(f[3])),
                  let start = Int64(OpenLaneBytes.text(f[4])) else { return .unconfirmed(.invalidAnswer) }
            let id = OpenLaneBytes.text(f[0]), socket = OpenLaneBytes.text(f[5])
            guard OpenLaneShell.isSessionID(id), created > 0, pid > 1, start > 0, AttachOnly.isSafePath(socket) else { return .unconfirmed(.invalidAnswer) }
            rows.append(Row(id: id, name: OpenLaneBytes.text(f[1]), created: created, pid: pid, start: start, socket: socket))
        }
        guard let first = rows.first else { return .unconfirmed(.invalidAnswer) }
        if gone {
            // Whatever server answers now, a session of this name is not proof that the recorded one ended.
            if rows.contains(where: { OpenLaneBytes.equal($0.name, bound.name) }) { return .unconfirmed(.sameNameReturned) }
            return .ended(.serverProcessGone)
        }
        guard rows.allSatisfy({ $0.pid == first.pid && $0.start == first.start && OpenLaneBytes.equal($0.socket, first.socket) }) else {
            return .unconfirmed(.inconsistent)
        }
        guard first.pid == bound.serverPID, first.start == bound.serverStart, OpenLaneBytes.equal(first.socket, bound.socket) else {
            return .unconfirmed(.differentServer)
        }
        if let same = rows.first(where: { OpenLaneBytes.equal($0.id, bound.id) }) {
            return OpenLaneBytes.equal(same.name, bound.name) && same.created == bound.created ? .running : .unconfirmed(.inconsistent)
        }
        if rows.contains(where: { OpenLaneBytes.equal($0.name, bound.name) }) { return .unconfirmed(.sameNameReturned) }
        return .ended(.sessionAbsentOnSameServer)
    }
}

/// What asking to attach exactly the recorded session came to.
enum ExactAttachAnswer: Equatable, Sendable {
    /// A line that attaches that session by id, and does nothing else if it is not as recorded.
    case line(String)
    /// The session is not running, so nothing is attached.
    case notRunning
    /// Another session has the name now, or the answer was not usable.
    case refused(String)
}

/// The commands behind the check, with the way they are run passed in so a test runs none.
struct TmuxEndChecker: Sendable {
    var tmux: String
    var runner: any BoundedCommandRunner
    var serverProcessExists: @Sendable (Int64) -> Bool?
    var timeout: TimeInterval = 5
    /// How long to wait before asking again when the server's process still exists but did not answer, which is the moment
    /// a last session's server is exiting.
    var recheckDelay: Duration = .seconds(1)
    static let outputLimit = 64 * 1024

    init(tmux: String, runner: any BoundedCommandRunner = ProcessCommandRunner(),
         serverProcessExists: @escaping @Sendable (Int64) -> Bool? = TmuxEndChecker.processExists,
         timeout: TimeInterval = 5, recheckDelay: Duration = .seconds(1)) {
        self.tmux = tmux
        self.runner = runner
        self.serverProcessExists = serverProcessExists
        self.timeout = timeout
        self.recheckDelay = recheckDelay
    }

    /// `kill(pid, 0)`: it sends nothing. "No such process" is the one answer that means the process is gone.
    static func processExists(_ pid: Int64) -> Bool? {
        guard pid > 1, pid <= Int64(Int32.max) else { return nil }
        if kill(pid_t(pid), 0) == 0 { return true }
        switch errno {
        case ESRCH: return false
        case EPERM: return true
        default: return nil
        }
    }

    private var usable: Bool { AttachOnly.isSafeProgram(tmux) }

    /// The session the terminal on `tty` is attached to, or nil when it cannot be told.
    func capture(tty: String, expectedName: String) async -> AttachedTmuxSession? {
        guard usable, let output = await runner.run(executable: tmux, arguments: AttachedTmuxSession.clientsArguments, environment: nil,
                                                    limit: Self.outputLimit, timeout: timeout) else { return nil }
        return AttachedTmuxSession.attached(toTTY: tty, expectedName: expectedName, in: output)
    }

    /// `list-sessions` on exactly the recorded socket, so no other server can answer for it.
    private func list(format: String, socket: String) async -> TmuxSessionEnd.Answer {
        guard usable, AttachOnly.isSafePath(socket) else { return .failed }
        let script = TmuxSessionEnd.listScript(tmux: tmux, socket: socket, format: format)
        let output = await runner.run(executable: "/bin/sh", arguments: ["-c", script], environment: nil, limit: Self.outputLimit, timeout: timeout)
        return TmuxSessionEnd.answer(fromScriptOutput: output, socket: socket)
    }

    func verdict(for bound: AttachedTmuxSession) async -> TmuxSessionVerdict {
        guard usable else { return .unconfirmed(.noAnswer) }
        var last: TmuxSessionVerdict = .unconfirmed(.noAnswer)
        for attempt in 0..<2 {
            if attempt > 0 {
                try? await Task.sleep(for: recheckDelay)
                if Task.isCancelled { return last }
            }
            let exists = serverProcessExists(bound.serverPID)
            let answer = await list(format: TmuxSessionEnd.listFormat, socket: bound.socket)
            last = TmuxSessionEnd.judge(bound, answer: answer, serverProcessExists: exists)
            // The server's process is still there but did not answer: the moment a last session's server is exiting.
            if last == .unconfirmed(.noAnswer), exists == true { continue }
            return last
        }
        return last
    }

    /// The attach-only line for exactly `bound`, from a fresh look at the server on its socket.
    func exactAttach(_ bound: AttachedTmuxSession) async -> ExactAttachAnswer {
        let this = "this-mac"
        // A server whose process is gone has no session to attach. A session of the same name on a server started since is
        // another session, and is never attached from here.
        if serverProcessExists(bound.serverPID) == false { return .notRunning }
        guard usable, AttachOnly.identityQuery(name: bound.name, host: this, thisMac: [this], tmux: tmux) != nil else {
            return .refused("tmux could not be asked.")
        }
        switch await list(format: AttachOnly.queryFormat, socket: bound.socket) {
        case .failed: return .refused("tmux did not answer.")
        case .noServer: return serverProcessExists(bound.serverPID) == false ? .notRunning : .refused("tmux did not answer.")
        case .sessions(let data):
            guard let text = String(data: data, encoding: .utf8) else { return .refused("The answer was not usable.") }
            if AttachOnly.lines(named: bound.name, in: text).isEmpty { return .notRunning }
            guard let identity = AttachOnly.identity(named: bound.name, in: text) else { return .refused("The answer was not usable.") }
            guard AttachOnly.matches(bound.record, identity), OpenLaneBytes.equal(identity.socket, bound.socket) else {
                return .refused("A different session has that name now.")
            }
            switch AttachOnly.plan(kind: "tmux", host: this, identity: identity, thisMac: [this], tmux: tmux, sizing: .shared, recorded: bound.record) {
            case .attach(let line): return .line(line)
            case .clickToConnect(let reason), .refused(let reason): return .refused(reason)
            }
        }
    }
}

/// What a lane row says about its tmux session once its terminal has ended, for a lane an app asked to close when the
/// session ends. Nil on every other row. While it is set nothing starts the lane's wrapper or attaches it by name; only the
/// person's Reattach, which attaches exactly the session recorded, can start the terminal again.
enum EndedSessionState: Equatable, Sendable {
    case checking
    /// Proved ended, and the app's own rule kept the row.
    case ended
    case stillRunning
    case unconfirmed
    /// A Reattach that started nothing, and why.
    case reattachRefused(String)

    func message(title: String) -> String {
        switch self {
        case .checking: "The terminal for \(title) ended. Checking whether its session has ended."
        case .ended: "\(title)'s session has ended. Nothing was started."
        case .stillRunning: "The terminal for \(title) ended. Its session was still running when checked."
        case .unconfirmed: "The terminal for \(title) ended. Whether its session is still running was not confirmed."
        case .reattachRefused(let why): "\(why) Nothing was started. Open a new session for this folder from the + menu."
        }
    }
}
