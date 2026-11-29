import XCTest
@testable import AgentsMate

/// With the switch off, with no registry, or with the setting off, the store makes no coordinator: no file, no ssh, no change.
@MainActor
final class StoreOpenLaneSyncGateTests: XCTestCase {
    private func store(shared: Bool, hosts: AgentHosts? = nil, defaults: UserDefaults? = nil) -> AgentLaneStore {
        let settings = shared ? SharedLaneSettings(appID: "ca.example.gate", hostsDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("no-hosts-\(UUID().uuidString)"), cacheFile: FileManager.default.temporaryDirectory.appendingPathComponent("gate-\(UUID().uuidString).json"),
                                                   transport: nil, hosts: hosts) : nil
        return AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil, sharedLanes: settings), backends: [CommandLaneBackend.shell],
                              statusFeed: nil, defaults: defaults ?? UserDefaults(suiteName: "agentsmate-gate-\(UUID().uuidString)")!)
    }
    private let registry = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"), .init(name: "laptop", role: .client, platform: "mac")], selfName: "laptop")

    override func tearDown() { OpenLaneSync.resetForTesting() }

    func testEverySwitchIsOffByDefault() {
        XCTAssertFalse(OpenLaneSync.recordingEnabled)
        XCTAssertFalse(OpenLaneSync.automaticOpeningEnabled)
        XCTAssertTrue(OpenLaneSync.automaticKinds.isEmpty)
        XCTAssertFalse(OpenLaneSync.sharedRestoreEnabled)
        XCTAssertFalse(OpenLaneSync.settingIsVisible)
        XCTAssertFalse(ClaudeLiveAttach.enabled)
        XCTAssertFalse(ClaudeLiveAttach.attachesIdleAtPrompt)
    }

    func testNothingStartsWithTheSwitchOff() {
        OpenLaneSync.recordingEnabled = false
        let s = store(shared: true, hosts: registry)
        XCTAssertFalse(s.sharesOpenLanes)
        s.startOpenLaneSync()
        XCTAssertNil(s.openLaneCoordinator)
        XCTAssertFalse(OpenLaneSync.settingIsVisible, "and the setting is hidden")
    }

    func testNothingStartsWithNoRegistryOrSharedLanes() {
        OpenLaneSync.recordingEnabled = true
        XCTAssertFalse(store(shared: false).sharesOpenLanes)
        XCTAssertFalse(store(shared: true, hosts: nil).sharesOpenLanes, "no hosts registry on this Mac")
        let noHub = AgentHosts(hosts: [.init(name: "laptop", role: .client)], selfName: "laptop")
        XCTAssertFalse(store(shared: true, hosts: noHub).sharesOpenLanes)
    }

    func testNothingSyncsRecordsOrAttachesWithNoStoredValuesAndTheSettingTurnsItOnAndOff() {
        OpenLaneSync.recordingEnabled = true            // even with the package switch on, a missing setting is off
        let suite = "agentsmate-gate-\(UUID().uuidString)"
        let s = store(shared: true, hosts: registry, defaults: UserDefaults(suiteName: suite)!)
        XCTAssertFalse(s.syncOpenLanesSetting, "a missing value is off")
        XCTAssertFalse(s.sharesOpenLanes)
        s.startOpenLaneSync()
        XCTAssertNil(s.openLaneCoordinator)
        XCTAssertNil(s.openLaneTimer, "no timer exists when it was never turned on")
        XCTAssertTrue(s.openLaneObservers.isEmpty)
        s.open("none", origin: .person)                  // no row: nothing to record either way
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: s.keys.syncOpenLanes)
        XCTAssertTrue(s.sharesOpenLanes, "on only because the person turned it on")
        defaults.set(false, forKey: s.keys.syncOpenLanes)
        XCTAssertFalse(s.sharesOpenLanes)
    }

    /// Every defaults write reaches the observer (the selected lane is written on each selection). Only a change to the
    /// setting does anything: a burst of unrelated writes causes no sync, no hub read and no change to the coordinator.
    func testABurstOfUnrelatedDefaultsWritesCausesNoSync() async {
        OpenLaneSync.recordingEnabled = true
        let suite = "agentsmate-gate-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let s = store(shared: true, hosts: registry, defaults: defaults)
        defaults.set(true, forKey: s.keys.syncOpenLanes)
        let hub = SharedHub()
        let clock = TestClock()
        let host = s
        let c = OpenLaneCoordinator(host: host, replica: OpenLaneReplica(actor: "laptop")!, probe: FakeProbe(answers: [:]), thisMac: ["laptop"],
                                    now: { clock.now }, readIO: { await hub.read() }, syncIO: hub.io(cache: MemoryCache()))
        s.openLaneCoordinator = c
        s.observeOpenLaneSetting()
        for i in 0..<200 { defaults.set(i, forKey: "unrelated-\(i % 7)") }
        for _ in 0..<5 { defaults.set("lane-\(Int.random(in: 0..<9))", forKey: s.keys.selectedLane) }
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(hub.transport.reads, 0, "no sync ran")
        XCTAssertEqual(c.status, .idle)
        XCTAssertNotNil(s.openLaneCoordinator)
        defaults.set(false, forKey: s.keys.syncOpenLanes)
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(s.openLaneCoordinator, "a real change to the setting is still acted on")
    }

    func testTheObserverIsNotInstalledWhileThePackageSwitchIsOff() {
        OpenLaneSync.recordingEnabled = false
        let s = store(shared: true, hosts: registry)
        s.observeOpenLaneSetting()
        XCTAssertNil(s.openLaneSettingObserver)
    }

    /// Starting reads the saved copy off the main thread, so no coordinator exists when the call returns; and if sharing is
    /// turned off while that read runs, none is built after it.
    func testStartingReadsTheSavedCopyOffTheMainThreadAndStaysOffIfTurnedOffMeanwhile() async {
        OpenLaneSync.recordingEnabled = true
        let suite = "agentsmate-gate-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let s = store(shared: true, hosts: registry, defaults: defaults)
        defaults.set(true, forKey: s.keys.syncOpenLanes)
        s.startOpenLaneSync()
        XCTAssertNil(s.openLaneCoordinator, "nothing is built until the saved copy has been read elsewhere")
        XCTAssertTrue(s.openLaneStarting)
        defaults.set(false, forKey: s.keys.syncOpenLanes)
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(s.openLaneStarting)
        XCTAssertNil(s.openLaneCoordinator, "turned off meanwhile: nothing was started")
        XCTAssertNil(s.openLaneTimer)
    }

    /// The live test is asked for by a launch argument and lasts for that launch: without it nothing is on, with it the three
    /// switches and the sync setting read as on, and nothing is written to the person's stored setting.
    func testTheLiveTestArgumentTurnsItOnForThatLaunchOnly() {
        OpenLaneSync.applyLaunchArguments(["/Applications/App.app/Contents/MacOS/App", "-NSDocumentRevisionsDebugMode", "YES"])
        XCTAssertFalse(OpenLaneSync.recordingEnabled); XCTAssertFalse(OpenLaneSync.liveTestMode)
        XCTAssertFalse(OpenLaneSync.automaticOpeningEnabled); XCTAssertTrue(OpenLaneSync.automaticKinds.isEmpty)

        let suite = "agentsmate-live-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        OpenLaneSync.applyLaunchArguments(["App", OpenLaneSync.liveTestArgument])
        XCTAssertTrue(OpenLaneSync.liveTestMode && OpenLaneSync.recordingEnabled && OpenLaneSync.automaticOpeningEnabled)
        XCTAssertEqual(OpenLaneSync.automaticKinds, ["tmux"])
        XCTAssertFalse(OpenLaneSync.sharedRestoreEnabled, "restore stays off")
        XCTAssertFalse(ClaudeLiveAttach.enabled, "and the Claude attach")
        let s = store(shared: true, hosts: registry, defaults: defaults)
        XCTAssertTrue(s.syncOpenLanesSetting, "the setting reads as on for this launch")
        XCTAssertTrue(s.sharesOpenLanes)
        XCTAssertNil(defaults.object(forKey: s.keys.syncOpenLanes), "and nothing was stored")

        // The next normal launch is a new process: with everything back at its default the setting is off again.
        OpenLaneSync.resetForTesting()
        XCTAssertFalse(s.syncOpenLanesSetting)
        XCTAssertFalse(s.sharesOpenLanes)
    }

    /// A live-test launch starts with nothing unsent and nothing the person opened before, and leaves nothing unsent behind.
    func testALiveTestLaunchStartsAndEndsWithNothingUnsent() {
        var r = OpenLaneReplica(actor: "laptop-aaaaaa")!
        r.recordOpen(laneKey("kept"))
        let saved = OpenLaneSnapshot(r)
        XCTAssertFalse(AgentLaneStore.startingReplica(saved: saved, install: "laptop-aaaaaa", liveTest: false)!.queue.isEmpty, "a normal launch keeps what it had")
        let live = AgentLaneStore.startingReplica(saved: saved, install: "laptop-aaaaaa", liveTest: true)!
        XCTAssertTrue(live.queue.isEmpty)
        XCTAssertTrue(live.openedByPerson.isEmpty)
        XCTAssertNil(AgentLaneStore.startingReplica(saved: saved, install: "not valid!", liveTest: true), "an install id that is not valid starts nothing")
    }

    func testAGoneLanesKeyIsNotKept() {
        let backend = CommandLaneBackend.tmuxLane(id: "t", displayName: "T", command: "claude-remote", statusAgent: nil,
                                                  tmuxSessions: TmuxLaneSessions(prefixes: ["t-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "t-")))
        let s = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil), backends: [backend],
                               statusFeed: nil, defaults: UserDefaults(suiteName: "agentsmate-prune-\(UUID().uuidString)")!)
        s.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"), .init(name: "laptop", role: .client, platform: "mac")], selfName: "laptop"))
        s.add(AgentLane(id: "x", title: "X", directory: URL(fileURLWithPath: "/w/x"), backendID: "t", isClosable: true), open: false, origin: .system)
        _ = s.openLaneRows()
        XCTAssertNotNil(s.openLaneKeyCache["x"])
        s.close("x", origin: .system)
        _ = s.openLaneRows()
        XCTAssertNil(s.openLaneKeyCache["x"])
        s.detachAll()
    }
}
