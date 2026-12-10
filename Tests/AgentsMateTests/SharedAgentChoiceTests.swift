import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A row the app lists itself, reopened as another agent, runs on that agent on every Mac. Everything is a
/// stand-in: stores use private preferences, and no ssh, tmux, Claude or Codex runs and no app state is read.
@MainActor
final class SharedAgentChoiceTests: XCTestCase {
    private func hosts(me: String) -> AgentHosts {
        AgentHosts(hosts: [.init(name: "hub-mac", role: .hub), .init(name: "laptop", role: .client)], selfName: me)
    }

    private func makeStore(me: String, defaults: UserDefaults? = nil) -> AgentLaneStore {
        let claude = CommandLaneBackend.tmuxLane(id: "cl", displayName: "Cl", command: "cl-wrapper", statusAgent: "claude")
        let codex = CommandLaneBackend.tmuxLane(id: "cx", displayName: "Cx", command: "cx-wrapper", statusAgent: "codex")
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  hostSessions: HostSessionsConfiguration(ssh: "/usr/bin/false", hosts: hosts(me: me)))
        let store = AgentLaneStore(configuration: config, backends: [claude, codex], statusFeed: nil,
                                   defaults: defaults ?? UserDefaults(suiteName: "agentsmate-agentchoice-\(UUID().uuidString)")!)
        store.sessionStartProbeForTests = { _, _ in }
        store.setAgentHostsForTesting(hosts(me: me))
        store.sync(lanes: [
            AgentLane(id: "ingest", title: "Ingest", directory: URL(fileURLWithPath: "/w/ingest"), backendID: "cx"),
            AgentLane(id: "sync", title: "Sync", directory: URL(fileURLWithPath: "/w/sync"), backendID: "cx"),
        ])
        return store
    }

    private func backend(_ store: AgentLaneStore, _ id: String) -> String? {
        store.lanes.first { $0.id == id }?.backendID
    }

    private func entry(_ entries: [SharedLaneList.Lane], _ id: String) -> SharedLaneList.Lane? {
        entries.first { $0.id == id }
    }

    func testTheHubWritesTheAgentItReopenedARowAsIntoTheList() {
        let hub = makeStore(me: "hub-mac")
        hub.reopen("ingest", as: "cl")
        let written = entry(hub.sharedLaneEntries(), "ingest")
        XCTAssertEqual(written?.overlay, true)
        XCTAssertEqual(written?.agent, "cl")
        XCTAssertNil(entry(hub.sharedLaneEntries(), "sync"), "a row never reopened gets no entry")
    }

    func testAClientRunsARowOnTheAgentTheHubReopenedItAs() {
        let client = makeStore(me: "laptop")
        let list = SharedLaneList(lanes: [.init(id: "ingest", backendID: "cx", overlay: true, agent: "cl")])
        client.applyShared(list, captured: client.sharedLaneEntries(), skipping: [])
        XCTAssertEqual(backend(client, "ingest"), "cl")
        XCTAssertEqual(backend(client, "sync"), "cx")
        XCTAssertEqual(entry(client.sharedLaneEntries(), "ingest")?.agent, "cl", "and writes back what the list holds")
    }

    func testAClientsOwnEarlierReopenGivesWayToTheList() {
        let defaults = UserDefaults(suiteName: "agentsmate-agentchoice-\(UUID().uuidString)")!
        let before = makeStore(me: "laptop", defaults: defaults)
        before.reopen("sync", as: "cl")
        XCTAssertEqual(backend(before, "sync"), "cl")
        let client = makeStore(me: "laptop", defaults: defaults)
        XCTAssertEqual(backend(client, "sync"), "cl", "kept across a relaunch, as before")
        XCTAssertNil(entry(client.sharedLaneEntries(), "sync"), "a choice from before the list carried them is never written")
        client.applyShared(SharedLaneList(), captured: client.sharedLaneEntries(), skipping: [])
        XCTAssertEqual(backend(client, "sync"), "cx", "the hub never reopened it, so it runs on the app's own agent")
    }

    func testTheHubKeepsItsChoiceWhenTheListIsWhatItWrote() {
        let hub = makeStore(me: "hub-mac")
        hub.reopen("ingest", as: "cl")
        let captured = hub.sharedLaneEntries()
        let merged = SharedLaneList.reconcile(local: captured, base: SharedLaneList(), remote: SharedLaneList(), closing: [])
        XCTAssertEqual(entry(merged.lanes, "ingest")?.agent, "cl", "the hub's choice wins over a list that has none")
        hub.applyShared(merged, captured: captured, skipping: [])
        XCTAssertEqual(backend(hub, "ingest"), "cl")
    }

    func testAReopenOnTheClientReachesTheHub() {
        let client = makeStore(me: "laptop")
        client.applyShared(SharedLaneList(), captured: client.sharedLaneEntries(), skipping: [])
        client.reopen("sync", as: "cl")
        let mine = client.sharedLaneEntries()
        XCTAssertEqual(entry(mine, "sync")?.agent, "cl")
        let merged = SharedLaneList.reconcile(local: mine, base: SharedLaneList(), remote: SharedLaneList(), closing: [])
        let hub = makeStore(me: "hub-mac")
        hub.applyShared(merged, captured: hub.sharedLaneEntries(), skipping: [])
        XCTAssertEqual(backend(hub, "sync"), "cl")
    }

    func testAReopenMadeHereDuringTheSyncIsNotUndone() {
        let hub = makeStore(me: "hub-mac")
        let captured = hub.sharedLaneEntries()
        hub.reopen("ingest", as: "cl")
        hub.applyShared(SharedLaneList(), captured: captured, skipping: [])
        XCTAssertEqual(backend(hub, "ingest"), "cl")
    }

    func testTheAgentIsReadBackFromTheFile() throws {
        let list = SharedLaneList(lanes: [.init(id: "ingest", backendID: "cx", overlay: true, agent: "cl"),
                                          .init(id: "sync", backendID: "cx", overlay: true)])
        let read = try SharedLaneList.decode(list.encoded())
        XCTAssertEqual(read.lanes.first { $0.id == "ingest" }?.agent, "cl")
        XCTAssertNil(read.lanes.first { $0.id == "sync" }?.agent)
        XCTAssertFalse(String(decoding: try list.encoded(), as: UTF8.self).contains("\"agent\" : null"),
                       "an entry with no agent is written as before")
    }
}
