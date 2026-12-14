import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// Reset Sidebar (FleetMate's Regenerate Repos Workspace): which rows close and which stay. Nothing here runs a shell,
/// tmux or an agent, and each store has its own preferences suite. All names are made up.
private struct QuietBackend: LaneBackend {
    var id = "quiet"
    var displayName = "Quiet"
    var keepsRunningWhenDetached = true
    var canStop: Bool { true }
    func stop(_ lane: AgentLane) { XCTFail("a reset never stops an agent") }
    func launch(for lane: AgentLane, shell: String) -> TerminalLaunch {
        TerminalLaunch(executable: "/usr/bin/true", arguments: [], directory: lane.path)
    }
    func statusMatch(for lane: AgentLane) -> LaneStatusMatch { .none }
}

@MainActor
final class SidebarResetTests: XCTestCase {
    private typealias Row = SidebarResetPlan.Row

    func testIdleStaleAndFreshRowsClose() {
        let plan = SidebarResetPlan.make([Row(id: "idle"), Row(id: "stale"), Row(id: "fresh")])
        XCTAssertEqual(plan.closing, ["idle", "stale", "fresh"])
        XCTAssertEqual(plan.staying, [])
    }

    func testEveryActiveRowStays() {
        let plan = SidebarResetPlan.make([
            Row(id: "working", running: true),
            Row(id: "waiting", needsYou: true),
            Row(id: "unread", unread: true),
            Row(id: "pinned", pinned: true),
            Row(id: "typing", focused: true),
            Row(id: "idle"),
        ])
        XCTAssertEqual(plan.closing, ["idle"])
        XCTAssertEqual(plan.staying, ["working", "waiting", "unread", "pinned", "typing"])
    }

    func testTheAppsOwnRowsStayAndRowsCloseCannotRemoveAreNotCounted() {
        let plan = SidebarResetPlan.make([
            Row(id: "repo", generated: true),
            Row(id: "listed", removable: false),
            Row(id: "mine"),
        ])
        XCTAssertEqual(plan.closing, ["mine"])
        XCTAssertEqual(plan.staying, ["repo", "listed"])
    }

    // MARK: The store

    private func makeStore() -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, notifies: false,
                                                  findsDetachedSessions: false, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "reset.\(UUID().uuidString)."
        return AgentLaneStore(configuration: config, backends: [QuietBackend()], statusFeed: nil,
                              defaults: UserDefaults(suiteName: "agentsmate-reset-\(UUID().uuidString)")!)
    }

    func testStoreKeepsGeneratedPinnedAndSelectedRowsAndClosesTheRestWithoutStopping() {
        let store = makeStore()
        store.sync(lanes: [AgentLane(id: "repo", title: "Repo", backendID: "quiet")])
        for id in ["pinned", "selected", "idle", "fresh"] {
            store.add(AgentLane(id: id, title: id, backendID: "quiet", isClosable: true),
                      focus: false, open: false, origin: .person)
        }
        store.setPinned("pinned", true)
        store.selectedID = "selected"

        let plan = store.sidebarResetPlan()
        XCTAssertEqual(Set(plan.closing), ["idle", "fresh"])
        XCTAssertEqual(Set(plan.staying), ["repo", "pinned", "selected"])

        store.closeResetRows(confirmed: Set(plan.closing))
        XCTAssertEqual(Set(store.lanes.map(\.id)), ["repo", "pinned", "selected"])
        store.detachAll()
    }

    func testARowThatTurnedActiveWhileAskingIsKept() {
        let store = makeStore()
        for id in ["a", "b"] {
            store.add(AgentLane(id: id, title: id, backendID: "quiet", isClosable: true),
                      focus: false, open: false, origin: .person)
        }
        store.selectedID = nil
        let plan = store.sidebarResetPlan()
        XCTAssertEqual(Set(plan.closing), ["a", "b"])

        store.setPinned("a", true)       // pinned while the sheet was up
        store.closeResetRows(confirmed: Set(plan.closing))
        XCTAssertEqual(store.lanes.map(\.id), ["a"])
        store.detachAll()
    }
}
