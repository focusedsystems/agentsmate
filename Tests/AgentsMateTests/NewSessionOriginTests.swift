import XCTest
@testable import AgentsMate

/// Each new-session path says whose act it is, and the coordinator hears only the person's. A new session started
/// by a person is recorded under its own numbered name; the automatic opens record nothing and keep the folder's name.
@MainActor
final class NewSessionOriginTests: XCTestCase {
    private var store: AgentLaneStore!
    private var coordinator: OpenLaneCoordinator!
    private let clock = TestClock()
    private var dir: URL!

    override func setUp() {
        OpenLaneSync.recordingEnabled = true
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("am-origin-\(UUID().uuidString)/depot")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let backend = CommandLaneBackend.tmuxLane(id: "t", displayName: "T", command: StubWrapper.path, statusAgent: nil, variantFlag: "-n",
                                                  tmuxSessions: TmuxLaneSessions(prefixes: ["t-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "t-")))
        let suite = "agentsmate-origin-\(UUID().uuidString)"
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, chooseFolder: { [dir] _ in dir }, liveSnapshotFile: nil,
                                                  opensActiveOnly: false, displayedExportFile: nil, mainFolder: dir)
        config.variantOccupied = nil
        store = AgentLaneStore(configuration: config, backends: [backend], statusFeed: nil, defaults: UserDefaults(suiteName: suite)!)
        UserDefaults(suiteName: suite)!.set("t", forKey: store.keys.newLaneBackend)
        UserDefaults(suiteName: suite)!.set(true, forKey: store.keys.syncOpenLanes)
        var next = 1_000_001
        store.variantNumberSource = { next += 1; return next }
        store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"), .init(name: "laptop", role: .client, platform: "mac")], selfName: "hub-mac"))
        let hub = SharedHub()
        let clock = self.clock
        coordinator = OpenLaneCoordinator(host: store, replica: OpenLaneReplica(actor: "laptop")!, probe: FakeProbe(answers: [:]), thisMac: ["hub-mac"],
                                          now: { clock.now }, readIO: { await hub.read() }, syncIO: hub.io(cache: MemoryCache()))
        store.openLaneCoordinator = coordinator
    }

    override func tearDown() {
        store.detachAll()
        OpenLaneSync.recordingEnabled = false
    }

    private var opened: [String] { coordinator.replica.queue.filter { $0.kind.rawValue == "open" }.compactMap(\.key.session) }
    private let group = LaneGroup(section: nil, lanes: [])

    func testAutomaticOpensKeepTheFoldersNameAndRecordNothing() throws {
        let first = try XCTUnwrap(store.openNewLane(in: dir, backendID: "t", focus: false, origin: .system))
        XCTAssertNil(first.lane.variant, "the folder's own name")
        XCTAssertFalse(first.lane.startsNewSession)
        XCTAssertNil(AgentLaneSession.laneEnvironment(for: first.lane)["AGENTSMATE_LANE_FRESH"])
        let backend = try XCTUnwrap(store.backend(id: "t") as? CommandLaneBackend)
        XCTAssertTrue(backend.launch(for: first.lane, shell: "/bin/zsh").arguments.joined(separator: " ").contains("'\(dir.path)'"))
        XCTAssertFalse(backend.launch(for: first.lane, shell: "/bin/zsh").arguments.joined(separator: " ").contains(" -n "))
        XCTAssertEqual(opened, [], "the coordinator hears nothing of an automatic open")
        // The empty-list open and the launch behaviour go through the same call.
        store.performLaunchBehavior(newLaneDirectory: dir)
        XCTAssertEqual(opened, [])
    }

    func testEveryPersonPathIsRecordedUnderItsOwnNumberedName() async throws {
        let a = await store.newSessionLane(in: group, focus: false, origin: .person)
        let b = await store.newLane(in: group, backendID: "t", focus: false, origin: .person)
        let c = try XCTUnwrap(store.newSessionInMainFolder(focus: false, origin: .person))
        let d = try XCTUnwrap(store.openNewLane(in: dir, backendID: "t", focus: false, separate: true, origin: .person))
        let e = try XCTUnwrap(store.duplicate(c.lane.id, focus: false, origin: .person))
        let lanes = [try XCTUnwrap(a), try XCTUnwrap(b), c, d, e].map(\.lane)
        let backend = try XCTUnwrap(store.backend(id: "t") as? CommandLaneBackend)
        var names: [String] = []
        for lane in lanes {
            let variant = try XCTUnwrap(lane.variant)
            XCTAssertGreaterThanOrEqual(Int(variant) ?? 0, 1_000_000)
            XCTAssertTrue(lane.startsNewSession)
            XCTAssertEqual(backend.sessionName(for: lane), "t-depot-\(variant)")
            names.append("t-depot-\(variant)")
        }
        XCTAssertEqual(Set(names).count, 5)
        XCTAssertEqual(Set(opened), Set(names), "each is recorded as the person's, under its own name and no other")
        XCTAssertFalse(opened.contains("t-depot"), "never the folder's name")
    }
}
