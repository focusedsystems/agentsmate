import XCTest
@testable import AgentsMate

@MainActor
final class LaneInspectorTests: XCTestCase {
    func testContextFollowsTheFrontLaneAndNamesItsFolder() throws {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, notifies: false,
                                                  findsDetachedSessions: false, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "inspector."
        let store = AgentLaneStore(configuration: config, backends: [CommandLaneBackend.shell], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-inspector-\(UUID().uuidString)")!)
        var lane = AgentLane(id: "one", title: "One", backendID: "shell")
        lane.directory = URL(fileURLWithPath: "/sample/project/.worktrees/topic")
        store.sync(lanes: [lane])
        let session = try XCTUnwrap(store.session(for: lane))
        let context = store.inspectorContext(for: session, turnEndedAt: nil)
        XCTAssertEqual(context.laneID, "one")
        XCTAssertEqual(context.folder, "/sample/project/.worktrees/topic")
        XCTAssertNil(context.turnEndedAt)
        XCTAssertEqual(context.host, .thisMac)
        store.detachAll()
    }

    private func registryStore() -> AgentLaneStore {
        var claude = ClaudeBackgroundLaneBackend(id: "bg", claude: "/usr/bin/true")
        claude.localHostNames = ["hub-mac"]
        claude.registryHostNames = ["hub-mac"]
        let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"),
                                       .init(name: "laptop", role: .client, platform: "mac"),
                                       .init(name: "win-box", role: .lane, platform: "windows")], selfName: "hub-mac")
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false,
                                                  displayedExportFile: nil)
        let store = AgentLaneStore(configuration: config, backends: [claude], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-inspector-\(UUID().uuidString)")!)
        store.setAgentHostsForTesting(hosts)
        return store
    }

    private func context(_ store: AgentLaneStore, host: String?) throws -> LaneInspectorContext {
        var lane = AgentLane(id: "lane-\(host ?? "none")", title: "Topic", backendID: "bg")
        lane.directory = URL(fileURLWithPath: "/sample/project")
        lane.host = host
        store.sync(lanes: [lane])
        return store.inspectorContext(for: try XCTUnwrap(store.session(for: lane)), turnEndedAt: nil)
    }

    func testALaneOnAnotherRegistryMacIsRemoteByItsRegistryName() throws {
        let store = registryStore()
        let remote = try context(store, host: "laptop")
        XCTAssertEqual(remote.host, .remote("laptop"))
        XCTAssertEqual(remote.hostPlatform, "mac")
        XCTAssertEqual(remote.folder, "/sample/project")
        XCTAssertEqual(try context(store, host: "hub-mac").host, .thisMac)
        let windows = try context(store, host: "win-box")
        XCTAssertEqual(windows.host, .remote("win-box"))
        XCTAssertEqual(windows.hostPlatform, "windows")
        store.detachAll()
    }

    func testAHostTheRegistryDoesNotListIsNeverReadAnywhere() throws {
        let store = registryStore()
        XCTAssertEqual(try context(store, host: "stranger").host, .unknown, "only registry names reach ssh")
        XCTAssertEqual(try context(store, host: "-oProxyCommand=x").host, .unknown)
        store.detachAll()
    }
}
