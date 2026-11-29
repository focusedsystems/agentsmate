import XCTest
import AgentsMateStatus
import UserNotifications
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
        store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"), .init(name: "laptop", role: .client, platform: "mac")], selfName: "hub-mac"))
        UserDefaults(suiteName: suite)!.set(true, forKey: store.keys.syncOpenLanes)
        let hub = SharedHub(), clock = TestClock()
        coordinator = OpenLaneCoordinator(host: store, replica: OpenLaneReplica(actor: "laptop")!, probe: FakeProbe(answers: [:]), thisMac: ["hub-mac"],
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
        store.showFromNotification("e", origin: .system)
        store.carryOut(LaneRequest(action: .close, app: "ca.example.trust", laneID: "e"), attempt: 0, origin: .system)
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

    // MARK: Dashboard clicks and notification clicks

    private func laneWithSession() {
        var lane = AgentLane(id: "e", title: "E", directory: URL(fileURLWithPath: "/w/e"), backendID: "cb", isClosable: true)
        lane.agentSessionID = "7bd28ac9"
        store.add(lane, focus: false, open: false, origin: .system)
    }

    func testAClickMarkedRequestFromThisMacRecordsAndNothingElseDoes() {
        laneWithSession()
        let now = Date()
        func request(click: Bool, at: Date = now, machine: String? = "laptop") -> LaneRequest {
            LaneRequest(action: .show, app: "ca.example.trust", laneID: "e", at: at, click: click, machine: machine)
        }
        XCTAssertTrue(request(click: true).isPersonClick(now: now, thisMac: "laptop"))
        XCTAssertFalse(request(click: false).isPersonClick(now: now, thisMac: "laptop"), "a request nobody clicked")
        XCTAssertFalse(request(click: true, at: now.addingTimeInterval(-60)).isPersonClick(now: now, thisMac: "laptop"), "a stale one: a leftover file")
        XCTAssertFalse(request(click: true, at: now.addingTimeInterval(120)).isPersonClick(now: now, thisMac: "laptop"), "a future one")
        XCTAssertFalse(request(click: true, machine: "hub-mac").isPersonClick(now: now, thisMac: "laptop"), "written on another Mac")
        XCTAssertFalse(request(click: true, machine: nil).isPersonClick(now: now, thisMac: "laptop"), "no machine named")
        XCTAssertFalse(request(click: true).isPersonClick(now: now, thisMac: nil), "no registry here")
        // The receiving store: only the click-marked one reaches the coordinator as the person's open.
        store.carryOut(request(click: false), attempt: 0, origin: request(click: false).isPersonClick(now: now, thisMac: "laptop") ? .person : .system)
        XCTAssertTrue(coordinator.replica.queue.isEmpty)
        store.carryOut(request(click: true), attempt: 0, origin: request(click: true).isPersonClick(now: now, thisMac: "laptop") ? .person : .system)
        XCTAssertFalse(coordinator.replica.queue.isEmpty, "the dashboard click is the person's open")
    }

    func testARequestWrittenWithoutTheFieldIsNotAClick() throws {
        let json = "{\"action\":\"show\",\"app\":\"ca.example.trust\",\"lane_id\":\"e\",\"at\":\"2026-11-28T12:00:00Z\"}"
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        let request = try d.decode(LaneRequest.self, from: Data(json.utf8))
        XCTAssertFalse(request.click)
        XCTAssertFalse(request.isPersonClick(now: request.at, thisMac: "laptop"))
    }

    func testANotificationArrivingRecordsNothingAndClickingItRecords() {
        laneWithSession()
        // Posting or receiving a notification calls nothing on the store; only the system's click callback does.
        XCTAssertTrue(coordinator.replica.queue.isEmpty)
        XCTAssertTrue(AgentLaneStore.isOwnNotificationClick(identifier: "agentsmate.e", action: UNNotificationDefaultActionIdentifier))
        XCTAssertFalse(AgentLaneStore.isOwnNotificationClick(identifier: "agentsmate.e", action: UNNotificationDismissActionIdentifier), "dismissing is not opening")
        XCTAssertFalse(AgentLaneStore.isOwnNotificationClick(identifier: "someone.else", action: UNNotificationDefaultActionIdentifier), "not one this app posted")
        store.showFromNotification("e", origin: AgentLaneStore.isOwnNotificationClick(identifier: "agentsmate.e", action: UNNotificationDefaultActionIdentifier) ? .person : .system)
        XCTAssertFalse(coordinator.replica.queue.isEmpty, "the click is the person's open")
    }
}
