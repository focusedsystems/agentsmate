import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A row's host and the rows an app lists are decided the same way on the hub and on a client. Stand-ins only.
@MainActor
final class SameRowsOnBothMacsTests: XCTestCase {
    private var folder: URL!
    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("same-\(UUID().uuidString)", isDirectory: true)
        let url = folder!
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    }

    private func hosts(me: String) -> AgentHosts {
        AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"),
                           .init(name: "laptop", role: .client, platform: "mac")], selfName: me)
    }

    private func makeStore(me: String) -> AgentLaneStore {
        var claude = ClaudeBackgroundLaneBackend(id: "bg", claude: "/usr/bin/true")
        claude.agentsListCache = folder.appendingPathComponent("agents.json")
        claude.startedIDDirectory = folder.appendingPathComponent("started", isDirectory: true)
        claude.localHostNames = [me]
        claude.registryHostNames = ["hub-mac", "laptop"]
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  hostSessions: HostSessionsConfiguration(ssh: "/usr/bin/false", hosts: hosts(me: me)))
        let store = AgentLaneStore(configuration: config, backends: [claude], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-same-\(UUID().uuidString)")!)
        store.sessionStartProbeForTests = { _, _ in }
        return store
    }

    private func running(_ short: String, name: String = "docs") -> LaneStatus {
        LaneStatus(agent: "claude", state: .running, lane: name, directory: "/w/docs",
                   sessionID: "\(short)-1111-4111-8111-111111111111", message: "background session",
                   event: ClaudeAgentsList.event, agentID: short)
    }

    func testAHostLessLaneTheHubsBindingsTieToAHubSessionIsTheHubsOnAClient() {
        let store = makeStore(me: "laptop")
        var listing = HostSessionListing(claude: [running("aaaa1111")], bindings: ["lane-1": "aaaa1111"], bindingsKnown: true)
        listing.home = "/Users/h"
        store.received(listing, from: "hub-mac", hosts: hosts(me: "laptop"))
        let lane = AgentLane(id: "lane-1", title: "Docs", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
        store.add(lane, open: false)
        XCTAssertEqual(store.sessionHost(for: lane), "hub-mac")
    }

    func testAHostLessLaneWhoseSavedSessionRunsOnTheClientIsTheClientsOnTheHub() {
        let store = makeStore(me: "hub-mac")
        store.received(HostSessionListing(claude: []), from: "hub-mac", hosts: hosts(me: "hub-mac"))
        store.received(HostSessionListing(claude: [running("bbbb2222")]), from: "laptop", hosts: hosts(me: "hub-mac"))
        var lane = AgentLane(id: "lane-2", title: "Ares", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
        lane.agentSessionID = "bbbb2222"
        store.add(lane, open: false)
        XCTAssertEqual(store.sessionHost(for: lane), "laptop")
        XCTAssertEqual(store.liveHost(for: lane), "laptop")
    }

    func testASessionThisMacRunsStaysThisMacsEvenWhenAnotherListsTheSameId() {
        let store = makeStore(me: "hub-mac")
        store.received(HostSessionListing(claude: [running("cccc3333")]), from: "hub-mac", hosts: hosts(me: "hub-mac"))
        store.received(HostSessionListing(claude: [running("cccc3333")]), from: "laptop", hosts: hosts(me: "hub-mac"))
        var lane = AgentLane(id: "lane-3", title: "Docs", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
        lane.agentSessionID = "cccc3333"
        store.add(lane, open: false)
        XCTAssertEqual(store.sessionHost(for: lane), "hub-mac")
    }
}
