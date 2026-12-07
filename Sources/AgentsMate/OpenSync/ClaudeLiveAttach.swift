import Foundation

/// The one exception to "an automatic open never starts a session": a Claude
/// background session, attached after a fresh check shows it running.
///
/// `claude attach <id>` is documented to open a stopped session again, so it
/// is not attach-only and `claude-bg` is in neither
/// ``AttachOnly/provenKinds`` nor ``OpenLaneSync/automaticKinds``. This path
/// has its own switch, off, and its own category, so it cannot weaken the tmux
/// path. The risk it accepts is the one the person was told about: a session
/// that stops right after the check can be opened again by the attach. Nothing
/// here starts, resumes, forks or respawns a session on purpose, and it never
/// retries one that ended.
public enum ClaudeLiveAttach {
    /// A second switch, off: whether a session the list calls `blocked` but whose job record shows it idle at its
    /// prompt (nothing asked, nothing in flight) also qualifies. Only for after the test in `docs/open-lanes.md`
    /// shows that attaching a second terminal to such a session changes nothing about it. A session really
    /// waiting on a question or permission never qualifies here.
    public static var attachesIdleAtPrompt: Bool {
        get { switches.value.idle }
        set { switches.update { $0.idle = newValue } }
    }

    /// A Claude session's short id: ASCII letters, digits and dashes, by scalar.
    static func isValidSessionID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 64 && !id.hasPrefix("-") && id.unicodeScalars.allSatisfy {
            ($0.value >= 0x30 && $0.value <= 0x39) || ($0.value >= 0x41 && $0.value <= 0x5A) || ($0.value >= 0x61 && $0.value <= 0x7A) || $0.value == 0x2D
        }
    }

    /// Off until the test that proves what attaching to a session that ended
    /// in between does (see `docs/open-lanes.md`) has been run and reviewed.
    public static var enabled: Bool {
        get { switches.value.enabled }
        set { switches.update { $0.enabled = newValue } }
    }

    private struct Switches { var enabled = false; var idle = false }
    private static let switches = LockedValue(Switches())

    /// What one entry of `claude agents --json` on the exact host said, with a
    /// check of its process made in the same query.
    public struct Evidence: Equatable, Sendable {
        public var host: String
        public var id: String
        public var kind: String
        public var state: String?
        public var pid: Int?
        public var sessionID: String?
        public var startedAt: Int64?
        /// The exact worker process: a process with that pid exists on the host, is
    /// the Claude worker, and began when the entry's start time says. Asked in
    /// the same query as the list, immediately before the attach.
        public var processMatches: Bool
        public var listedAt: Date
        /// How many entries in the list had this id.
        public var entriesWithID: Int
        /// The job record on the host shows the session idle at its prompt: state not `blocked`, no question,
        /// nothing in flight (the same reading as the status feed's).
        public var idleAtPrompt: Bool = false

        public init(host: String, id: String, kind: String, state: String?, pid: Int?, sessionID: String?,
                    startedAt: Int64?, processMatches: Bool, listedAt: Date, entriesWithID: Int) {
            self.host = host; self.id = id; self.kind = kind; self.state = state; self.pid = pid
            self.sessionID = sessionID; self.startedAt = startedAt; self.processMatches = processMatches
            self.listedAt = listedAt; self.entriesWithID = entriesWithID
        }
    }

    /// What the lane is known to be.
    public struct Expected: Equatable, Sendable {
        public var host: String
        public var id: String
        public var sessionID: String?
        public var startedAt: Int64?
        public init(host: String, id: String, sessionID: String? = nil, startedAt: Int64? = nil) {
            self.host = host; self.id = id; self.sessionID = sessionID; self.startedAt = startedAt
        }
    }

    public enum Plan: Equatable, Sendable {
        case attach(line: String)
        case clickToConnect(reason: String)
    }

    /// How old the list may be.
    public static let maximumListAge: TimeInterval = 10

    /// Only a session that is working. `done` is excluded because the daemon
    /// keeps a done entry (and its pid) in the list after the work ends, and
    /// retires idle sessions after a long wait, so a pid in a `done` entry says
    /// nothing about a live process. `blocked` is excluded because it means the
    /// session is waiting for the person, and attaching to one could not be
    /// shown, without using one of the person's own sessions, to leave its
    /// prompt unanswered and unchanged; it stays click-to-connect.
    static let runningStates: Set<String> = ["working"]

    /// The attach line when every fresh check passes, else a click. Only
    /// `claude attach <exact id>`, quoted, never a name.
    public static func plan(_ expected: Expected, evidence: Evidence?, thisMac: Set<String>, registryNames: Set<String> = [], now: Date,
                            claude: String = "claude", ssh: String = "/usr/bin/ssh") -> Plan {
        func click(_ why: String) -> Plan { .clickToConnect(reason: why) }
        guard enabled else { return click("Connecting a Claude session automatically is off.") }
        guard Self.isValidSessionID(expected.id), AttachOnly.isSafeWord(expected.host),
              AttachOnly.isSafeCommandName(claude), AttachOnly.isSafeProgram(ssh) else { return click("The session id or host is not usable.") }
        guard let e = evidence else { return click("The host's list could not be read.") }
        guard e.host == expected.host, e.id == expected.id, e.kind == "background" else { return click("The list does not show this session on this host.") }
        guard e.entriesWithID == 1 else { return click("More than one entry has this id.") }
        guard now.timeIntervalSince(e.listedAt) <= maximumListAge, e.listedAt <= now.addingTimeInterval(2) else { return click("The list is too old.") }
        guard let state = e.state else { return click("The session is not running.") }
        if state == "blocked" {
            guard attachesIdleAtPrompt, e.idleAtPrompt else { return click("The session is waiting for you, so it is not attached.") }
        } else {
            guard runningStates.contains(state) else { return click("The session is not running.") }
        }
        guard let pid = e.pid, pid > 1, e.processMatches else { return click("No running process was found for the session.") }
        if let want = expected.sessionID, e.sessionID != want { return click("The session's conversation is not the one this lane had.") }
        if let started = expected.startedAt, e.startedAt != started { return click("The session was started again since this lane last had it.") }
        let isLocal = AttachOnly.isThisMac(expected.host, thisMac, registryNames: registryNames)
        let line = ClaudeAttachGuard.line(claude: OpenLaneShell.quote(claude), id: OpenLaneShell.quote(expected.id), mode: isLocal ? .app : .shell)
        func checked(_ text: String) -> Plan { OpenLaneShell.isPrintableASCII(text) ? .attach(line: text) : click("The line holds a character outside the allowed set.") }
        if isLocal { return checked(line) }
        // The machine's own record must name the alias, as on the tmux path.
        let me = OpenLaneShell.quote(expected.host)
        let guarded = "if [ \"$(cat \"$HOME/.config/agent-hosts/self\" 2>/dev/null)\" = \(me) ]; then \(line); "
            + "else printf '%s\\n' 'This is not the Mac the alias is meant for, so nothing was started.'; exit 1; fi"
        return checked("exec " + OpenLaneShell.quote(ssh) + " -t " + AutomaticSSH.options.map(OpenLaneShell.quote).joined(separator: " ")
                       + " -- " + OpenLaneShell.quote(expected.host) + " " + OpenLaneShell.quote(guarded))
    }

    // MARK: Producing the evidence

    static let maximumListBytes = 1 << 20

    /// The one read-only question: `claude agents --json` on the host, here or
    /// over ssh with the automatic options. Asked immediately before the attach.
    public static func listQuery(host: String, thisMac: Set<String>, registryNames: Set<String> = [], claude: String = "claude",
                                 ssh: String = "/usr/bin/ssh") -> (executable: String, arguments: [String])? {
        guard AttachOnly.isSafeWord(host), AttachOnly.isSafeCommandName(claude), AttachOnly.isSafeProgram(ssh) else { return nil }
        if AttachOnly.isThisMac(host, thisMac, registryNames: registryNames) { return (claude, ["agents", "--json"]) }
        let remote = OpenLaneShell.quote(claude) + " agents --json"
        return (ssh, AutomaticSSH.options + ["--", host, remote])
    }

    /// What `ps` is asked about the pid the list gave: its start time and command.
    public static func processQuery(pid: Int, host: String, thisMac: Set<String>, registryNames: Set<String> = [], ssh: String = "/usr/bin/ssh") -> (executable: String, arguments: [String])? {
        guard pid > 1, AttachOnly.isSafeWord(host), AttachOnly.isSafeProgram(ssh) else { return nil }
        let ps = ["-p", String(pid), "-o", "lstart=", "-o", "command="]
        if AttachOnly.isThisMac(host, thisMac, registryNames: registryNames) { return ("/bin/ps", ps) }
        return (ssh, AutomaticSSH.options + ["--", host, (["/bin/ps"] + ps).map(OpenLaneShell.quote).joined(separator: " ")])
    }

    /// Whether a job record (`~/.claude/jobs/<id>/state.json`, read from the host) shows an idle session at its
    /// prompt: not itself blocked, no question asked, nothing in flight. Unreadable or oversized: not idle.
    public static func idleAtPrompt(jobRecord: Data?) -> Bool {
        struct Job: Decodable {
            struct InFlight: Decodable { var tasks: Int? }
            struct Ask: Decodable { var text: String? }
            var state: String?; var needs: String?; var needsAsk: Ask?; var inFlight: InFlight?
        }
        guard let jobRecord, jobRecord.count < 1_000_000, let job = try? JSONDecoder().decode(Job.self, from: jobRecord) else { return false }
        let asks = [job.needsAsk?.text, job.needs].contains { !($0 ?? "").isEmpty }
        return job.state != nil && job.state != "blocked" && !asks && (job.inFlight?.tasks ?? 0) == 0
    }

    /// The evidence for `id` from the list and the `ps` answer for its pid. Nil
    /// when the list is too large or not a list. `processMatches` holds only if
    /// that exact pid is a Claude process that began when the entry's start time says.
    public static func evidence(host: String, id: String, list: Data, processLine: String?, jobRecord: Data? = nil, listedAt: Date) -> Evidence? {
        guard list.count <= maximumListBytes,
              let entries = (try? JSONSerialization.jsonObject(with: list)) as? [[String: Any]] else { return nil }
        let found = entries.filter { ($0["id"] as? String) == id }
        guard let e = found.first else { return nil }
        let pid = (e["pid"] as? Int)
        let started = (e["startedAt"] as? NSNumber)?.int64Value
        var evidence = Evidence(host: host, id: id, kind: (e["kind"] as? String) ?? "", state: e["state"] as? String, pid: pid,
                                sessionID: e["sessionId"] as? String, startedAt: started,
                                processMatches: processMatches(processLine, startedAtMilliseconds: started),
                                listedAt: listedAt, entriesWithID: found.count)
        evidence.idleAtPrompt = idleAtPrompt(jobRecord: jobRecord)
        return evidence
    }

    /// `ps -o lstart=,command=`: "Sat Nov 28 16:00:00 2026 /path/claude ...".
    static func processMatches(_ line: String?, startedAtMilliseconds: Int64?) -> Bool {
        guard let line, let started = startedAtMilliseconds else { return false }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 6 else { return false }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        guard let began = formatter.date(from: parts[0..<5].joined(separator: " ")) else { return false }
        let command = parts[5...].joined(separator: " ")
        let program = (String(parts[5]) as NSString).lastPathComponent
        // The program itself, never a path that merely has claude in it.
        _ = command
        guard program == "claude" else { return false }
        return abs(began.timeIntervalSince1970 - Double(started) / 1000) <= 5
    }
}

/// A value several threads read and one sets, behind a lock, so a switch needs no unchecked concurrency.
final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}
