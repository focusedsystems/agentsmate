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
    private let registry = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub), .init(name: "laptop", role: .client)], selfName: "laptop")

    override func tearDown() { OpenLaneSync.recordingEnabled = false }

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
}
