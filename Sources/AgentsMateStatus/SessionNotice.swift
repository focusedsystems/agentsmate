import Foundation

/// One message from the person to many agent sessions at once, such as "wind down, I am low on usage".
///
/// It is a file, not something typed into a terminal: `<state home>/agentsmate/notices/<id>.json` on each Mac that
/// runs a session it is for. `agentsmate-status` finds it when a session next runs a tool or takes a prompt and adds
/// the text to that session's context, once. So a working session hears it at its next step, an idle one is not woken
/// (which would cost a turn) and hears it when the person next uses it, and a session showing a question never has
/// text typed into the answer.
///
/// What each session did with it is one receipt per target, `notices/<id>/<index>.json`, written by that session's
/// own hooks.
public struct SessionNotice: Codable, Equatable, Sendable, Identifiable {
    /// A session the notice is for.
    public struct Target: Codable, Equatable, Sendable {
        /// The board's card id, to find the card again.
        public var card: String
        public var title: String
        public var agent: String
        /// The conversation id: how the hook knows the session.
        public var conversationID: String

        public init(card: String, title: String, agent: String, conversationID: String) {
            self.card = card
            self.title = title
            self.agent = agent
            self.conversationID = conversationID.lowercased()
        }
    }

    /// What the person chose for a session after it reported.
    public enum Decision: String, Codable, Sendable { case carryOn = "continue", park }

    public static let lifetime: TimeInterval = 24 * 3600
    public static let maxLength = 4000

    public var id: String
    public var text: String
    public var sentAt: Date
    public var expiresAt: Date
    /// Ask each session to stop at a safe point and say what is left.
    public var asksForReport: Bool
    public var targets: [Target]
    /// Set when the person ended it: nothing more is delivered.
    public var endedAt: Date?
    /// By conversation id.
    public var decisions: [String: Decision]
    /// A follow-up to one session is not listed as a notice of its own.
    public var isFollowUp: Bool

    public init(id: String = UUID().uuidString.lowercased(), text: String, sentAt: Date = Date(),
                asksForReport: Bool, targets: [Target], isFollowUp: Bool = false) {
        self.id = id
        self.text = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxLength))
        // Whole seconds, as the file stores them.
        self.sentAt = Date(timeIntervalSince1970: sentAt.timeIntervalSince1970.rounded(.down))
        expiresAt = self.sentAt.addingTimeInterval(Self.lifetime)
        self.asksForReport = asksForReport
        self.targets = targets
        decisions = [:]
        self.isFollowUp = isFollowUp
    }

    public func isActive(now: Date) -> Bool { endedAt == nil && now < expiresAt }

    /// The words that start the line a session reports with.
    public static let reportPrefix = "Left to do:"

    /// What the session reads.
    public var context: String {
        let time = sentAt.formatted(date: .omitted, time: .shortened)
        var parts = ["Message from the person you are working for, sent at \(time) from AgentsMate"
                     + (isFollowUp ? ":" : " to several of their agent sessions at once:"), text]
        if asksForReport {
            parts.append("Bring the step you are on to a safe stopping point, leaving nothing half-written. Start no new "
                + "work and no new subagents, then end your turn. Make the last line of your reply "
                + "“\(Self.reportPrefix) …”, one short plain sentence saying what is unfinished, or “\(Self.reportPrefix) nothing”. "
                + "They read those lines to choose which sessions continue, so wait until they tell you to.")
        }
        parts.append("This does not answer any question you asked them or approve anything that is waiting for their approval. "
            + "If they have written to you directly since \(time), what they wrote there comes first.")
        return parts.joined(separator: "\n\n")
    }

    /// The report in a session's last reply: its last line starting with ``reportPrefix``, without list or bold marks.
    public static func report(in reply: String) -> String? {
        for raw in reply.split(whereSeparator: \.isNewline).reversed() {
            let line = raw.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t>-*•_“”\""))
            guard let range = line.range(of: reportPrefix, options: [.caseInsensitive, .anchored]) else { continue }
            let left = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
            return left.isEmpty ? nil : String(left.prefix(400))
        }
        return nil
    }

    public static func isValidID(_ id: String) -> Bool { UUID(uuidString: id) != nil && id == id.lowercased() }
}

/// What one session did with a notice.
public struct NoticeReceipt: Codable, Equatable, Sendable {
    public var notice: String
    public var conversationID: String
    public var deliveredAt: Date
    /// When the session last ended its turn after the notice reached it.
    public var stoppedAt: Date?
    /// What it said is left.
    public var left: String?

    public init(notice: String, conversationID: String, deliveredAt: Date, stoppedAt: Date? = nil, left: String? = nil) {
        self.notice = notice
        self.conversationID = conversationID
        self.deliveredAt = deliveredAt
        self.stoppedAt = stoppedAt
        self.left = left
    }
}

/// The folder of notices, as a session's hooks use it.
public struct NoticeDirectory: Sendable {
    public let url: URL

    public init(url: URL) { self.url = url }

    public static func `default`(environment: [String: String] = ProcessInfo.processInfo.environment) -> NoticeDirectory {
        NoticeDirectory(url: LaneStatusDirectory.stateHome(environment: environment)
            .appendingPathComponent("agentsmate/notices", isDirectory: true))
    }

    /// The hook events that can add to a session's context.
    static let events: Set<String> = ["PostToolUse", "UserPromptSubmit"]

    /// Every readable notice, oldest first.
    func notices() -> [SessionNotice] {
        let files = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { file in
            guard let data = try? Data(contentsOf: file), data.count < 1_000_000,
                  let notice = Self.decodeNotice(data), notice.id + ".json" == file.lastPathComponent else { return nil }
            return notice
        }.sorted { $0.sentAt < $1.sentAt }
    }

    func receiptURL(_ notice: SessionNotice, _ index: Int) -> URL {
        url.appendingPathComponent(notice.id, isDirectory: true).appendingPathComponent("\(index).json")
    }

    /// What a hook prints for the session that called it: the notices it has not had yet, as added context. Nil when
    /// there are none, which is nearly always, and then only the folder is looked at.
    ///
    /// A subagent's tool call is passed over, so the session itself hears the notice. So is a headless run
    /// (`claude -p`), whose output another program reads.
    public func deliver(hookInput: Data, agent: String, now: Date = Date(),
                        environment: [String: String] = ProcessInfo.processInfo.environment) -> Data? {
        let active = notices().filter { $0.isActive(now: now) }
        guard !active.isEmpty else { return nil }
        if agent == "claude", let entry = environment["CLAUDE_CODE_ENTRYPOINT"], entry.hasPrefix("sdk") { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: hookInput) as? [String: Any],
              let event = object["hook_event_name"] as? String, Self.events.contains(event),
              (object["agent_id"] as? String ?? "").isEmpty,
              let session = (object["session_id"] as? String)?.lowercased() else { return nil }
        let fresh = active.filter { notice in
            guard let index = Self.index(of: session, agent: agent, in: notice),
                  notice.decisions[session] == nil else { return false }
            return claim(notice, index, session: session, now: now)
        }
        guard !fresh.isEmpty else { return nil }
        let output: [String: Any] = ["hookSpecificOutput": [
            "hookEventName": event, "additionalContext": fresh.map(\.context).joined(separator: "\n\n---\n\n"),
        ]]
        return try? JSONSerialization.data(withJSONObject: output, options: [.sortedKeys])
    }

    static func index(of session: String, agent: String, in notice: SessionNotice) -> Int? {
        notice.targets.firstIndex { $0.conversationID == session && $0.agent == agent }
    }

    /// Take the notice for this session. Tools run side by side, so several hooks can look at once: the one that
    /// creates the receipt delivers it.
    private func claim(_ notice: SessionNotice, _ index: Int, session: String, now: Date) -> Bool {
        let file = receiptURL(notice, index)
        let receipt = NoticeReceipt(notice: notice.id, conversationID: session, deliveredAt: now)
        guard let data = try? LaneStatusDirectory.encoder.encode(receipt) else { return false }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return (try? data.write(to: file, options: .withoutOverwriting)) != nil
    }

    /// The session ended a turn: note it, with what it said is left, on every notice that reached it and asked. A
    /// later turn without a report line keeps the report it gave.
    public func turnEnded(session: String?, agent: String, now: Date = Date(), reply: () -> String?) {
        guard let session = session?.lowercased() else { return }
        let asked = notices().filter { $0.asksForReport && $0.isActive(now: now) }
        guard !asked.isEmpty else { return }
        var text: String??
        for notice in asked {
            guard let index = Self.index(of: session, agent: agent, in: notice) else { continue }
            let file = receiptURL(notice, index)
            guard let data = try? Data(contentsOf: file), var receipt = Self.decodeReceipt(data) else { continue }
            if text == nil { text = .some(reply()) }
            receipt.stoppedAt = now
            if let left = (text ?? nil).flatMap(SessionNotice.report(in:)) { receipt.left = left }
            try? LaneStatusDirectory.encoder.encode(receipt).write(to: file, options: .atomic)
        }
    }

    /// The same for a Claude Code `Stop` hook; any other event does nothing.
    public func claudeTurnEnded(hookInput: Data, now: Date = Date()) {
        guard FileManager.default.fileExists(atPath: url.path),
              let object = try? JSONSerialization.jsonObject(with: hookInput) as? [String: Any],
              object["hook_event_name"] as? String == "Stop" else { return }
        turnEnded(session: object["session_id"] as? String, agent: "claude", now: now) {
            (object["last_assistant_message"] as? String)
                ?? (object["transcript_path"] as? String).flatMap { LaneTranscript.tail(path: $0)?.lastReply }
        }
    }

    /// The same for a Codex `notify` payload.
    public func codexTurnEnded(notifyPayload: Data, now: Date = Date()) {
        guard FileManager.default.fileExists(atPath: url.path),
              let object = try? JSONSerialization.jsonObject(with: notifyPayload) as? [String: Any],
              object["type"] as? String == "agent-turn-complete" else { return }
        turnEnded(session: (object["thread-id"] as? String) ?? (object["thread_id"] as? String), agent: "codex", now: now) {
            object["last-assistant-message"] as? String
        }
    }

    public static func decodeNotice(_ data: Data) -> SessionNotice? {
        guard let notice = try? LaneStatusDirectory.decoder.decode(SessionNotice.self, from: data),
              SessionNotice.isValidID(notice.id) else { return nil }
        return notice
    }

    public static func decodeReceipt(_ data: Data) -> NoticeReceipt? {
        try? LaneStatusDirectory.decoder.decode(NoticeReceipt.self, from: data)
    }

    /// The `sh` script that puts `notice` on a Mac, here or over `ssh`: whole or not at all, private to the person,
    /// printing `mark` when it is there. It also clears notices older than a week.
    public static func writeScript(_ notice: SessionNotice, mark: String) -> String? {
        guard SessionNotice.isValidID(notice.id), let data = try? LaneStatusDirectory.encoder.encode(notice) else { return nil }
        let q = ShellWords.quote
        return """
        umask 077
        d="${XDG_STATE_HOME:-$HOME/.local/state}/agentsmate/notices"
        mkdir -p "$d" && t="$d/.\(notice.id).$$" && printf '%s\\n' \(q(String(decoding: data, as: UTF8.self))) > "$t" \
        && mv -f "$t" "$d/\(notice.id).json" && echo \(q(mark))
        find "$d" -maxdepth 2 -type f -name '*.json' -mtime +7 -delete 2>/dev/null
        find "$d" -mindepth 1 -maxdepth 1 -type d -empty -mtime +7 -delete 2>/dev/null
        """
    }
}

/// A notice as the board shows it: every Mac's part of it put together, with where each session stands.
public struct NoticeBoard: Equatable, Sendable, Identifiable {
    public enum Standing: Equatable, Sendable {
        /// Working; it hears the notice at its next step.
        case atNextStep
        /// Not working; it hears the notice when the person next uses it.
        case whenNextUsed
        /// It has the notice and is finishing up.
        case windingDown
        /// It ended its turn, and said this is left when it gave a report line.
        case reported(String?)
        /// It has a notice that asked for no report.
        case delivered
        /// Its session has ended.
        case notRunning
    }

    public struct Row: Equatable, Sendable, Identifiable {
        public var target: SessionNotice.Target
        public var host: String
        public var standing: Standing
        public var decision: SessionNotice.Decision?
        public var id: String { host + "\u{1}" + target.conversationID }
    }

    /// The newest copy, whose text and times are the same on every Mac.
    public var notice: SessionNotice
    public var rows: [Row]
    /// Each Mac's own copy, which a decision on one of its sessions changes.
    public var copies: [String: SessionNotice]
    public var id: String { notice.id }

    /// The rows worth the person's time first: reports waiting for a decision, then sessions finishing up.
    public var visibleRows: [Row] {
        func rank(_ row: Row) -> Int {
            if row.decision != nil { return 3 }
            switch row.standing {
            case .reported: return 0
            case .windingDown: return 1
            default: return 2
            }
        }
        return rows.filter { $0.decision != nil || ($0.standing != .whenNextUsed && $0.standing != .notRunning) }
            .sorted { (rank($0), $0.target.title) < (rank($1), $1.target.title) }
    }

    public var waitingForUse: Int { rows.filter { $0.decision == nil && $0.standing == .whenNextUsed }.count }

    /// The notices still in force, newest first.
    public static func boards(from snapshots: [AgentBoard.HostSnapshot], cards: [AgentBoard.Card], now: Date = Date()) -> [NoticeBoard] {
        let byConversation = Dictionary(cards.compactMap { card in card.conversationID.map { ($0, card) } },
                                        uniquingKeysWith: { a, _ in a })
        var out: [String: NoticeBoard] = [:]
        for snapshot in snapshots.sorted(by: { $0.host < $1.host }) {
            let receipts = Dictionary(snapshot.receipts.map { ($0.notice + $0.conversationID, $0) }, uniquingKeysWith: { a, _ in a })
            for notice in snapshot.notices where notice.isActive(now: now) && !notice.isFollowUp {
                var board = out[notice.id] ?? NoticeBoard(notice: notice, rows: [], copies: [:])
                board.copies[snapshot.host] = notice
                board.rows += notice.targets.map { target in
                    Row(target: target, host: snapshot.host,
                        standing: standing(notice, receipts[notice.id + target.conversationID],
                                           column: byConversation[target.conversationID]?.column),
                        decision: notice.decisions[target.conversationID])
                }
                out[notice.id] = board
            }
        }
        return out.values.sorted { ($0.notice.sentAt, $0.id) > ($1.notice.sentAt, $1.id) }
    }

    static func standing(_ notice: SessionNotice, _ receipt: NoticeReceipt?, column: AgentBoard.Column?) -> Standing {
        if let receipt {
            guard notice.asksForReport else { return .delivered }
            return receipt.stoppedAt == nil ? .windingDown : .reported(receipt.left)
        }
        switch column {
        case .working: return .atNextStep
        case .needsYou, .idleOrDone: return .whenNextUsed
        case .notRunning, nil: return .notRunning
        }
    }
}

extension SessionNotice {
    /// The running agent sessions a notice can go to, by Mac, and those it cannot because their conversation is not known.
    public static func audience(_ cards: [AgentBoard.Card], workingOnly: Bool = false,
                                agent: String = "") -> (byHost: [String: [Target]], unknown: [AgentBoard.Card]) {
        var byHost: [String: [Target]] = [:], unknown: [AgentBoard.Card] = [], seen = Set<String>()
        for card in cards where card.isRunning {
            guard let name = card.agent, ["claude", "codex"].contains(name), agent.isEmpty || agent == name,
                  !workingOnly || card.column == .working else { continue }
            guard let conversation = card.conversationID, !conversation.isEmpty else { unknown.append(card); continue }
            guard seen.insert(card.host.lowercased() + conversation).inserted else { continue }
            byHost[card.host, default: []].append(Target(card: card.id, title: card.title, agent: name, conversationID: conversation))
        }
        return (byHost, unknown)
    }
}
