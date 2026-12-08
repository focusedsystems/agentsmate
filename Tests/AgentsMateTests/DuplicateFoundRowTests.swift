import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A found row for a tmux session another row of the person's attaches as well. Every name here is made up.
@MainActor
final class DuplicateFoundRowTests: XCTestCase {
    private func store() -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil)
        config.notifies = false
        let backend = CommandLaneBackend.tmuxLane(id: "t", displayName: "T", command: "w", statusAgent: "codex",
                                                  tmuxSessions: TmuxLaneSessions(sessionName: { @Sendable lane in lane.sessionName }))
        return AgentLaneStore(configuration: config, backends: [backend], statusFeed: nil,
                              defaults: UserDefaults(suiteName: "agentsmate-dup-found-\(UUID().uuidString)")!)
    }

    private func found(_ name: String, host: String? = nil) -> DetachedSessions.Found {
        .init(backendID: "t", session: DiscoveredSession(kind: TmuxLaneSessions.kind, name: name, directory: "/w/x", host: host))
    }

    private func lane(_ id: String, session name: String, host: String? = nil) -> AgentLane {
        var lane = AgentLane(id: id, title: id, directory: URL(fileURLWithPath: "/w/x"), backendID: "t")
        lane.sessionName = name
        lane.host = host
        return lane
    }

    func testAFoundRowForASessionASavedRowAttachesIsDropped() throws {
        let store = store()
        let item = found("x")
        let foundID = DetachedSessions.laneID(item)
        store.received(found: [item])
        XCTAssertTrue(store.isDetached(foundID), "nothing else holds the session, so it is listed")
        store.sessions[foundID]?.markStartedForTests()

        store.add(lane("a", session: "x"), open: false)
        store.received(found: [item])
        XCTAssertTrue(store.lanes.contains { $0.id == foundID }, "the saved row has no terminal, so the found row keeps the only one")

        store.sessions["a"]?.markStartedForTests()
        store.received(found: [item])
        XCTAssertEqual(store.lanes.map(\.id), ["a"], "one row, and so one terminal, for the session")
    }

    func testTheSameNameOnAnotherHostKeepsBothRows() throws {
        let store = store()
        let item = found("x", host: "other-mac")
        let foundID = DetachedSessions.laneID(item)
        store.received(found: [item])
        store.sessions[foundID]?.markStartedForTests()
        store.add(lane("a", session: "x"), open: false)
        store.sessions["a"]?.markStartedForTests()
        store.received(found: [item])
        XCTAssertTrue(store.lanes.contains { $0.id == foundID }, "another host's session is another session")
        XCTAssertTrue(store.lanes.contains { $0.id == "a" })
    }

    func testTheOnlyRowHoldingASessionIsNeverDropped() throws {
        let store = store()
        let item = found("x")
        let foundID = DetachedSessions.laneID(item)
        store.received(found: [item])
        store.sessions[foundID]?.markStartedForTests()
        store.received(found: [item])
        XCTAssertTrue(store.lanes.contains { $0.id == foundID })

        // Another row with another name does not count.
        store.add(lane("b", session: "y"), open: false)
        store.sessions["b"]?.markStartedForTests()
        store.received(found: [item])
        XCTAssertTrue(store.lanes.contains { $0.id == foundID })
        XCTAssertTrue(store.lanes.contains { $0.id == "b" })
    }
}
