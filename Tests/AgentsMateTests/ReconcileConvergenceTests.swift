import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// Reconcile, apply and reattach never call each other recursively, and a state that used to flip every pass
/// settles. Stand-ins only: nothing runs.
@MainActor
final class ReconcileConvergenceTests: XCTestCase {
    private var folder: URL!
    private let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub)], selfName: "hub-mac")

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("reconcile-\(UUID().uuidString)", isDirectory: true)
        let url = folder!
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    }

    private struct Listed: LaneStatusSource {
        var list: [LaneStatus]
        func records() async -> [LaneStatus] { list }
    }

    private struct Running: LanePresenceSource {
        var list: [LanePresence]
        func sessions() async -> [LanePresence] { list }
    }

    private var feed: LaneStatusFeed?

    private func makeStore(merging rowID: String, session: String, listing: [LaneStatus] = [], running: [LanePresence] = []) -> AgentLaneStore {
        if !listing.isEmpty || !running.isEmpty {
            feed = LaneStatusFeed(directory: LaneStatusDirectory(url: folder.appendingPathComponent("status")),
                                  sources: [Listed(list: listing)], presenceSources: [Running(list: running)])
            addTeardownBlock { [feed] in feed?.stop() }
        }
        var claude = ClaudeBackgroundLaneBackend(id: "bg", claude: "/usr/bin/true")
        claude.agentsListCache = folder.appendingPathComponent("agents.json")
        claude.startedIDDirectory = folder.appendingPathComponent("started", isDirectory: true)
        claude.localHostNames = ["hub-mac"]
        claude.registryHostNames = ["hub-mac"]
        let tmux = CommandLaneBackend.tmuxLane(
            id: "claude-tmux", displayName: "Claude (tmux)", command: "claude-remote", statusAgent: "claude",
            tmuxSessions: TmuxLaneSessions(sessionName: TmuxLaneSessions.folderSessionName()))
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  hostSessions: HostSessionsConfiguration(ssh: "/usr/bin/false", hosts: hosts))
        let defaults = UserDefaults(suiteName: "agentsmate-reconcile-\(UUID().uuidString)")!
        defaults.set([rowID: session], forKey: AgentsModeKeys(prefix: config.defaultsPrefix).mergedSessions)
        return AgentLaneStore(configuration: config, backends: [claude, tmux], statusFeed: feed, defaults: defaults)
    }

    private func background() -> LaneStatus {
        LaneStatus(agent: "claude", state: .waitingForInput, lane: "projects", directory: "/w/projects",
                   sessionID: "e525f429-4a0a-41ba-8e5a-50acafb19949", message: "background session",
                   event: ClaudeAgentsList.event, agentID: "e525f429")
    }

    /// A tmux row that owns a background session, while the presence sources list another tmux session in its
    /// folder. Owning the session moved the row's match to its folder, which found that other session and said
    /// the row ran its own; that dropped the ownership, which moved the match back to its name, which found
    /// nothing; and so on without end.
    func testATmuxRowThatOwnsASessionNextToAnotherTmuxSessionInItsFolderSettles() async throws {
        let other = [LanePresence(name: "other-session", directory: "/w/projects", attachedClients: 0, hasAgent: true)]
        let store = makeStore(merging: "archmate:projects", session: "e525f429", listing: [background()], running: other)
        feed?.start()
        for _ in 0..<300 where feed?.presenceAnswered != true || feed?.records.isEmpty != false {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(feed?.records.count, 1)
        let row = AgentLane(id: "archmate:projects", title: "projects", directory: URL(fileURLWithPath: "/w/projects"),
                            backendID: "claude-tmux", isClosable: false, statusMatch: nil, section: "Projects")
        store.sync(lanes: [row])
        store.received(HostSessionListing(claude: [background()]), from: "hub-mac", hosts: hosts)
        store.received(found: [.init(backendID: "bg", session: DiscoveredSession(
            kind: ClaudeBackgroundLaneBackend.kind, name: "projects", directory: "/w/projects",
            sessionID: "e525f429-4a0a-41ba-8e5a-50acafb19949", agentID: "e525f429"))])
        for _ in 0..<4 { store.apply(presence: other) }
        XCTAssertEqual(store.followUpLimitHits, 0, "the passes settle")
        let owner = store.ownedSession(for: row)
        let ids = store.detachedIDs
        store.apply(presence: other)
        XCTAssertEqual(store.ownedSession(for: row), owner, "another pass changes nothing")
        XCTAssertEqual(store.detachedIDs, ids)
        XCTAssertEqual(store.followUpLimitHits, 0)
        XCTAssertLessThanOrEqual(store.passDepthHighWater, 4, "no pass calls itself through the others")
    }

    func testARequestMadeInsideAPassWaitsForItInsteadOfRecursing() {
        let store = makeStore(merging: "none", session: "none")
        let row = AgentLane(id: "archmate:projects", title: "projects", directory: URL(fileURLWithPath: "/w/projects"),
                            backendID: "claude-tmux", isClosable: false, statusMatch: nil, section: "Projects")
        store.sync(lanes: [row])
        store.received(HostSessionListing(claude: [background()]), from: "hub-mac", hosts: hosts)
        store.received(found: [.init(backendID: "bg", session: DiscoveredSession(
            kind: ClaudeBackgroundLaneBackend.kind, name: "projects", directory: "/w/projects",
            sessionID: "e525f429-4a0a-41ba-8e5a-50acafb19949", agentID: "e525f429"))])
        store.apply(presence: [LanePresence(name: "projects", directory: "/w/projects", attachedClients: 0, hasAgent: true)])
        store.apply(presence: [])
        store.apply(presence: [LanePresence(name: "projects", directory: "/w/projects", attachedClients: 0, hasAgent: true)])
        XCTAssertLessThanOrEqual(store.passDepthHighWater, 4)
        XCTAssertEqual(store.followUpLimitHits, 0)
    }

    func testAStateThatNeverSettlesStopsAtTheLimit() {
        let store = makeStore(merging: "none", session: "none")
        var passes = 0
        store.followUpHookForTests = { passes += 1; store.followUpReconcile = true }
        store.followUpReconcile = true
        store.apply(presence: [])
        XCTAssertEqual(store.followUpLimitHits, 1)
        XCTAssertEqual(passes, AgentLaneStore.followUpLimit)
    }
}
