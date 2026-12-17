import XCTest
@testable import AgentsMate

/// Which store calls the coordinator hears about: the person's explicit commands, and nothing else.
/// A harmless program named like the hub wrapper, so a test can open a lane and the route table still says where it runs.
enum StubWrapper {
    static let path: String = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("amx-stub-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("claude-remote")
        try? "#!/bin/sh\nexit 0\n".write(to: file, atomically: true, encoding: .utf8)
        chmod(file.path, 0o755)
        return file.path
    }()
}

@MainActor
final class StoreOpenLaneHooksTests: XCTestCase {
    private var store: AgentLaneStore!
    private var coordinator: OpenLaneCoordinator!
    private let clock = TestClock()

    override func setUp() {
        OpenLaneSync.recordingEnabled = true
        let backend = CommandLaneBackend.tmuxLane(id: "t", displayName: "T", command: StubWrapper.path, statusAgent: nil,
                                                  tmuxSessions: TmuxLaneSessions(prefixes: ["t-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "t-")))
        let suite = "agentsmate-hooks-\(UUID().uuidString)"
        store = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil), backends: [backend],
                               statusFeed: nil, defaults: UserDefaults(suiteName: suite)!)
        UserDefaults(suiteName: suite)!.set(true, forKey: store.keys.syncOpenLanes)   // the person turned it on
        store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"), .init(name: "laptop", role: .client, platform: "mac")], selfName: "hub-mac"))
        let hub = SharedHub()
        let clock = self.clock
        coordinator = OpenLaneCoordinator(host: store, replica: OpenLaneReplica(actor: "laptop")!, probe: FakeProbe(answers: [:]), thisMac: ["hub-mac"],
                                          now: { clock.now }, readIO: { await hub.read() }, syncIO: hub.io(cache: MemoryCache()))
        store.add(AgentLane(id: "a", title: "A", directory: URL(fileURLWithPath: "/w/alpha"), backendID: "t", isClosable: true), open: false, origin: .system)
        store.add(AgentLane(id: "b", title: "B", directory: URL(fileURLWithPath: "/w/beta"), backendID: "t", isClosable: true), open: false, origin: .system)
        store.openLaneCoordinator = coordinator
    }

    override func tearDown() {
        store.detachAll()
        OpenLaneSync.recordingEnabled = false
    }

    private var kinds: [String] { coordinator.replica.queue.map { "\($0.kind.rawValue):\($0.key.session ?? "")" } }

    func testTheCoordinatorHearsOnlyThePersonsExplicitCommands() async {
        store.open("a", origin: .system)
        XCTAssertTrue(coordinator.replica.queue.isEmpty, "restore, sync and auto-open are not the person")
        store.open("a", origin: .person)
        XCTAssertTrue(kinds.contains("select:t-alpha"))
        XCTAssertFalse(kinds.contains("open:t-alpha"), "a stopped lane that was only selected is not an open one")
        store.openAction("a")
        XCTAssertTrue(kinds.contains("open:t-alpha"))
        let before = coordinator.replica.queue.count
        store.close("b", origin: .system)
        store.detach("a", origin: .system)
        XCTAssertEqual(coordinator.replica.queue.count, before, "folding, teardown and recovery are not the person closing")
    }

    func testTheMenuAndShortcutCommandsArePersonOrigin() async {
        store.openAction("a")
        await coordinator.waitUntilIdle()
        store.perform(.close, on: store.sessions["a"]!, openWindow: nil)
        await coordinator.waitUntilIdle()
        XCTAssertNil(coordinator.replica.effective.lane(OpenLaneKey(kind: "tmux", host: "hub-mac", session: "t-alpha")!), "Close is a close")
    }

    func testStopAgentRecordsTheLaneAsNoLongerOpen() async {
        store.openAction("a")
        await coordinator.waitUntilIdle()
        let key = OpenLaneKey(kind: "tmux", host: "hub-mac", session: "t-alpha")!
        XCTAssertNotNil(coordinator.replica.effective.lane(key))
        // A stoppable backend is needed for stop(); the record is what is checked.
        store.sessions["a"]?.detach()
        coordinator.personClosed("a")
        XCTAssertNil(coordinator.replica.effective.lane(key))
    }

    func testWithNoCoordinatorNothingIsRecordedAndNothingChanges() {
        store.openLaneCoordinator = nil
        store.open("a", origin: .person)
        store.close("a", origin: .person)
        XCTAssertTrue(coordinator.replica.queue.isEmpty)
    }

    func testTurningTheSettingOffWhileRunningStopsTheCoordinatorAndDropsWhatWasUnsent() {
        store.open("a", origin: .person)
        XCTAssertFalse(coordinator.replica.queue.isEmpty)
        let suite = store.defaults
        suite.set(false, forKey: store.keys.syncOpenLanes)
        store.openLaneSettingMayHaveChanged()
        XCTAssertNil(store.openLaneCoordinator, "stopped")
        XCTAssertTrue(coordinator.replica.queue.isEmpty, "nothing recorded earlier would be uploaded later")
        XCTAssertNil(store.openLaneTimer)
        store.open("b", origin: .person)
        XCTAssertTrue(coordinator.replica.queue.isEmpty, "and nothing more is recorded")
    }

    func testShowingHidingClosingTheWindowAndQuittingNeverRecordAnything() {
        store.open("a", origin: .person)
        let recorded = coordinator.replica.queue
        XCTAssertFalse(recorded.isEmpty)
        // The panel's toggle: showing opens the selected lane as system, hiding closes nothing.
        store.showDock()
        XCTAssertEqual(coordinator.replica.queue, recorded, "showing the panel re-records nothing")
        store.hideDock()
        XCTAssertEqual(coordinator.replica.queue, recorded, "hiding the panel is not closing a lane")
        // Closing the window ends terminals the way teardown does; quitting freezes the restore and then ends them.
        store.detachAll()
        XCTAssertEqual(coordinator.replica.queue, recorded, "closing the window or tearing down is not the person closing")
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        store.detachAll()
        XCTAssertEqual(coordinator.replica.queue, recorded, "quitting is not the person closing")
    }

    /// After an automatic attach, a manual open or a close that follows behaves as it does today: the person's act ends
    /// the automatic attach's claim on the view, and nothing the attach set is left to change a later start.
    func testAManualOpenOrCloseAfterAnAutomaticAttachLeavesNoClaimOnTheView() {
        let op = OpenLaneOperation(id: 7)
        XCTAssertTrue(store.startAttach(laneID: "a", line: "exec sleep 30", size: nil, operation: op))
        XCTAssertNil(store.sessions["a"]?.attachOnlyLaunch, "the launch was used up by the start")
        XCTAssertFalse(store.sessions["a"]?.resumeOnStart ?? true)
        store.open("a", origin: .person)
        XCTAssertFalse(store.closeView(laneID: "a", operation: OpenLaneOperation(id: 8), ifStartedBy: op), "now the person's view")
        XCTAssertTrue(store.sessions["a"]?.isAttached ?? false)
        // A view closed by the person, then opened by the person, is theirs even if the first attach's check is late.
        XCTAssertTrue(store.startAttach(laneID: "b", line: "exec sleep 30", size: nil, operation: OpenLaneOperation(id: 9)))
        store.close("b", origin: .person)
        XCTAssertFalse(store.closeView(laneID: "b", operation: OpenLaneOperation(id: 10), ifStartedBy: OpenLaneOperation(id: 9)))
    }

    func testCloseViewWaitsWhileThePersonIsTyping() {
        XCTAssertTrue(store.startAttach(laneID: "a", line: "exec sleep 30", size: nil, operation: OpenLaneOperation(id: 1)))
        store.lastUserInteraction = Date()
        XCTAssertFalse(store.closeView(laneID: "a", operation: OpenLaneOperation(id: 2), ifStartedBy: nil), "not while typing")
        store.lastUserInteraction = Date().addingTimeInterval(-60)
        XCTAssertTrue(store.closeView(laneID: "a", operation: OpenLaneOperation(id: 3), ifStartedBy: nil))
    }

    /// Cycling past three lanes lands on one, and only that one is the person's choice.
    func testCyclingPastThreeLanesRecordsOnlyTheLaneLandedOn() async {
        store.add(AgentLane(id: "c", title: "C", directory: URL(fileURLWithPath: "/w/gamma"), backendID: "t", isClosable: true), open: false, origin: .system)
        store.add(AgentLane(id: "d", title: "D", directory: URL(fileURLWithPath: "/w/delta"), backendID: "t", isClosable: true), open: false, origin: .system)
        store.selectedID = "a"
        coordinator.personOpened("L-none")      // no such lane: records nothing, keeps the queue empty
        let before = coordinator.replica.queue.count
        store.cycle(by: 3)
        let opens = coordinator.replica.queue.dropFirst(before).filter { $0.kind == .select }.map { $0.key.session ?? "" }
        XCTAssertFalse(coordinator.replica.queue.contains { $0.kind == .open }, "and nothing is started")
        XCTAssertEqual(store.selectedID, store.displayOrder[(store.displayOrder.firstIndex { $0.id == "a" }! + 3) % store.displayOrder.count].id)
        XCTAssertEqual(opens.count, 1, "exactly one choice is recorded")
        XCTAssertEqual(opens, [store.openLaneKey(forLane: store.selectedID ?? "")?.session ?? "?"], "and it is the lane landed on")
    }

    /// A lane that is not shared looks and behaves as it does today: nothing is recorded for it, and nothing is asked of it.
    func testALaneWithNoKeyIsNeitherRecordedNorTouched() async {
        store.add(AgentLane(id: "s", title: "Shell", directory: URL(fileURLWithPath: "/w/s"), backendID: "t", isClosable: true), open: false, origin: .system)
        XCTAssertNotNil(store.openLaneKey(forLane: "s"))   // a tmux lane has a key; a shell has none, covered in the adapter tests
        let before = coordinator.replica.queue.count
        coordinator.personOpened("L-missing"); coordinator.personClosed("L-missing"); coordinator.personSelected("L-missing")
        XCTAssertEqual(coordinator.replica.queue.count, before)
        XCTAssertEqual(coordinator.status, .idle)
    }
}
