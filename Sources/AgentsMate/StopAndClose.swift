import AppKit
import AgentsMateStatus

/// What a Stop and Close holds while it runs. The row is the same row only while all of it still holds.
struct StopAndCloseAttempt: Equatable {
    var token = UUID()
    var laneID: AgentLane.ID
    /// The ssh destination of another Mac, or nil for this one.
    var host: String?
    /// The host as recorded with the id: empty for this Mac.
    var hostKey: String
    var agentID: String
    var session: ObjectIdentifier
}

/// The one session a row may stop and close, proved by ``AgentLaneStore/stopAndCloseTarget(for:)``.
struct StopAndCloseTarget: Equatable {
    var laneID: AgentLane.ID
    var host: String?
    var hostKey: String
    var agentID: String
}

extension AgentLaneStore {
    // MARK: Proof of the row's own session

    private static func exactRecord(hostKey: String, id: String) -> String { hostKey + "\u{1}" + id }

    /// Record that `id` is exactly the session this row's own start (or an id the person gave) made it. These are the
    /// only records Stop and Close trusts: a row's session id can also be filled in from a name and folder
    /// (``recordBackgroundSessionIDs(_:)``), a found row or a shared copy, and none of those prove it.
    func recordExactSession(laneID: AgentLane.ID, host: String?, id: String) {
        exactSessions[laneID] = Self.exactRecord(hostKey: host ?? "", id: id)
        defaults.set(exactSessions, forKey: keys.exactSessions)
    }

    func forgetExactSession(laneID: AgentLane.ID) {
        guard exactSessions.removeValue(forKey: laneID) != nil else { return }
        defaults.set(exactSessions, forKey: keys.exactSessions)
    }

    /// The session Stop and Close would stop for this row, or nil when anything is unclear. Needs all of: the app
    /// offers it for this lane; a closable, saved Claude background row (not a found row); the id the row holds is a
    /// valid Claude id, recorded by this app as exactly this row's own on exactly this host; a host that can be named
    /// safely; and no other row holding the same id on that host. It never looks at the row's name, folder, title,
    /// a list of sessions or the backend's own guess.
    func stopAndCloseTarget(for id: AgentLane.ID) -> StopAndCloseTarget? {
        guard let offers = configuration.offersStopAndClose, let session = sessions[id], !detachedIDs.contains(id),
              let backend = session.backend as? ClaudeBackgroundLaneBackend,
              let lane = lanes.first(where: { $0.id == id }), lane.isClosable, offers(lane),
              let agentID = lane.agentSessionID, HostSessions.isValidAgentID(agentID), AgentSessionStop.isValidClaudeID(agentID)
        else { return nil }
        let host: String?
        if backend.isRemote(lane.host) {
            guard let named = backend.remoteHost(for: lane) else { return nil }
            host = named
        } else {
            host = nil
        }
        let hostKey = host ?? ""
        guard exactSessions[id] == Self.exactRecord(hostKey: hostKey, id: agentID) else { return nil }
        let sameSession = lanes.filter { other in
            guard other.agentSessionID == agentID else { return false }
            return (backend.isRemote(other.host) ? backend.remoteHost(for: other) ?? other.host : nil) ?? "" == hostKey
        }
        guard sameSession.count == 1 else { return nil }
        return StopAndCloseTarget(laneID: id, host: host, hostKey: hostKey, agentID: agentID)
    }

    /// Whether the row's menu offers Stop and Close in place of Stop Agent… (the attempt running is not counted, so
    /// the plain Stop does not appear beside it).
    func offersStopAndClose(_ id: AgentLane.ID) -> Bool { stopAndCloseTarget(for: id) != nil }

    /// Whether Stop and Close can be chosen now: offered, and not already running for the row.
    func canStopAndClose(_ id: AgentLane.ID) -> Bool { stopAndCloseAttempts[id] == nil && offersStopAndClose(id) }

    // MARK: Asking

    /// What the confirmation shows and later holds the row to.
    func askStopAndClose(_ id: AgentLane.ID) {
        guard stopAndCloseAttempts[id] == nil, let target = stopAndCloseTarget(for: id), let session = sessions[id] else { return }
        menus.pendingStopAndClose = .init(id: id, title: session.title, agentID: target.agentID, hostKey: target.hostKey)
    }

    // MARK: Running

    /// The person confirmed. Runs one attempt for the row, or does nothing. Returns the running task for tests.
    @discardableResult
    func confirmStopAndClose(_ pending: LaneMenuPresentation.PendingStopAndClose) -> Task<Void, Never>? {
        let id = pending.id
        // Not twice, and only for the session the person was asked about.
        guard stopAndCloseAttempts[id] == nil, let target = stopAndCloseTarget(for: id),
              target.agentID == pending.agentID, target.hostKey == pending.hostKey,
              let session = sessions[id], let backend = session.backend as? ClaudeBackgroundLaneBackend else { return nil }
        let attempt = StopAndCloseAttempt(laneID: id, host: target.host, hostKey: target.hostKey, agentID: target.agentID,
                                          session: ObjectIdentifier(session))
        stopAndCloseAttempts[id] = attempt
        // Nothing starts this row's process from here until the person opens it again.
        stopAndCloseHeld.insert(id)
        session.startBlocked = true
        let binary = target.host == nil ? (backend.claude.isEmpty ? "claude" : backend.claude) : "claude"
        let title = session.title
        return Task { @MainActor [weak self] in
            guard let run = self?.beginStopRun(attempt, session: session, binary: binary) else { return }
            // Nothing here keeps the store alive: if it has gone, nothing is closed.
            let outcome = await run()
            self?.finishStopAndClose(attempt, title: title, outcome: outcome, backend: backend)
        }
    }

    /// Just before the stop: asked again, the terminal here ends, and the stop is handed back to run. Nil, with
    /// nothing done, when the row or the app no longer allows it.
    private func beginStopRun(_ attempt: StopAndCloseAttempt, session: AgentLaneSession,
                              binary: String) -> (@Sendable () async -> AgentSessionStop.Outcome)? {
        let target = stopAndCloseTarget(for: attempt.laneID)
        guard stopAndCloseAttempts[attempt.laneID] == attempt, target?.agentID == attempt.agentID,
              target?.hostKey == attempt.hostKey else {
            endStopAndCloseAttempt(attempt, keepingHold: false)
            return nil
        }
        // The terminal here ends before the stop; the session is not touched by that.
        session.detach()
        let runner = stopRunner, id = attempt.agentID, host = attempt.host
        return { await runner(.claudeBackground(id: id), host, binary) }
    }

    private func endStopAndCloseAttempt(_ attempt: StopAndCloseAttempt, keepingHold: Bool) {
        guard stopAndCloseAttempts[attempt.laneID] == attempt else { return }
        stopAndCloseAttempts.removeValue(forKey: attempt.laneID)
        if !keepingHold { releaseStopAndCloseHold(attempt.laneID) }
    }

    /// The person opened the row, which lifts the hold, unless an attempt is still running.
    func releaseStopAndCloseHold(_ id: AgentLane.ID) {
        guard stopAndCloseAttempts[id] == nil, stopAndCloseHeld.remove(id) != nil else { return }
        sessions[id]?.startBlocked = false
    }

    /// The result is in. Only a confirmed stop of the very same row closes it.
    private func finishStopAndClose(_ attempt: StopAndCloseAttempt, title: String, outcome: AgentSessionStop.Outcome,
                                    backend: ClaudeBackgroundLaneBackend) {
        let id = attempt.laneID
        // A newer attempt, or none, means this result is no longer the one asked for.
        guard stopAndCloseAttempts[id] == attempt else { return }
        let sameSession = stopAndCloseTarget(for: id).map { $0.agentID == attempt.agentID && $0.hostKey == attempt.hostKey } ?? false
        let sameRow = sessions[id].map { ObjectIdentifier($0) == attempt.session } ?? false
        let same = sameSession && sameRow
        guard same else {
            endStopAndCloseAttempt(attempt, keepingHold: true)
            if sessions[id] != nil {
                reportStopAndClose(title, "The row changed while Claude was asked to stop it, so it was left open and nothing was started.")
            }
            return
        }
        guard outcome.result == .confirmed else {
            endStopAndCloseAttempt(attempt, keepingHold: true)
            reportStopAndClose(title, Self.stopAndCloseMessage(outcome))
            return
        }
        // Confirmed: the id was in a valid list before and is missing from a valid list now. The row closes as the
        // person's close, and its session is not hidden: Claude can run a stopped job again under the same id.
        let host = attempt.host
        let key = attempt.hostKey + "\u{1}" + attempt.agentID
        stopClosedTombstones[key] = Date()
        discovered.removeAll { item in
            item.session.kind == ClaudeBackgroundLaneBackend.kind && item.session.agentID == attempt.agentID
                && (item.session.host.map { backend.isRemote($0) ? $0 : "" } ?? "") == attempt.hostKey
        }
        if host == nil { backend.forgetInList(attempt.agentID) }
        unhideSession(hosts: host == nil ? [nil, lanes.first { $0.id == id }?.host] : [host], id: attempt.agentID)
        endStopAndCloseAttempt(attempt, keepingHold: false)
        stopAndCloseHeld.remove(id)
        forgetExactSession(laneID: id)
        performClose(id, origin: .person, hidingSessions: false)
        statusFeed?.reload()
    }

    static func stopAndCloseMessage(_ outcome: AgentSessionStop.Outcome) -> String {
        switch outcome.result {
        case .stillListed:
            return "Claude still lists this session, so it was not closed. It may still be running. The row stays, and nothing was started."
        case .notListedBefore:
            return "Claude's list did not include this session, so no stop was sent and the row stays."
        case .ambiguous:
            return "Claude's list has this session id more than once, so no stop was sent and the row stays."
        default:
            let detail = outcome.message.map { " (\($0))" } ?? ""
            return "It could not be confirmed that Claude stopped this session\(detail), so the row stays. It may or may not be running. Nothing was started."
        }
    }

    /// A session shown again must not stay hidden by an earlier plain Close of a row on it.
    private func unhideSession(hosts: [String?], id: String) {
        guard !hiddenSessions.isEmpty else { return }
        var entries = Set<String>()
        for host in hosts {
            entries.insert(Self.hiddenID(host: host, id: id))
            entries.insert("key:" + [ClaudeBackgroundLaneBackend.kind, host ?? "", id].joined(separator: "\u{1}"))
        }
        removeHidden(entries)
    }

    /// Sessions a Stop and Close closed that a sweep begun before it came back with: not shown again.
    func withoutStopClosed(_ found: [DetachedSessions.Found], sweptAt: Date) -> [DetachedSessions.Found] {
        guard !stopClosedTombstones.isEmpty else { return found }
        return found.filter { item in
            guard item.session.kind == ClaudeBackgroundLaneBackend.kind, let id = item.session.agentID else { return true }
            let backend = backends[item.backendID] as? ClaudeBackgroundLaneBackend
            let hostKey = item.session.host.map { (backend?.isRemote($0) ?? true) ? $0 : "" } ?? ""
            let key = hostKey + "\u{1}" + id
            guard let closedAt = stopClosedTombstones[key] else { return true }
            if sweptAt > closedAt {
                // A listing taken after the stop shows it again: Claude is running it, so it is found.
                stopClosedTombstones.removeValue(forKey: key)
                return true
            }
            return false
        }
    }
}
