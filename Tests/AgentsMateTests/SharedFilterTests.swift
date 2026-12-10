import XCTest
import AgentsMateStatus
@testable import AgentsMate

private func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + seconds) }

private func entry(_ on: Bool, _ seconds: TimeInterval) -> SharedLaneList.Filters.Entry { .init(on: on, updated: at(seconds)) }

final class SharedFilterListTests: XCTestCase {
    func testAFileWithoutFiltersReadsAsNothingSharedAndIsWrittenWithout() throws {
        let old = Data(#"{"version":1,"restore":true,"lanes":[],"closed":[]}"#.utf8)
        let list = try SharedLaneList.decode(old)
        XCTAssertNil(list.filters)
        let text = String(decoding: try list.encoded(), as: UTF8.self)
        XCTAssertFalse(text.contains("filters"))
    }

    func testFiltersRoundTripAndUnknownOrBadEntriesAreSkipped() throws {
        let data = Data(#"""
        {"version":1,"lanes":[],"closed":[],"filters":{"running":{"on":true,"updated":"2026-01-02T03:04:05Z"},
         "idle":{"on":"yes","updated":"2026-01-02T03:04:05Z"},"later":{"on":true,"updated":"2026-01-02T03:04:05Z"}}}
        """#.utf8)
        let list = try SharedLaneList.decode(data)
        XCTAssertEqual(list.filters?.entries.keys.sorted(), ["running"])
        let again = try SharedLaneList.decode(list.encoded())
        XCTAssertEqual(again, list)
        let notAnObject = try SharedLaneList.decode(Data(#"{"lanes":[],"filters":5}"#.utf8))
        XCTAssertNil(notAnObject.filters)
    }

    func testTheLaterChangeWinsInEitherOrder() {
        let a = SharedLaneList(filters: .init(entries: ["running": entry(true, 10), "idle": entry(false, 50)]))
        let b = SharedLaneList(filters: .init(entries: ["running": entry(false, 20), "idle": entry(true, 40)]))
        for copies in [[a, b], [b, a]] {
            let merged = SharedLaneList.merge(copies, now: at(100))
            XCTAssertEqual(merged.filters?["running"], entry(false, 20))
            XCTAssertEqual(merged.filters?["idle"], entry(false, 50))
        }
    }

    func testAChangeMadeHereIsStampedNowAndAnUnchangedSwitchKeepsItsTime() {
        let base = SharedLaneList(filters: .init(entries: ["running": entry(false, 10), "idle": entry(false, 10)]))
        let merged = SharedLaneList.reconcile(local: [], base: base, remote: base, closing: [], now: at(50),
                                              filters: ["running": true, "idle": false])
        XCTAssertEqual(merged.filters?["running"], entry(true, 50))
        XCTAssertEqual(merged.filters?["idle"], entry(false, 10))
    }

    func testAMacWithNoTimeNeverReplacesAnotherMacsSwitch() {
        let remote = SharedLaneList(filters: .init(entries: ["running": entry(true, 10)]))
        let merged = SharedLaneList.reconcile(local: [], base: SharedLaneList(), remote: remote, closing: [], now: at(50),
                                              filters: ["running": false, "idle": true])
        XCTAssertEqual(merged.filters?["running"], entry(true, 10))
        XCTAssertEqual(merged.filters?["idle"], entry(true, 50), "a switch the list has none of is offered")
    }

    func testChangesOnBothMacsTheLaterOneWins() {
        let base = SharedLaneList(filters: .init(entries: ["waiting": entry(false, 10)]))
        let remote = SharedLaneList(filters: .init(entries: ["waiting": entry(true, 60)]))
        let older = SharedLaneList.reconcile(local: [], base: base, remote: remote, closing: [], now: at(50),
                                             filters: ["waiting": false])
        XCTAssertEqual(older.filters?["waiting"], entry(true, 60))
        let newer = SharedLaneList.reconcile(local: [], base: base, remote: remote, closing: [], now: at(70),
                                             filters: ["waiting": false, "unread": false])
        XCTAssertEqual(newer.filters?["waiting"], entry(true, 60), "unchanged here, so the list's copy stands")
        let changedHere = SharedLaneList.reconcile(local: [], base: SharedLaneList(filters: .init(entries: ["waiting": entry(true, 10)])),
                                                   remote: remote, closing: [], now: at(70), filters: ["waiting": false])
        XCTAssertEqual(changedHere.filters?["waiting"], entry(false, 70))
    }

    func testNoFiltersAnywhereLeavesTheListAlone() {
        let remote = SharedLaneList()
        let merged = SharedLaneList.reconcile(local: [], base: remote, remote: remote, closing: [], now: at(50))
        XCTAssertEqual(merged, remote)
    }
}

private final class FilterHub: SharedLaneTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private(set) var writes = 0
    func read() throws -> Data? { lock.lock(); defer { lock.unlock() }; return data }
    func write(_ data: Data) throws { lock.lock(); defer { lock.unlock() }; self.data = data; writes += 1 }
    var list: SharedLaneList? { lock.lock(); defer { lock.unlock() }; return try? data.map(SharedLaneList.decode) }
    func seed(_ list: SharedLaneList) throws { try write(list.encoded()) }
}

@MainActor
final class SharedFilterStoreTests: XCTestCase {
    private func makeStore(hub: FilterHub, me: String) -> (AgentLaneStore, UserDefaults) {
        let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub), .init(name: "laptop", role: .client)], selfName: me)
        let settings = SharedLaneSettings(
            appID: "example.app",
            cacheFile: FileManager.default.temporaryDirectory.appendingPathComponent("filters-\(UUID().uuidString).json"),
            transport: hub, hosts: hosts)
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, workspaceFile: nil,
                                                  findsDetachedSessions: false, sharedLanes: settings)
        let defaults = UserDefaults(suiteName: "agentsmate-filters-\(UUID().uuidString)")!
        return (AgentLaneStore(configuration: config, backends: [], statusFeed: nil, defaults: defaults), defaults)
    }

    private func sync(_ store: AgentLaneStore) {
        let done = expectation(description: "sync")
        store.sharedLanes?.sync { done.fulfill() }
        wait(for: [done], timeout: 10)
    }

    /// The hub reads the list from its own disk, so it keeps syncing every 30 seconds while another Mac is the one in
    /// use, and a chip turned on or off there shows on the hub within that. Another Mac asks over ssh and waits longer.
    func testTheHubKeepsTheActiveCadenceWhileInactiveAndAnotherMacDoesNot() {
        let (store, _) = makeStore(hub: FilterHub(), me: "hub-mac")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lanes-\(UUID().uuidString).json")
        let onHub = SharedLaneSync(store: store, transport: LocalSharedLaneTransport(file: file), cacheFile: nil)
        XCTAssertEqual(onHub.inactiveInterval, SharedLaneSync.activeInterval)
        let elsewhere = SharedLaneSync(store: store, transport: SSHSharedLaneTransport(hub: "hub-mac", appID: "example.app"),
                                       cacheFile: nil)
        XCTAssertEqual(elsewhere.inactiveInterval, SharedLaneSync.idleInterval)
    }

    func testOneMacChangesAFilterAndTheOtherTakesIt() {
        let hub = FilterHub()
        let (desktop, desktopDefaults) = makeStore(hub: hub, me: "hub-mac")
        let (laptop, laptopDefaults) = makeStore(hub: hub, me: "laptop")
        sync(desktop)
        sync(laptop)
        let keys = laptop.keys
        laptopDefaults.set("lane-9", forKey: keys.selectedLane)
        laptopDefaults.set(3, forKey: keys.fontOffset)
        laptopDefaults.set(true, forKey: keys.filterIdle)
        sync(laptop)
        sync(desktop)
        XCTAssertTrue(desktopDefaults.bool(forKey: keys.filterIdle), "the laptop's change reached the desktop")

        desktopDefaults.set(true, forKey: keys.filterRunning)
        sync(desktop)
        sync(laptop)
        XCTAssertTrue(laptopDefaults.bool(forKey: keys.filterRunning))
        XCTAssertTrue(laptopDefaults.bool(forKey: keys.filterIdle), "a switch nobody changed again stays")
        XCTAssertEqual(laptopDefaults.string(forKey: keys.selectedLane), "lane-9", "the selection stays per Mac")
        XCTAssertEqual(laptopDefaults.integer(forKey: keys.fontOffset), 3)
        XCTAssertTrue(laptop.lanes.isEmpty)
        XCTAssertTrue(laptop.sessions.isEmpty, "nothing was opened, attached or started")
        let writes = hub.writes
        sync(laptop)
        sync(desktop)
        XCTAssertEqual(hub.writes, writes, "a sync that changes nothing writes nothing")
    }

    func testTheLaterChangeOnTwoMacsWins() throws {
        let hub = FilterHub()
        let (laptop, laptopDefaults) = makeStore(hub: hub, me: "laptop")
        let past = Date(timeIntervalSince1970: 1_000_000_000)
        try hub.seed(SharedLaneList(filters: .init(entries: ["running": .init(on: false, updated: past)])))
        sync(laptop)
        laptopDefaults.set(true, forKey: laptop.keys.filterRunning)
        sync(laptop)
        XCTAssertEqual(hub.list?.filters?["running"]?.on, true, "this Mac's change is the later one")

        let future = Date(timeIntervalSince1970: SharedLaneList.now().timeIntervalSince1970 + 3600)
        try hub.seed(SharedLaneList(filters: .init(entries: ["running": .init(on: false, updated: future)])))
        laptopDefaults.set(true, forKey: laptop.keys.filterWaiting)
        sync(laptop)
        XCTAssertFalse(laptopDefaults.bool(forKey: laptop.keys.filterRunning), "the other Mac's change was later")
        XCTAssertEqual(hub.list?.filters?["running"]?.updated, future)
    }

    func testAMacWithNoSavedTimeTakesTheListsFilterAndOldFilesStillWork() throws {
        let hub = FilterHub()
        try hub.seed(SharedLaneList(filters: .init(entries: ["pinned": entry(true, 0)])))
        let (laptop, laptopDefaults) = makeStore(hub: hub, me: "laptop")
        sync(laptop)
        XCTAssertTrue(laptopDefaults.bool(forKey: laptop.keys.filterPinned))
        XCTAssertEqual(hub.list?.filters?["pinned"], entry(true, 0))

        let oldHub = FilterHub()
        try oldHub.write(Data(#"{"version":1,"restore":true,"lanes":[],"closed":[]}"#.utf8))
        let (other, otherDefaults) = makeStore(hub: oldHub, me: "laptop")
        otherDefaults.set(true, forKey: other.keys.filterUnread)
        sync(other)
        XCTAssertTrue(otherDefaults.bool(forKey: other.keys.filterUnread), "an old file changes nothing here")
        XCTAssertEqual(oldHub.list?.filters?["unread"]?.on, true)
    }
}
