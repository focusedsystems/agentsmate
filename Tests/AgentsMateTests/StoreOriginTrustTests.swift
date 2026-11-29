import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// Paths that start from text on a screen, a notification, a file or a peer are not the person's command.
@MainActor
final class StoreOriginTrustTests: XCTestCase {
    private var store: AgentLaneStore!
    private var coordinator: OpenLaneCoordinator!
    private var syncs = true

    override func setUp() {
        OpenLaneSync.recordingEnabled = true
        var backend = ClaudeBackgroundLaneBackend(id: "cb", displayName: "Claude (Background)", claude: "/usr/bin/true")
        backend.agentsListCache = FileManager.default.temporaryDirectory.appendingPathComponent("no-list-\(UUID().uuidString).json")
        backend.discoversSessions = false
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, notifies: false, findsDetachedSessions: false,
                                                  sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "trust.\(UUID().uuidString)."
        let suite = "agentsmate-trust-\(UUID().uuidString)"
        store = AgentLaneStore(configuration: config, backends: [backend], statusFeed: nil, defaults: UserDefaults(suiteName: suite)!)
        store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub), .init(name: "laptop", role: .client)], selfName: "laptop"))
        UserDefaults(suiteName: suite)!.set(true, forKey: store.keys.syncOpenLanes)
        let hub = SharedHub(), clock = TestClock()
        coordinator = OpenLaneCoordinator(host: store, replica: OpenLaneReplica(actor: "laptop")!, probe: FakeProbe(answers: [:]), thisMac: ["laptop"],
                                          now: { clock.now }, readIO: { await hub.read() }, syncIO: hub.io(cache: MemoryCache()))
        store.openLaneCoordinator = coordinator
    }

    override func tearDown() {
        store.detachAll()
        OpenLaneSync.recordingEnabled = false
    }

    func testTheRefusalTheTerminalPrintsRecordsNothingForAnExistingRowOrANewOne() {
        var existing = AgentLane(id: "e", title: "E", directory: URL(fileURLWithPath: "/w/e"), backendID: "cb", isClosable: true)
        existing.agentSessionID = "7bd28ac9"
        store.add(existing, focus: false, open: false, origin: .system)
        store.add(AgentLane(id: "anchor", title: "A", directory: URL(fileURLWithPath: "/w/a"), backendID: "cb", isClosable: true), open: false, origin: .system)
        // Existing row: the same running session is named by text on the screen.
        store.sessions["anchor"]?.onBackgroundSessionRefusal?("7bd28ac9")
        XCTAssertTrue(coordinator.replica.queue.isEmpty, "for an existing row")
        // New row: a session no row holds.
        store.sessions["anchor"]?.onBackgroundSessionRefusal?("0a1b2c3d")
        XCTAssertGreaterThan(store.lanes.count, 2, "a row was made")
        XCTAssertTrue(coordinator.replica.queue.isEmpty, "and for a new one")
    }

    func testTheSamePathFromTheResumePickerIsThePersons() throws {
        store.add(AgentLane(id: "anchor", title: "A", directory: URL(fileURLWithPath: "/w/a"), backendID: "cb", isClosable: true), open: false, origin: .system)
        let id = store.openRunningSession("0a1b2c3d", near: "anchor", origin: .person)
        XCTAssertNotNil(id)
        XCTAssertFalse(coordinator.replica.queue.isEmpty)
    }

    func testANotificationOrADashboardRequestIsNotThePersonsCommand() {
        var lane = AgentLane(id: "e", title: "E", directory: URL(fileURLWithPath: "/w/e"), backendID: "cb", isClosable: true)
        lane.agentSessionID = "7bd28ac9"
        store.add(lane, focus: false, open: false, origin: .system)
        store.showFromNotification("e")
        store.carryOut(LaneRequest(action: .close, app: "ca.example.trust", laneID: "e"), attempt: 0)
        XCTAssertTrue(coordinator.replica.queue.isEmpty)
    }

    func testTheSettingReadsOffWhenNothingIsStoredAndEveryDefaultIsOff() {
        let fresh = UserDefaults(suiteName: "agentsmate-trust-fresh-\(UUID().uuidString)")!
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, notifies: false, findsDetachedSessions: false,
                                                  sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "fresh.\(UUID().uuidString)."
        let s = AgentLaneStore(configuration: config, backends: [], statusFeed: nil, defaults: fresh)
        XCTAssertFalse(s.syncOpenLanesSetting)
        XCTAssertFalse(s.syncsOpenLanes)
    }
}
