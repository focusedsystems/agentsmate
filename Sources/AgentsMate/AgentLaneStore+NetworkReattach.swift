import Foundation
import Network

/// Reattaching a row whose attach was cut, by itself, once its host answers again and still lists the row's session.
///
/// A row qualifies only when all of these hold:
/// - its terminal ended by itself (a detach, Close or Stop ends it from the app first, and is never reported here);
/// - the person did not leave the session (`/exit` or the left arrow inside a local `claude attach`);
/// - the way it ended is not how a person leaves. On another Mac, reached over ssh, that is how a dropped connection or a
///   killed process ends one (``TerminalExit/looksLikeNetworkDrop``, ``TerminalExit/wasKilled``): ssh's own 255, a signal, or
///   128 plus one; `/exit`, or a detach inside the session, comes back as the remote command's own code. On this Mac it is
///   any signal or failure code (``TerminalExit/endedAbnormally``), as when Claude's daemon restarts or its attach client is
///   killed; a clean exit is the person leaving.
///
/// A row on this Mac gives up after ``localReattachLimit`` tries within ``localReattachWindow``, so an attach that fails at
/// once never loops; the ended-session rules judge it from there.
///
/// The host is asked again after 2, 5 and 15 seconds, then every 30 seconds while it does not answer, and at once when
/// the network changes. When it answers and still lists the row's exact session, the same row attaches it again in
/// place, without being selected or shown. When it answers without the session, the row is handed to the ended-session
/// rules as any ended terminal is. The person's own Open, Detach, Close or Stop on the row ends the waiting.
extension AgentLaneStore {
    struct NetworkDrop {
        var host: String
        var object: ObjectIdentifier
        var attempt: Int
        var task: Task<Void, Never>?
        var asking = false
        /// Answers that came back without the row's session, since the connection dropped.
        var misses = 0
        /// The row's session runs on this Mac, so it is asked of this Mac and attached without ssh.
        var local = false
    }

    /// How many times a row on this Mac is reattached by itself within ``localReattachWindow``.
    static let localReattachLimit = 6
    static let localReattachWindow: TimeInterval = 600

    /// Whether this ended terminal is a dropped connection the store will reattach by itself; if so it starts waiting.
    func beginNetworkReattach(_ session: AgentLaneSession) -> Bool {
        guard session.hasExited, !session.isAttached, !session.leftClaudeSession,
              session.endedSession == nil, Self.attachesWhenFollowing(session.backend),
              lanes.contains(where: { $0.id == session.id }),
              let host = networkDropHost(of: session) else { return false }
        let id = session.id
        let local = isThisMac(host)
        let exit = session.lastExit
        guard local ? exit.endedAbnormally : (exit.looksLikeNetworkDrop || exit.wasKilled) else { return false }
        if local {
            var count = 0
            if let last = localReattachRuns[id], Date().timeIntervalSince(last.at) < Self.localReattachWindow { count = last.count }
            guard count < Self.localReattachLimit else { return false }
            localReattachRuns[id] = (count + 1, Date())
        }
        // A drop soon after the last reattach continues the back-off instead of starting it over.
        var attempt = 0
        if let last = lastNetworkReattach[id], Date().timeIntervalSince(last.at) < Self.networkDropMemory {
            attempt = min(last.attempt + 1, networkRetryDelays.count - 1)
        }
        networkDrops[id]?.task?.cancel()
        networkDrops[id] = NetworkDrop(host: host, object: ObjectIdentifier(session), attempt: attempt, local: local)
        session.showRenameNotice(local ? "The terminal ended while its session was running. Reattaching."
                                       : "The connection to \(host) dropped. Reattaching when it answers again.")
        scheduleNetworkReattach(id)
        startNetworkPathWatch()
        return true
    }

    /// How long a reattach is remembered, so a connection that drops again at once backs off further.
    static let networkDropMemory: TimeInterval = 60

    /// The Mac the row's session runs on (this Mac's own name for a session here); nil for a host that is not known.
    private func networkDropHost(of session: AgentLaneSession) -> String? {
        guard let hosts = listingHosts else { return nil }
        let host = hubFoundRowIDs.contains(session.id) ? hubFoundHost(of: session.id) : sessionHost(for: session.lane)
        guard let host, !host.isEmpty else { return nil }
        return isThisMac(host) ? hosts.selfName : host
    }

    /// The person took the row in hand (Open, Detach, Close, Stop): nothing reattaches it by itself any more.
    func cancelNetworkReattach(_ id: AgentLane.ID) {
        networkDrops.removeValue(forKey: id)?.task?.cancel()
        lastNetworkReattach.removeValue(forKey: id)
    }

    private func scheduleNetworkReattach(_ id: AgentLane.ID, now: Bool = false) {
        guard var drop = networkDrops[id], !drop.asking else { return }
        drop.task?.cancel()
        let delay = now ? 0 : networkRetryDelays[min(drop.attempt, networkRetryDelays.count - 1)]
        drop.task = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            self?.attemptNetworkReattach(id)
        }
        networkDrops[id] = drop
    }

    /// The row still waits for its own session: same row, nothing attached or started since, not ended or put away.
    private func stillWaiting(_ id: AgentLane.ID) -> AgentLaneSession? {
        guard let drop = networkDrops[id], let session = sessions[id], ObjectIdentifier(session) == drop.object,
              lanes.contains(where: { $0.id == id }), session.hasExited, !session.isAttached,
              session.endedSession == nil else {
            networkDrops.removeValue(forKey: id)?.task?.cancel()
            return nil
        }
        return session
    }

    private func attemptNetworkReattach(_ id: AgentLane.ID) {
        guard stillWaiting(id) != nil, var drop = networkDrops[id], let config = hostListingConfiguration else { return }
        drop.asking = true
        drop.task = nil
        networkDrops[id] = drop
        let host = drop.host
        let askedOf: String? = drop.local ? nil : host
        let list = hostListerForTests
        Task { @MainActor [weak self] in
            let listing: HostSessionListing?
            if let list { listing = await list(host) } else { listing = await HostSessions.list(host: askedOf, config: config) }
            guard let self else { return }
            self.networkDrops[id]?.asking = false
            // Every row that waits on this host, and the rest of the store, learn the answer.
            self.received(listing, from: host)
            self.finishNetworkReattach(id, listing: listing)
        }
    }

    private func finishNetworkReattach(_ id: AgentLane.ID, listing: HostSessionListing?, othersToo: Bool = true) {
        guard let session = stillWaiting(id), var drop = networkDrops[id] else { return }
        guard let listing else {
            drop.attempt = min(drop.attempt + 1, networkRetryDelays.count - 1)
            networkDrops[id] = drop
            scheduleNetworkReattach(id)
            return
        }
        // A host just back from an outage can answer before it has its sessions listed again, and that is not the
        // session ending. The first answers without it are asked again; only a settled answer ends the row.
        if networkReattachLaunch(for: session, host: drop.host, listing: listing) == nil, drop.misses < Self.networkMissesBeforeEnded {
            drop.misses += 1
            networkDrops[id] = drop
            scheduleNetworkReattach(id)
            return
        }
        // This row stops waiting before any other row hears the answer, so no row hands it back to this one.
        networkDrops.removeValue(forKey: id)
        // Other rows on the same host get their turn now, not at their next delay, one level deep.
        if othersToo {
            let others = networkDrops.filter { $0.value.host == drop.host && !$0.value.asking }.keys.sorted()
            for other in others {
                networkDrops[other]?.task?.cancel()
                finishNetworkReattach(other, listing: listing, othersToo: false)
            }
        }
        if let launch = networkReattachLaunch(for: session, host: drop.host, listing: listing) {
            lastNetworkReattach[id] = (drop.attempt, Date())
            session.showRenameNotice(drop.local ? "Reattached its running session."
                                                : "Reattached after the connection to \(drop.host) came back.")
            reattachQuietly(id, with: launch)
        } else {
            // The host answered, again, without the session: it ended while the network was down, or ended the attach itself.
            endedSessionTerminalEndedJudging(session)
        }
    }

    /// How many answers without a row's session are asked again before the row is judged by the ended-session rules.
    static let networkMissesBeforeEnded = 2

    /// The attach of exactly the row's session on `host`, as the reattach at launch builds it, or nil when the host's
    /// answer does not list it.
    private func networkReattachLaunch(for session: AgentLaneSession, host: String,
                                       listing: HostSessionListing) -> TerminalLaunch? {
        if hubFoundRowIDs.contains(session.id) { return hubFoundLaunch(for: session.lane) }
        let local = isThisMac(host)
        // A session on this Mac is attached as launch attaches it: by the exact id the row owns, else the listing's own match.
        if local, let launch = exactClaudeAttach(for: session) { return launch }
        guard let config = effectiveHostSessions,
              let target = HostSessions.target(for: session.lane, backend: session.backend, listing: listing,
                                                config: config, remoteHost: local ? nil : host) else { return nil }
        return HostSessions.launch(target, lane: session.lane, shell: AgentLaneSession.loginShell, config: config)
    }

    /// Ask every row still waiting at once: the network changed, or the Mac woke.
    func networkMayBeBack() {
        for id in networkDrops.keys.sorted() { scheduleNetworkReattach(id, now: true) }
    }

    /// Watch the network path while any row waits, and ask again as soon as it is usable.
    private func startNetworkPathWatch() {
        guard networkPathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor [weak self] in self?.networkMayBeBack() }
        }
        monitor.start(queue: DispatchQueue(label: "agentsmate.network-path"))
        networkPathMonitor = monitor
    }
}
