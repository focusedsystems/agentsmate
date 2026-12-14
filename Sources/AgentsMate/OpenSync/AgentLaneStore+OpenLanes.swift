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
        if let command = backend as? CommandLaneBackend, command.keepsRunningWhenDetached, command.tmuxSessions != nil { return "tmux" }
        if backend is ClaudeBackgroundLaneBackend { return "claude-bg" }
        return nil
    }

    /// The Mac a lane's session runs on, which is what its key names, taken from the one answer the app has to "where does
    /// this lane run": the paste target resolved from the launch's own route. Nothing is guessed from the command's text.
    ///
    /// The key must come from where the session was observed, never from where a new one would be started. So:
    /// - A lane that adopted a session (it carries a session name or a Claude session id) is keyed only when its launch
    ///   really reaches that session: a local attach (`.local`) or the app's own ssh to a named host (`.ssh`). A wrapper's
    ///   default says where a new session would start, not where the adopted one was found, so it is not used and the
    ///   lane is not shared.
    /// - A lane that has adopted nothing is a fresh one, and the wrapper's own choice is where its session will be.
    private func openLaneHost(of lane: AgentLane) -> String? {
        guard let registry = agentHosts, let backend = sessions[lane.id]?.backend else { return nil }
        let adopted = lane.sessionName != nil || lane.agentSessionID != nil
        let launch = backend.launch(for: lane, shell: "/bin/sh")
        if adopted {
            switch launch.route {
            case .local, .ssh: break
            case .hostWrapper, .uncertain: return nil
            }
        }
        var environment = AgentLaneSession.scrubbed(ProcessInfo.processInfo.environment)
        for (key, value) in launch.environment { environment[key] = value }
        for (key, value) in AgentLaneSession.hostEnvironment(for: lane) { environment[key] = value }
        for (key, value) in lane.environment { environment[key] = value }
        let target = PasteTargets.resolve(route: launch.route, environment: environment, command: launch.command,
                                          state: .valid(registry), generation: 0).target
        switch target {
        case .thisMac: return registry.selfName
        case .registryMac(let name):
            // Only the two Macs that sync (the hub and the clients) are named in a key. The other Mac's attach asks tmux there
            // by an absolute path and checks the machine's own `self` file, which is known to hold for them and is not
            // for a lane host or a worker, so a lane on any other host is left unshared.
            return registry.hosts.first(where: { $0.name == name }).map { $0.role == .hub || $0.role == .client } == true ? name : nil
        case .uncertain: return nil
        }
    }

    /// A lane's key, worked out once and kept until what it was worked out from changes: the lane, the registry, or the
    /// session name the backend gives it. Rows are asked for on every sync, catch-up and check, so this keeps that from
    /// building a launch each time. There is no expiry by time. A Claude background lane's route follows the agents list,
    /// which changes on its own, so that kind is worked out each time instead of kept.
    public func openLaneKey(forLane id: String) -> OpenLaneKey? {
        guard let lane = lanes.first(where: { $0.id == id }), let registry = agentHosts else { return nil }
        let name = sessions[id]?.backend.sessionName(for: lane)
        if let held = openLaneKeyCache[id], held.lane == lane, held.registry == registry, held.sessionName == name { return held.key }
        openLaneKeyResolutions += 1
        let key = resolveOpenLaneKey(lane)
        if openLaneKind(of: lane) == "claude-bg" {
            openLaneKeyCache.removeValue(forKey: id)
        } else {
            openLaneKeyCache[id] = OpenLaneKeyEntry(lane: lane, registry: registry, sessionName: name, key: key)
        }
        return key
    }

    private func resolveOpenLaneKey(_ lane: AgentLane) -> OpenLaneKey? {
        guard lane.accessory == nil, let kind = openLaneKind(of: lane), agentHosts?.hub != nil, let session = sessions[lane.id],
              let host = openLaneHost(of: lane) else { return nil }
        switch kind {
        case "tmux":
            guard let name = session.backend.sessionName(for: lane) else { return nil }
            return OpenLaneKey(kind: kind, host: host, session: name)
        default:
            guard let agent = lane.agentSessionID, ClaudeLiveAttach.isValidSessionID(agent) else { return nil }
            return OpenLaneKey(kind: kind, host: host, session: agent)
        }
    }

    public func openLaneRows() -> [OpenLaneRow] {
        // A lane that has gone leaves no key behind.
        if openLaneKeyCache.count > lanes.count || openLaneKeyCache.keys.contains(where: { id in !lanes.contains { $0.id == id } }) {
            let ids = Set(lanes.map(\.id))
            openLaneKeyCache = openLaneKeyCache.filter { ids.contains($0.key) }
        }
        return lanes.filter { $0.accessory == nil }.map { lane in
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
        // One terminal per session per Mac: a session another app on this Mac holds is not attached a second time.
        if deferAttach(session) { return false }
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

    public func releaseSizeWhenVisible(laneID: String, command: (executable: String, arguments: [String])?) {
        guard let session = sessions[laneID] else { return }
        session.sizeRelease = command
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
