import XCTest
import AgentsMateStatus
@testable import AgentsMate

private func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + seconds) }

/// A row the person opened.
private func opened(_ id: String, order: Int, updated: TimeInterval = 10) -> SharedLaneList.Lane {
    SharedLaneList.Lane(id: id, directory: "~/work", backendID: "w", command: "lane-wrapper", variantFlag: "-n",
                        variant: "v\(id)", order: order, updated: at(updated))
}

/// An entry that only styles a row the app lists itself.
private func listed(_ id: String, order: Int, backend: String = "claude", updated: TimeInterval = 10) -> SharedLaneList.Lane {
    SharedLaneList.Lane(id: id, title: "Name \(id)", backendID: backend, overlay: true, order: order, updated: at(updated))
}

/// This Mac's entries as the store hands them to a sync: no time of their own.
private func here(_ lanes: [SharedLaneList.Lane]) -> [SharedLaneList.Lane] {
    lanes.map { lane in
        var lane = lane
        lane.updated = .distantPast
        return lane
    }
}

final class RestartKeepsSidebarListTests: XCTestCase {
    private var base: SharedLaneList {
        SharedLaneList(lanes: [opened("a", order: 0), listed("o1", order: 1), opened("b", order: 2),
                               listed("o2", order: 3), opened("c", order: 4)])
    }

    func testWhereAListedRowSitsHereIsNoMoveAndTheListIsLeftAlone() {
        let local = here([listed("o2", order: 0), opened("a", order: 1), listed("o1", order: 2),
                          opened("b", order: 3), opened("c", order: 4)])
        let merged = SharedLaneList.reconcile(local: local, base: base, remote: base, closing: [], now: at(50))
        XCTAssertEqual(merged, base)
    }

    /// Once the Mac has taken the list's order this launch, a listed row it moved is a move like any other.
    func testAfterTheFirstApplyAMovedListedRowReachesTheList() {
        let local = here([listed("o2", order: 0), opened("a", order: 1), listed("o1", order: 2),
                          opened("b", order: 3), opened("c", order: 4)])
        let merged = SharedLaneList.reconcile(local: local, base: base, remote: base, closing: [], now: at(50),
                                              listedRowsMove: true)
        XCTAssertEqual(merged.lanes.map(\.id), ["o2", "a", "o1", "b", "c"])
        XCTAssertEqual(merged.lane("o2")?.updated, at(50))
    }

    func testListedRowsInADifferentOrderOnTheOtherMacLeaveItsOrderAlone() {
        let remote = SharedLaneList(lanes: [listed("o2", order: 0), opened("a", order: 1), listed("o1", order: 2),
                                            opened("b", order: 3), opened("c", order: 4)])
        let local = here([opened("a", order: 0), opened("b", order: 1), opened("c", order: 2),
                          listed("o1", order: 3), listed("o2", order: 4)])
        let merged = SharedLaneList.reconcile(local: local, base: remote, remote: remote, closing: [], now: at(50))
        XCTAssertEqual(merged, remote)
    }

    func testAMoveOfOpenedRowsStillReachesTheListAndListedRowsKeepTheirPlaces() {
        let local = here([opened("c", order: 0), listed("o1", order: 1), opened("a", order: 2),
                          opened("b", order: 3), listed("o2", order: 4)])
        let merged = SharedLaneList.reconcile(local: local, base: base, remote: base, closing: [], now: at(50))
        XCTAssertEqual(merged.lanes.map(\.id), ["c", "o1", "a", "o2", "b"])
        XCTAssertEqual(merged.lanes.map(\.order), [0, 1, 2, 3, 4])
        XCTAssertEqual(merged.lane("c")?.updated, at(50))
        XCTAssertEqual(merged.lane("a")?.updated, at(50))
        XCTAssertEqual(merged.lane("b")?.updated, at(10), "a row that kept its neighbour is not restamped")
        XCTAssertEqual(merged.lane("o1"), base.lane("o1"))
        XCTAssertEqual(merged.lane("o2")?.updated, at(10))
    }

    func testARowNewHereAndAMoveBothReach() {
        let start = SharedLaneList(lanes: [opened("a", order: 0), opened("b", order: 1)])
        let local = here([opened("b", order: 0), opened("a", order: 1), opened("n", order: 2)])
        let merged = SharedLaneList.reconcile(local: local, base: start, remote: start, closing: [], now: at(50))
        XCTAssertEqual(merged.lanes.map(\.id), ["b", "a", "n"])
    }

    func testTheAgentAListedRowRunsWithIsNoChange() {
        let remote = SharedLaneList(lanes: [listed("o", order: 0, backend: "claude")])
        let local = here([listed("o", order: 0, backend: "codex")])
        let merged = SharedLaneList.reconcile(local: local, base: remote, remote: remote, closing: [], now: at(50))
        XCTAssertEqual(merged, remote)
    }

    func testAStyleChangeHereNeverReplacesTheAgentTheListHolds() {
        let remote = SharedLaneList(lanes: [listed("o", order: 0, backend: "claude")])
        var mine = listed("o", order: 0, backend: "codex")
        mine.pinned = true
        let merged = SharedLaneList.reconcile(local: here([mine]), base: remote, remote: remote, closing: [], now: at(50))
        XCTAssertEqual(merged.lane("o")?.backendID, "claude")
        XCTAssertEqual(merged.lane("o")?.pinned, true)
        XCTAssertEqual(merged.lane("o")?.updated, at(50))
    }

    func testARenameHereStillReachesTheListForAListedRow() {
        let remote = SharedLaneList(lanes: [listed("o", order: 0)])
        var mine = listed("o", order: 0)
        mine.title = "New name"
        let merged = SharedLaneList.reconcile(local: here([mine]), base: remote, remote: remote, closing: [], now: at(50))
        XCTAssertEqual(merged.lane("o")?.title, "New name")
        XCTAssertEqual(merged.lane("o")?.updated, at(50))
    }

    func testAListedRowThisMacNeverSyncedStillMergesAndKeepsTheListsAgent() {
        let remote = SharedLaneList(lanes: [listed("o", order: 0, backend: "claude", updated: 10)])
        var mine = listed("o", order: 0, backend: "codex")
        mine.title = "Mine"
        let merged = SharedLaneList.reconcile(local: here([mine]), base: SharedLaneList(), remote: remote, closing: [],
                                              edited: at(60), now: at(100))
        XCTAssertEqual(merged.lane("o")?.title, "Mine", "the newer edit still wins")
        XCTAssertEqual(merged.lane("o")?.backendID, "claude")
        let same = SharedLaneList.reconcile(local: here([listed("o", order: 0, backend: "codex")]), base: SharedLaneList(),
                                            remote: remote, closing: [], now: at(100))
        XCTAssertEqual(same, remote, "the same style under another agent is not a difference")
    }

    func testTheAgentOfARowThePersonOpenedIsNotContent() {
        var one = opened("a", order: 0), two = opened("a", order: 0)
        two.backendID = "other"
        XCTAssertTrue(one.sameContent(as: two), "the agent is each Mac's own, for an opened row too")
        two.title = "Other"
        XCTAssertFalse(one.sameContent(as: two))
        two.title = nil
        one.overlay = true; two.overlay = true
        XCTAssertTrue(one.sameContent(as: two))
        two.overlay = nil
        XCTAssertFalse(one.sameContent(as: two), "a listed entry and an opened row are not the same")
    }

    func testAnOpenedRowRunWithAnotherAgentHereLeavesTheListAlone() {
        var mine = base.lanes.map { $0 }
        for index in mine.indices where mine[index].overlay != true { mine[index].backendID = "x" }
        let merged = SharedLaneList.reconcile(local: here(mine), base: base, remote: base, closing: [], now: at(50))
        XCTAssertEqual(merged, base)
    }

    func testAChangeToAnOpenedRowKeepsTheListsAgentAndItsPlace() {
        var mine = base.lanes
        mine[2].backendID = "x"
        mine[2].title = "Renamed"
        let merged = SharedLaneList.reconcile(local: here(mine), base: base, remote: base, closing: [], now: at(50))
        XCTAssertEqual(merged.lanes.map(\.id), ["a", "o1", "b", "o2", "c"])
        XCTAssertEqual(merged.lane("b")?.backendID, "w")
        XCTAssertEqual(merged.lane("b")?.title, "Renamed")
        XCTAssertEqual(merged.lane("b")?.updated, at(50))
    }

    func testAChangeToARowIsNotMovedByAnotherRowsMove() {
        let start = SharedLaneList(lanes: [opened("a", order: 0), opened("b", order: 1), opened("c", order: 2),
                                           opened("d", order: 3), opened("e", order: 4)])
        var b = opened("b", order: 2)
        b.title = "Renamed"
        let local = here([opened("e", order: 0), opened("a", order: 1), b, opened("c", order: 3), opened("d", order: 4)])
        let merged = SharedLaneList.reconcile(local: local, base: start, remote: start, closing: [], now: at(50))
        XCTAssertEqual(merged.lane("b")?.title, "Renamed")
        XCTAssertEqual(merged.lanes.map(\.id), ["e", "b", "a", "c", "d"], "the move reaches the list and b keeps the place it had")
    }

    func testARowNewToTheListTakesItsOwnAgent() {
        let start = SharedLaneList(lanes: [opened("a", order: 0)])
        var fresh = opened("n", order: 1)
        fresh.backendID = "x"
        let merged = SharedLaneList.reconcile(local: here([opened("a", order: 0), fresh]), base: start, remote: start,
                                              closing: [], now: at(50))
        XCTAssertEqual(merged.lane("n")?.backendID, "x")
        XCTAssertEqual(merged.lane("a")?.backendID, "w")
    }

    func testAnOlderFileReadsAndSyncsWithoutChange() throws {
        let json = """
        {"version":1,"restore":true,"lanes":[
        {"id":"x","backendID":"w","order":0,"updated":"2027-01-15T08:00:00Z"},
        {"id":"y","backendID":"w","overlay":true,"order":1,"updated":"2027-01-15T08:00:00Z"}],"closed":[]}
        """
        let list = try SharedLaneList.decode(Data(json.utf8))
        let local = here([SharedLaneList.Lane(id: "y", backendID: "w", overlay: true, order: 0),
                          SharedLaneList.Lane(id: "x", backendID: "w", order: 1)])
        let merged = SharedLaneList.reconcile(local: local, base: list, remote: list, closing: [], now: at(50))
        XCTAssertEqual(merged, list)
    }

    func testTheFileStillCarriesTheAgentOfAListedRow() throws {
        let data = try SharedLaneList(lanes: [listed("o", order: 0, backend: "codex")]).encoded()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let lanes = try XCTUnwrap(object["lanes"] as? [[String: Any]])
        XCTAssertEqual(lanes.first?["backendID"] as? String, "codex")
        XCTAssertEqual(lanes.first?["overlay"] as? Bool, true)
    }
}

private final class RestartHub: SharedLaneTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private var count = 0

    func read() throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        return data
    }

    func write(_ data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        self.data = data
        count += 1
    }

    var list: SharedLaneList? {
        lock.lock(); defer { lock.unlock() }
        return try? data.map(SharedLaneList.decode)
    }

    var writes: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }
}

/// Two stores on one in-memory hub, each Mac with preferences and a cache of its own, so a
/// relaunch reads what the last launch left. No test here touches a real hub, a host, a tmux
/// session or an agent.
@MainActor
final class RestartKeepsSidebarStoreTests: XCTestCase {
    private struct Mac {
        let name: String
        let defaults = UserDefaults(suiteName: "agentsmate-restart-\(UUID().uuidString)")!
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("restart-cache-\(UUID().uuidString).json")
        init(_ name: String) { self.name = name }
    }

    private func backend(_ id: String) -> CommandLaneBackend {
        CommandLaneBackend.tmuxLane(id: id, displayName: id, command: "lane-wrapper", statusAgent: "claude", variantFlag: "-n",
                                    tmuxSessions: TmuxLaneSessions(prefixes: [], sessionName: TmuxLaneSessions.folderSessionName()))
    }

    private func launch(_ mac: Mac, hub: RestartHub, backends: [String] = ["w"]) -> AgentLaneStore {
        let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub), .init(name: "laptop", role: .client)], selfName: mac.name)
        let settings = SharedLaneSettings(appID: "example.app", cacheFile: mac.cache, transport: hub, hosts: hosts)
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, workspaceFile: nil,
                                                  findsDetachedSessions: false, sharedLanes: settings)
        return AgentLaneStore(configuration: config, backends: backends.map(backend), statusFeed: nil, defaults: mac.defaults)
    }

    private func sync(_ store: AgentLaneStore) {
        let done = expectation(description: "sync")
        store.sharedLanes?.sync { done.fulfill() }
        wait(for: [done], timeout: 10)
    }

    private func settle(_ stores: [AgentLaneStore], rounds: Int = 2) {
        for _ in 0..<rounds {
            for store in stores { sync(store) }
        }
    }

    private func folderLane(_ id: String) -> AgentLane {
        AgentLane(id: id, title: "Work", directory: URL(fileURLWithPath: "/tmp/restart-work-\(id)"), backendID: "w", isClosable: true)
    }

    private func appRow(_ id: String, backend: String = "w") -> AgentLane {
        AgentLane(id: id, title: "Row", directory: URL(fileURLWithPath: "/tmp/restart-app-\(id)"), backendID: backend, isClosable: false)
    }

    private func openedIDs(_ store: AgentLaneStore) -> [String] {
        store.displayOrder.filter(\.isClosable).map(\.id)
    }

    private func openedIDs(_ list: SharedLaneList?) -> [String] {
        (list?.lanes ?? []).filter { $0.overlay != true }.map(\.id)
    }

    func testARowThatArrivesAfterTheOthersTakesItsPlaceInsteadOfMovingTheListLater() {
        let hub = RestartHub()
        let m1 = launch(Mac("hub-mac"), hub: hub), m2 = launch(Mac("laptop"), hub: hub)
        m1.add(folderLane("a"), open: false)
        m1.add(folderLane("c"), open: false)
        settle([m1, m2])
        m1.add(folderLane("b"), open: false)
        m1.layout.moveLane("a", before: nil, lanes: m1.lanes)
        settle([m1])
        XCTAssertEqual(openedIDs(hub.list), ["c", "b", "a"])

        sync(m2)
        XCTAssertEqual(openedIDs(m2), ["c", "b", "a"], "the row arrives where the list has it")
        let writes = hub.writes
        settle([m2, m1])
        XCTAssertEqual(openedIDs(hub.list), ["c", "b", "a"])
        XCTAssertEqual(hub.writes, writes, "the Mac the row came to does not write its own order back")
        XCTAssertEqual(openedIDs(m1), ["c", "b", "a"])
    }

    func testMacsThatListTheSameRowsInAnotherOrderKeepOneSharedListThroughRelaunches() {
        let hub = RestartHub()
        let (one, two) = (Mac("hub-mac"), Mac("laptop"))
        var m1 = launch(one, hub: hub), m2 = launch(two, hub: hub)
        m1.sync(lanes: [appRow("f1"), appRow("f2")])
        m1.setName("f1", to: "One")
        m1.setName("f2", to: "Two")
        for id in ["a", "b", "c"] { m1.add(folderLane(id), open: false) }
        m1.layout.moveLane("c", before: "a", lanes: m1.lanes)
        settle([m1])
        m2.sync(lanes: [appRow("f2"), appRow("f1")])
        settle([m2])
        sync(m1)

        let settled = hub.list
        let writes = hub.writes
        XCTAssertEqual(openedIDs(settled), ["c", "a", "b"])
        XCTAssertEqual(openedIDs(m1), ["c", "a", "b"])
        XCTAssertEqual(openedIDs(m2), ["c", "a", "b"])
        XCTAssertEqual(m2.layout.names["f1"], "One")
        for _ in 0..<3 { settle([m1, m2], rounds: 1) }
        XCTAssertEqual(hub.list, settled, "listing the rows in another order is not a move")
        XCTAssertEqual(hub.writes, writes)

        // Both Macs quit and open again, the Mac that held the list first, the app's rows in
        // the other order than before and ready before the first sync.
        m1.sharedLanes?.flush(); m2.sharedLanes?.flush()
        m1 = launch(one, hub: hub)
        m1.sync(lanes: [appRow("f2"), appRow("f1")])
        settle([m1])
        m2 = launch(two, hub: hub)
        m2.sync(lanes: [appRow("f1"), appRow("f2")])
        settle([m2, m1])
        XCTAssertEqual(hub.list, settled)
        XCTAssertEqual(hub.writes, writes)
        XCTAssertEqual(openedIDs(m1), ["c", "a", "b"])
        XCTAssertEqual(openedIDs(m2), ["c", "a", "b"])

        // And again, the other Mac first, the app's rows arriving after the first sync.
        m1.sharedLanes?.flush(); m2.sharedLanes?.flush()
        m2 = launch(two, hub: hub)
        sync(m2)
        m2.sync(lanes: [appRow("f2"), appRow("f1")])
        m1 = launch(one, hub: hub)
        sync(m1)
        m1.sync(lanes: [appRow("f1"), appRow("f2")])
        settle([m2, m1, m2, m1], rounds: 1)
        XCTAssertEqual(hub.list, settled)
        XCTAssertEqual(hub.writes, writes)
        XCTAssertEqual(openedIDs(m1), ["c", "a", "b"])
        XCTAssertEqual(openedIDs(m2), ["c", "a", "b"])
        XCTAssertEqual(m1.layout.names["f2"], "Two")
        XCTAssertEqual(m2.layout.names["f2"], "Two")
    }

    func testMacsThatRunAListedRowWithAnotherAgentKeepOneStyleAndEachItsOwnAgent() {
        let hub = RestartHub()
        let m1 = launch(Mac("hub-mac"), hub: hub, backends: ["w", "x"])
        let m2 = launch(Mac("laptop"), hub: hub, backends: ["w", "x"])
        m1.sync(lanes: [appRow("f1", backend: "w")])
        m1.setName("f1", to: "One")
        settle([m1])
        m2.sync(lanes: [appRow("f1", backend: "x")])
        settle([m2])
        sync(m1)

        let settled = hub.list
        let writes = hub.writes
        XCTAssertEqual(settled?.lane("f1")?.backendID, "w", "the list keeps the agent it was first written with")
        XCTAssertEqual(m2.layout.names["f1"], "One")
        for _ in 0..<3 { settle([m1, m2], rounds: 1) }
        XCTAssertEqual(hub.list, settled)
        XCTAssertEqual(hub.writes, writes)

        m2.setName("f1", to: "Renamed")
        settle([m2, m1])
        XCTAssertEqual(hub.list?.lane("f1")?.title, "Renamed", "a rename still syncs")
        XCTAssertEqual(hub.list?.lane("f1")?.backendID, "w")
        XCTAssertEqual(m1.layout.names["f1"], "Renamed")
        XCTAssertEqual(m1.lanes.first { $0.id == "f1" }?.backendID, "w")
        XCTAssertEqual(m2.lanes.first { $0.id == "f1" }?.backendID, "x")
    }

    private func folderLane(_ id: String, backend: String) -> AgentLane {
        AgentLane(id: id, title: "Work", directory: URL(fileURLWithPath: "/tmp/restart-work-\(id)"), backendID: backend, isClosable: true)
    }

    func testMacsThatRunAnOpenedRowWithAnotherAgentLeaveTheListAndItsOrderAlone() {
        let hub = RestartHub()
        let m1 = launch(Mac("hub-mac"), hub: hub, backends: ["w", "x"])
        let m2 = launch(Mac("laptop"), hub: hub, backends: ["w", "x"])
        for id in ["a", "b", "c", "d"] { m1.add(folderLane(id, backend: "w"), open: false) }
        for id in ["a", "b", "c", "d"] { m2.add(folderLane(id, backend: "x"), open: false) }
        settle([m1, m2], rounds: 3)

        let settled = hub.list
        let writes = hub.writes
        XCTAssertEqual(openedIDs(settled), ["a", "b", "c", "d"])
        XCTAssertEqual(settled?.lanes.map(\.backendID), ["w", "w", "w", "w"])
        for _ in 0..<3 {
            settle([m1, m2], rounds: 1)
            settle([m2, m1], rounds: 1)
        }
        XCTAssertEqual(hub.list, settled)
        XCTAssertEqual(hub.writes, writes)
        XCTAssertEqual(m1.lanes.first { $0.id == "b" }?.backendID, "w")
        XCTAssertEqual(m2.lanes.first { $0.id == "b" }?.backendID, "x", "each Mac keeps running the row with its own agent")

        m2.setName("b", to: "Renamed")
        settle([m2, m1])
        XCTAssertEqual(hub.list?.lane("b")?.title, "Renamed")
        XCTAssertEqual(hub.list?.lane("b")?.backendID, "w")
        XCTAssertEqual(openedIDs(hub.list), ["a", "b", "c", "d"], "a change of content never moves the row")
        XCTAssertEqual(m1.layout.names["b"], "Renamed")

        m1.layout.moveLane("d", before: "a", lanes: m1.lanes)
        settle([m1, m2])
        XCTAssertEqual(openedIDs(hub.list), ["d", "a", "b", "c"], "a move by the person still syncs")
        XCTAssertEqual(openedIDs(m2), ["d", "a", "b", "c"])
        XCTAssertEqual(hub.list?.lanes.map(\.backendID), ["w", "w", "w", "w"])
    }

    func testARowFromTheListIsAddedWithTheListsAgent() {
        let hub = RestartHub()
        let m1 = launch(Mac("hub-mac"), hub: hub, backends: ["w", "x"])
        let m2 = launch(Mac("laptop"), hub: hub, backends: ["w", "x"])
        m1.add(folderLane("a", backend: "x"), open: false)
        settle([m1, m2])
        XCTAssertEqual(m2.lanes.first { $0.id == "a" }?.backendID, "x")
        XCTAssertEqual(hub.list?.lane("a")?.backendID, "x")
    }

    func testAPersonsMoveOfOpenedRowsStillReachesTheOtherMacWithListedRowsBetween() {
        let hub = RestartHub()
        let m1 = launch(Mac("hub-mac"), hub: hub), m2 = launch(Mac("laptop"), hub: hub)
        m1.sync(lanes: [appRow("f1")])
        m1.setName("f1", to: "One")
        for id in ["a", "b", "c"] { m1.add(folderLane(id), open: false) }
        settle([m1, m2])
        XCTAssertEqual(openedIDs(m2), ["a", "b", "c"])
        m1.layout.moveLane("c", before: "a", lanes: m1.lanes)
        settle([m1, m2])
        XCTAssertEqual(openedIDs(hub.list), ["c", "a", "b"])
        XCTAssertEqual(openedIDs(m2), ["c", "a", "b"])
    }
}
