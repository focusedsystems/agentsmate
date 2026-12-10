import SwiftUI
import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A row whose session runs keeps a running state when its own terminal ended (it yielded to a higher-priority app)
/// or never started (that app holds the session). Such a row belongs to that other app, so it is left out of the sidebar
/// and the export's rows, and stays on All Agents. A session that ended drops out. The other apps are a stand-in
/// (``AttachPeers``) and every name is made up.
@MainActor
final class YieldedRowsVisibleTests: XCTestCase {
    private var cleanup: [() -> Void] = []
    private var starts: [String: TerminalLaunch?] = [:]

    override func tearDown() {
        cleanup.forEach { $0() }
        cleanup = []
        starts = [:]
        super.tearDown()
    }

    private let tmuxBackend = CommandLaneBackend.tmuxLane(
        id: "cx", displayName: "Cx", command: "cx-wrapper", statusAgent: "codex",
        tmuxSessions: TmuxLaneSessions(sessionName: { @Sendable lane in lane.sessionName }))

    private func launched(mac: OneAttachPerMacTests.Mac) throws -> AgentLaneStore {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("yielded-\(UUID().uuidString).json")
        var content = LaneWorkspaceFile()
        content.restore = LaneWorkspace(name: "Last Session", lanes: [
            .init(directory: "/w/cx-alpha", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        try content.save(file)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yielded-status-\(UUID().uuidString)")
        let feed = LaneStatusFeed(directory: LaneStatusDirectory(url: dir))
        let suite = "agentsmate-yielded-\(UUID().uuidString)"
        var config = AgentLaneStore.Configuration(termProgram: "T")
        config.sessionFileDirectory = nil
        config.notifies = false
        config.findsDetachedSessions = false
        config.sharedLanes = nil
        config.workspaceFile = file
        config.defaultsPrefix = "yielded.\(UUID().uuidString)."
        config.attachPeers = mac.peers(own: "com.example.hub")
        let store = AgentLaneStore(configuration: config, backends: [tmuxBackend], statusFeed: feed,
                                   defaults: UserDefaults(suiteName: suite)!)
        cleanup.append {
            store.attachDeferralTimer?.invalidate()
            store.detachAll()
            UserDefaults().removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: file)
        }
        XCTAssertTrue(store.restoreAtLaunch())
        for session in store.sessions.values {
            let id = session.id
            session.startProbeForTests = { [unowned self] launch in self.starts[id] = .some(launch) }
        }
        return store
    }

    private func row(_ name: String) -> DisplayedExport.Row {
        DisplayedExport.Row(title: "area-a", laneID: "area-a", backend: "tmux", sessionName: name, state: .active, attached: true)
    }

    private func running(_ store: AgentLaneStore, _ names: [String]) {
        store.presenceAnswered = true
        store.apply(presence: names.map { LanePresence(name: $0, directory: "/w/\($0)", attachedClients: 0, hasAgent: true) })
    }

    private func admitsOpen(_ session: AgentLaneSession) -> Bool {
        LaneStatusFilter.active.admits(AgentLaneSidebar<EmptyView>.filterState(session))
    }

    /// The row the export lists for the lane, with the Open chip on as the apps ship it.
    private func exportedRow(_ store: AgentLaneStore) -> DisplayedExport.Row? {
        let export = store.displayedExport()
        XCTAssertEqual(export.filter.statuses, ["active"], "the export is the Open list")
        return export.rows.first { $0.laneID == "a" }
    }

    func testARowThatYieldedToAHigherPeerStaysInOpenAndExportsARunningState() throws {
        let mac = OneAttachPerMacTests.Mac()
        let store = try launched(mac: mac)
        var now = Date()
        store.attachClock = { now }
        running(store, ["cx-alpha"])
        store.reattachOpenLanes()
        let session = try XCTUnwrap(store.sessions["a"])
        XCTAssertTrue(session.isAttached)

        mac.launch("com.example.area", name: "Area", priority: 10, rows: [row("cx-alpha")])
        store.refreshAttachDeferrals()
        XCTAssertTrue(session.isAttached, "a momentary listing drops nothing")
        now.addTimeInterval(AgentLaneStore.yieldDebounce + 1)
        store.refreshAttachDeferrals()
        XCTAssertFalse(session.isAttached)
        // Yielding ends the terminal and gives the row a fresh session object, so read the row again.
        let yielded = try XCTUnwrap(store.sessions["a"])
        XCTAssertFalse(yielded.isAttached)
        XCTAssertEqual(yielded.openElsewhere?.appName, "Area")
        XCTAssertFalse(yielded.isAlive, "isAlive keeps its meaning: this row cannot attach it")
        XCTAssertTrue(yielded.isRunningAnywhere)
        XCTAssertTrue(yielded.isActive)
        XCTAssertTrue(admitsOpen(yielded))
        XCTAssertNil(exportedRow(store), "another app holds it, so it is not in the sidebar or the export's rows")
        XCTAssertFalse(store.sidebarLanes.contains { $0.id == "a" })
        XCTAssertTrue(store.lanes.contains { $0.id == "a" }, "it stays a lane")

        store.refreshAttachDeferrals()
        XCTAssertEqual(store.sessions["a"]?.openElsewhere?.appName, "Area", "the next pass keeps the mark")
        XCTAssertFalse(store.sessions["a"]?.isAttached ?? true, "and does not attach the session again")
    }

    func testARowDeferredAtLaunchToAnAttachedWinnerIsInOpen() throws {
        let mac = OneAttachPerMacTests.Mac()
        mac.launch("com.example.area", name: "Area", priority: 10, rows: [row("cx-alpha")])
        let store = try launched(mac: mac)
        running(store, ["cx-alpha"])
        store.reattachOpenLanes()
        let session = try XCTUnwrap(store.sessions["a"])
        XCTAssertFalse(session.isAttached)
        XCTAssertEqual(session.openElsewhere?.appName, "Area")
        XCTAssertTrue(session.isActive)
        XCTAssertTrue(admitsOpen(session))
        XCTAssertNil(exportedRow(store), "another app holds it, so it is not in the sidebar or the export's rows")
        XCTAssertFalse(store.sidebarLanes.contains { $0.id == "a" })
    }

    func testARowWhoseSessionEndedIsNotInOpen() throws {
        let mac = OneAttachPerMacTests.Mac()
        let store = try launched(mac: mac)
        let session = try XCTUnwrap(store.sessions["a"])
        session.markStartedForTests()
        session.processEnded(ofView: ObjectIdentifier(session.view))
        session.update(record: LaneStatus(agent: "codex", state: .ended, lane: "cx-alpha", directory: "/w/cx-alpha",
                                          sessionID: "s", event: "SessionEnd", updatedAt: Date().addingTimeInterval(60)))
        session.update(openElsewhere: OpenElsewhere(appName: "Area", bundleID: "com.example.area"))
        XCTAssertFalse(session.isRunningAnywhere)
        XCTAssertFalse(session.isActive)
        XCTAssertFalse(admitsOpen(session))
        XCTAssertNil(exportedRow(store), "an ended session is not in the export's rows")
    }

    func testATerminalEndedRowWithAHostListingThatHasItRunningIsInOpen() throws {
        let mac = OneAttachPerMacTests.Mac()
        let store = try launched(mac: mac)
        let session = try XCTUnwrap(store.sessions["a"])
        session.markStartedForTests()
        session.processEnded(ofView: ObjectIdentifier(session.view))
        XCTAssertFalse(session.isActive)
        XCTAssertFalse(admitsOpen(session))
        XCTAssertNil(exportedRow(store))
        let polled = LaneStatus(agent: "codex", state: .running, lane: "cx-alpha", directory: "/w/cx-alpha", sessionID: "s",
                                event: ClaudeAgentsList.event, updatedAt: Date())
        session.update(record: nil, polled: polled, remote: nil, exact: true)
        XCTAssertTrue(session.isActive)
        XCTAssertTrue(admitsOpen(session))
        XCTAssertNotNil(exportedRow(store), "listed in the export's rows")
        XCTAssertNotEqual(exportedRow(store)?.state, .stopped)
    }
}
