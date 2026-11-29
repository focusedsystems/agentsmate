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
    /// Off until the test that proves what attaching to a session that ended
    /// in between does (see `docs/open-lanes.md`) has been run and reviewed.
    nonisolated(unsafe) public static var enabled = false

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
        /// A process with that pid exists on the host and began when the entry says.
        public var processMatches: Bool
        public var listedAt: Date
        /// How many entries in the list had this id.
        public var entriesWithID: Int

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

    /// States that mean the session is doing something: `done` and `stopped`
    /// are not, whatever the entry's pid says.
    static let runningStates: Set<String> = ["working", "blocked"]

    /// The attach line when every fresh check passes, else a click. Only
    /// `claude attach <exact id>`, quoted, never a name.
    public static func plan(_ expected: Expected, evidence: Evidence?, thisMac: Set<String>, now: Date,
                            claude: String = "claude", ssh: String = "/usr/bin/ssh") -> Plan {
        func click(_ why: String) -> Plan { .clickToConnect(reason: why) }
        guard enabled else { return click("Connecting a Claude session automatically is off.") }
        guard HostSessions.isValidAgentID(expected.id), AttachOnly.isSafeWord(expected.host),
              AttachOnly.isSafeProgram(claude), AttachOnly.isSafeProgram(ssh) else { return click("The session id or host is not usable.") }
        guard let e = evidence else { return click("The host's list could not be read.") }
        guard e.host == expected.host, e.id == expected.id, e.kind == "background" else { return click("The list does not show this session on this host.") }
        guard e.entriesWithID == 1 else { return click("More than one entry has this id.") }
        guard now.timeIntervalSince(e.listedAt) <= maximumListAge, e.listedAt <= now.addingTimeInterval(2) else { return click("The list is too old.") }
        guard let state = e.state, runningStates.contains(state) else { return click("The session is not running.") }
        guard let pid = e.pid, pid > 1, e.processMatches else { return click("No running process was found for the session.") }
        if let want = expected.sessionID, e.sessionID != want { return click("The session's conversation is not the one this lane had.") }
        if let started = expected.startedAt, e.startedAt != started { return click("The session was started again since this lane last had it.") }
        let line = "exec " + ShellQuote.quote(claude) + " attach " + ShellQuote.quote(expected.id)
        if thisMac.map({ $0.lowercased() }).contains(expected.host.lowercased()) { return .attach(line: line) }
        return .attach(line: "exec " + ShellQuote.quote(ssh) + " -t " + AutomaticSSH.options.map(ShellQuote.quote).joined(separator: " ")
                       + " -- " + ShellQuote.quote(expected.host) + " " + ShellQuote.quote(line))
    }
}
