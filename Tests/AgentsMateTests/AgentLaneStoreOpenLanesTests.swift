import XCTest
@testable import AgentsMate

/// The real store as the coordinator's host: keys, rows, an attach that takes nothing from the person, a close that
/// ends one view, and a selection that opens nothing.
@MainActor
final class AgentLaneStoreOpenLanesTests: XCTestCase {
    private var store: AgentLaneStore!

    override func setUp() {
        let backend = CommandLaneBackend.tmuxLane(id: "t", displayName: "T", command: "lane-wrapper", statusAgent: nil,
                                                  tmuxSessions: TmuxLaneSessions(prefixes: ["t-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "t-")))
        store = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil), backends: [backend, CommandLaneBackend.shell],
                               statusFeed: nil, defaults: UserDefaults(suiteName: "agentsmate-openlanes-\(UUID().uuidString)")!)
        store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub), .init(name: "laptop", role: .client)], selfName: "laptop"))
        store.add(AgentLane(id: "a", title: "A", directory: URL(fileURLWithPath: "/w/alpha"), backendID: "t", isClosable: true), open: false)
        store.add(AgentLane(id: "s", title: "Shell", directory: URL(fileURLWithPath: "/w/shell"), backendID: "shell", isClosable: true), open: false)
        store.add(AgentLane(id: "r", title: "Remote", directory: URL(fileURLWithPath: "/w/r"), backendID: "t", isClosable: true), open: false)
        store.setHost("r", to: "laptop", reattach: false)
    }

    override func tearDown() { store.detachAll() }

    func testARowHasAKeyOnlyWhenItsHostAndSessionAreKnown() {
        XCTAssertEqual(store.openLaneKey(forLane: "a"), OpenLaneKey(kind: "tmux", host: "hub-mac", session: "t-alpha"), "a lane with no host is on the hub")
        XCTAssertEqual(store.openLaneKey(forLane: "r")?.host, "laptop")
        XCTAssertNil(store.openLaneKey(forLane: "s"), "a shell has no session identity")
        XCTAssertNil(store.openLaneKey(forLane: "missing"))
        store.setAgentHostsForTesting(nil)
        XCTAssertNil(store.openLaneKey(forLane: "a"), "without a registry no host is confirmed")
    }

    func testRowsCarryTheKeyAndWhetherTheTerminalIsAttached() {
        let rows = store.openLaneRows()
        XCTAssertEqual(rows.map(\.laneID).sorted(), ["a", "r", "s"])
        XCTAssertTrue(rows.allSatisfy { !$0.isAttached })
    }

    func testAnAutomaticAttachStartsAViewAndTakesNothingFromThePerson() {
        let before = (store.selectedID, store.dockVisible)
        let op = OpenLaneOperation(id: 1)
        XCTAssertTrue(store.startAttach(laneID: "a", line: "exec sleep 30", size: nil, operation: op))
        XCTAssertTrue(store.sessions["a"]?.isAttached ?? false)
        XCTAssertEqual(store.selectedID, before.0, "the selection did not move")
        XCTAssertEqual(store.dockVisible, before.1, "no dock or window opened")
        XCTAssertFalse(store.sessions["a"]?.wantsFocus ?? true, "no focus taken")
        XCTAssertFalse(store.startAttach(laneID: "a", line: "exec sleep 30", size: nil, operation: op), "never twice")
        XCTAssertFalse(store.startAttach(laneID: "missing", line: "true", size: nil, operation: op))
    }

    func testClosingAViewEndsOnlyTheViewAndOnlyTheOneAnOperationStarted() {
        XCTAssertTrue(store.startAttach(laneID: "a", line: "exec sleep 30", size: nil, operation: OpenLaneOperation(id: 7)))
        XCTAssertFalse(store.closeView(laneID: "a", operation: OpenLaneOperation(id: 8), ifStartedBy: OpenLaneOperation(id: 99)), "not the view that attempt started")
        XCTAssertTrue(store.sessions["a"]?.isAttached ?? false)
        XCTAssertTrue(store.closeView(laneID: "a", operation: OpenLaneOperation(id: 9), ifStartedBy: OpenLaneOperation(id: 7)))
        XCTAssertFalse(store.sessions["a"]?.isAttached ?? true)
        XCTAssertTrue(store.lanes.contains { $0.id == "a" }, "the row stays")
        XCTAssertFalse(store.closeView(laneID: "a", operation: OpenLaneOperation(id: 10), ifStartedBy: nil), "nothing left to close")
    }

    func testASelectionOnlyAssignsAndTheLaneIsNotOpened() {
        XCTAssertTrue(store.selectLane("a", operation: OpenLaneOperation(id: 1)))
        XCTAssertEqual(store.selectedID, "a")
        XCTAssertFalse(store.sessions["a"]?.isStarted ?? true)
        XCTAssertFalse(store.selectLane("missing", operation: OpenLaneOperation(id: 2)))
    }

    func testTheHostGatesATypingPersonAndTheReopenSetting() {
        XCTAssertFalse(store.hasUnsentText)
        store.lastUserInteraction = Date()
        XCTAssertTrue(store.hasUnsentText)
        store.lastUserInteraction = Date().addingTimeInterval(-60)
        XCTAssertFalse(store.hasUnsentText)
        XCTAssertTrue(store.reopensLanes)
        store.defaults.set(false, forKey: store.keys.reopenLast)
        XCTAssertFalse(store.reopensLanes)
    }
}
