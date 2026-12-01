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
    /// The host exactly as the row had it, which a hidden entry may have been made with.
    var rawHost: String?
    /// Whether the row was already held, and the exact saved value, before this attempt: put back when no stop was sent.
    var priorHeld = false
    var priorValue: String?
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
        let key = Self.exactRecord(hostKey: hostKey, id: agentID)
        // Not while a terminal is attached: whoever is in it could switch the conversation (a resume, a clear) without
        // any record naming a different job, and nothing here can tell. After this app detaches it for the stop, the
        // row has to be unattached still, so a row attached again while the stop runs stays open.
        guard !session.isAttached else { return nil }
        // Sources that load later must have loaded: missing information is not agreement.
        guard sessionSourcesLoaded(host: host) else { return nil }
        // Every source that can name the session the row shows must name this one, or nothing.
        guard session.attachOnlyLaunch == nil,
              sessionClaims(of: lane, session: session, backend: backend).allSatisfy({ $0 == key }) else { return nil }
        // The row's own other sessions are siblings: separate sessions it does not show, never attached or stopped by
        // this. The target being one of them means the row shows something else.
        if (laneSiblings[id] ?? []).contains(where: { Self.exactRecord(hostKey: $0.host ?? "", id: $0.agentID) == key }) { return nil }
        // No other row, found or saved, may use the same session through any source, or have it as a sibling.
        for other in lanes where other.id != id {
            let otherSession = sessions[other.id]
            let otherBackend = backends[other.backendID] as? ClaudeBackgroundLaneBackend
            if sessionClaims(of: other, session: otherSession, backend: otherBackend).contains(key) { return nil }
            if (laneSiblings[other.id] ?? []).contains(where: { Self.exactRecord(hostKey: $0.host ?? "", id: $0.agentID) == key }) { return nil }
        }
        return StopAndCloseTarget(laneID: id, host: host, hostKey: hostKey, agentID: agentID)
    }

    /// Whether what the sources that load later say can be believed for `host` (nil is this Mac). Sources the app does
    /// not use never block: bindings only when the app has a bindings command, the ledger only when it has a ledger
    /// source, another Mac's listing only for a row on another Mac. A ledger read that found nothing cannot be told
    /// from one that failed, so an empty ledger is not believed.
    func sessionSourcesLoaded(host: String?) -> Bool {
        if isLoadingRows { return false }
        if let config = configuration.hostSessions, config.bindingsCommand?.isEmpty == false {
            guard !awaitingFirstBindings, bindingsAllowLedger(host: host) else { return false }
        }
        if configuration.sessionLedger != nil {
            guard firstSweepFinished else { return false }
            if let host {
                guard let known = hostLedgers[host], !known.isEmpty else { return false }
            } else if ledger.isEmpty {
                return false
            }
        }
        if let host, hostListings[host] == nil || unknownHosts.contains(host) { return false }
        return true
    }

    /// Every session (host and short id) a row is shown or claimed to use, from every source the app has: the id the
    /// row holds, a merge, the hosts' bindings, the ledger, the resolved owner and the owner the status shows, the ids
    /// the row's status holds, the status records of the running or attached session, the id its own start wrote, and
    /// the row's own id when it was made from a found session. `resolvedOwners` is only one of them: it can be out of
    /// date, so the raw sources are read as well.
    func sessionClaims(of lane: AgentLane, session: AgentLaneSession?, backend: ClaudeBackgroundLaneBackend?) -> Set<String> {
        var claims = Set<String>()
        func add(_ host: String?, _ id: String) { claims.insert(Self.exactRecord(hostKey: host ?? "", id: id)) }
        let ownHost: String?
        if let backend {
            ownHost = backend.isRemote(lane.host) ? (backend.remoteHost(for: lane) ?? lane.host) : nil
        } else {
            ownHost = lane.host.flatMap { $0.isEmpty ? nil : $0 }
        }
        if let held = lane.agentSessionID { add(ownHost, held) }
        if let merged = mergedSessions[lane.id] { add(nil, merged) }
        if let bound = boundSession(for: lane) { add(bound.host, bound.agentID) }
        if let ledger = ledgerSessions[lane.id] { add(ledger.host, ledger.agentID) }
        if let owner = resolvedOwners[lane.id] { add(owner.host, owner.agentID) }
        if let owned = ownedSessionIDs[lane.id] { add(owned.host, owned.agentID) }
        if let own = DetachedSessions.ownSession(ofLaneID: lane.id) { add(own.host, own.id) }
        // Read only for a row that has not bound its start's id yet.
        if lane.agentSessionID == nil || lane.startsNewSession, let started = backend?.startedID(for: lane) { add(nil, started) }
        for record in [session?.record, session?.polledRecord] { if let id = record?.agentID { add(ownHost, id) } }
        // Ids the row's status holds may be full ids; one that is not this session's is another session.
        for held in heldSessionIDs[lane.id] ?? [] {
            let same = lane.agentSessionID.map { DetachedSessions.sameSession(held, $0) } ?? false
                || lane.agentConversationID.map { DetachedSessions.sameSession(held, $0) } ?? false
            if !same { add(ownHost, held) }
        }
        return claims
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
        var draft = StopAndCloseAttempt(laneID: id, host: target.host, hostKey: target.hostKey, agentID: target.agentID,
                                        session: ObjectIdentifier(session), rawHost: lanes.first { $0.id == id }?.host)
        // What the row had before, kept exactly: no failed or unsent attempt may remove an older hold.
        draft.priorHeld = stopAndCloseHeld.contains(id)
        draft.priorValue = stopHolds[id]
        let attempt = draft
        stopAndCloseAttempts[id] = attempt
        // Nothing starts this row's process from here until a person's explicit command lifts the hold.
        stopAndCloseHeld.insert(id)
        session.startBlocked = true
        let binary = target.host == nil ? (backend.claude.isEmpty ? "claude" : backend.claude) : "claude"
        let title = session.title
        return Task { @MainActor [weak self] in
            guard let run = self?.beginStopRun(attempt, session: session, title: title, binary: binary) else { return }
            // Nothing here keeps the store alive: if it has gone, nothing is closed.
            let outcome = await run()
            self?.finishStopAndClose(attempt, title: title, outcome: outcome, backend: backend)
        }
    }

    /// Just before the stop: the row is proved again, the hold is saved and read back from its own preferences domain
    /// (no stop runs, and the terminal is not touched, if it was not saved), the terminal here ends, and the stop is
    /// handed back to run. Nil, with nothing sent, when the row or the app no longer allows it; whatever hold the row
    /// had before is then put back exactly.
    private func beginStopRun(_ attempt: StopAndCloseAttempt, session: AgentLaneSession, title: String,
                              binary: String) -> (@Sendable () async -> AgentSessionStop.Outcome)? {
        let id = attempt.laneID
        let target = stopAndCloseTarget(for: id)
        guard stopAndCloseAttempts[id] == attempt, sessions[id] === session, target?.agentID == attempt.agentID,
              target?.hostKey == attempt.hostKey else {
            abortBeforeStop(attempt, title: title, message: nil, rewrite: false)
            return nil
        }
        var next = stopHolds
        next[id] = Self.exactRecord(hostKey: attempt.hostKey, id: attempt.agentID)
        guard holdWriter(next, defaults, keys.stopHolds, preferencesDomain) else {
            abortBeforeStop(attempt, title: title,
                            message: "The app could not save that this row is being stopped, so it did not send the stop and did not end the terminal. The row stays and nothing was started.",
                            rewrite: true)
            return nil
        }
        stopHolds = next
        // The terminal here ends before the stop; the session is not touched by that.
        session.detach()
        let runner = stopRunner, agent = attempt.agentID, host = attempt.host
        return { await runner(.claudeBackground(id: agent), host, binary) }
    }

    /// An attempt that sent nothing ends: its own hold goes and an older one stays, as it was. When the earlier value
    /// cannot be put back and checked, the row stays blocked, and says so.
    private func abortBeforeStop(_ attempt: StopAndCloseAttempt, title: String, message: String?, rewrite: Bool) {
        endStopAndCloseAttempt(attempt)
        let restored = restorePriorHold(attempt, rewrite: rewrite)
        var text = message
        if !restored {
            text = (text.map { $0 + " " } ?? "") + "The hold the row had before could not be put back and checked, so the row stays blocked."
        }
        if let text { reportStopAndClose(title, text) }
    }

    /// Put the row's hold back to what it was before the attempt: the exact saved value, or none. With `rewrite` the
    /// saved value is written again even if memory already agrees, because a failed save may have changed the disk.
    @discardableResult
    func restorePriorHold(_ attempt: StopAndCloseAttempt, rewrite: Bool) -> Bool {
        let id = attempt.laneID
        var prior = stopHolds
        if let value = attempt.priorValue { prior[id] = value } else { prior.removeValue(forKey: id) }
        if rewrite || prior != stopHolds {
            guard holdWriter(prior, defaults, keys.stopHolds, preferencesDomain) else {
                stopAndCloseHeld.insert(id)
                sessions[id]?.startBlocked = true
                return false
            }
            stopHolds = prior
        }
        if attempt.priorHeld {
            stopAndCloseHeld.insert(id)
            sessions[id]?.startBlocked = true
        } else {
            stopAndCloseHeld.remove(id)
            sessions[id]?.startBlocked = false
        }
        return true
    }

    private func endStopAndCloseAttempt(_ attempt: StopAndCloseAttempt) {
        guard stopAndCloseAttempts[attempt.laneID] == attempt else { return }
        stopAndCloseAttempts.removeValue(forKey: attempt.laneID)
    }

    /// Lift the hold on a row: from the saved preferences first, then in memory and on its terminal. Never while an
    /// attempt runs. If the removal cannot be saved the row stays blocked, so it never looks open now and is blocked
    /// again after a restart. Returns whether the hold is gone.
    @discardableResult
    func releaseStopAndCloseHold(_ id: AgentLane.ID) -> Bool {
        guard stopAndCloseAttempts[id] == nil else { return false }
        if stopHolds[id] != nil {
            var next = stopHolds
            next.removeValue(forKey: id)
            guard holdWriter(next, defaults, keys.stopHolds, preferencesDomain) else {
                sessions[id]?.showRenameNotice("The hold on this row could not be removed from the saved preferences, so it stays blocked and nothing was started.")
                return false
            }
            stopHolds = next
        }
        stopAndCloseHeld.remove(id)
        sessions[id]?.startBlocked = false
        return true
    }

    /// What a held row does with each deliberate command. Returns false when the command must not go on.
    /// Open, Reattach, Resume and Resume Here are the commands that start this very row, and lift the hold on
    /// purpose. Switching agent and Bring Session Here would act on the row without opening it, so they refuse and
    /// say why. Every other command, and every row without a hold, is as before.
    func allowsCommandOnHeldRow(_ command: LaneMenuCommand, id: AgentLane.ID) -> Bool {
        guard stopAndCloseHeld.contains(id) else { return true }
        switch command {
        case .open, .reattach, .resume, .resumeHere:
            guard stopAndCloseAttempts[id] == nil else {
                sessions[id]?.showRenameNotice("Stop and Close is still running for this row, so it was not started.")
                return false
            }
            if command == .resume, isBackgroundLive(id) {
                sessions[id]?.showRenameNotice("Claude may still list this session. Use Resume Here, which stops it first, or wait until it is gone.")
                return false
            }
            return releaseStopAndCloseHold(id)
        case .switchToClaude, .switchToCodex, .bringSessionHere:
            sessions[id]?.showRenameNotice("This row is held after Stop and Close. Choose Open from its menu first; nothing was changed.")
            return false
        default:
            return true
        }
    }

    /// Keep the proofs in step with the rows. A proof is deleted when its row is removed, inserted again (a restore, a
    /// shared copy or a reused lane id may be a different row), or has its id, host or agent changed, even if it is
    /// changed back. A hold is never lifted here: a row removed for any reason other than this attempt's confirmed close
    /// leaves its hold in the saved preferences, so a row that comes back with the same lane id (a shared sync, say) is
    /// still blocked. Choosing Open from the returned row's menu lifts it; a hold for a row that never returns is
    /// harmless and only blocks a row with that lane id.
    func reconcileStopAndClose(old: [AgentLane]) {
        guard !exactSessions.isEmpty else { return }
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let now = Dictionary(lanes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for laneID in Array(exactSessions.keys) {
            guard let new = now[laneID], let was = before[laneID], was.agentSessionID == new.agentSessionID,
                  was.host == new.host, was.backendID == new.backendID else {
                forgetExactSession(laneID: laneID)
                continue
            }
        }
    }

    /// The result is in. Only a confirmed stop of the very same row closes it.
    private func finishStopAndClose(_ attempt: StopAndCloseAttempt, title: String, outcome: AgentSessionStop.Outcome,
                                    backend: ClaudeBackgroundLaneBackend) {
        let id = attempt.laneID
        // A newer attempt, or none, means this result is no longer the one asked for.
        guard stopAndCloseAttempts[id] == attempt else { return }
        // These two results prove no stop was sent, so the hold this attempt added goes and an older one stays.
        let noStopSent = outcome.result == .notListedBefore || outcome.result == .ambiguous
        func stillSame() -> Bool {
            let target = stopAndCloseTarget(for: id)
            let sameSession = target.map { $0.agentID == attempt.agentID && $0.hostKey == attempt.hostKey } ?? false
            let sameRow = sessions[id].map { ObjectIdentifier($0) == attempt.session } ?? false
            return sameSession && sameRow
        }
        guard stillSame() else {
            // The hold stays unless no stop was sent: a changed row is not proof that nothing was stopped.
            endStopAndCloseAttempt(attempt)
            let restored = noStopSent ? restorePriorHold(attempt, rewrite: false) : true
            if sessions[id] != nil || lanes.contains(where: { $0.id == id }) {
                reportStopAndClose(title, "The row changed while Claude was asked to stop it, so it was left open and nothing was started."
                    + (restored ? "" : " The hold it had before could not be put back and checked, so the row stays blocked."))
            }
            return
        }
        guard outcome.result == .confirmed else {
            endStopAndCloseAttempt(attempt)
            var text = Self.stopAndCloseMessage(outcome)
            if noStopSent, !restorePriorHold(attempt, rewrite: false) {
                text += " The hold the row had before could not be put back and checked, so the row stays blocked."
            }
            reportStopAndClose(title, text)
            return
        }
        // Confirmed: `claude stop` exited 0, the id was in a valid list before, and a valid list after no longer has it.
        // The row closes as the person's close, and its session is not hidden. Nothing is changed in the shared list file.
        let host = attempt.host
        let result = performClose(id, origin: .person, options: CloseOptions(hidesSessions: false, verify: { stillSame() }, onRemoved: {
            // Only now that the row is gone: the old list is not believed, and an earlier hidden entry goes.
            self.stopClosedTombstones[attempt.hostKey + "\u{1}" + attempt.agentID] = Date()
            self.discovered.removeAll { item in
                item.session.kind == ClaudeBackgroundLaneBackend.kind && item.session.agentID == attempt.agentID
                    && (item.session.host.map { backend.isRemote($0) ? $0 : "" } ?? "") == attempt.hostKey
            }
            self.unhideSession(hosts: host == nil ? [nil, attempt.rawHost] : [host], id: attempt.agentID)
        }))
        endStopAndCloseAttempt(attempt)
        switch result {
        case .removed:
            // The hold goes with the row this attempt closed. If that cannot be saved the hold stays, and says so.
            if !releaseStopAndCloseHold(id) {
                reportStopAndClose(title, "The row is closed, but the hold on its lane id could not be removed from the saved preferences, so a row that comes back with the same id stays blocked until you choose Open.")
            }
            statusFeed?.reload()
        case .keptByApp:
            reportStopAndClose(title, "Claude no longer lists this session, but the app kept the row. It stays blocked from starting until you choose Open from its menu, and nothing was started.")
        case .changed:
            reportStopAndClose(title, "Claude no longer lists this session, but the row changed while it was being closed, so it was left open and nothing was removed. It stays blocked from starting until you choose Open from its menu.")
        case .notFound:
            reportStopAndClose(title, "Claude no longer lists this session, but the row was removed by something else before it could be closed. If a row with the same lane id comes back it stays blocked from starting until you choose Open from its menu.")
        }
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

    /// Sessions a Stop and Close closed that a list older than the stop still shows: not shown again. A sweep that
    /// began before the stop is old, and so is a copy of this Mac's list file last written before it. The file itself is
    /// never edited here, because another app may be writing it. A later list, written after the stop, that shows the id
    /// again finds it as a session: Claude can run a stopped job again under the same id. A copy another app wrote late
    /// from an older read cannot be told from a new one, so it can show the session until the next fresh list.
    func withoutStopClosed(_ found: [DetachedSessions.Found], sweptAt: Date) -> [DetachedSessions.Found] {
        guard !stopClosedTombstones.isEmpty else { return found }
        return found.filter { item in
            guard item.session.kind == ClaudeBackgroundLaneBackend.kind, let id = item.session.agentID else { return true }
            let backend = backends[item.backendID] as? ClaudeBackgroundLaneBackend
            let hostKey = item.session.host.map { (backend?.isRemote($0) ?? true) ? $0 : "" } ?? ""
            let key = hostKey + "\u{1}" + id
            guard let closedAt = stopClosedTombstones[key] else { return true }
            var dataDate = sweptAt
            if hostKey.isEmpty, let backend,
               let modified = (try? FileManager.default.attributesOfItem(atPath: backend.agentsListCache.path))?[.modificationDate] as? Date {
                dataDate = min(dataDate, modified)
            }
            if dataDate > closedAt {
                stopClosedTombstones.removeValue(forKey: key)
                return true
            }
            return false
        }
    }
}
