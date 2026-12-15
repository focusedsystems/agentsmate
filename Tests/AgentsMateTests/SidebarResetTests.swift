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

    // MARK: A reset that regenerates

    /// Rows the app adds itself, closable as FleetMate's Repos rows are, with a found session or two of the person's.
    private func storeWithRepoRows() -> AgentLaneStore {
        let store = makeStore()
        for id in ["repo:a", "repo:b", "mine"] {
            store.add(AgentLane(id: id, title: id, backendID: "quiet", isClosable: true),
                      focus: false, open: false, origin: .system)
        }
        store.selectedID = nil
        return store
    }

    func testRowsTheRegenerateLoadedAreNeverClosed() {
        let store = storeWithRepoRows()
        let plan = store.sidebarResetPlan()
        XCTAssertEqual(Set(plan.closing), ["repo:a", "repo:b", "mine"])

        store.finishReset(confirmed: Set(plan.closing), regeneration: .loaded(["repo:a", "repo:b"]))
        XCTAssertEqual(Set(store.lanes.map(\.id)), ["repo:a", "repo:b"])
        XCTAssertNil(store.sidebarNote)
        store.detachAll()
    }

    func testRowsTheAppMarksAsItsOwnStayAndAreNotCountedAsClosing() {
        let store = storeWithRepoRows()
        store.isGeneratedRow = { $0.id.hasPrefix("repo:") }
        let plan = store.sidebarResetPlan()
        XCTAssertEqual(plan.closing, ["mine"])
        XCTAssertEqual(Set(plan.staying), ["repo:a", "repo:b"])
        store.detachAll()
    }

    func testAFailedRegenerateClosesNothingAndSaysWhy() {
        let store = storeWithRepoRows()
        let plan = store.sidebarResetPlan()
        store.finishReset(confirmed: Set(plan.closing), regeneration: .failed("No repositories are checked out yet."))
        XCTAssertEqual(Set(store.lanes.map(\.id)), ["repo:a", "repo:b", "mine"])
        XCTAssertEqual(store.sidebarNote?.isWarning, true)
        XCTAssertTrue(store.sidebarNote?.text.contains("No rows were closed") == true)
        store.detachAll()
    }

    func testARegenerateThatLoadedNoRowsClosesNothing() {
        let store = storeWithRepoRows()
        let plan = store.sidebarResetPlan()
        store.finishReset(confirmed: Set(plan.closing), regeneration: .loaded([]))
        XCTAssertEqual(Set(store.lanes.map(\.id)), ["repo:a", "repo:b", "mine"])
        XCTAssertEqual(store.sidebarNote?.isWarning, true)
        store.detachAll()
    }

    func testARegenerateThatSaysNothingClosesAsBefore() {
        let store = storeWithRepoRows()
        let plan = store.sidebarResetPlan()
        store.finishReset(confirmed: Set(plan.closing), regeneration: nil)
        XCTAssertEqual(store.lanes.map(\.id), [])
        store.detachAll()
    }

    // MARK: Rows the app lists, across Macs

    private func listedStore() -> AgentLaneStore {
        let store = makeStore()
        store.isAppListedRow = { $0.id.hasPrefix("repo:") }
        for id in ["repo:a", "mine"] {
            store.add(AgentLane(id: id, title: id, backendID: "quiet", isClosable: true),
                      focus: false, open: false, origin: .system)
        }
        store.selectedID = nil
        return store
    }

    func testAResetKeepsTheRowsTheAppLists() {
        let store = listedStore()
        let plan = store.sidebarResetPlan()
        XCTAssertEqual(plan.closing, ["mine"])
        XCTAssertEqual(plan.staying, ["repo:a"])
        store.detachAll()
    }

    func testAPersonsCloseOfAListedRowIsSharedAndARegenerateClearsIt() throws {
        let store = listedStore()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("reset-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let sync = SharedLaneSync(store: store, transport: LocalSharedLaneTransport(file: file), cacheFile: nil)
        store.sharedLanes = sync

        store.close("repo:a", origin: .person)
        XCTAssertNotNil(sync.pendingClosed["repo:a"], "the close goes to the other Macs")

        store.add(AgentLane(id: "repo:a", title: "repo:a", backendID: "quiet", isClosable: true),
                  focus: false, open: false, origin: .system)
        store.forgetSharedCloses(of: ["repo:a"])
        XCTAssertNil(sync.pendingClosed["repo:a"])
        XCTAssertTrue(sync.pendingReopened.contains("repo:a"), "the list's close is dropped at the next sync")
        store.sharedLanes = nil
        store.detachAll()
    }

    func testAListedRowClosedOnAnotherMacClosesHereToo() {
        let laptop = listedStore()
        let list = SharedLaneList(lanes: [], closed: [.init(id: "repo:a", at: SharedLaneList.now())])
        laptop.applyShared(list, captured: [], skipping: [])
        XCTAssertFalse(laptop.lanes.contains { $0.id == "repo:a" })
        laptop.detachAll()
    }

    func testARegenerateDropsTheListsCloseOfARowItLoadedAgain() {
        let closedAt = SharedLaneList.now()
        let remote = SharedLaneList(lanes: [], closed: [.init(id: "repo:a", at: closedAt)])
        let local = [SharedLaneList.Lane(id: "repo:a", backendID: "quiet", order: 0)]
        let kept = SharedLaneList.reconcile(local: local, base: SharedLaneList(), remote: remote, closing: [],
                                            edited: closedAt.addingTimeInterval(-60), now: closedAt,
                                            reopening: ["repo:a"])
        XCTAssertEqual(kept.lanes.map(\.id), ["repo:a"])
        XCTAssertFalse(kept.closed.contains { $0.id == "repo:a" })
        let dropped = SharedLaneList.reconcile(local: local, base: SharedLaneList(), remote: remote, closing: [],
                                               edited: closedAt.addingTimeInterval(-60), now: closedAt)
        XCTAssertEqual(dropped.lanes.map(\.id), [], "without it, the old close takes the row away again")
    }
}
