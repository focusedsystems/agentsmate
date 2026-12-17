import AgentsMateStatus
import Foundation

/// What showing a lane may do to its session.
public enum LaneOpenIntent: Sendable, Equatable {
    /// Show the row: a click, an arrow key, a shortcut, a restore, a view coming back. The session is attached only when
    /// that exact session is known to be running; a stopped, unstarted or unknown one is never started.
    case select
    /// The person asked for the session: Resume, a double-click, Return, a message, a new lane.
    case resume
}

/// What is known about whether the exact session a row holds is running.
enum LaneRunAnswer: Equatable {
    /// It runs, and this attaches it and does nothing else.
    case running(TerminalLaunch)
    case stopped
    /// Whatever would say has not answered, or cannot.
    case unknown
}

/// The same, as the pane of an unattached row says it.
enum LaneRunState: Equatable, Sendable {
    case running, stopped, unknown
}

extension LaneRunAnswer {
    var state: LaneRunState {
        switch self {
        case .running: .running
        case .stopped: .stopped
        case .unknown: .unknown
        }
    }
}

extension LaneStatus {
    /// Whether attaching this session joins one that runs. Claude's list keeps a finished session, and one that was waiting
    /// for an answer, after its worker has been retired, and attaching either starts a worker again. One still waiting on a
    /// permission prompt has its worker and runs.
    var isAttachable: Bool {
        state != .ended && !(event == ClaudeAgentsList.event && [.done, .permissionRequested, .waitingForInput].contains(state)
            && workerRunning == false)
    }
}

/// Selecting a row, and anything automatic, goes through here: it can attach a running session and has no way to start one.
extension AgentLaneStore {
    /// What the presence sources list now; nothing until they have answered.
    var listedPresence: [LanePresence] {
        guard presenceAnswered else { return [] }
        let fed = statusFeed?.presence ?? []
        return fed.isEmpty ? (lastPresence ?? []) : fed
    }

    /// Attach a row whose session is running, else leave it as it is and wait for the session to be seen running.
    func attachIfRunning(_ session: AgentLaneSession) {
        guard !session.isAttached else { return }
        // A launch left by a command that never ran is not this selection's to run.
        session.attachOnlyLaunch = nil
        session.startsIfNotRunning = false
        guard session.endedSession == nil, session.unavailableReason == nil else { return }
        guard case .running(let launch) = noteRunState(of: session) else {
            selectionAwaiting.insert(session.id)
            return
        }
        selectionAwaiting.remove(session.id)
        reattachQuietly(session.id, with: launch)
    }

    /// Attach the rows the person was shown unattached whose session is running now.
    func attachAwaitingSelections() {
        for id in selectionAwaiting.sorted() {
            guard let session = sessions[id], !session.isAttached, session.endedSession == nil else {
                selectionAwaiting.remove(id)
                continue
            }
            guard session.openElsewhere == nil, case .running(let launch) = noteRunState(of: session) else { continue }
            selectionAwaiting.remove(id)
            reattachQuietly(id, with: launch)
            updateShown()
        }
        // The pane on show says what is known now, also for a row nobody opened.
        for id in [selectedID, splitID].compactMap({ $0 }) where !selectionAwaiting.contains(id) {
            if let session = sessions[id], !session.isStarted { noteRunState(of: session) }
        }
    }

    /// An attach that looked again and found its session over (``ClaudeAttachGuard/runningCheck(claude:id:)``) leaves a
    /// stopped row, not an ended terminal, and is not tried again by itself.
    func putBackIfNotRunning(_ session: AgentLaneSession) -> Bool {
        guard session.lastExit == .exited(ClaudeAttachGuard.notRunningStatus), session.launchChecksRunning else { return false }
        for set in [\AgentLaneStore.selectionAwaiting, \.reattachAwaiting] { self[keyPath: set].remove(session.id) }
        reattachWaiting.removeValue(forKey: session.id)
        session.putBack()
        if session.startsIfNotRunning {
            session.startsIfNotRunning = false
            session.start(configuration: configuration, font: font)
            return true
        }
        session.runState = .stopped
        return true
    }

    /// What is known about a row's session, kept on the row for its pane.
    @discardableResult
    func noteRunState(of session: AgentLaneSession) -> LaneRunAnswer {
        let answer = runAnswer(for: session)
        if session.runState != answer.state { session.runState = answer.state }
        return answer
    }

    /// The attach of exactly `id`, which looks again first and never starts a stopped session.
    func claudeAttach(id: String, host: String?, lane: AgentLane, claude: String? = nil) -> TerminalLaunch? {
        var config = effectiveHostSessions ?? HostSessionsConfiguration()
        if host == nil, let claude, !claude.isEmpty { config.claude = claude }
        return HostSessions.launch(.claude(id: id, host: host), lane: lane, shell: AgentLaneSession.loginShell, config: config)
    }

    /// Whether the exact session a row holds is running, from what the Macs, the presence sources and the agent's own
    /// list last said. Nothing is asked or started here, and a session that only shares the row's folder is not the row's.
    func runAnswer(for session: AgentLaneSession) -> LaneRunAnswer {
        let lane = session.lane, id = session.id, shell = AgentLaneSession.loginShell
        if hubFoundRowIDs.contains(id) {
            if let launch = hubFoundLaunch(for: lane) { return .running(launch) }
            return hubFoundHost(of: id).flatMap { hostListings[$0] } == nil ? .unknown : .stopped
        }
        // Its process is its terminal's own, so with no terminal there is nothing running.
        guard session.backend.keepsRunningWhenDetached else { return .stopped }
        if detachedIDs.contains(id), let found = discovered.first(where: { DetachedSessions.laneID($0) == id }),
           found.session.host == nil,
           let attach = session.backend.attachLaunch(for: lane, sessionName: found.session.name, shell: shell) {
            return .running(attach)
        }
        if let name = session.presenceName, let attach = session.backend.attachLaunch(for: lane, sessionName: name, shell: shell) {
            return .running(attach)
        }
        if let attach = derivedNameAttach(for: session, presence: listedPresence) { return .running(attach) }
        if let attach = exactClaudeAttach(for: session) { return .running(attach) }

        // The Mac that would run it, when the app lists Macs.
        var hostSays: LaneRunAnswer?
        if let config = effectiveHostSessions, let host = sessionHost(for: lane) {
            let remote = host == listingHosts?.selfName ? nil : host
            if let listing = hostListings[host] {
                if let target = HostSessions.target(for: lane, backend: session.backend, listing: listing, config: config, remoteHost: remote),
                   let launch = HostSessions.launch(target, lane: lane, shell: shell, config: config) { return .running(launch) }
                hostSays = listing.bindingsKnown && !unknownHosts.contains(host) ? .stopped : .unknown
            } else {
                hostSays = .unknown
            }
            // Another Mac's session is only what that Mac says.
            if remote != nil { return hostSays ?? .unknown }
        }
        // A Claude session on this Mac, by its exact id, in the list every app shares.
        if canResumeBackground(id) || session.backend is ClaudeBackgroundLaneBackend, let backend = claudeBackend(for: session),
           !backend.isRemote(lane.host),
           let short = claudeRowID(session) ?? (session.backend as? ClaudeBackgroundLaneBackend)?.attachID(for: lane) {
            switch backend.liveness(of: short) {
            case .live where !backend.isAttachable(short): return .stopped
            case .live: return claudeAttach(id: short, host: nil, lane: lane, claude: backend.claude).map { .running($0) } ?? .unknown
            case .stopped: return .stopped
            case .unknown: return hostSays ?? .unknown
            }
        }
        if let hostSays { return hostSays }
        if session.backend is ClaudeBackgroundLaneBackend { return .stopped }
        return presenceAnswered ? .stopped : .unknown
    }
}
