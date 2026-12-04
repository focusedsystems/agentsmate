import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A Mac that is not the hub lists the sessions found running on the hub, from the hub's own answer to the
/// host listing, and the hub lists what it finds itself. Everything here is a stand-in: no ssh, tmux or Claude runs.
@MainActor
final class HubFoundSessionsTests: XCTestCase {
    private let sessionID = "11111111-1111-4111-8111-111111111111"
    private var folder: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("hub-found-\(UUID().uuidString)", isDirectory: true)
        let url = folder!
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    }

    private func hosts(me: String) -> AgentHosts {
        AgentHosts(hosts: [.init(name: "hub-mac", role: .hub), .init(name: "laptop", role: .client)], selfName: me)
    }

    private func makeStore(me: String = "laptop") -> AgentLaneStore {
        var claude = ClaudeBackgroundLaneBackend(id: "bg", claude: "/usr/bin/true")
        claude.agentsListCache = folder.appendingPathComponent("agents.json")
        claude.startedIDDirectory = folder.appendingPathComponent("started", isDirectory: true)
        claude.localHostNames = ["laptop"]
        claude.registryHostNames = ["laptop"]
        let tmux = CommandLaneBackend.tmuxLane(id: "t", displayName: "T", command: "wrapper", statusAgent: "claude",
                                               tmuxSessions: TmuxLaneSessions(prefixes: ["lane-"], tmux: "/usr/bin/true"))
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  hostSessions: HostSessionsConfiguration(ssh: "/usr/bin/false", hosts: hosts(me: me)))
        return AgentLaneStore(configuration: config, backends: [claude, tmux], statusFeed: nil,
                              defaults: UserDefaults(suiteName: "agentsmate-hubfound-\(UUID().uuidString)")!)
    }

    private func background(_ name: String, short: String, directory: String = "/hub/docs", ended: Bool = false) -> LaneStatus {
        LaneStatus(agent: "claude", state: ended ? .ended : .running, lane: name, directory: directory,
                   sessionID: sessionID, event: ClaudeAgentsList.event, agentID: short)
    }

    private func titles(_ store: AgentLaneStore) -> [String] {
        store.detachedIDs.compactMap { id in store.lanes.first { $0.id == id }?.title }.sorted()
    }

    private func answer(_ store: AgentLaneStore, claude: [LaneStatus] = [], tmux: [String] = [], me: String = "laptop") {
        store.received(HostSessionListing(claude: claude, tmux: tmux), from: "hub-mac", hosts: hosts(me: me))
    }

    func testAnotherMacListsWhatTheHubRuns() throws {
        let store = makeStore()
        XCTAssertTrue(store.detachedIDs.isEmpty, "nothing before the hub answers")
        answer(store, claude: [background("hub-docs", short: "aaaa1111")], tmux: ["lane-two", "unrelated"])
        XCTAssertEqual(titles(store), ["hub-docs", "lane-two"], "only what a backend counts as its own, as on the hub")
        for id in store.detachedIDs {
            XCTAssertEqual(store.lanes.first { $0.id == id }?.host, "hub-mac")
            XCTAssertEqual(store.sessions[id]?.isStarted, false)
            XCTAssertFalse(store.lanes.first { $0.id == id }?.isClosable ?? true)
        }
    }

    func testNothingIsAttachedStartedOrClaimedByListing() {
        let store = makeStore()
        answer(store, claude: [background("hub-docs", short: "aaaa1111")], tmux: ["lane-two"])
        XCTAssertFalse(store.detachedIDs.isEmpty)
        XCTAssertTrue(store.sessions.values.allSatisfy { !$0.isStarted && !$0.isAttached })
        XCTAssertTrue(store.hiddenSessions.isEmpty, "nothing is hidden or closed")
    }

    func testASessionAlreadyASavedLaneIsNotListedAgain() {
        let store = makeStore()
        var claude = AgentLane(id: "saved-claude", title: "Docs", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
        claude.agentSessionID = "aaaa1111"
        var tmux = AgentLane(id: "saved-tmux", title: "Two", directory: URL(fileURLWithPath: "/w/two"), backendID: "t")
        tmux.sessionName = "lane-two"
        store.add(claude, open: false)
        store.add(tmux, open: false)
        answer(store, claude: [background("hub-docs", short: "aaaa1111"), background("other", short: "bbbb2222")],
               tmux: ["lane-two", "lane-three"])
        XCTAssertEqual(titles(store), ["lane-three", "other"], "matched by exact id or name, and the rest still show")
    }

    func testAFolderAloneNeverHidesASession() {
        let store = makeStore()
        var saved = AgentLane(id: "saved", title: "Docs", directory: URL(fileURLWithPath: "/hub/docs"), backendID: "bg")
        saved.agentSessionID = "cccc3333"
        store.add(saved, open: false)
        answer(store, claude: [background("hub-docs", short: "aaaa1111", directory: "/hub/docs")])
        XCTAssertEqual(titles(store), ["hub-docs"], "a lane in the same folder holds another session")
    }

    func testOpeningARowAttachesExactlyThatSessionOnTheHub() throws {
        let store = makeStore()
        answer(store, claude: [background("hub-docs", short: "aaaa1111")], tmux: ["lane-two"])
        var launches: [TerminalLaunch?] = []
        for id in store.detachedIDs { store.sessions[id]?.startProbeForTests = { launches.append($0) } }
        let claudeRow = try XCTUnwrap(store.lanes.first { $0.title == "hub-docs" })
        let tmuxRow = try XCTUnwrap(store.lanes.first { $0.title == "lane-two" })
        store.open(claudeRow.id, focus: false, origin: .person)
        store.open(tmuxRow.id, focus: false, origin: .person)
        let lines = launches.compactMap { $0?.arguments.joined(separator: " ") }
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].contains("hub-mac") && lines[0].contains("attach") && lines[0].contains("aaaa1111"))
        XCTAssertTrue(lines[1].contains("hub-mac") && lines[1].contains("attach-session") && lines[1].contains("lane-two"))
        XCTAssertFalse(lines.joined().contains("--bg"), "nothing is started in its place")
    }

    func testARowTheHubNoLongerListsStartsNothing() throws {
        let store = makeStore()
        answer(store, claude: [background("hub-docs", short: "aaaa1111")])
        let row = try XCTUnwrap(store.lanes.first { $0.title == "hub-docs" })
        var launches: [TerminalLaunch?] = []
        store.sessions[row.id]?.startProbeForTests = { launches.append($0) }
        answer(store, claude: [background("hub-docs", short: "aaaa1111", ended: true)])
        store.open(row.id, focus: false, origin: .person)
        XCTAssertTrue(launches.isEmpty)
        XCTAssertNil(store.hubFoundLaunch(for: row), "the hub no longer lists it, so there is nothing exact to attach")
        XCTAssertNotEqual(store.sessions[row.id]?.isStarted, true)
    }

    func testAHubThatCannotBeReachedAddsNothingAndRemovesNothing() {
        let store = makeStore()
        store.received(nil, from: "hub-mac", hosts: hosts(me: "laptop"))
        XCTAssertTrue(store.detachedIDs.isEmpty)
        answer(store, claude: [background("hub-docs", short: "aaaa1111")], tmux: ["lane-two"])
        let before = titles(store)
        store.received(nil, from: "hub-mac", hosts: hosts(me: "laptop"))
        XCTAssertEqual(titles(store), before)
        XCTAssertEqual(before, ["hub-docs", "lane-two"])
    }

    func testClosingARowHidesItOnThisMacOnly() throws {
        let store = makeStore()
        answer(store, claude: [background("hub-docs", short: "aaaa1111")])
        let row = try XCTUnwrap(store.lanes.first { $0.title == "hub-docs" })
        store.close(row.id, origin: .person)
        XCTAssertTrue(titles(store).isEmpty)
        answer(store, claude: [background("hub-docs", short: "aaaa1111")])
        XCTAssertTrue(titles(store).isEmpty, "still hidden at the next answer")
        XCTAssertEqual(store.hiddenSessions.count, 2, "recorded here, by id and key")
    }

    func testTheHubsOwnViewIsUnchanged() {
        let store = makeStore(me: "hub-mac")
        answer(store, claude: [background("hub-docs", short: "aaaa1111")], tmux: ["lane-two"], me: "hub-mac")
        XCTAssertTrue(store.detachedIDs.isEmpty, "the hub lists what its own backends find")
        XCTAssertTrue(store.hubFound.isEmpty)
    }
}
