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
              let backend = session.backend as? ClaudeBackgroundLaneBackend,
              session.launchedRoute == .local(.claudeBackground),
              let lane = lanes.first(where: { $0.id == session.id }),
              lane.isClosable, lane.accessory == nil, !detachedIDs.contains(lane.id), lane.host?.isEmpty ?? true,
              !backend.isRemote(lane.host), let id = backend.attachID(for: lane), HostSessions.isValidAgentID(id) else { return nil }
        if let wants = configuration.closesLaneWhenSessionEnds, !wants(lane) { return nil }
        return id
    }

    func claudeTerminalEnded(_ session: AgentLaneSession) {
        guard session.endedSession != .checking, session.hasExited, let id = claudeEndedEligibleID(session),
              let backend = session.backend as? ClaudeBackgroundLaneBackend else { return }
        session.claudeEndedID = id
        setEndedSession(.checking, on: session)
        let object = ObjectIdentifier(session), generation = session.generation, laneID = session.id
        let claude = backend.claude.isEmpty ? "claude" : backend.claude
        Task.detached { [weak self] in
            let verdict = ClaudeSessionEnd.judge(ClaudeSessionEnd.fetch(claude: claude), id: id)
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
        guard session.endedSession != .checking, let id = session.claudeEndedID,
              let backend = session.backend as? ClaudeBackgroundLaneBackend else {
            setEndedSession(.reattachRefused("Which session this terminal had is not known."), on: session)
            return
        }
        setEndedSession(.checking, on: session)
        let object = ObjectIdentifier(session), generation = session.generation, laneID = session.id
        let claude = backend.claude.isEmpty ? "claude" : backend.claude
        Task.detached { [weak self] in
            let verdict = ClaudeSessionEnd.judge(ClaudeSessionEnd.fetch(claude: claude), id: id)
            await MainActor.run { self?.finishClaudeReattach(laneID, object: object, generation: generation, id: id, verdict) }
        }
    }

    private func finishClaudeReattach(_ laneID: AgentLane.ID, object: ObjectIdentifier, generation: Int, id: String,
                                      _ verdict: ClaudeSessionEnd.Verdict) {
        guard let session = sessions[laneID], ObjectIdentifier(session) == object, session.generation == generation,
              session.endedSession == .checking, !session.isAttached, session.claudeEndedID == id,
              let backend = session.backend as? ClaudeBackgroundLaneBackend,
              let lane = lanes.first(where: { $0.id == laneID }) else { return }
        switch verdict {
        case .running:
            let line = backend.attachLine(claude: backend.claude, id: id)
            session.attachOnlyLaunch = TerminalLaunch(executable: AgentLaneSession.loginShell, arguments: ["-l", "-i", "-c", line],
                                                      directory: lane.path, route: .local(.claudeBackground))
            session.permitsGuardedStart = true
            session.detach()
            open(session.id, origin: .person)
            session.permitsGuardedStart = false
            if session.isAttached { setEndedSession(nil, on: session) } else { setEndedSession(.unconfirmed, on: session) }
        case .ended:
            if claudeEndedEligibleID(session) == id { closeEndedLane(session) } else { setEndedSession(.ended, on: session) }
        case .unconfirmed:
            setEndedSession(.reattachRefused("Claude's list does not show that session."), on: session)
        }
    }
}
