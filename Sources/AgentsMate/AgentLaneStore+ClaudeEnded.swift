import Foundation

/// Closing a Claude background lane's row when its own session has ended, and never starting or resuming a session.
///
/// A lane's pane runs `claude attach <id>` under ``ClaudeAttachGuard``, so when the session detaches (`/exit`, the left
/// arrow) the pane's process ends instead of showing Claude Code's sessions screen. When the pane ends by itself, Claude's
/// own list is asked about that exact id (`claude agents --json --all`, see ``ClaudeSessionEnd``): over closes the row,
/// still running shows the row's Reattach bar, and anything else keeps the row. Nothing is read from the terminal's text.
/// Until the person's Reattach, nothing starts the row's pane by itself.
extension AgentLaneStore {
    /// The id this row's pane attached, when the feature may act on the row: on, a local row that is closable and not a
    /// found (Detached) row, started as an attach by id, and not kept by the app's own rule.
    func claudeEndedEligibleID(_ session: AgentLaneSession) -> String? {
        guard configuration.closesClaudeLaneWhenSessionEnds,
              let lane = lanes.first(where: { $0.id == session.id }),
              lane.accessory == nil, lane.host?.isEmpty ?? true else { return nil }
        // The id the pane's own process attached, whatever started it (a wrapper, a bound launch, a found row), else the
        // id the background backend's own attach line used.
        var id = session.attachedClaudeID
        if id == nil, let backend = session.backend as? ClaudeBackgroundLaneBackend, session.launchedRoute == .local(.claudeBackground),
           !backend.isRemote(lane.host) {
            id = backend.attachID(for: lane)
        }
        guard let id, HostSessions.isValidAgentID(id) else { return nil }
        if let wants = configuration.closesLaneWhenSessionEnds, !wants(lane) { return nil }
        return id
    }

    /// The `claude` command for a row: its background backend's, else the one on the login shell's path.
    func claudeCommand(for session: AgentLaneSession) -> String {
        let named = (session.backend as? ClaudeBackgroundLaneBackend)?.claude ?? "claude"
        return named.isEmpty ? "claude" : named
    }

    /// Whether a row whose person left its Claude session closes now, whatever the list says: the app opted in to closing
    /// Claude rows with their sessions, the pane was a local attach, and the app's own rule does not keep the row. A found
    /// (Detached) row counts, since closing it only hides it.
    func closesAfterLeaving(_ session: AgentLaneSession) -> Bool {
        guard configuration.closesClaudeLaneWhenSessionEnds, session.leftClaudeSession,
              let lane = lanes.first(where: { $0.id == session.id }), lane.accessory == nil else { return false }
        if let wants = configuration.closesLaneWhenSessionEnds, !wants(lane) { return false }
        return true
    }

    /// `/exit` or the left arrow inside a local `claude attach`: the person left the session. The row closes and the session,
    /// which keeps running, is hidden so it does not come back as a found row; nothing is stopped. True when it did.
    func closeAfterLeavingClaude(_ session: AgentLaneSession) -> Bool {
        guard session.leftClaudeSession, closesAfterLeaving(session) else { return false }
        session.leftClaudeSession = false
        close(session.id, origin: .person)
        return true
    }

    func claudeTerminalEnded(_ session: AgentLaneSession) {
        guard session.endedSession != .checking, session.hasExited, let id = claudeEndedEligibleID(session) else { return }
        session.claudeEndedID = id
        setEndedSession(.checking, on: session)
        let object = ObjectIdentifier(session), generation = session.generation, laneID = session.id
        let claude = claudeCommand(for: session)
        let fetch = claudeListForTests
        Task.detached { [weak self] in
            let verdict = ClaudeSessionEnd.judge(fetch.map { $0(claude) } ?? ClaudeSessionEnd.fetch(claude: claude), id: id)
            await MainActor.run { self?.finishClaudeEnd(laneID, object: object, generation: generation, id: id, verdict) }
        }
    }

    private func finishClaudeEnd(_ laneID: AgentLane.ID, object: ObjectIdentifier, generation: Int, id: String,
                                 _ verdict: ClaudeSessionEnd.Verdict) {
        // The answer only counts for the very terminal and session it was asked about.
        guard let session = sessions[laneID], ObjectIdentifier(session) == object, session.generation == generation,
              session.hasExited, !session.isAttached, session.endedSession == .checking,
              session.claudeEndedID == id, claudeEndedEligibleID(session) == id else {
            if let session = sessions[laneID], ObjectIdentifier(session) == object, session.endedSession == .checking {
                setEndedSession(.unconfirmed, on: session)
            }
            return
        }
        switch verdict {
        case .ended: closeEndedLane(session)
        case .running: setEndedSession(.stillRunning, on: session)
        case .unconfirmed: setEndedSession(.unconfirmed, on: session)
        }
    }

    /// The person's Reattach on a Claude row whose pane ended: attaches exactly the recorded id, only if Claude's list shows
    /// it still running. It never starts, resumes or stops a session.
    func reattachClaudeEnded(_ session: AgentLaneSession) {
        guard session.endedSession != .checking, let id = session.claudeEndedID else {
            setEndedSession(.reattachRefused("Which session this terminal had is not known."), on: session)
            return
        }
        setEndedSession(.checking, on: session)
        let object = ObjectIdentifier(session), generation = session.generation, laneID = session.id
        let claude = claudeCommand(for: session)
        let fetch = claudeListForTests
        Task.detached { [weak self] in
            let verdict = ClaudeSessionEnd.judge(fetch.map { $0(claude) } ?? ClaudeSessionEnd.fetch(claude: claude), id: id)
            await MainActor.run { self?.finishClaudeReattach(laneID, object: object, generation: generation, id: id, verdict) }
        }
    }

    private func finishClaudeReattach(_ laneID: AgentLane.ID, object: ObjectIdentifier, generation: Int, id: String,
                                      _ verdict: ClaudeSessionEnd.Verdict) {
        guard let session = sessions[laneID], ObjectIdentifier(session) == object, session.generation == generation,
              session.endedSession == .checking, !session.isAttached, session.claudeEndedID == id,
              let lane = lanes.first(where: { $0.id == laneID }) else { return }
        switch verdict {
        case .running:
            let line = ClaudeAttachGuard.line(claude: ShellQuote.quote(claudeCommand(for: session)), id: ShellQuote.quote(id), mode: .app)
            session.attachOnlyLaunch = TerminalLaunch(executable: AgentLaneSession.loginShell, arguments: ["-l", "-i", "-c", line],
                                                      directory: lane.path, route: .local(.claudeBackground))
            session.permitsGuardedStart = true
            session.detach()
            open(session.id, origin: .person, intent: .resume)
            session.permitsGuardedStart = false
            if session.isAttached { setEndedSession(nil, on: session) } else { setEndedSession(.unconfirmed, on: session) }
        case .ended:
            // Stopped since: the one open action continues its conversation in the background, by the same exact id.
            if canResumeBackground(laneID), claudeRowID(session) == id {
                session.claudeEndedID = nil
                resumeBackground(laneID, stoppingBackground: false, forced: true)
            } else if claudeEndedEligibleID(session) == id { closeEndedLane(session) } else { setEndedSession(.ended, on: session) }
        case .unconfirmed:
            setEndedSession(.reattachRefused("Claude's list does not show that session."), on: session)
        }
    }
}
