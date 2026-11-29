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

    /// The Mac a lane's session runs on, which is what its key names, taken from the one answer the app has to "where does
    /// this lane run": the paste target resolved from the launch's own route (the host wrapper's choice, the host the lane
    /// names, or a program that runs here). Where that is not established the lane is not shared; nothing is guessed from
    /// the command's text.
    /// The route is the fresh launch's, as it is when a lane is resumed: a lane bound to a session it found has no other
    /// home than the one its wrapper gives it, and the paste route is only cautious about the wrapper's fallback.
    private func openLaneHost(of lane: AgentLane) -> String? {
        guard let registry = agentHosts, let backend = sessions[lane.id]?.backend else { return nil }
        var fresh = lane
        fresh.sessionName = nil
        let launch = backend.launch(for: fresh, shell: "/bin/sh")
        var environment = AgentLaneSession.scrubbed(ProcessInfo.processInfo.environment)
        for (key, value) in launch.environment { environment[key] = value }
        for (key, value) in AgentLaneSession.hostEnvironment(for: lane) { environment[key] = value }
        for (key, value) in lane.environment { environment[key] = value }
        let target = PasteTargets.resolve(route: launch.route, environment: environment, command: launch.command,
                                          state: .valid(registry), generation: 0).target
        switch target {
        case .thisMac: return registry.selfName
        case .registryMac(let name): return name
        case .uncertain: return nil
        }
    }

    public func openLaneKey(forLane id: String) -> OpenLaneKey? {
        guard let lane = lanes.first(where: { $0.id == id }), lane.accessory == nil, let kind = openLaneKind(of: lane),
              let hub = agentHosts?.hub?.name, let session = sessions[id] else { return nil }
        guard let host = openLaneHost(of: lane) else { return nil }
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
            OpenLaneRow(key: openLaneKey(forLane: lane.id), laneID: lane.id, isAttached: sessions[lane.id]?.isAttached == true,
                        startedBySync: automaticViewOperations[lane.id] != nil)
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
