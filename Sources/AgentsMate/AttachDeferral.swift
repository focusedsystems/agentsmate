import AppKit
import AgentsMateStatus

/// A row whose running session another app on this Mac has the terminal for. The row stays as it is, running,
/// and offers "Open in <app>" in place of a second terminal.
public struct OpenElsewhere: Equatable, Sendable {
    public var appName: String
    public var bundleID: String
    /// The row's lane id in that app, so a show request finds it at once.
    public var laneID: String?
    /// What names the session there, for the request's fallback match.
    public var sessionID: String?
    public var sessionName: String?
    public var host: String?

    public init(appName: String, bundleID: String, laneID: String? = nil, sessionID: String? = nil,
                sessionName: String? = nil, host: String? = nil) {
        self.appName = appName
        self.bundleID = bundleID
        self.laneID = laneID
        self.sessionID = sessionID
        self.sessionName = sessionName
        self.host = host
    }
}

/// One terminal per session per Mac. When several apps on a Mac list the same running session, only the app that wins
/// attaches it (``AgentLaneStore/Configuration/attachPriority``); the others show the row running and offer to open
/// the winner. This is where the apps and what each lists are read, so a test can stand in for the Mac.
public struct AttachPeers: Sendable {
    /// What a peer app lists, read from its `displayed.json`.
    public struct Peer: Equatable, Sendable {
        public var bundleID: String
        public var name: String
        public var priority: Int
        public var rows: [DisplayedExport.Row]
        /// The peer's own lanes, whether its filters show them or not: every row in All Agents that is not a found
        /// session. A session one of them names is that app's, and no other app lists it as a found row.
        public var lanes: [DisplayedExport.Row]

        public init(bundleID: String, name: String, priority: Int, rows: [DisplayedExport.Row],
                    lanes: [DisplayedExport.Row] = []) {
            self.bundleID = bundleID
            self.name = name
            self.priority = priority
            self.rows = rows
            self.lanes = lanes
        }
    }

    /// This app's bundle id.
    public var ownBundleID: String
    /// The apps running on this Mac now, each with the name it shows, by bundle id.
    public var runningApps: @Sendable () -> [String: String]
    /// What the app with this bundle id lists, or nil when it has no readable export.
    public var export: @Sendable (String) -> DisplayedExport?
    /// Brings the app forward with the row selected: sends the request and opens the app.
    public var show: @MainActor @Sendable (OpenElsewhere, LaneRequest) -> Void

    public init(ownBundleID: String, runningApps: @escaping @Sendable () -> [String: String],
                export: @escaping @Sendable (String) -> DisplayedExport?,
                show: @escaping @MainActor @Sendable (OpenElsewhere, LaneRequest) -> Void) {
        self.ownBundleID = ownBundleID
        self.runningApps = runningApps
        self.export = export
        self.show = show
    }

    /// The running apps of this Mac and their `displayed.json` files. Nil outside an app bundle, so a test host or a
    /// command-line tool never reads or shows anything.
    public static var standard: AttachPeers? {
        guard let own = Bundle.main.bundleIdentifier, !own.isEmpty, Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        return AttachPeers(
            ownBundleID: own,
            runningApps: { AppPresenceCache.shared.runningApps { AttachPeers.scanRunningApps() } },
            export: { DisplayedExport.load(DisplayedExport.standardURL(bundleID: $0)) },
            show: { target, request in
                request.send()
                guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: target.bundleID) else { return }
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            })
    }

    /// Every running app by bundle id, read from LaunchServices. Callers go through ``AppPresenceCache`` instead.
    static func scanRunningApps() -> [String: String] {
        var found: [String: String] = [:]
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
            guard let id = app.bundleIdentifier, found[id] == nil else { continue }
            found[id] = app.localizedName ?? id
        }
        return found
    }

    /// The running peers that list something: every other running app with a readable export.
    func peers() -> [Peer] {
        runningApps().compactMap { id, name in
            guard id != ownBundleID, let export = export(id) else { return nil }
            return Peer(bundleID: id, name: name, priority: export.app.attachPriority ?? 0, rows: export.rows,
                        lanes: export.allAgents.filter { !$0.laneID.hasPrefix(DetachedSessions.laneIDPrefix) })
        }
    }
}

/// What names a session, to find the same one in another app's list.
struct AttachIdentity: Equatable {
    /// The agent's session ids for the row (short id, conversation id), lowercased.
    var ids: Set<String> = []
    /// The tmux session name, for a tmux row only.
    var tmuxName: String?
    var host: String?

    var isEmpty: Bool { ids.isEmpty && tmuxName == nil }

    /// The short id a conversation id (a UUID) begins with, which is how Claude's background list names the session. A
    /// row that knows only one of the two forms is still the same session as a row that knows the other.
    static func shortForm(of id: String) -> String? {
        guard id.count == 36, id.filter({ $0 == "-" }).count == 4 else { return nil }
        return String(id.prefix(8))
    }

    /// Every form of the ids that name this session, lowercased.
    static func forms(of id: String) -> [String] {
        let lowered = id.lowercased()
        return [lowered] + (shortForm(of: lowered).map { [$0] } ?? [])
    }
}

enum AttachDeferral {
    /// Whether the app with `theirs` wins the session over the app with `mine`: the higher priority, and on a tie the
    /// lexically smaller bundle id.
    static func wins(theirs: (priority: Int, bundleID: String), over mine: (priority: Int, bundleID: String)) -> Bool {
        theirs.priority != mine.priority ? theirs.priority > mine.priority : theirs.bundleID < mine.bundleID
    }

    /// The winning peer that lists exactly this session, the best of them when several do. Matching is exact: the
    /// same agent session id, or the same tmux session name, on the same host. Never a folder, a title or a prefix.
    ///
    /// Only a peer whose row is attached there holds the session for good. A peer that merely lists it unattached
    /// holds it while `unattachedHolds` says so (the grace the store gives it), so a winner that failed to attach never
    /// leaves every other app standing down.
    static func owner(of identity: AttachIdentity, ownBundleID: String, ownPriority: Int, peers: [AttachPeers.Peer],
                      sameHost: (String?, String?) -> Bool,
                      unattachedHolds: (AttachPeers.Peer, DisplayedExport.Row) -> Bool = { _, _ in false }) -> OpenElsewhere? {
        guard !identity.isEmpty else { return nil }
        var best: (peer: AttachPeers.Peer, row: DisplayedExport.Row)?
        for peer in peers where wins(theirs: (peer.priority, peer.bundleID), over: (ownPriority, ownBundleID)) {
            let rows = peer.rows.filter { matches($0, identity, sameHost: sameHost) }
            guard let row = rows.first(where: { $0.attachedHere ?? $0.attached })
                    ?? rows.first(where: { unattachedHolds(peer, $0) }) else { continue }
            if let current = best, wins(theirs: (current.peer.priority, current.peer.bundleID), over: (peer.priority, peer.bundleID)) { continue }
            best = (peer, row)
        }
        guard let (peer, row) = best else { return nil }
        return OpenElsewhere(appName: peer.name, bundleID: peer.bundleID, laneID: row.laneID,
                             sessionID: row.sessionID ?? row.attachedSessionID, sessionName: row.sessionName, host: row.host)
    }

    private static func matches(_ row: DisplayedExport.Row, _ identity: AttachIdentity,
                                sameHost: (String?, String?) -> Bool) -> Bool {
        // A row that shows its session stopped holds no terminal for anyone.
        guard row.state != .stopped, sameHost(row.host, identity.host) else { return false }
        for id in [row.sessionID, row.attachedSessionID] {
            if let id, !id.isEmpty, AttachIdentity.forms(of: id).contains(where: { identity.ids.contains($0) }) { return true }
        }
        if row.backend == "tmux", let name = row.sessionName, !name.isEmpty, name == identity.tmuxName { return true }
        return false
    }
}

extension AgentLaneStore {
    /// How often the apps on this Mac are looked at again, so an app that quits or stops listing a session is
    /// followed by an attach within this long.
    static let attachDeferralPoll: TimeInterval = 3

    /// How long a peer that lists a session without a terminal on it is given the first go, from when it first
    /// listed it. After that this app attaches, and one terminal per Mac is kept by the poll, never at the cost of none.
    static let unattachedPeerGrace: TimeInterval = 10

    /// What names the row's session, as the exporter would write it.
    func attachIdentity(of session: AgentLaneSession) -> AttachIdentity {
        let lane = session.lane
        var identity = AttachIdentity()
        let running = session.record.flatMap { $0.state == .ended ? nil : $0 }
        for id in [lane.agentSessionID, ownedSession(for: lane)?.agentID, running?.agentID, running?.sessionID] {
            if let id, !id.isEmpty { identity.ids.formUnion(AttachIdentity.forms(of: id)) }
        }
        if session.backend.keepsRunningWhenDetached, let name = lane.sessionName ?? session.backend.sessionName(for: lane), !name.isEmpty {
            identity.tmuxName = name
        }
        identity.host = liveHost(for: lane) ?? DetachedSessions.laneHost(session.backend) ?? lane.host
        return identity
    }

    /// The app that holds this row's session on this Mac, read now: nil when this app is the one to attach it.
    /// Only a row whose session is running is ever deferred, and one already attached here keeps its terminal.
    /// `listed` is the peers as one pass read them; nil reads them now.
    func attachDeferral(for session: AgentLaneSession, among listed: [AttachPeers.Peer]? = nil) -> OpenElsewhere? {
        // A row that yielded has an ended terminal, so it is not alive here; it is still held while it shows the
        // peer's mark, or while its host lists the session running. Otherwise the pass after a yield clears the
        // mark it just set and asks launch to attach the session again.
        guard let peers = configuration.attachPeers, !session.isAttached,
              session.isAlive || session.isAttachPending || detachedIDs.contains(session.id)
                || session.openElsewhere != nil || session.hostListsRunning else { return nil }
        return AttachDeferral.owner(of: attachIdentity(of: session), ownBundleID: peers.ownBundleID,
                                    ownPriority: configuration.attachPriority, peers: listed ?? peers.peers(),
                                    sameHost: { Self.sameHost($0, $1) },
                                    unattachedHolds: { [self] peer, _ in
            let key = "\(peer.bundleID)|\(session.id)"
            let first = peerFirstListed[key] ?? attachClock()
            peerFirstListed[key] = first
            return attachClock().timeIntervalSince(first) < Self.unattachedPeerGrace
        })
    }

    /// Look at every unattached row again. A row another app now holds is marked; one that was held and is free
    /// is let attach, as at launch. The other apps' lists are read once for the pass, not once for each row:
    /// reading them decodes a file per running app.
    func refreshAttachDeferrals() {
        guard let peers = configuration.attachPeers else { return }
        let listed = peers.peers()
        yieldToHigherPeers(among: listed)
        var freed = false
        for session in sessions.values {
            let now = Self.attachesWhenFollowing(session.backend) ? attachDeferral(for: session, among: listed) : nil
            let was = session.openElsewhere
            guard now != was else { continue }
            session.update(openElsewhere: now)
            if was != nil, now == nil, !session.isAttached {
                // Looked at again: the launch rules decide whether its session is running and attach it.
                requeueForAttach(session.id)
                freed = true
            }
        }
        if freed { reattachOpenLanes() }
    }

    /// How long a winning peer must show a session attached before this app lets its own terminal go, so a
    /// momentary export never drops a terminal and two apps never both drop.
    static let yieldDebounce: TimeInterval = 4

    /// The winning peer that shows this row's session attached on this Mac, read now. An unattached listing never counts.
    func attachedWinner(for session: AgentLaneSession, among listed: [AttachPeers.Peer]? = nil) -> OpenElsewhere? {
        guard let peers = configuration.attachPeers else { return nil }
        return AttachDeferral.owner(of: attachIdentity(of: session), ownBundleID: peers.ownBundleID,
                                    ownPriority: configuration.attachPriority, peers: listed ?? peers.peers(),
                                    sameHost: { Self.sameHost($0, $1) })
    }

    /// A row this app has attached whose session a higher-priority app now shows attached ends only this app's
    /// terminal: the attach client, never the session, as Close does without ending. The row then shows it is open
    /// elsewhere. Never at the cost of none: only a peer whose row is attached counts, and only after the debounce.
    /// If two terminals remain (the peer's row stops showing attached), nothing is detached.
    func yieldToHigherPeers(among listed: [AttachPeers.Peer]? = nil) {
        var yielding: [(AgentLane.ID, OpenElsewhere)] = []
        let now = attachClock()
        for session in sessions.values {
            guard session.isAttached, Self.attachesWhenFollowing(session.backend),
                  let winner = attachedWinner(for: session, among: listed) else { yieldingSince[session.id] = nil; continue }
            let since = yieldingSince[session.id] ?? now
            yieldingSince[session.id] = since
            if now.timeIntervalSince(since) >= Self.yieldDebounce { yielding.append((session.id, winner)) }
        }
        for (id, winner) in yielding {
            yieldingSince[id] = nil
            collapse(id)
            sessions[id]?.update(openElsewhere: winner)
        }
    }

    /// Whether another app on this Mac holds the row's session, read now; the row is marked or cleared to match.
    /// Every automatic attach and every open asks this first.
    func deferAttach(_ session: AgentLaneSession) -> Bool {
        guard configuration.attachPeers != nil else { return false }
        let other = Self.attachesWhenFollowing(session.backend) ? attachDeferral(for: session) : nil
        session.update(openElsewhere: other)
        return other != nil
    }

    /// Let launch's reattach look at the row again.
    func requeueForAttach(_ id: AgentLane.ID) {
        reattachConsidered.remove(id)
    }

    func startAttachDeferral() {
        guard configuration.attachPeers != nil, attachDeferralTimer == nil else { return }
        attachDeferralTimer = Timer.scheduledTimer(withTimeInterval: Self.attachDeferralPoll, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAttachDeferrals() }
        }
        refreshAttachDeferrals()
    }

    /// Bring the owning app forward with the row's session selected. Attaches nothing here.
    @discardableResult
    func openInOwner(_ session: AgentLaneSession) -> Bool {
        guard let peers = configuration.attachPeers, let target = attachDeferral(for: session) else { return false }
        let request = LaneRequest(action: .show, app: target.bundleID, laneID: target.laneID, sessionID: target.sessionID,
                                  conversationID: nil, sessionName: target.sessionName, host: target.host,
                                  click: true, machine: agentHosts?.selfName)
        peers.show(target, request)
        return true
    }
}
