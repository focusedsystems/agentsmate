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

    func testTheSettingTurnsItOffAndIsOnByDefault() {
        OpenLaneSync.recordingEnabled = true
        let defaults = UserDefaults(suiteName: "agentsmate-gate-\(UUID().uuidString)")!
        let s = store(shared: true, hosts: registry, defaults: defaults)
        XCTAssertTrue(s.sharesOpenLanes, "on by default when a hub is configured")
        defaults.set(false, forKey: s.keys.syncOpenLanes)
        XCTAssertFalse(s.sharesOpenLanes)
    }
}
