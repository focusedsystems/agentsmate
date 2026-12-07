import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A tmux row is not the owner of a Claude background session that shares its folder or its name, whatever it
/// saved. That session is a found row of its own, and it attaches. Stand-ins only: nothing runs.
@MainActor
final class TmuxRowOwnsNoBackgroundSessionTests: XCTestCase {
    private var folder: URL!
    private var starts: [String: String] = [:]
    private let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub)], selfName: "hub-mac")

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tmux-owns-\(UUID().uuidString)", isDirectory: true)
        let url = folder!
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    }

    private func makeStore() -> AgentLaneStore {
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
        let store = AgentLaneStore(configuration: config, backends: [claude, tmux], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-tmux-owns-\(UUID().uuidString)")!)
        store.sessionStartProbeForTests = { [unowned self] id, launch in self.starts[id] = launch?.arguments.joined(separator: " ") ?? "-" }
        return store
    }

    private func background() -> LaneStatus {
        LaneStatus(agent: "claude", state: .waitingForInput, lane: "projects", directory: "/w/projects",
                   sessionID: "e525f429-4a0a-41ba-8e5a-50acafb19949", message: "background session",
                   event: ClaudeAgentsList.event, agentID: "e525f429")
    }

    func testABackgroundSessionInATmuxRowsFolderAndNameIsAFoundRowThatAttaches() {
        let store = makeStore()
        var row = AgentLane(id: "archmate:projects", title: "projects", directory: URL(fileURLWithPath: "/w/projects"),
                            backendID: "claude-tmux", isClosable: false, statusMatch: nil, section: "Projects")
        row.agentSessionID = "e525f429"
        store.sync(lanes: [row])
        store.received(HostSessionListing(claude: [background()]), from: "hub-mac", hosts: hosts)
        store.received(found: [.init(backendID: "bg", session: DiscoveredSession(
            kind: ClaudeBackgroundLaneBackend.kind, name: "projects", directory: "/w/projects",
            sessionID: "e525f429-4a0a-41ba-8e5a-50acafb19949", agentID: "e525f429"))])
        store.apply(presence: [LanePresence(name: "projects", directory: "/w/projects", attachedClients: 0, hasAgent: true)])
        XCTAssertNil(store.ownedSession(for: row), "a tmux row running in tmux owns no background session")
        XCTAssertEqual(store.detachedIDs.count, 1, "the session shows as a found row of its own")
        let found = store.detachedIDs.first!
        XCTAssertTrue(starts[found]?.contains("e525f429") ?? false, "and it attaches: \(starts)")
        XCTAssertNil(starts["archmate:projects"], "the tmux row attaches nothing")
    }

    func testATmuxRowTakesNoBackgroundRecordByItsNameOrFolder() {
        let backend = CommandLaneBackend.tmuxLane(
            id: "t", displayName: "T", command: "w", statusAgent: "claude",
            tmuxSessions: TmuxLaneSessions(sessionName: TmuxLaneSessions.folderSessionName()))
        let lane = AgentLane(id: "row", title: "projects", directory: URL(fileURLWithPath: "/w/projects"), backendID: "t")
        XCTAssertTrue(backend.statusMatch(for: lane).find(in: [background()])?.isBackgroundSession == true,
                      "the name alone does match; the store refuses such a record for a tmux row")
    }
}
