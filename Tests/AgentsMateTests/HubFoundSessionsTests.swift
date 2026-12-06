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

    /// Every attach a row made by itself, as the launch it was started with, in order.
    private var attaches: [(id: String, line: String)] = []

    private func probed(_ store: AgentLaneStore) {
        store.sessionStartProbeForTests = { [unowned self] id, launch in
            self.attaches.append((id, launch?.arguments.joined(separator: " ") ?? "<backend's own>"))
        }
    }

    func testAnotherMacListsWhatTheHubRunsAndAttachesIt() {
        let store = makeStore()
        probed(store)
        XCTAssertTrue(store.detachedIDs.isEmpty, "nothing before the hub answers")
        answer(store, claude: [background("hub-docs", short: "aaaa1111")], tmux: ["lane-two", "unrelated"])
        XCTAssertEqual(titles(store), ["hub-docs", "lane-two"], "only what a backend counts as its own, as on the hub")
        for id in store.detachedIDs {
            XCTAssertEqual(store.lanes.first { $0.id == id }?.host, "hub-mac")
            XCTAssertEqual(store.sessions[id]?.isStarted, true, "a running session attaches by itself")
            XCTAssertTrue(store.sessions[id]?.isActive ?? false)
            XCTAssertFalse(store.lanes.first { $0.id == id }?.isClosable ?? true)
        }
    }

    func testListingAttachesOnlyTheExactSessionAndStartsOrClaimsNothing() {
        let store = makeStore()
        probed(store)
        answer(store, claude: [background("hub-docs", short: "aaaa1111")], tmux: ["lane-two"])
        XCTAssertEqual(store.detachedIDs.count, 2)
        XCTAssertEqual(attaches.count, 2, "one attach per row, none doubled")
        XCTAssertEqual(Set(attaches.map(\.id)), store.detachedIDs, "each row attached once")
        let joined = attaches.map(\.line).joined(separator: "\n")
        XCTAssertTrue(joined.contains("aaaa1111") && joined.contains("lane-two"))
        XCTAssertFalse(joined.contains("unrelated"))
        for word in ["--bg", "new-session", "--resume", "--continue", "kill-", "respawn", "send-keys"] {
            XCTAssertFalse(joined.contains(word), word)
        }
        XCTAssertTrue(store.hiddenSessions.isEmpty, "nothing is hidden or closed")
        answer(store, claude: [background("hub-docs", short: "aaaa1111")], tmux: ["lane-two"])
        XCTAssertEqual(attaches.count, 2, "the next answer attaches nothing again")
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

    func testARowAttachesExactlyThatSessionOnTheHub() throws {
        let store = makeStore()
        probed(store)
        answer(store, claude: [background("hub-docs", short: "aaaa1111")], tmux: ["lane-two"])
        let claudeRow = try XCTUnwrap(store.lanes.first { $0.title == "hub-docs" })
        let tmuxRow = try XCTUnwrap(store.lanes.first { $0.title == "lane-two" })
        let claudeLine = try XCTUnwrap(attaches.first { $0.id == claudeRow.id }?.line)
        let tmuxLine = try XCTUnwrap(attaches.first { $0.id == tmuxRow.id }?.line)
        XCTAssertEqual(attaches.count, 2)
        XCTAssertTrue(claudeLine.contains("hub-mac") && claudeLine.contains("attach") && claudeLine.contains("aaaa1111"), claudeLine)
        XCTAssertTrue(tmuxLine.contains("hub-mac") && tmuxLine.contains("attach-session") && tmuxLine.contains("lane-two"), tmuxLine)
        XCTAssertFalse((claudeLine + tmuxLine).contains("--bg"), "nothing is started in its place")
        store.open(claudeRow.id, focus: false, origin: .person)
        store.open(tmuxRow.id, focus: false, origin: .person)
        XCTAssertEqual(attaches.count, 2, "opening an attached row attaches nothing a second time")
    }

    func testARowTheHubNoLongerListsStartsNothingMore() throws {
        let store = makeStore()
        probed(store)
        answer(store, claude: [background("hub-docs", short: "aaaa1111")])
        let row = try XCTUnwrap(store.lanes.first { $0.title == "hub-docs" })
        XCTAssertEqual(attaches.count, 1)
        answer(store, claude: [background("hub-docs", short: "aaaa1111", ended: true)])
        store.open(row.id, focus: false, origin: .person)
        XCTAssertEqual(attaches.count, 1, "nothing is started or attached in its place")
        XCTAssertNil(store.hubFoundLaunch(for: row), "the hub no longer lists it, so there is nothing exact to attach")
    }

    func testARowThatEndedBeforeItWasListedIsNeverAttached() {
        let store = makeStore()
        probed(store)
        answer(store, claude: [background("hub-docs", short: "aaaa1111", ended: true)])
        XCTAssertTrue(attaches.isEmpty)
        XCTAssertTrue(store.sessions.values.allSatisfy { !$0.isStarted })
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

    func testTheHubAttachesItsOwnFoundTmuxSessionByExactNameAndStartsNothing() throws {
        let store = makeStore(me: "hub-mac")
        probed(store)
        store.received(found: [.init(backendID: "t", session: DiscoveredSession(kind: TmuxLaneSessions.kind, name: "lane-two"))])
        let row = try XCTUnwrap(store.lanes.first { $0.title == "lane-two" })
        XCTAssertEqual(attaches.count, 1, "attached once")
        let line = try XCTUnwrap(attaches.first?.line)
        XCTAssertTrue(line.contains("attach-session") && line.contains("lane-two"), line)
        for word in ["new-session", "--bg", "--resume", "kill-", "respawn", "send-keys", "ssh"] {
            XCTAssertFalse(line.contains(word), word)
        }
        XCTAssertEqual(store.sessions[row.id]?.isStarted, true)
        store.received(found: [.init(backendID: "t", session: DiscoveredSession(kind: TmuxLaneSessions.kind, name: "lane-two"))])
        XCTAssertEqual(attaches.count, 1, "the next sweep attaches nothing again")
        store.close(row.id, origin: .person)
        XCTAssertEqual(attaches.count, 1, "closing only lets go of the row; it starts, stops and kills nothing")
    }
}
