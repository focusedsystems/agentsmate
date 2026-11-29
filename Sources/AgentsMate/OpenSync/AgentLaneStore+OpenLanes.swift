import AppKit

/// The lane store as the open-lane coordinator's host. Nothing creates a coordinator yet, so nothing here runs.
///
/// What each call does, and what it never does:
/// - It reads rows and keys only; a row has a key only when its host (the lane's, else the hub's, from the
///   registry) and its session (a tmux name, or a Claude session's short id) are known.
/// - `startAttach` starts a terminal on an attach-only line without selecting the lane, taking focus, claiming
///   ownership, running the app's start hook, or reading the app's bindings.
/// - `closeView` ends this Mac's terminal only, never the session, and only the view a given operation started
///   when asked to.
/// - `selectLane` only assigns the selection; it never opens the lane.
extension AgentLaneStore: OpenLaneHost {
    /// How recently the person must have typed for a synced selection to wait.
    static let typingHold: TimeInterval = 20

    private func openLaneKind(of lane: AgentLane) -> String? {
        guard let backend = sessions[lane.id]?.backend else { return nil }
        if let command = backend as? CommandLaneBackend, command.keepsRunningWhenDetached, let tmux = command.tmuxSessions, tmux.host == nil { return "tmux" }
        if backend is ClaudeBackgroundLaneBackend { return "claude-bg" }
        return nil
    }

    /// The wrappers that run a lane on the hub when no host is named, which is what a lane with no host means for
    /// them: they read the same registry's hub, run in place on it and go over ssh from any other Mac.
    static let hubDefaultingWrappers: Set<String> = ["claude-remote", "codex-remote"]

    /// The Mac a lane's session really runs on, which is what the key names.
    /// - A host the lane names is where its wrapper is told to run it (a name that is this Mac's own is this Mac).
    /// - With none named, a tmux lane under a wrapper that defaults to the hub runs on the hub, from either Mac.
    /// - With none named, any other lane runs on this Mac: a Claude background lane runs `claude` here (the backend
    ///   sends a lane to another Mac only by its host), and a tmux lane's session is in this Mac's tmux, which is what
    ///   its discovery is configured to list. On the hub that is the hub.
    /// The other Mac's attach checks the session on the Mac the key names before connecting, so a wrong guess finds no
    /// such session there and attaches nothing. Lanes with no session identity (shells) have no key at all.
    private func openLaneHost(of lane: AgentLane, kind: String, hub: String) -> String? {
        let backend = sessions[lane.id]?.backend
        let isThisMac: (String) -> Bool = { name in
            (backend as? ClaudeBackgroundLaneBackend).map { !$0.isRemote(name) } ?? AgentHosts.thisMacNames.contains(name.lowercased())
        }
        guard let own = agentHosts?.selfName else { return nil }
        if let named = lane.host, !named.isEmpty { return isThisMac(named) ? own : named }
        if kind == "tmux", let command = (backend as? CommandLaneBackend)?.command {
            let program = command.split(separator: " ", omittingEmptySubsequences: true).first.map { ($0 as NSString).lastPathComponent }
            if program.map(Self.hubDefaultingWrappers.contains) == true { return hub }
        }
        return own
    }

    public func openLaneKey(forLane id: String) -> OpenLaneKey? {
        guard let lane = lanes.first(where: { $0.id == id }), lane.accessory == nil, let kind = openLaneKind(of: lane),
              let hub = agentHosts?.hub?.name, let session = sessions[id] else { return nil }
        guard let host = openLaneHost(of: lane, kind: kind, hub: hub) else { return nil }
        switch kind {
        case "tmux":
            guard let name = session.backend.sessionName(for: lane) else { return nil }
            return OpenLaneKey(kind: kind, host: host, session: name)
        default:
            guard let agent = lane.agentSessionID, HostSessions.isValidAgentID(agent) else { return nil }
            return OpenLaneKey(kind: kind, host: host, session: agent)
        }
    }

    public func openLaneRows() -> [OpenLaneRow] {
        lanes.filter { $0.accessory == nil }.map { lane in
            OpenLaneRow(key: openLaneKey(forLane: lane.id), laneID: lane.id, isAttached: sessions[lane.id]?.isAttached == true)
        }
    }

    public func laneIsInScope(_ id: String) -> Bool {
        guard let lane = lanes.first(where: { $0.id == id }) else { return false }
        if let scope = configuration.sessionScope { return scope(lane.directory?.path, lane.host) }
        return true
    }

    public var hasUnsentText: Bool {
        guard let last = lastUserInteraction else { return false }
        return Date().timeIntervalSince(last) < Self.typingHold
    }

    public var isLoadingRows: Bool {
        awaitingFirstBindings || (configuration.findsDetachedSessions && !firstSweepFinished)
    }

    public var syncsOpenLanes: Bool { syncOpenLanesSetting }

    public var reopensLanes: Bool { defaults.object(forKey: keys.reopenLast) as? Bool ?? true }

    public func startAttach(laneID: String, line: String, size: (columns: Int, rows: Int)?, operation: OpenLaneOperation) -> Bool {
        guard let session = sessions[laneID], !session.isAttached, let lane = lanes.first(where: { $0.id == laneID }) else { return false }
        session.resumeOnStart = false
        // The terminal starts at the window's size when it is known, so the first client of a session nobody has
        // open does not give it a size nobody chose. A later layout may still change it. Only a view that never ran: one
        // that has held output is resized by its layout, through the scrollback governor, not by a direct resize here.
        if let size, !session.isStarted { session.view.getTerminal().resize(cols: size.columns, rows: size.rows) }
        session.attachOnlyLaunch = TerminalLaunch(executable: AgentLaneSession.loginShell, arguments: ["-l", "-i", "-c", line], directory: lane.path)
        automaticViewOperations[laneID] = operation
        // Straight to the session: not the app's start hook, not its bindings, no selection, no focus, no ownership.
        session.start(configuration: configuration, font: font)
        return session.isAttached
    }

    public func closeView(laneID: String, operation: OpenLaneOperation, ifStartedBy started: OpenLaneOperation?) -> Bool {
        guard let session = sessions[laneID], session.isAttached else { return false }
        if let started, automaticViewOperations[laneID] != started { return false }
        // Not a view the person is typing in: a catch-up that finds one waits for the next, and the lane stays watched.
        if started == nil, hasUnsentText { return false }
        automaticViewOperations.removeValue(forKey: laneID)
        session.detach()
        return true
    }

    public func selectLane(_ id: String, operation: OpenLaneOperation) -> Bool {
        guard lanes.contains(where: { $0.id == id }) else { return false }
        if selectedID != id { selectedID = id }
        return true
    }
}
