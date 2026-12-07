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
}
