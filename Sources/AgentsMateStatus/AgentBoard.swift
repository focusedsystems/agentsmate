import Foundation

/// Every agent session on every Mac, gathered from what each app on each
/// Mac exports (``DisplayedExport``), for a board that is not itself an
/// agent app.
///
/// Each Mac is read the same way, by one read-only `sh` script
/// (``AgentBoard/script(marks:)``): run here directly, or over `ssh` in
/// batch mode for another Mac. Its output carries every app's export, every
/// app's summaries, the Mac's Claude Code background sessions and the bundle
/// ids of the apps running there. ``AgentBoard/cards(from:localHost:)``
/// turns those snapshots into one card per session.
public enum AgentBoard {
    /// Which column a card sits in.
    public enum Column: String, Sendable, CaseIterable, Identifiable {
        case needsYou = "needs_you"
        case working
        case idleOrDone = "idle_or_done"
        case notRunning = "not_running"

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .needsYou: "Needs You"
            case .working: "Working"
            case .idleOrDone: "Idle & Done"
            case .notRunning: "Not Running"
            }
        }

        /// The more urgent column first: what a duplicate of a card keeps.
        var urgency: Int {
            switch self {
            case .needsYou: 0
            case .working: 1
            case .idleOrDone: 2
            case .notRunning: 3
            }
        }

        static func of(row: DisplayedExport.Row) -> Column {
            if let column = row.column, let known = Column(rawValue: column) { return known }
            switch row.state {
            case .needsYou: return .needsYou
            case .working: return .working
            case .active, .idle: return .idleOrDone
            case .notAttached, .stopped, .unknown: return .notRunning
            }
        }

        static func of(state: LaneState) -> Column {
            switch state {
            case .waitingForInput, .permissionRequested: .needsYou
            case .running: .working
            case .done: .idleOrDone
            case .ended: .notRunning
            }
        }
    }

    /// One summary an app wrote for a session's conversation.
    public struct Summary: Equatable, Sendable {
        public var text: String
        public var generatedAt: Date?
        /// The conversation id, from the transcript file's name.
        public var conversationID: String
    }

    /// When a conversation's transcript file was last written, and where it is.
    public struct TranscriptTime: Equatable, Sendable {
        public var modified: Date
        public var path: String

        public init(modified: Date, path: String) {
            self.modified = modified
            self.path = path
        }
    }

    /// What one Mac had when it was asked.
    public struct HostSnapshot: Equatable, Sendable {
        /// The Mac's name in the hosts registry.
        public var host: String
        public var exports: [DisplayedExport]
        /// Conversation id to the newest summary any app on the Mac wrote.
        public var summaries: [String: Summary]
        /// Claude Code's background sessions on the Mac.
        public var claudeSessions: [LaneStatus]
        /// Bundle ids of the apps running on the Mac; nil when not known.
        public var runningApps: Set<String>?
        /// The latest status record each agent's hooks wrote for a lane or a
        /// conversation (`agentsmate-status`): when it last did something and,
        /// for Codex, the last thing it said.
        public var laneRecords: [LaneStatus]
        /// When each conversation's transcript was last written, by
        /// conversation id; nil when this read did not look.
        public var transcripts: [String: TranscriptTime]?
        /// Messages the person sent to many sessions, and what the Mac's sessions did with them.
        public var notices: [SessionNotice] = []
        public var receipts: [NoticeReceipt] = []

        public init(host: String, exports: [DisplayedExport] = [], summaries: [String: Summary] = [:],
                    claudeSessions: [LaneStatus] = [], runningApps: Set<String>? = nil,
                    laneRecords: [LaneStatus] = [], transcripts: [String: TranscriptTime]? = nil) {
            self.host = host
            self.exports = exports
            self.summaries = summaries
            self.claudeSessions = claudeSessions
            self.runningApps = runningApps
            self.laneRecords = laneRecords
            self.transcripts = transcripts
        }
    }

    /// The cards the host and agent chips and the search let through. Every
    /// card is a candidate: a stopped one is not left out.
    public static func filter(_ cards: [Card], query: String, host: String, agent: String,
                              appName: (String?) -> String?) -> [Card] {
        let text = query.trimmingCharacters(in: .whitespaces)
        return cards.filter { card in
            if !host.isEmpty, card.host.caseInsensitiveCompare(host) != .orderedSame { return false }
            if !agent.isEmpty, (card.agent ?? "").caseInsensitiveCompare(agent) != .orderedSame { return false }
            guard !text.isEmpty else { return true }
            let fields = [card.title, card.sessionTitle, card.recap, card.section, card.folder, card.host,
                          appName(card.app)]
            return fields.contains { $0?.localizedCaseInsensitiveContains(text) == true }
        }
    }

    /// Every column in board order, empty ones included.
    public static func columns(_ cards: [Card]) -> [(column: Column, cards: [Card])] {
        Column.allCases.map { column in (column, cards.filter { $0.column == column }) }
    }

    /// One session as the board shows it.
    public struct Card: Identifiable, Equatable, Sendable {
        /// Where the session runs and which it is: stable across refreshes.
        public var id: String
        public var title: String
        /// The session's own title (`/rename`), when the row shows one.
        public var sessionTitle: String?
        public var summary: String?
        public var column: Column
        public var state: DisplayedExport.State
        /// The app that shows the session: its owner when known. Nil for a
        /// background session no app lists.
        public var app: String?
        /// The heading the app lists it under.
        public var section: String?
        /// The Mac the session runs on.
        public var host: String
        /// The Mac whose app export the card came from.
        public var seenOn: String
        public var folder: String?
        /// `claude`, `codex`, or nil.
        public var agent: String?
        /// `tmux`, `claude-bg`, `command`, … or `claude-bg` for an unlisted session.
        public var backend: String
        /// The row's lane id in its app; nil for an unlisted session.
        public var laneID: String?
        /// A background session's short id.
        public var sessionID: String?
        /// The conversation id, when known.
        public var conversationID: String?
        /// The tmux session name.
        public var sessionName: String?
        /// When the session's summary was last written, which follows its
        /// last reply; nil when it has none. (A polled list's time is only
        /// when it was read.)
        public var updatedAt: Date?
        /// When the agent last did anything in the session: its transcript's
        /// last write, or its newest hook record. Known for a stopped or
        /// unattached session too; nil only when no source has it.
        public var lastActiveAt: Date?
        /// The first line of the agent's last reply, for a session with no
        /// summary: what its hook reported at the end of the turn, or what
        /// the end of its transcript says.
        public var lastReply: String?
        /// Claude Code's own recap from the transcript (`away_summary`), when
        /// the conversation has one and nothing was said after it. Read from
        /// the transcript on this Mac only.
        public var awaySummary: String?
        /// The conversation's transcript file on the Mac the session runs on,
        /// for a card with no recap to read the end of.
        public var transcriptPath: String?
        /// Whether a terminal in the app has it open.
        public var attached: Bool

        /// Whether the session is running at all.
        public var isRunning: Bool { column != .notRunning }

        /// The line a card shows: Claude Code's own recap, else the app's
        /// summary, else the agent's last reply.
        public var recap: String? {
            if let awaySummary, !awaySummary.isEmpty { return awaySummary }
            if let summary, !summary.isEmpty { return summary }
            if let lastReply, !lastReply.isEmpty { return lastReply }
            return nil
        }

        /// When the session last did anything, as far as any source knows.
        public var activity: Date? { lastActiveAt ?? updatedAt }
    }

    // MARK: Script

    /// The frame's marks for one read, each with a fresh nonce so nothing a
    /// file contains can move the frame.
    public struct Marks: Equatable, Sendable {
        public let nonce: String
        public init(nonce: String = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()) {
            self.nonce = nonce
        }
        func mark(_ name: String) -> String { "<<agentsmate:\(nonce):\(name)>>" }
        var export: String { mark("export") }
        var summariesPrefix: String { mark("summaries") }
        var agents: String { mark("agents") }
        var apps: String { mark("apps") }
        var lanes: String { mark("lanes") }
        var times: String { mark("times") }
        var notices: String { mark("notices") }
        var receipts: String { mark("receipts") }
        var end: String { mark("end") }
    }

    /// The read-only script that prints one Mac's snapshot.
    ///
    /// `listsApps` false leaves out the running-app lookup (a `ps` and one `PlistBuddy` per app, every few seconds), for the
    /// Mac the board runs on, which asks the system for its running apps in process instead.
    ///
    /// `listsActivity` adds when each recent conversation's transcript was last written (one `find`, a fifth of a second
    /// on a Mac with thousands of transcripts), so a poll every few seconds leaves it out most times.
    public static func script(marks: Marks, listsApps: Bool = true, listsActivity: Bool = true,
                              activityDays: Int = 7) -> String {
        let q = ShellWords.quote
        // Every file in one `awk`, not an `echo` and a `cat` per file: a Mac with a hundred lane records is read every few
        // seconds, by every Mac that shows it. `getline` passes over a file that went away since the shell listed it,
        // where naming the file to `awk` as input would end the read there.
        func each(_ mark: String, _ files: String) -> String {
            "LC_ALL=C awk 'BEGIN { for (i = 2; i < ARGC; i++) { n = 0; while ((getline l < ARGV[i]) > 0) { if (!n++) print ARGV[1]; print l } "
                + "close(ARGV[i]) } }' " + q(mark) + " " + files + " 2>/dev/null"
        }
        var lines = [
            "d=\"${XDG_STATE_HOME:-$HOME/.local/state}/agentsmate\"",
            each(marks.export, "\"$d\"/*/displayed.json"),
            each(marks.summariesPrefix, "\"$HOME\"/Library/Caches/*/agent-summaries.json"),
            "echo " + q(marks.agents) + "; cat \"$d/claude-agents.json\" 2>/dev/null; echo",
            each(marks.lanes, "\"$d\"/lanes/*.json"),
            each(marks.notices, "\"$d\"/notices/*.json"),
            each(marks.receipts, "\"$d\"/notices/*/*.json"),
            "echo " + q(marks.apps),
        ]
        if listsActivity {
            lines.append("echo " + q(marks.times))
            lines.append("find \"$HOME/.claude/projects\" \"$HOME/.codex/sessions\" -name '*.jsonl' -mtime -\(max(activityDays, 1)) "
                + "-not -path '*/subagents/*' -exec stat -f '%m %N' {} + 2>/dev/null")
        }
        if listsApps {
            lines.append("ps -axo comm= | sed -n 's#^\\(.*\\.app\\)/Contents/MacOS/[^/]*$#\\1#p' | sort -u | while read -r a; do "
                + "/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' \"$a/Contents/Info.plist\" 2>/dev/null; done")
        }
        lines.append("echo " + q(marks.end))
        return lines.joined(separator: "\n")
    }

    /// The snapshot in a Mac's output, or nil when it did not answer to the end.
    public static func parse(_ output: String, host: String, marks: Marks, now: Date = Date()) -> HostSnapshot? {
        let lines = output.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        guard lines.filter({ $0 == marks.end }).count == 1 else { return nil }
        var snapshot = HostSnapshot(host: host)
        var current: String?
        var body: [String] = []
        var apps: Set<String> = []
        var sawApps = false
        var times: [String: TranscriptTime] = [:]
        var sawTimes = false
        func flush() {
            defer { body = [] }
            guard let current else { return }
            let data = Data(body.joined(separator: "\n").utf8)
            switch current {
            case "export":
                if let export = DisplayedExport.decode(data) { snapshot.exports.append(export) }
            case "summaries":
                for summary in summaries(in: data) {
                    if let have = snapshot.summaries[summary.conversationID],
                       (have.generatedAt ?? .distantPast) >= (summary.generatedAt ?? .distantPast) { continue }
                    snapshot.summaries[summary.conversationID] = summary
                }
            case "agents":
                snapshot.claudeSessions = ClaudeAgentsList.parse(data, includeInteractive: false, now: now)
            case "lanes":
                if let record = LaneStatusDirectory.decode(data) { snapshot.laneRecords.append(record) }
            case "notices":
                if let notice = NoticeDirectory.decodeNotice(data) { snapshot.notices.append(notice) }
            case "receipts":
                if let receipt = NoticeDirectory.decodeReceipt(data) { snapshot.receipts.append(receipt) }
            case "times":
                sawTimes = true
                for line in body {
                    guard let space = line.firstIndex(of: " "), let epoch = TimeInterval(line[..<space]) else { continue }
                    let path = String(line[line.index(after: space)...])
                    guard let conversation = conversationID(inTranscript: path) else { continue }
                    let at = Date(timeIntervalSince1970: epoch)
                    if let have = times[conversation], have.modified >= at { continue }
                    times[conversation] = TranscriptTime(modified: at, path: path)
                }
            case "apps":
                sawApps = true
                apps.formUnion(body.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
            default: break
            }
        }
        for line in lines {
            let section: String? = switch line {
            case marks.export: "export"
            case marks.summariesPrefix: "summaries"
            case marks.agents: "agents"
            case marks.apps: "apps"
            case marks.lanes: "lanes"
            case marks.times: "times"
            case marks.notices: "notices"
            case marks.receipts: "receipts"
            case marks.end: "end"
            default: nil
            }
            if let section {
                flush()
                if section == "end" { break }
                current = section
            } else {
                body.append(line)
            }
        }
        if sawApps { snapshot.runningApps = apps }
        if sawTimes { snapshot.transcripts = times }
        return snapshot
    }

    /// The summaries in one app's `agent-summaries.json`, each tied to the
    /// conversation its transcript file names.
    static func summaries(in data: Data) -> [Summary] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let iso = ISO8601DateFormatter()
        return object.values.compactMap { value in
            guard let fields = value as? [String: Any], let text = fields["summary"] as? String, !text.isEmpty,
                  let source = fields["source"] as? String,
                  let conversation = conversationID(inTranscript: source) else { return nil }
            let at = (fields["generatedAt"] as? String).flatMap { iso.date(from: $0) }
            return Summary(text: text, generatedAt: at, conversationID: conversation)
        }
    }

    /// The conversation id a transcript's file name ends with: a UUID.
    static func conversationID(inTranscript path: String) -> String? {
        let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        guard name.count >= 36 else { return nil }
        let tail = String(name.suffix(36)).lowercased()
        return UUID(uuidString: tail) != nil ? tail : nil
    }

    // MARK: Cards

    /// One card per session across every snapshot.
    ///
    /// The same session can be listed by several apps and seen from several
    /// Macs. It is one card, keyed by the Mac it runs on and its id (its
    /// short id, else its conversation, else its tmux name, else its lane).
    /// The copy kept is the one an app on `localHost` lists, so opening it
    /// opens it here; then the copy from the app that owns the session; then
    /// the most urgent. An export from an app that is no longer running is
    /// stale and ignored. Background sessions no app lists get a card of
    /// their own with no app.
    public static func cards(from snapshots: [HostSnapshot], localHost: String) -> [Card] {
        var byKey: [String: (card: Card, rank: [Int])] = [:]
        var summaries: [String: Summary] = [:]
        for snapshot in snapshots {
            for (key, summary) in snapshot.summaries {
                if let have = summaries[key], (have.generatedAt ?? .distantPast) >= (summary.generatedAt ?? .distantPast) { continue }
                summaries[key] = summary
            }
        }
        // Short id to conversation id, from every Mac's background list.
        var conversations: [String: String] = [:]
        for snapshot in snapshots {
            for record in snapshot.claudeSessions {
                guard let id = record.agentID else { continue }
                if let full = record.sessionID { conversations[snapshot.host + "\u{1}" + id] = full.lowercased() }
            }
        }

        let activity = ActivityIndex(snapshots)

        for snapshot in snapshots {
            for export in snapshot.exports {
                let bundle = export.app.bundleID
                if let running = snapshot.runningApps, !running.contains(bundle) { continue }
                let rows = export.allAgents.isEmpty ? export.rows : export.allAgents
                for row in rows {
                    let host = (row.host?.isEmpty == false ? row.host! : snapshot.host)
                    let short = row.sessionID.flatMap { $0.isEmpty ? nil : $0 }
                    var conversation = row.attachedSessionID.flatMap { $0.count >= 32 ? $0.lowercased() : nil }
                    if conversation == nil, let short { conversation = conversations[host + "\u{1}" + short] }
                    let identity = short.map { "id:" + $0 } ?? conversation.map { "conv:" + $0 }
                        ?? row.sessionName.map { "tmux:" + $0 } ?? "lane:" + row.laneID
                    let key = host.lowercased() + "\u{1}" + identity
                    let column = Column.of(row: row)
                    let summary = conversation.flatMap { summaries[$0] }
                        ?? short.flatMap { id in summaries.first { $0.key.hasPrefix(id.lowercased()) }?.value }
                    let seen = activity.lookup(host: host, conversation: conversation, session: row.sessionName,
                                               lane: row.laneID)
                    let card = Card(id: key, title: row.title, sessionTitle: row.sessionTitle, summary: summary?.text,
                                    column: column, state: row.state, app: row.ownerApp ?? bundle, section: row.section,
                                    host: host, seenOn: snapshot.host, folder: row.folder, agent: row.agent,
                                    backend: row.backend, laneID: row.laneID, sessionID: short,
                                    conversationID: conversation, sessionName: row.sessionName,
                                    updatedAt: summary?.generatedAt, lastActiveAt: seen.at,
                                    lastReply: summary == nil ? seen.reply : nil, transcriptPath: seen.path,
                                    attached: row.attached)
                    // Lower ranks win: listed here, listed by its owner, urgent, open.
                    let rank = [snapshot.host == localHost ? 0 : 1,
                                (row.ownerApp == nil || row.ownerApp == bundle) ? 0 : 1,
                                column.urgency,
                                row.attached ? 0 : 1]
                    if let have = byKey[key], have.rank.lexicographicallyPrecedes(rank) || have.rank == rank { continue }
                    byKey[key] = (card, rank)
                }
            }
        }

        // Background sessions no app lists.
        for snapshot in snapshots {
            for record in snapshot.claudeSessions where record.state != .ended {
                guard let id = record.agentID else { continue }
                let key = snapshot.host.lowercased() + "\u{1}id:" + id
                if byKey[key] != nil { continue }
                let conversation = record.sessionID?.lowercased()
                if let conversation, byKey.values.contains(where: { $0.card.conversationID == conversation }) { continue }
                let column = Column.of(state: record.state)
                let seen = activity.lookup(host: snapshot.host, conversation: conversation, session: nil, lane: nil)
                let card = Card(id: key, title: record.lane ?? id, sessionTitle: nil,
                                summary: conversation.flatMap { summaries[$0]?.text }, column: column,
                                state: column == .needsYou ? .needsYou : column == .working ? .working : .idle,
                                app: nil, section: nil, host: snapshot.host, seenOn: snapshot.host,
                                folder: record.directory, agent: "claude", backend: "claude-bg", laneID: nil,
                                sessionID: id, conversationID: conversation, sessionName: nil,
                                updatedAt: conversation.flatMap { summaries[$0]?.generatedAt }, lastActiveAt: seen.at,
                                lastReply: conversation.flatMap { summaries[$0] } == nil ? seen.reply : nil,
                                transcriptPath: seen.path, attached: false)
                byKey[key] = (card, [2, 1, column.urgency, 1])
            }
        }

        return byKey.values.map(\.card).sorted { a, b in
            if a.column != b.column { return a.column.urgency < b.column.urgency }
            let at = a.activity ?? .distantPast, bt = b.activity ?? .distantPast
            if at != bt { return at > bt }
            return a.title.localizedStandardCompare(b.title) == .orderedAscending
        }
    }
}

/// When each session last did anything and what it last said, from the hook
/// records and the transcript times every Mac reported.
struct ActivityIndex {
    private struct Key: Hashable { var host: String; var name: String }
    private var records: [Key: LaneStatus] = [:]
    private var bySession: [Key: LaneStatus] = [:]
    private var transcripts: [Key: AgentBoard.TranscriptTime] = [:]

    init(_ snapshots: [AgentBoard.HostSnapshot]) {
        for snapshot in snapshots {
            let host = snapshot.host.lowercased()
            for record in snapshot.laneRecords {
                if let lane = record.lane, !lane.isEmpty { Self.keep(record, in: &records, Key(host: host, name: lane)) }
                if let id = record.sessionID, !id.isEmpty { Self.keep(record, in: &bySession, Key(host: host, name: id.lowercased())) }
            }
            for (conversation, time) in snapshot.transcripts ?? [:] {
                let key = Key(host: host, name: conversation)
                if let have = transcripts[key], have.modified >= time.modified { continue }
                transcripts[key] = time
            }
        }
    }

    private static func keep(_ record: LaneStatus, in table: inout [Key: LaneStatus], _ key: Key) {
        if let have = table[key], have.updatedAt >= record.updatedAt { return }
        table[key] = record
    }

    /// The session's last activity and last reply. A hook record found by the
    /// session's tmux name or its app lane id counts only when it does not
    /// name a different conversation than the one the row is attached to.
    func lookup(host: String, conversation: String?, session: String?, lane: String?) -> (at: Date?, reply: String?, path: String?) {
        let host = host.lowercased()
        var record = conversation.flatMap { bySession[Key(host: host, name: $0)] }
        if record == nil {
            let names = [session, lane.map(LaneStatus.appLaneKey)].compactMap { $0 }
            record = names.compactMap { records[Key(host: host, name: $0)] }.max { $0.updatedAt < $1.updatedAt }
            if let found = record, let conversation, let id = found.sessionID, !id.isEmpty, id.lowercased() != conversation { record = nil }
        }
        let conversation = conversation ?? record?.sessionID?.lowercased()
        let transcript = conversation.flatMap { transcripts[Key(host: host, name: $0)] }
        let at = [record?.updatedAt, transcript?.modified].compactMap { $0 }.max()
        let reply = record.flatMap { $0.event == "Stop" || $0.agent == "codex" ? $0.message : nil }.flatMap(RecapLine.make)
        return (at, reply, transcript?.path)
    }
}

/// A one-line recap taken from an agent's own words, without a model.
public enum RecapLine {
    public static let maxLength = 140

    /// Claude Code's own recap, which is already a few sentences: whitespace
    /// folded and cut to a short paragraph at a word.
    public static func recap(_ text: String) -> String? {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !flat.isEmpty else { return nil }
        guard flat.count > 240 else { return flat }
        let cut = flat.prefix(239)
        let atWord = cut.lastIndex(of: " ").map { String(cut[..<$0]) } ?? String(cut)
        return atWord.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) + "…"
    }

    /// The first sentence or line of a reply, with markdown marks removed
    /// and cut to a short line at a word; nil for an empty reply.
    public static func make(_ reply: String) -> String? {
        guard var text = reply.split(whereSeparator: \.isNewline).lazy.compactMap({ plain($0) }).first else { return nil }
        if let stop = text.range(of: ". ") ?? text.range(of: ": "), text.distance(from: text.startIndex, to: stop.lowerBound) >= 30 {
            if text[stop].hasPrefix(".") { text = String(text[..<stop.lowerBound]) }
        }
        return cut(text, to: maxLength)
    }

    /// A whole reply as plain text on one line: no markdown marks, links as
    /// their text, and no code blocks, tables or rules; nil when nothing is
    /// left. A reply that was cut short may end inside a link.
    public static func spoken(_ reply: String) -> String? {
        var inFence = false
        var lines: [String] = []
        for raw in reply.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") { inFence.toggle(); continue }
            if !inFence, let text = plain(raw) { lines.append(text) }
        }
        var text = lines.joined(separator: " ")
        for (pattern, with) in [(#"!?\[([^\]\[]*)\]\([^)\s]*(\)|…?$)"#, "$1"), (#"(?<![\w*])\*([^*\s][^*]*)\*(?![\w*])"#, "$1"),
                                (#"(?<!\w)__?([^_\s][^_]*)__?(?!\w)"#, "$1"), (#"~~"#, ""), (#"<(https?://[^>\s]+)>"#, "$1")] {
            text = text.replacingOccurrences(of: pattern, with: with, options: .regularExpression)
        }
        text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return text.isEmpty ? nil : text
    }

    /// One line without its markdown marks; nil for a rule, a table row, a fence or an empty line.
    private static func plain(_ raw: Substring) -> String? {
        var line = raw.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("```") || line.hasPrefix("|") || line.allSatisfy({ "-=*_# ".contains($0) }) { return nil }
        while let first = line.first, "#>-*• ".contains(first) { line.removeFirst() }
        line = line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
        return line.isEmpty ? nil : line
    }

    /// `text` cut at a word to at most `limit` characters.
    public static func cut(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        let cut = text.prefix(limit - 1)
        let atWord = cut.lastIndex(of: " ").map { String(cut[..<$0]) } ?? String(cut)
        return atWord.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) + "…"
    }
}

/// POSIX shell single-quoting, for the scripts this module hands to `sh`.
public enum ShellWords {
    public static func quote(_ s: String) -> String {
        // Scalar by scalar: an apostrophe joined to a combining mark is one
        // Character, which a search for "'" steps over.
        var quoted = String.UnicodeScalarView()
        quoted.append("'")
        for scalar in s.unicodeScalars {
            if scalar == "'" { quoted.append(contentsOf: "'\\''".unicodeScalars) } else { quoted.append(scalar) }
        }
        quoted.append("'")
        return String(quoted)
    }
}
