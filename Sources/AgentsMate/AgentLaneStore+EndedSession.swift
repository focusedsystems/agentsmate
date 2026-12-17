import AppKit

/// What the store knows of one opted-in lane's tmux session, for the current terminal.
struct EndWatch {
    /// The ``AgentLaneSession/generation`` this belongs to; another start is another terminal.
    var generation: Int
    /// The session the terminal's own client was found in, once tmux has said so.
    var bound: AttachedTmuxSession?
    var captureAttempts = 0
    var capturing = false
    /// The check in flight, so a result that is not the current one's changes nothing.
    var checkToken: UUID?
}

/// Closing a lane's row when its own tmux session has really ended, and never starting a new session by itself.
///
/// Nothing here runs unless the app set ``AgentLaneStore/Configuration/closesLaneWhenSessionEnds`` and answers true for the
/// lane. What it does:
/// - While the terminal runs, the first few times it prints (not on a timer), tmux is asked which session the client on
///   this terminal's own pseudo terminal is in. That is what ties the row to one session: name, id, creation time and
///   server (process id, start time, socket).
/// - When the terminal's process ends by itself, tmux and the operating system are asked about that session, off the main
///   actor and with a time limit (see ``TmuxSessionEnd/judge(_:listing:serverProcessExists:)``). Only a proof that the very
///   session is gone closes the row; every other answer keeps it.
/// - From the moment the terminal ends, the row starts nothing by itself (`AgentLaneSession.endedSession`).
extension AgentLaneStore {
    static let maxCaptureAttempts = 4

    // MARK: Which lanes

    /// Whether this lane is one the feature may act on, asked again at every step: the app wants it for this lane, and it
    /// is a closable Codex row run by a tmux wrapper on this Mac that is not a found (Detached) row.
    func endedSessionEligible(_ session: AgentLaneSession) -> Bool {
        guard let wants = configuration.closesLaneWhenSessionEnds,
              let lane = lanes.first(where: { $0.id == session.id }),
              lane.isClosable, lane.accessory == nil, !detachedIDs.contains(lane.id), lane.host?.isEmpty ?? true,
              let command = session.backend as? CommandLaneBackend, command.keepsRunningWhenDetached,
              command.statusAgent == "codex", let tmux = command.tmuxSessions, tmux.host == nil,
              let name = command.sessionName(for: lane), AttachOnly.isSafeWord(name) else { return false }
        return wants(lane)
    }

    private func sessionName(of session: AgentLaneSession, lane: AgentLane) -> String? {
        (session.backend as? CommandLaneBackend)?.sessionName(for: lane)
    }

    private func tmuxPath(of session: AgentLaneSession) -> String? {
        (session.backend as? CommandLaneBackend)?.tmuxSessions?.tmux
    }

    private func watch(for session: AgentLaneSession) -> EndWatch {
        if let held = endWatches[session.id], held.generation == session.generation { return held }
        return EndWatch(generation: session.generation)
    }

    // MARK: Remembering the guard

    func setEndedSession(_ state: EndedSessionState?, on session: AgentLaneSession) {
        if session.endedSession != state { session.endedSession = state }
        var ids = defaults.stringArray(forKey: keys.endedSessions) ?? []
        // A Claude row's check lives only in memory: after a restart it attaches its own id again.
        if state != nil, Self.keepsEndedSessionAcrossLaunch(session.backend) {
            if !ids.contains(session.id) { ids.append(session.id); defaults.set(ids, forKey: keys.endedSessions) }
        } else if ids.contains(session.id) {
            ids.removeAll { $0 == session.id }
            defaults.set(ids, forKey: keys.endedSessions)
        }
    }

    /// Whether a row's ended check is remembered across a relaunch. Only a Codex row's is. A Claude row, whatever runs it
    /// (the background backend, or a tmux wrapper whose pane attached a background session), is judged afresh: its session
    /// may have kept running while the app was closed, and a remembered check would keep the row from attaching it again.
    static func keepsEndedSessionAcrossLaunch(_ backend: any LaneBackend) -> Bool {
        if backend is ClaudeBackgroundLaneBackend { return false }
        return (backend as? CommandLaneBackend)?.statusAgent != "claude"
    }

    func clearEndedSession(_ session: AgentLaneSession) {
        guard session.endedSession != nil else { return }
        setEndedSession(nil, on: session)
        endWatches.removeValue(forKey: session.id)
    }

    /// A row whose session runs on another host keeps no ended mark while that host lists the row's tmux session as
    /// running. This Mac cannot see that host's tmux, so a mark it set (or kept from an earlier launch) says only that
    /// its own terminal ended, and the row would stay ended on this Mac while every other Mac shows it running.
    func clearEndedSessions(listedRunningBy host: String, listing: HostSessionListing) {
        let hosts = listingHosts ?? agentHosts
        guard let hosts, host != hosts.selfName, !listing.tmux.isEmpty else { return }
        for (id, session) in sessions where session.endedSession != nil {
            guard let lane = lanes.first(where: { $0.id == id }), (lane.host ?? hosts.hub?.name) == host,
                  let command = session.backend as? CommandLaneBackend, command.keepsRunningWhenDetached,
                  command.tmuxSessions?.host == nil, let name = command.sessionName(for: lane),
                  listing.tmux.contains(where: { OpenLaneBytes.equal($0, name) }) else { continue }
            clearEndedSession(session)
        }
    }

    func forgetEndedSession(_ id: AgentLane.ID) {
        endWatches.removeValue(forKey: id)
        guard var ids = defaults.stringArray(forKey: keys.endedSessions), ids.contains(id) else { return }
        ids.removeAll { $0 == id }
        defaults.set(ids, forKey: keys.endedSessions)
    }

    // MARK: Finding which session the terminal is in

    func endedSessionOutput(_ session: AgentLaneSession) {
        guard session.endedSession == nil, session.isAttached, endedSessionEligible(session), let tty = session.terminalTTY,
              let lane = lanes.first(where: { $0.id == session.id }), let name = sessionName(of: session, lane: lane),
              let tmux = tmuxPath(of: session) else { return }
        var held = watch(for: session)
        guard held.bound == nil, !held.capturing, held.captureAttempts < Self.maxCaptureAttempts else { return }
        held.capturing = true
        held.captureAttempts += 1
        endWatches[session.id] = held
        let id = session.id, generation = session.generation, view = ObjectIdentifier(session.view)
        let checker = makeTmuxEndChecker(tmux)
        Task.detached { [weak self] in
            let bound = await checker.capture(tty: tty, expectedName: name)
            await MainActor.run { self?.finishCapture(id, generation: generation, view: view, name: name, tty: tty, bound: bound) }
        }
    }

    private func finishCapture(_ id: AgentLane.ID, generation: Int, view: ObjectIdentifier, name: String, tty: String, bound: AttachedTmuxSession?) {
        guard var held = endWatches[id], held.generation == generation else { return }
        held.capturing = false
        // What was found only counts if it is still the same terminal, running, of the same lane and session name, and
        // still on the same pseudo terminal it was asked about.
        if let bound, let session = sessions[id], session.generation == generation, ObjectIdentifier(session.view) == view,
           session.isAttached, session.terminalTTY == tty, session.endedSession == nil, endedSessionEligible(session),
           let lane = lanes.first(where: { $0.id == id }), let now = sessionName(of: session, lane: lane),
           OpenLaneBytes.equal(now, name), OpenLaneBytes.equal(bound.name, name) {
            held.bound = bound
        }
        endWatches[id] = held
    }

    // MARK: The terminal ended

    func endedSessionTerminalEnded(_ session: AgentLaneSession) {
        if putBackIfNotRunning(session) { return }
        if closeAfterLeavingClaude(session) { return }
        // A connection the network cut is not an ending: the row waits for its host and reattaches by itself.
        if beginNetworkReattach(session) { return }
        endedSessionTerminalEndedJudging(session)
    }

    /// What an ended terminal means for its row, by the ended-session rules: a Claude row's session is asked about, a
    /// tmux row's session is checked, and nothing starts the row by itself until that is settled.
    func endedSessionTerminalEndedJudging(_ session: AgentLaneSession) {
        if session.backend is ClaudeBackgroundLaneBackend || session.attachedClaudeID != nil { return claudeTerminalEnded(session) }
        guard session.endedSession != .checking, endedSessionEligible(session), session.hasExited,
              let lane = lanes.first(where: { $0.id == session.id }), let name = sessionName(of: session, lane: lane),
              let tmux = tmuxPath(of: session) else { return }
        // From now on nothing starts this row by itself.
        setEndedSession(.checking, on: session)
        var held = watch(for: session)
        guard let bound = held.bound else {
            held.checkToken = nil
            endWatches[session.id] = held
            setEndedSession(.unconfirmed, on: session)
            return
        }
        let token = UUID()
        held.checkToken = token
        endWatches[session.id] = held
        let snapshot = EndCheckSnapshot(id: session.id, object: ObjectIdentifier(session), generation: session.generation,
                                        view: ObjectIdentifier(session.view), host: lane.host, backendID: lane.backendID,
                                        name: name, bound: bound, token: token)
        let checker = makeTmuxEndChecker(tmux)
        Task.detached { [weak self] in
            let verdict = await checker.verdict(for: bound)
            await MainActor.run { self?.finishEndCheck(snapshot, verdict) }
        }
    }

    struct EndCheckSnapshot: Sendable {
        var id: AgentLane.ID
        var object: ObjectIdentifier
        var generation: Int
        var view: ObjectIdentifier
        var host: String?
        var backendID: String
        var name: String
        var bound: AttachedTmuxSession
        var token: UUID
    }

    /// Whether the row is still exactly what a check or a reattach was started for.
    private func isUnchanged(_ snapshot: EndCheckSnapshot) -> AgentLaneSession? {
        guard let session = sessions[snapshot.id], ObjectIdentifier(session) == snapshot.object,
              session.generation == snapshot.generation, ObjectIdentifier(session.view) == snapshot.view,
              session.hasExited, !session.isAttached, endWatches[snapshot.id]?.checkToken == snapshot.token,
              endWatches[snapshot.id]?.bound == snapshot.bound,
              let lane = lanes.first(where: { $0.id == snapshot.id }), lane.host == snapshot.host, lane.backendID == snapshot.backendID,
              let name = sessionName(of: session, lane: lane), OpenLaneBytes.equal(name, snapshot.name),
              endedSessionEligible(session) else { return nil }
        return session
    }

    private func finishEndCheck(_ snapshot: EndCheckSnapshot, _ verdict: TmuxSessionVerdict) {
        guard let session = isUnchanged(snapshot) else {
            // Something changed while tmux was asked: the answer is not about this row any more, so the row stays.
            if let session = sessions[snapshot.id], ObjectIdentifier(session) == snapshot.object, session.endedSession == .checking {
                endWatches[snapshot.id]?.checkToken = nil
                setEndedSession(.unconfirmed, on: session)
            }
            return
        }
        endWatches[snapshot.id]?.checkToken = nil
        switch verdict {
        case .ended: closeEndedLane(session)
        case .running: setEndedSession(.stillRunning, on: session)
        case .unconfirmed: setEndedSession(.unconfirmed, on: session)
        }
    }

    /// Close a row whose session is proved ended. As the person's own close it tells the other Mac, and only now, after the
    /// proof. No session is left running, so nothing is hidden from Detached and a later session with the same name shows
    /// as it would have. The app's own rule can still keep the row.
    func closeEndedLane(_ session: AgentLaneSession) {
        let id = session.id
        // A found row is hidden, and a row the app lists is collapsed to an unattached row: neither stays as an error.
        if detachedIDs.contains(id) { return close(id, origin: .person) }
        guard let index = lanes.firstIndex(where: { $0.id == id }) else {
            setEndedSession(.unconfirmed, on: session)
            return
        }
        guard lanes[index].isClosable else { return collapse(id) }
        let lane = lanes[index]
        if willCloseLane?(lane, false) == .keepRow {
            setEndedSession(.ended, on: session)
            didCloseLane?(lane, .keepRow)
            return
        }
        automaticViewOperations.removeValue(forKey: id)
        openLaneCoordinator?.personClosed(id)
        if let backend = backends[lane.backendID] { forgetDiscovered(claimedBy: lane, backend: backend) }
        removeClosedLane(lane, at: index, hidingSessions: false)
    }

    // MARK: Reattach

    /// Reattach on a row whose terminal ended. Only the person's own command does anything. It attaches exactly the session
    /// the terminal had, by its id, and only if tmux still shows it as recorded; else nothing starts, and the row says why.
    func reattachEnded(_ session: AgentLaneSession, origin: LaneChangeOrigin) {
        guard origin == .person, !session.isAttached, session.endedSession != .checking else { return }
        let id = session.id
        if session.claudeEndedID != nil, session.attachOnlyLaunch == nil {
            reattachClaudeEnded(session)
            return
        }
        if session.attachOnlyLaunch != nil {
            // Another command of the person's (Bring Session Here, Open Past Session) prepared its own attach.
            startEnded(session, bound: nil)
            return
        }
        guard endedSessionEligible(session), let bound = endWatches[id]?.bound,
              let lane = lanes.first(where: { $0.id == id }), let name = sessionName(of: session, lane: lane),
              let tmux = tmuxPath(of: session) else {
            setEndedSession(.reattachRefused("Which session this terminal had is not known."), on: session)
            return
        }
        let token = UUID()
        endWatches[id]?.checkToken = token
        let snapshot = EndCheckSnapshot(id: id, object: ObjectIdentifier(session), generation: session.generation,
                                        view: ObjectIdentifier(session.view), host: lane.host, backendID: lane.backendID,
                                        name: name, bound: bound, token: token)
        let checker = makeTmuxEndChecker(tmux)
        Task.detached { [weak self] in
            let answer = await checker.exactAttach(bound)
            await MainActor.run { self?.finishReattach(snapshot, answer) }
        }
    }

    private func finishReattach(_ snapshot: EndCheckSnapshot, _ answer: ExactAttachAnswer) {
        guard let session = sessions[snapshot.id], ObjectIdentifier(session) == snapshot.object,
              session.generation == snapshot.generation, ObjectIdentifier(session.view) == snapshot.view, session.endedSession != nil,
              !session.isAttached, endWatches[snapshot.id]?.checkToken == snapshot.token,
              endWatches[snapshot.id]?.bound == snapshot.bound, endedSessionEligible(session),
              let lane = lanes.first(where: { $0.id == snapshot.id }), lane.host == snapshot.host, lane.backendID == snapshot.backendID,
              let name = sessionName(of: session, lane: lane), OpenLaneBytes.equal(name, snapshot.name) else { return }
        endWatches[snapshot.id]?.checkToken = nil
        switch answer {
        case .notRunning:
            setEndedSession(.reattachRefused("Its session is not running."), on: session)
        case .refused(let why):
            setEndedSession(.reattachRefused(why), on: session)
        case .line(let line):
            session.attachOnlyLaunch = TerminalLaunch(executable: AgentLaneSession.loginShell, arguments: ["-l", "-i", "-c", line],
                                                      directory: lane.path, route: .local(.exactAttach))
            startEnded(session, bound: snapshot.bound)
        }
    }

    private func startEnded(_ session: AgentLaneSession, bound: AttachedTmuxSession?) {
        session.permitsGuardedStart = true
        session.detach()
        open(session.id, origin: .person, intent: .resume)
        session.permitsGuardedStart = false
        guard session.isAttached else { return }
        // The terminal is back: from here it is an ordinary one again, in the session it is known to be in.
        setEndedSession(nil, on: session)
        var held = EndWatch(generation: session.generation)
        held.bound = bound
        held.captureAttempts = bound == nil ? 0 : Self.maxCaptureAttempts
        endWatches[session.id] = held
    }
}
