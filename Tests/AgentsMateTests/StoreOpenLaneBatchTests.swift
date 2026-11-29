import XCTest
import Combine
@testable import AgentsMate

/// How often the store publishes while a catch-up closes and selects several lanes.
@MainActor
final class StoreOpenLaneBatchTests: XCTestCase {
    func testACatchUpsClosesAndSelectionPublishAtMostOnce() {
        let backend = CommandLaneBackend.tmuxLane(id: "t", displayName: "T", command: "claude-remote", statusAgent: nil,
                                                  tmuxSessions: TmuxLaneSessions(prefixes: ["t-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "t-")))
        let store = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil), backends: [backend],
                                   statusFeed: nil, defaults: UserDefaults(suiteName: "agentsmate-batch-\(UUID().uuidString)")!)
        store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"), .init(name: "laptop", role: .client, platform: "mac")], selfName: "laptop"))
        var sends = 0
        let sub = store.objectWillChange.sink { sends += 1 }
        for n in ["a", "b", "c", "d", "e"] {
            store.add(AgentLane(id: n, title: n, directory: URL(fileURLWithPath: "/w/" + n), backendID: "t", isClosable: true), open: false, origin: .system)
        }
        sends = 0
        for n in ["a", "b", "c", "d", "e"] {
            XCTAssertTrue(store.startAttach(laneID: n, line: "exec sleep 30", size: nil, operation: OpenLaneOperation(id: 1)))
        }
        XCTAssertEqual(sends, 0, "attaching starts views and publishes nothing for the store")
        sends = 0
        var op: UInt64 = 10
        store.performBatch {
            for n in ["a", "b", "c", "d"] { op += 1; _ = store.closeView(laneID: n, operation: OpenLaneOperation(id: op), ifStartedBy: nil) }
            _ = store.selectLane("e", operation: OpenLaneOperation(id: 99))
        }
        XCTAssertLessThanOrEqual(sends, 1, "four views closed and a lane selected publish once, for the selection")
        sub.cancel()
        store.detachAll()
    }
}
