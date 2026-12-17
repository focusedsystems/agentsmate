import Foundation
import AgentsMateStatus

/// How the store reads what each lane host has running, so launch can
/// reattach a lane whose session runs on another Mac. Off unless an app sets
/// ``AgentLaneStore/Configuration/hostSessions``.
///
/// Every Mac in the hosts registry (``AgentHosts``) with role hub or lane is
/// asked once at launch (a host on another platform never is): this Mac by running the commands, any other over
/// read-only `ssh` in batch mode (never prompting) with a connect timeout. A
/// host that does not answer is unknown, never a host whose sessions ended.
public struct HostSessionsConfiguration: Sendable {
    /// The `claude` command on each host, run in its login shell.
    public var claude: String
    /// The `tmux` command on each host, run in its login shell.
    public var tmux: String
    /// The login shell the commands run in on each host.
    public var shell: String
    /// A `sh` command run on each host that prints one `<key>\t<id>` line per
    /// lane, tying a lane (by ``bindingKey``) to the Claude background
    /// session that is its own, by that session's short id. A lane bound
    /// this way is attached by id, never by name. Nil when the app has none.
    public var bindingsCommand: String?
    /// The key a lane is listed under in ``bindingsCommand``'s output; its id
    /// by default.
    public var bindingKey: @Sendable (AgentLane) -> String
    public var ssh: String
    public var connectTimeout: Int
    /// How long one host may take to answer before it counts as unknown.
    public var timeout: TimeInterval
    /// The hosts registry to ask; nil reads ``AgentHosts/load(from:)``.
    public var hosts: AgentHosts?

    public init(claude: String = "claude", tmux: String = "tmux", shell: String = "/bin/zsh",
                bindingsCommand: String? = nil,
                bindingKey: @escaping @Sendable (AgentLane) -> String = { $0.id },
                ssh: String = "/usr/bin/ssh", connectTimeout: Int = 5, timeout: TimeInterval = 15,
                hosts: AgentHosts? = nil) {
        self.hosts = hosts
        self.claude = claude
        self.tmux = tmux
        self.shell = shell
        self.bindingsCommand = bindingsCommand
        self.bindingKey = bindingKey
        self.ssh = ssh
        self.connectTimeout = connectTimeout
        self.timeout = timeout
    }
}

/// What one host had running when it was asked.
public struct HostSessionListing: Equatable, Sendable {
    /// Claude Code's background sessions there, each with its short id
    /// (``LaneStatus/agentID``).
    public var claude: [LaneStatus]
    /// The names of the tmux sessions there.
    public var tmux: [String]
    /// The folder each tmux session in ``tmux`` works in (its active pane's
    /// current folder, as this Mac's own tmux listing reads it), by session
    /// name. A session the host gave no folder for is missing. Empty from a
    /// listing made before the folders were asked for.
    public var tmuxFolders: [String: String] = [:]
    /// The host's home folder, so a folder in this listing can be read as the
    /// same place under this Mac's home. Nil from a host that did not send it.
    public var home: String?
    /// Lane key to Claude session short id, from
    /// ``HostSessionsConfiguration/bindingsCommand``.
    public var bindings: [String: String]
    /// False when the bindings command failed, so which lanes are bound is
    /// not known and launch attaches none of the host's lanes.
    public var bindingsKnown: Bool
    /// The lane status records in the host's status folder (the files the
    /// hooks and `agentsmate-status` write), as that host holds them.
    public var records: [LaneStatus]
    /// The host's ledger files and job records, read in the same ask, when it
    /// sent them (see ``SessionLedger``). Nil from a host that sent none.
    var ledger: SessionLedger?
    /// The titles that host's agents give their sessions, read in the same ask.
    /// Empty from a host that sent none.
    public var titles = RemoteTitles()
    /// The Claude session ids this answer was asked the titles of, and whether
    /// Codex's names were asked: what a title read covers, as against nothing asked.
    public var titlesAskedFor: [String] = []
    public var codexTitlesAsked = false

    public init(claude: [LaneStatus] = [], tmux: [String] = [], bindings: [String: String] = [:],
                bindingsKnown: Bool = true, records: [LaneStatus] = []) {
        self.records = records
        self.claude = claude
        self.tmux = tmux
        self.bindings = bindings
        self.bindingsKnown = bindingsKnown
    }
}

/// What a host's agents call their sessions, by the exact session id, read
/// from that host's own conversation files and Codex name index. Only what
/// was read: a session missing here has no known title, never an empty one.
public struct RemoteTitles: Equatable, Sendable {
    /// Claude's title for a session, as its conversation file gives it (a
    /// title Claude generated is not one).
    public var claude: [String: String] = [:]
    /// Codex's name for a thread.
    public var codex: [String: String] = [:]

    public init(claude: [String: String] = [:], codex: [String: String] = [:]) {
        self.claude = claude
        self.codex = codex
    }

    /// The title of one session, nil when not known.
    public func title(sessionID: String, agent: String?) -> String? {
        switch agent?.lowercased() {
        case "claude": claude[sessionID]
        case "codex": codex[sessionID]
        default: nil
        }
    }
}

/// The one session launch attaches for a lane, found exactly: by a Claude
/// session's short id, or a tmux session's whole name, on the lane's host.
public enum HostAttachTarget: Equatable, Sendable {
    case claude(id: String, host: String?)
    case tmux(name: String, host: String?)
}

enum HostSessions {
    /// The hosts asked what they run: hub and lane hosts that are Macs. The
    /// listing is a POSIX shell script, so a host on another platform, or
    /// one whose platform is not given, is never asked and its lanes are
    /// attached by hand.
    static func askedHosts(_ hosts: AgentHosts) -> [AgentHosts.Host] {
        // The hub also asks the clients: a session started on a client runs only there, so the hub reads where it runs
        // from the client, as the client reads it from the hub. A client asks the hub and the lane hosts, not other clients.
        let asksClients = hosts.hub?.name == hosts.selfName
        return hosts.hosts.filter {
            ($0.role == .hub || $0.role == .lane || ($0.role == .client && asksClients)) && $0.platform == "mac"
        }
    }

    /// The frame's marks for one listing. Each carries a nonce made fresh
    /// for every ask, so a session name or task text that contains a mark
    /// cannot move the frame.
    struct Marks: Equatable, Sendable {
        let nonce: String
        init(nonce: String = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()) {
            self.nonce = nonce
        }
        var tmux: String { "<<agentsmate:\(nonce):tmux>>" }
        /// After the tmux sessions: the host's home folder, on one line.
        var home: String { "<<agentsmate:\(nonce):home>>" }
        var bindings: String { "<<agentsmate:\(nonce):bindings>>" }
        /// Before the host's lane status files, one record to a line.
        var records: String { "<<agentsmate:\(nonce):records>>" }
        /// Before the titles its agents give the sessions the status files name.
        var titles: String { "<<agentsmate:\(nonce):titles>>" }
        /// Before the host's ledger lines, after its lane status files.
        var ledger: String { "<<agentsmate:\(nonce):ledger>>" }
        /// Followed on its line by the bindings command's exit status.
        var status: String { "<<agentsmate:\(nonce):status>>" }
        var end: String { "<<agentsmate:\(nonce):end>>" }
    }

    /// The script each host runs: three read-only listings, each followed
    /// by a mark on a line of its own, then the bindings command's exit
    /// status and the end mark. Each listing may fail on its own and is
    /// then empty; the end mark is what says the host answered.
    /// The `sh` command that prints each lane status file under a host's
    /// status folder as one line: the folder is `$AGENTSMATE_STATUS_DIR`,
    /// else `$XDG_STATE_HOME/agentsmate/lanes`, else
    /// `~/.local/state/agentsmate/lanes`, as the writers choose it.
    static let recordsCommand = #"d="${AGENTSMATE_STATUS_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/agentsmate/lanes}"; "# +
        #"for f in "$d"/*.json; do [ -f "$f" ] && { tr -d '\n' < "$f"; echo; }; done"#

    /// The sessions whose titles one ask wants: full Claude session ids of the rows
    /// shown on that host, and whether any Codex row needs the name index. Anything
    /// that is not a whole session id is dropped, repeats are dropped, and no more
    /// than ``maximumIDs`` are kept.
    struct TitleRequest: Equatable, Sendable {
        static let maximumIDs = 40
        let claudeIDs: [String]
        let codex: Bool

        init(claudeIDs: [String], codex: Bool = false) {
            var seen = Set<String>()
            self.claudeIDs = claudeIDs.filter { HostSessions.isValidSessionID($0) && seen.insert($0).inserted }
                .prefix(Self.maximumIDs).map { $0 }
            self.codex = codex
        }

        var isEmpty: Bool { claudeIDs.isEmpty && !codex }
    }

    /// A whole Claude session id: five groups of hex digits, as a UUID is written.
    static func isValidSessionID(_ id: String) -> Bool {
        let groups = id.split(separator: "-", omittingEmptySubsequences: false)
        guard groups.map(\.count) == [8, 4, 4, 4, 12] else { return false }
        return groups.allSatisfy { $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isHexDigit) }
    }

    /// The `sh` command that prints, read-only and bounded, what the agents on
    /// this host call the sessions asked about, and nothing else: for each
    /// Claude session id given, the one file `~/.claude/projects/*/<id>.jsonl`
    /// (none, or more than one, or a link, gives nothing) with the last few title
    /// lines of its final 256 KB, and for Codex the last 300 lines of its name
    /// index. No status file is read, no path is taken from one, and every line is
    /// cut to 1000 characters. Each session found costs two processes (`tail` and
    /// `awk`); one not found costs none. Nil when nothing is asked.
    static func titlesCommand(_ request: TitleRequest) -> String? {
        guard !request.isEmpty else { return nil }
        var parts: [String] = []
        if !request.claudeIDs.isEmpty {
            let ids = request.claudeIDs.map { ShellQuote.quote($0) }.joined(separator: " ")
            parts.append("for id in " + ids + #"; do set -- "$HOME"/.claude/projects/*/"$id".jsonl; "# +
                #"[ $# -eq 1 ] && [ -f "$1" ] && [ ! -L "$1" ] || continue; echo "@claude $id"; "# +
                #"tail -c 262144 "$1" 2>/dev/null | LC_ALL=C awk '"# + titleAwkProgram + #"'; done"#)
        }
        if request.codex {
            parts.append(#"x="$HOME/.codex/session_index.jsonl"; [ -f "$x" ] && { echo "@codex"; "# +
                #"tail -n 300 "$x" 2>/dev/null | LC_ALL=C awk '{ print substr($0, 1, 1000) }'; }"#)
        }
        return (parts + ["true"]).joined(separator: "; ")
    }

    /// Keeps the last six title lines, each cut to 1000 characters.
    static let titleAwkProgram = #"/"type": *"(custom-title|agent-name|ai-title)"/ { l[n++ % 6] = substr($0, 1, 1000) } "# +
        #"END { s = (n > 6) ? n - 6 : 0; for (i = s; i < n; i++) print l[i % 6] }"#

    /// What each tmux session is listed as: its name, a tab, and its active pane's folder.
    static let tmuxListFormat = "#{session_name}\t#{pane_current_path}"

    /// With `statusOnly`, the lighter ask that keeps remote status current:
    /// Claude's session list, the tmux names and the status files, without
    /// running the bindings command.
    static func script(_ config: HostSessionsConfiguration, marks: Marks, statusOnly: Bool = false,
                       titles: TitleRequest? = nil) -> String {
        // Claude's list is written to a file and then printed. Claude is a Node program: it makes the pipe it writes to
        // non-blocking, and it may do so after it has returned, through a helper it left running. That setting is shared by
        // every later command writing to the same pipe, which then fail with "Resource temporarily unavailable" whenever
        // the reader is a moment behind, so the ledger and bindings after it arrived cut.
        let list = "t=$(mktemp \"${TMPDIR:-/tmp}/agentsmate-list.XXXXXX\"); "
            + ShellQuote.quote(config.claude) + " agents --json >\"$t\" 2>/dev/null; cat \"$t\"; rm -f \"$t\""
        var lines = [list,
                     "echo; echo " + ShellQuote.quote(marks.tmux),
                     // -u: without a UTF-8 locale tmux prints the tab between fields as an underscore.
                     ShellQuote.quote(config.tmux) + " -u list-sessions -F " + ShellQuote.quote(tmuxListFormat) + " 2>/dev/null",
                     "echo; echo " + ShellQuote.quote(marks.home),
                     #"printf '%s\n' "$HOME""#,
                     "echo; echo " + ShellQuote.quote(marks.bindings)]
        // In sh, so a login shell's own rules (zsh ending the whole script
        // on a glob that matches nothing) never cut the listing short.
        if !statusOnly, let bindings = config.bindingsCommand, !bindings.isEmpty {
            lines.append("/bin/sh -c " + ShellQuote.quote(bindings) + " 2>/dev/null; s=$?")
        } else {
            lines.append("s=0")
        }
        lines.append("echo; echo " + ShellQuote.quote(marks.records))
        lines.append("/bin/sh -c " + ShellQuote.quote(recordsCommand) + " 2>/dev/null")
        if let titles, let command = titlesCommand(titles) {
            lines.append("echo; echo " + ShellQuote.quote(marks.titles))
            lines.append("/bin/sh -c " + ShellQuote.quote(command) + " 2>/dev/null")
        }
        if !statusOnly {
            lines.append("echo; echo " + ShellQuote.quote(marks.ledger))
            lines.append("/bin/sh -c " + ShellQuote.quote(SessionLedger.listingCommand) + " 2>/dev/null")
        }
        lines.append("echo; echo " + ShellQuote.quote(marks.status) + "$s")
        lines.append("echo " + ShellQuote.quote(marks.end))
        return lines.joined(separator: "; ")
    }

    /// The process that lists `host`'s sessions: the script in a login shell
    /// here when `host` is nil, else the same over ssh in batch mode. Nil
    /// for a host name ssh cannot be handed safely.
    static func command(host: String?, config: HostSessionsConfiguration, marks: Marks = Marks(),
                        statusOnly: Bool = false, titles: TitleRequest? = nil,
                        quick: Bool = false) -> (executable: String, arguments: [String])? {
        let script = script(config, marks: marks, statusOnly: statusOnly, titles: titles)
        guard let host else { return (config.shell, ["-lc", script]) }
        guard AgentHosts.isValidName(host) else { return nil }
        let remote = ShellQuote.quote(config.shell) + " -lc " + ShellQuote.quote(script)
        return (config.ssh, ["-o", "BatchMode=yes", "-o", "ConnectTimeout=\(quick ? min(config.connectTimeout, quickConnectTimeout) : config.connectTimeout)"]
                            + listingConnectionOptions
                            + ["-T", "--", host, remote])
    }

    /// The listing rides a connection of its own, kept for ten minutes, and never the one the person's ssh
    /// settings share with every terminal attached to the host. That shared connection carries at most the host's
    /// `MaxSessions` (ten) channels; past them ssh quietly opens a new connection per command, and a host whose
    /// sshd allows a fixed number of connections (macOS runs it from launchd with 42) then refuses the listing
    /// itself, so every row on this Mac looks unattached and the hub's rows are never found.
    /// A Mac that sleeps whenever its lid is closed: the hub asks it with this connect timeout and gives its whole answer
    /// ``quickTimeout`` seconds, so a client that is away costs the hub three seconds in the background and nothing else.
    static let quickConnectTimeout = 3
    static let quickTimeout: TimeInterval = 8

    static let listingConnectionOptions = ["-o", "ControlMaster=auto", "-o", "ControlPath=~/.ssh/agentsmate-%C",
                                           "-o", "ControlPersist=600"]

    /// The listing in a host's output, or nil when the host did not answer
    /// to the end. Each mark must be a whole line, once, in order.
    static func parse(_ output: String, marks: Marks) -> HostSessionListing? {
        let lines = output.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        func only(_ mark: String) -> Int? {
            let found = lines.indices.filter { lines[$0] == mark }
            return found.count == 1 ? found[0] : nil
        }
        let statusLines = lines.indices.filter { lines[$0].hasPrefix(marks.status) }
        let homeMarks = lines.indices.filter { lines[$0] == marks.home }
        let recordMarks = lines.indices.filter { lines[$0] == marks.records }
        let ledgerMarks = lines.indices.filter { lines[$0] == marks.ledger }
        let titleMarks = lines.indices.filter { lines[$0] == marks.titles }
        guard let tmux = only(marks.tmux), let bindings = only(marks.bindings), let end = only(marks.end),
              statusLines.count == 1, case let status = statusLines[0], recordMarks.count <= 1, ledgerMarks.count <= 1,
              titleMarks.count <= 1, homeMarks.count <= 1,
              homeMarks.first.map({ tmux < $0 && $0 < bindings }) ?? true,
              titleMarks.first.map({ (recordMarks.first ?? bindings) < $0 && $0 < (ledgerMarks.first ?? status) }) ?? true,
              tmux < bindings, bindings < status, status < end,
              recordMarks.first.map({ bindings < $0 && $0 < status }) ?? true,
              ledgerMarks.first.map({ (recordMarks.first ?? bindings) < $0 && $0 < status }) ?? true,
              let code = Int(lines[status].dropFirst(marks.status.count)) else { return nil }
        let recordsAt = recordMarks.first
        let ledgerAt = ledgerMarks.first
        let titlesAt = titleMarks.first
        let records = (recordsAt.map { Array(lines[($0 + 1)..<(titlesAt ?? ledgerAt ?? status)]) } ?? []).compactMap { line -> LaneStatus? in
            let text = line.trimmingCharacters(in: .whitespaces)
            return text.isEmpty ? nil : LaneStatusDirectory.decode(Data(text.utf8))
        }
        let claude = ClaudeAgentsList.parse(Data(lines[..<tmux].joined(separator: "\n").utf8))
        var names: [String] = []
        var folders: [String: String] = [:]
        // A line is a name, or a name, a tab and its folder; an older listing has names alone.
        for line in lines[(tmux + 1)..<(homeMarks.first ?? bindings)] where !line.isEmpty {
            let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(fields[0])
            guard !name.isEmpty else { continue }
            names.append(name)
            if fields.count == 2, isAbsoluteFolder(String(fields[1])) { folders[name] = String(fields[1]) }
        }
        let home = homeMarks.first.flatMap { at in
            lines[(at + 1)..<bindings].first { isAbsoluteFolder($0) }
        }
        // Any failure, a missing command included, means the bindings are
        // not known.
        let bindingsKnown = code == 0
        var bound: [String: String] = [:]
        for line in lines[(bindings + 1)..<(recordsAt ?? titlesAt ?? ledgerAt ?? status)] {
            let fields = line.split(separator: "\t", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count == 2, !fields[0].isEmpty, isValidAgentID(fields[1]) else { continue }
            bound[fields[0]] = fields[1]
        }
        var listing = HostSessionListing(claude: claude, tmux: names, bindings: bindingsKnown ? bound : [:],
                                         bindingsKnown: bindingsKnown, records: records)
        listing.tmuxFolders = folders
        listing.home = home
        listing.titles = titlesAt.map { parseTitles(Array(lines[($0 + 1)..<(ledgerAt ?? status)])) } ?? RemoteTitles()
        listing.ledger = ledgerAt.map { SessionLedger.parse(listing: Array(lines[($0 + 1)..<status])) }
        return listing
    }

    /// A folder as a host prints one: absolute, and not absurdly long.
    static func isAbsoluteFolder(_ path: String) -> Bool { path.hasPrefix("/") && path.count <= 1024 }

    /// `folder`, a path on the host whose home is `home`, as the same place under `localHome`.
    /// A folder outside the host's home, or a host that sent no home, is left as it is.
    static func folder(_ folder: String?, onHostWithHome home: String?, as localHome: String) -> String? {
        guard let folder else { return nil }
        guard let home, home.count > 1 else { return folder }
        let root = home.hasSuffix("/") ? String(home.dropLast()) : home
        if folder == root { return localHome }
        guard folder.hasPrefix(root + "/") else { return folder }
        return (localHome.hasSuffix("/") ? String(localHome.dropLast()) : localHome) + String(folder.dropFirst(root.count))
    }

    /// The most sessions' titles one answer carries.
    static let maximumTitledSessions = 100

    /// Titles from the lines of a host's titles section (see ``titlesCommand``).
    /// A title is read as the agent's own conversation file would be read, so
    /// one Claude generated is left out, and anything unreadable adds nothing.
    static func parseTitles(_ lines: [String]) -> RemoteTitles {
        var titles = RemoteTitles()
        var claudeID: String?
        var claudeLines: [String] = []
        var codexLines: [String] = []
        var inCodex = false
        func finishClaude() {
            guard let id = claudeID, titles.claude.count < maximumTitledSessions else { claudeID = nil; claudeLines = []; return }
            var transcript = LaneTranscript(path: "", window: nil)
            // The host sends the last few title lines of a long file, so a
            // generated title's own line may be just before the first one.
            transcript.startsMidStream = true
            transcript.consume(Data((claudeLines.joined(separator: "\n") + "\n").utf8))
            if let title = transcript.sessionTitle { titles.claude[id] = title }
            claudeID = nil
            claudeLines = []
        }
        for line in lines {
            if line.hasPrefix("@claude ") {
                finishClaude()
                inCodex = false
                let id = String(line.dropFirst(8)).trimmingCharacters(in: .whitespaces)
                claudeID = isValidAgentID(id) ? id : nil
            } else if line == "@codex" {
                finishClaude()
                inCodex = true
            } else if inCodex {
                codexLines.append(line)
            } else if claudeID != nil {
                claudeLines.append(line)
            }
        }
        finishClaude()
        if !codexLines.isEmpty {
            titles.codex = SessionTitle.codexNames(parsing: Data((codexLines.joined(separator: "\n") + "\n").utf8))
        }
        return titles
    }

    /// Ask one host. Nil means unknown: ssh failed, timed out, or the
    /// output did not reach the end mark.
    static func list(host: String?, config: HostSessionsConfiguration, statusOnly: Bool = false,
                     titles: TitleRequest? = nil, quick: Bool = false) async -> HostSessionListing? {
        let marks = Marks()
        guard let command = command(host: host, config: config, marks: marks, statusOnly: statusOnly, titles: titles,
                                    quick: quick) else { return nil }
        var timeout = statusOnly ? min(config.timeout, 10) : config.timeout
        if quick { timeout = min(timeout, quickTimeout) }
        return await Task.detached(priority: .utility) { () -> HostSessionListing? in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: command.executable)
            process.arguments = command.arguments
            let stdout = Pipe()
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            // A host's answer is untrusted: past the cap it is no answer, and
            // the ssh this started is ended.
            guard let data = BoundedProcessOutput.read(process, from: stdout, limit: HostSessions.maximumAnswer, timeout: timeout) else {
                return nil
            }
            guard let listing = parse(String(decoding: data, as: UTF8.self), marks: marks) else { return nil }
            return restrict(listing, to: titles)
        }.value
    }

    /// A host's answer is untrusted: its titles are believed only for what was asked.
    static func restrict(_ listing: HostSessionListing, to request: TitleRequest?) -> HostSessionListing {
        var listing = listing
        guard let request, !request.isEmpty else {
            listing.titles = RemoteTitles()
            return listing
        }
        let asked = Set(request.claudeIDs)
        listing.titles.claude = listing.titles.claude.filter { asked.contains($0.key) }
        if !request.codex { listing.titles.codex = [:] }
        listing.titlesAskedFor = request.claudeIDs
        listing.codexTitlesAsked = request.codex
        return listing
    }

    /// The most a host's answer may be.
    static let maximumAnswer = 4 << 20

    /// A Claude short id: letters, digits and dashes only.
    static func isValidAgentID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && !id.hasPrefix("-")
            && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    /// The one session launch may attach for `lane`, from what its host had
    /// running. A lane bound to a Claude session attaches it by short id
    /// while the host still lists that id; a Claude background lane
    /// attaches the one session whose name is exactly its own, working in
    /// its own folder; otherwise a
    /// tmux session with exactly the lane's session name. Nil when none of
    /// these holds; nothing is matched by folder or by part of a name.
    static func target(for lane: AgentLane, backend: any LaneBackend, listing: HostSessionListing,
                       config: HostSessionsConfiguration, remoteHost: String?) -> HostAttachTarget? {
        // A lane may be bound to its session and the host could not say
        // which: matching it by name instead could attach another session.
        guard backend.keepsRunningWhenDetached, listing.bindingsKnown else { return nil }
        let live = listing.claude.filter { $0.state != .ended && $0.agentID.map(isValidAgentID) == true }
        // A binding names a Claude session. It never decides a lane whose agent is not Claude (a lane reopened as Codex
        // keeps the binding its Claude session left), on the hub or anywhere, so that lane is attached by its tmux name.
        let bindingApplies = DetachedSessions.runsClaude(backend)
        if bindingApplies, let bound = listing.bindings[config.bindingKey(lane)] {
            let found = live.filter { $0.agentID == bound }
            if found.count == 1, found[0].isAttachable, let id = found[0].agentID { return .claude(id: id, host: remoteHost) }
            // Bound to a session the host no longer lists: nothing to attach.
            return nil
        }
        // A row that knows its session's short id attaches that one only.
        if backend is ClaudeBackgroundLaneBackend, let held = lane.agentSessionID, isValidAgentID(held) {
            let found = live.filter { $0.agentID == held }
            if found.count == 1, found[0].isAttachable { return .claude(id: held, host: remoteHost) }
            return nil
        }
        let name = backend.sessionName(for: lane)
        if backend is ClaudeBackgroundLaneBackend, let name {
            let folder = LaneStatusMatch.normalizedPath(lane.path)
            let found = live.filter { record in
                record.lane == name && record.directory.map(LaneStatusMatch.normalizedPath) == folder
            }
            if found.count == 1, found[0].isAttachable, let id = found[0].agentID { return .claude(id: id, host: remoteHost) }
            return nil
        }
        if let name, TmuxLaneSessions.isValidSessionName(name), listing.tmux.contains(name) {
            return .tmux(name: name, host: remoteHost)
        }
        return nil
    }

    /// The terminal process that attaches `target` and does nothing else:
    /// no fallback that starts a session. If it fails, the terminal ends and
    /// the row offers Reattach.
    static func launch(_ target: HostAttachTarget, lane: AgentLane, shell: String,
                       config: HostSessionsConfiguration) -> TerminalLaunch? {
        let attach: String
        let host: String?
        switch target {
        case .claude(let id, let on):
            guard isValidAgentID(id) else { return nil }
            // This Mac's terminal watches the process itself; another host's shell has to carry its own guard.
            attach = ClaudeAttachGuard.runningCheck(claude: ShellQuote.quote(config.claude), id: ShellQuote.quote(id))
                + ClaudeAttachGuard.line(claude: ShellQuote.quote(config.claude), id: ShellQuote.quote(id), mode: on == nil ? .app : .shell)
            host = on
        case .tmux(let name, let on):
            guard TmuxLaneSessions.isValidSessionName(name) else { return nil }
            attach = "exec " + ShellQuote.quote(config.tmux) + " attach-session -t " + ShellQuote.quote("=" + name)
            host = on
        }
        guard let host else {
            return TerminalLaunch(executable: shell, arguments: ["-l", "-i", "-c", attach], directory: lane.path, route: .local(.exactAttach))
        }
        guard AgentHosts.isValidName(host) else { return nil }
        let remote = ShellQuote.quote(config.shell) + " -lc " + ShellQuote.quote(attach)
        let line = "exec " + ShellQuote.quote(config.ssh) + " -t -o " + ShellQuote.quote("ConnectTimeout=\(config.connectTimeout)")
            + " -- " + ShellQuote.quote(host) + " " + ShellQuote.quote(remote)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return TerminalLaunch(executable: shell, arguments: ["-l", "-i", "-c", line], directory: home, route: .ssh(alias: host))
    }
}
