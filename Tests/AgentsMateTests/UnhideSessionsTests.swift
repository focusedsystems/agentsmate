import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// Closing a row hides only the session the row itself attached, and a hidden session that later needs the person is
/// listed again. Stand-ins only: no ssh, tmux or Claude runs, and the status readings are fed in by hand.
@MainActor
final class UnhideSessionsTests: XCTestCase {
    /// Each session has its own conversation id, as real ones do.
    private func sessionID(_ short: String) -> String { "11111111-1111-4111-8111-" + String(repeating: String(short.suffix(1)), count: 12) }
    private var folder: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("unhide-\(UUID().uuidString)", isDirectory: true)
        let url = folder!
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    }

    private func hosts() -> AgentHosts {
        AgentHosts(hosts: [.init(name: "hub-mac", role: .hub), .init(name: "laptop", role: .client)], selfName: "laptop")
    }

    private func makeStore() -> AgentLaneStore {
        var claude = ClaudeBackgroundLaneBackend(id: "bg", claude: "/usr/bin/true")
        claude.agentsListCache = folder.appendingPathComponent("agents.json")
        claude.startedIDDirectory = folder.appendingPathComponent("started", isDirectory: true)
        claude.localHostNames = ["laptop"]
        claude.registryHostNames = ["laptop"]
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  hostSessions: HostSessionsConfiguration(ssh: "/usr/bin/false", hosts: hosts()))
        return AgentLaneStore(configuration: config, backends: [claude], statusFeed: nil,
                              defaults: UserDefaults(suiteName: "agentsmate-unhide-\(UUID().uuidString)")!)
    }

    private func background(_ name: String, short: String, directory: String = "/hub/docs") -> LaneStatus {
        LaneStatus(agent: "claude", state: .running, lane: name, directory: directory, sessionID: sessionID(short),
                   event: ClaudeAgentsList.event, agentID: short)
    }

    private func answer(_ store: AgentLaneStore, _ claude: [LaneStatus]) {
        store.received(HostSessionListing(claude: claude, tmux: []), from: "hub-mac", hosts: hosts())
    }

    /// What the hub's hooks wrote for one session: the state, and when.
    private func hook(short: String, _ state: LaneState, at time: Date) -> LaneStatus {
        LaneStatus(agent: "claude", state: state, lane: nil, directory: "/hub/docs", sessionID: sessionID(short),
                   event: "Notification", updatedAt: time, agentID: short)
    }

    private func status(_ store: AgentLaneStore, _ records: [LaneStatus]) {
        store.receivedStatus(HostSessionListing(records: records), from: "hub-mac")
    }

    private func titles(_ store: AgentLaneStore) -> [String] {
        store.detachedIDs.compactMap { id in store.lanes.first { $0.id == id }?.title }.sorted()
    }

    private func foundRow(_ store: AgentLaneStore, titled title: String) throws -> AgentLane {
        try XCTUnwrap(store.lanes.first { store.detachedIDs.contains($0.id) && $0.title == title })
    }

    private let hubOne = AgentLaneStore.hiddenID(host: "hub-mac", id: "aaaa1111")
    private let hubTwo = AgentLaneStore.hiddenID(host: "hub-mac", id: "bbbb2222")

    func testClosingARepoRowHidesNoSessionThatOnlySitsInItsFolder() throws {
        let store = makeStore()
        let repo = AgentLane(id: "repo", title: "Docs", directory: URL(fileURLWithPath: "/hub/docs"), backendID: "bg", isClosable: true)
        store.add(repo, open: false)
        answer(store, [background("one", short: "aaaa1111"), background("two", short: "bbbb2222")])
        store.close("repo", origin: .person)
        XCTAssertNil(store.lanes.first { $0.id == "repo" })
        XCTAssertTrue(store.hiddenSessions.isEmpty, "\(store.hiddenSessions)")
        XCTAssertEqual(titles(store), ["one", "two"], "both stay listed")
    }

    func testClosingARowHidesItsOwnSessionAndNoOther() throws {
        let store = makeStore()
        answer(store, [background("one", short: "aaaa1111"), background("two", short: "bbbb2222")])
        store.close(try foundRow(store, titled: "one").id, origin: .person)
        XCTAssertTrue(store.hiddenSessions.contains(hubOne))
        XCTAssertFalse(store.hiddenSessions.contains(hubTwo))
        XCTAssertEqual(titles(store), ["two"])
        XCTAssertNotNil(store.hiddenAt[hubOne], "the hide is timed")
    }

    func testAHiddenSessionThatTurnsNeedsYouAfterTheHideIsListedOnceAndLeavesTheList() throws {
        let store = makeStore()
        answer(store, [background("one", short: "aaaa1111")])
        store.close(try foundRow(store, titled: "one").id, origin: .person)
        status(store, [hook(short: "aaaa1111", .running, at: Date().addingTimeInterval(30))])
        XCTAssertTrue(titles(store).isEmpty, "working is not needing the person")
        status(store, [hook(short: "aaaa1111", .waitingForInput, at: Date().addingTimeInterval(60))])
        XCTAssertEqual(titles(store), ["one"])
        XCTAssertTrue(store.hiddenSessions.isEmpty, "off the hidden list")
        XCTAssertNil(store.hiddenAt[hubOne])
        status(store, [hook(short: "aaaa1111", .waitingForInput, at: Date().addingTimeInterval(90))])
        answer(store, [background("one", short: "aaaa1111")])
        XCTAssertEqual(titles(store), ["one"], "one row, not two")
    }

    func testASessionAlreadyNeedingYouWhenClosedStaysHiddenUntilANewerNeed() throws {
        let store = makeStore()
        answer(store, [background("one", short: "aaaa1111")])
        status(store, [hook(short: "aaaa1111", .waitingForInput, at: Date().addingTimeInterval(-600))])
        store.close(try foundRow(store, titled: "one").id, origin: .person)
        status(store, [hook(short: "aaaa1111", .waitingForInput, at: Date().addingTimeInterval(-600))])
        answer(store, [background("one", short: "aaaa1111")])
        XCTAssertTrue(titles(store).isEmpty, "the old need does not bring it back")
        XCTAssertTrue(store.hiddenSessions.contains(hubOne))
        status(store, [hook(short: "aaaa1111", .waitingForInput, at: Date().addingTimeInterval(600))])
        XCTAssertEqual(titles(store), ["one"])
        XCTAssertTrue(store.hiddenSessions.isEmpty)
    }

    func testAnotherSessionsNeedNeverBringsBackAHiddenOne() throws {
        let store = makeStore()
        answer(store, [background("one", short: "aaaa1111"), background("two", short: "bbbb2222")])
        store.close(try foundRow(store, titled: "one").id, origin: .person)
        status(store, [hook(short: "bbbb2222", .permissionRequested, at: Date().addingTimeInterval(60))])
        XCTAssertEqual(titles(store), ["two"])
        XCTAssertTrue(store.hiddenSessions.contains(hubOne))
    }

    func testAHiddenEntryWithNoTimeCountsAsHiddenLongAgo() throws {
        let store = makeStore()
        answer(store, [background("one", short: "aaaa1111")])
        let row = try foundRow(store, titled: "one")
        store.close(row.id, origin: .person)
        store.setHiddenForTests([hubOne, "key:" + (try XCTUnwrap(store.discovered.first?.session.key))], times: [:])
        answer(store, [background("one", short: "aaaa1111")])
        XCTAssertTrue(titles(store).isEmpty)
        status(store, [hook(short: "aaaa1111", .waitingForInput, at: Date().addingTimeInterval(-3600))])
        XCTAssertEqual(titles(store), ["one"])
    }
}
