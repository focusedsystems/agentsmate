import XCTest
import AgentsMateStatus
@testable import AgentsMate

private func moment(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + seconds) }

final class SharedFoundIDTests: XCTestCase {
    private let tmuxKey = ["tmux", "", "lane-two"].joined(separator: "\u{1}")

    func testTheSharedIdNamesTheMacAndTheLocalIdDropsItAgain() {
        let legacy = "agentsmate.detached:t:" + tmuxKey
        let shared = "agentsmate.detached:t:" + ["tmux", "hub-mac", "lane-two"].joined(separator: "\u{1}")
        XCTAssertEqual(SharedFoundIDs.shared(legacy, selfName: "hub-mac"), shared)
        XCTAssertEqual(SharedFoundIDs.local(shared, selfName: "hub-mac"), legacy)
        XCTAssertEqual(SharedFoundIDs.shared(shared, selfName: "laptop"), shared, "a row on another Mac already has it")
        XCTAssertEqual(SharedFoundIDs.local(shared, selfName: "laptop"), shared)
        XCTAssertTrue(SharedFoundIDs.isLegacy(legacy))
        XCTAssertFalse(SharedFoundIDs.isLegacy(shared))
    }

    func testAnyOtherIdIsLeftAlone() {
        for id in ["6F1C", "agentsmate.detached:t", "agentsmate.detached:t:no-separator", "agentsmate.detached:t:a\u{1}b"] {
            XCTAssertEqual(SharedFoundIDs.shared(id, selfName: "hub-mac"), id)
            XCTAssertEqual(SharedFoundIDs.local(id, selfName: "hub-mac"), id)
            XCTAssertFalse(SharedFoundIDs.isLegacy(id))
        }
        XCTAssertEqual(SharedFoundIDs.shared("agentsmate.detached:t:" + tmuxKey, selfName: nil), "agentsmate.detached:t:" + tmuxKey)
    }

    func testAnOldEntryStandsForTheHubsSessionUnlessTheSharedOneExistsOrWasClosed() {
        let legacy = "agentsmate.detached:t:" + tmuxKey
        let shared = SharedFoundIDs.shared(legacy, selfName: "hub-mac")
        let old = SharedLaneList.Lane(id: legacy, backendID: "t", pinned: true, overlay: true)
        var current = old
        current.id = shared

        let alone = SharedFoundIDs.localEntries([old], selfName: "laptop", hub: "hub-mac")
        XCTAssertEqual(alone.map(\.id), [shared], "read as the hub's session on another Mac")
        XCTAssertEqual(SharedFoundIDs.localEntries([old], selfName: "hub-mac", hub: "hub-mac").map(\.id), [legacy],
                       "on the hub it is the row's own id")
        XCTAssertEqual(SharedFoundIDs.localEntries([old, current], selfName: "laptop", hub: "hub-mac").map(\.id), [shared])
        XCTAssertEqual(SharedFoundIDs.localEntries([old, current], selfName: "hub-mac", hub: "hub-mac").map(\.id), [legacy])
        XCTAssertTrue(SharedFoundIDs.localEntries([old], selfName: "laptop", hub: "hub-mac", closed: [shared]).isEmpty)
        XCTAssertEqual(SharedFoundIDs.localEntries([old], selfName: "laptop", hub: nil).map(\.id), [legacy], "no hub, no guess")
        XCTAssertEqual(old.id, legacy, "the entry itself is not changed")
    }
}

final class SharedLayoutListTests: XCTestCase {
    private func sections(_ names: [String], _ seconds: TimeInterval) -> SharedLaneList.LayoutSettings.Sections {
        .init(names: names, updated: moment(seconds))
    }

    private func sort(_ value: String, _ seconds: TimeInterval) -> SharedLaneList.LayoutSettings.Sort {
        .init(value: value, updated: moment(seconds))
    }

    func testAFileWithoutLayoutReadsAsNothingSharedAndIsWrittenWithout() throws {
        let old = Data(#"{"version":1,"restore":true,"lanes":[],"closed":[]}"#.utf8)
        let list = try SharedLaneList.decode(old)
        XCTAssertNil(list.layout)
        XCTAssertFalse(String(decoding: try list.encoded(), as: UTF8.self).contains("layout"))
    }

    func testLayoutRoundTripsAndABadSettingIsSkippedAlone() throws {
        let data = Data(#"""
        {"version":1,"lanes":[],"closed":[],"layout":{"sections":{"names":["Work","Home"],"updated":"2026-01-02T03:04:05Z"},
         "sort":{"value":5,"updated":"2026-01-02T03:04:05Z"}}}
        """#.utf8)
        let list = try SharedLaneList.decode(data)
        XCTAssertEqual(list.layout?.sections?.names, ["Work", "Home"])
        XCTAssertNil(list.layout?.sort)
        XCTAssertEqual(try SharedLaneList.decode(list.encoded()), list)
        XCTAssertNil(try SharedLaneList.decode(Data(#"{"lanes":[],"layout":5}"#.utf8)).layout)
    }

    func testTheLaterChangeWinsInEitherOrderAndATieSettlesTheSame() {
        let a = SharedLaneList(layout: .init(sections: sections(["B", "A"], 10), sort: sort("recentFirst", 50)))
        let b = SharedLaneList(layout: .init(sections: sections(["A", "B"], 20), sort: sort("manual", 40)))
        for copies in [[a, b], [b, a]] {
            let merged = SharedLaneList.merge(copies, now: moment(100))
            XCTAssertEqual(merged.layout?.sections, sections(["A", "B"], 20))
            XCTAssertEqual(merged.layout?.sort, sort("recentFirst", 50))
        }
        let c = SharedLaneList(layout: .init(sections: sections(["A", "B"], 30), sort: sort("recentLast", 30)))
        let d = SharedLaneList(layout: .init(sections: sections(["B", "A"], 30), sort: sort("manual", 30)))
        XCTAssertEqual(SharedLaneList.merge([c, d], now: moment(100)).layout, SharedLaneList.merge([d, c], now: moment(100)).layout)
    }

    func testAChangeMadeHereIsStampedNowAndAnUnchangedSettingKeepsItsTime() {
        let base = SharedLaneList(layout: .init(sections: sections(["A"], 10), sort: sort("manual", 10)))
        let merged = SharedLaneList.reconcile(local: [], base: base, remote: base, closing: [], now: moment(50),
                                              layout: .init(sections: ["B", "A"], sort: "manual"))
        XCTAssertEqual(merged.layout?.sections, sections(["B", "A"], 50))
        XCTAssertEqual(merged.layout?.sort, sort("manual", 10))
    }

    func testAMacThatNeverSyncedTakesTheListsValueAndOffersOnlyWhatTheListLacks() {
        let remote = SharedLaneList(layout: .init(sections: sections(["A"], 10), sort: nil))
        let merged = SharedLaneList.reconcile(local: [], base: SharedLaneList(), remote: remote, closing: [], now: moment(50),
                                              layout: .init(sections: ["Z"], sort: "recentFirst"))
        XCTAssertEqual(merged.layout?.sections, sections(["A"], 10), "the list's value stands")
        XCTAssertEqual(merged.layout?.sort, sort("recentFirst", 50), "a setting the list has none of is offered")
        let defaults = SharedLaneList.reconcile(local: [], base: SharedLaneList(), remote: SharedLaneList(), closing: [],
                                                now: moment(50), layout: .init(sections: [], sort: "manual"))
        XCTAssertNil(defaults.layout, "a default nobody chose is not offered")
    }

    func testAnOldBuildThatDropsLayoutLosesNothingElse() throws {
        let list = SharedLaneList(lanes: [.init(id: "x", backendID: "t")], layout: .init(sections: sections(["A"], 10)))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: list.encoded()) as? [String: Any])
        object.removeValue(forKey: "layout")
        let stripped = try SharedLaneList.decode(JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(stripped.lanes.map(\.id), ["x"])
        XCTAssertNil(stripped.layout)
    }
}

private func past(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_000_000_000 + seconds) }

private final class SidebarHub: SharedLaneTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private(set) var writes = 0
    func read() throws -> Data? { lock.lock(); defer { lock.unlock() }; return data }
    func write(_ data: Data) throws { lock.lock(); defer { lock.unlock() }; self.data = data; writes += 1 }
    var list: SharedLaneList? { lock.lock(); defer { lock.unlock() }; return try? data.map(SharedLaneList.decode) }
    func seed(_ list: SharedLaneList) throws { try write(list.encoded()) }
}

/// Two stores with stand-in hubs and private preferences. No ssh, tmux, Claude or Codex runs, and no app state is read.
@MainActor
final class SidebarSameEverywhereTests: XCTestCase {
    private func hosts(me: String) -> AgentHosts {
        AgentHosts(hosts: [.init(name: "hub-mac", role: .hub), .init(name: "laptop", role: .client)], selfName: me)
    }

    private func makeStore(hub: SidebarHub, me: String) -> (AgentLaneStore, UserDefaults) {
        let registry = hosts(me: me)
        let settings = SharedLaneSettings(
            appID: "example.app",
            cacheFile: FileManager.default.temporaryDirectory.appendingPathComponent("sidebar-\(UUID().uuidString).json"),
            transport: hub, hosts: registry)
        let tmux = CommandLaneBackend.tmuxLane(id: "t", displayName: "T", command: "wrapper", statusAgent: "claude",
                                               tmuxSessions: TmuxLaneSessions(prefixes: ["lane-"], tmux: "/usr/bin/true"))
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, workspaceFile: nil,
                                                  sharedLanes: settings,
                                                  hostSessions: HostSessionsConfiguration(ssh: "/usr/bin/false", hosts: registry))
        let defaults = UserDefaults(suiteName: "agentsmate-sidebar-\(UUID().uuidString)")!
        let store = AgentLaneStore(configuration: config, backends: [tmux], statusFeed: nil, defaults: defaults)
        store.sessionStartProbeForTests = { [unowned self, unowned store] _, launch in
            self.launched[ObjectIdentifier(store), default: []].append(launch?.arguments.joined(separator: " ") ?? "<backend's own>")
        }
        return (store, defaults)
    }

    private func sync(_ store: AgentLaneStore) {
        let done = expectation(description: "sync")
        store.sharedLanes?.sync { done.fulfill() }
        wait(for: [done], timeout: 10)
    }

    /// The hub lists its own session; any other Mac lists it from the hub's answer. Both are stood in here.
    private func listSession(_ store: AgentLaneStore, me: String, name: String = "lane-two") {
        if me == "hub-mac" {
            store.received(found: [.init(backendID: "t", session: DiscoveredSession(kind: TmuxLaneSessions.kind, name: name))])
        } else {
            store.received(HostSessionListing(claude: [], tmux: [name]), from: "hub-mac", hosts: hosts(me: me))
        }
    }

    private func row(_ store: AgentLaneStore) throws -> AgentLane.ID {
        XCTAssertEqual(store.detachedIDs.count, 1)
        return try XCTUnwrap(store.detachedIDs.first)
    }

    /// Every attach a store made by itself, as the launch it was started with.
    private var launched: [ObjectIdentifier: [String]] = [:]

    /// A listed session attaches by itself, by its exact name and nothing else: nothing is started, resumed, created or claimed.
    private func nothingStarted(_ store: AgentLaneStore, file: StaticString = #filePath, line: UInt = #line) {
        let lines = launched[ObjectIdentifier(store)] ?? []
        XCTAssertTrue(lines.allSatisfy { $0.contains("attach-session") && $0.contains("lane-two") }, "\(lines)", file: file, line: line)
        for word in ["new-session", "--bg", "--resume", "--continue", "kill-", "respawn", "send-keys"] {
            XCTAssertFalse(lines.joined().contains(word), word, file: file, line: line)
        }
        XCTAssertLessThanOrEqual(lines.count, 2, "a row is attached once, and again only after it was shown again", file: file, line: line)
    }

    func testAHubFoundRowStyledOnOneMacIsStyledOnTheOtherBothWays() throws {
        let hub = SidebarHub()
        let (desktop, _) = makeStore(hub: hub, me: "hub-mac")
        let (laptop, _) = makeStore(hub: hub, me: "laptop")
        listSession(desktop, me: "hub-mac")
        listSession(laptop, me: "laptop")
        let onDesktop = try row(desktop), onLaptop = try row(laptop)
        XCTAssertNotEqual(onDesktop, onLaptop, "the hub still holds the row under the id it always had")
        XCTAssertEqual(SharedFoundIDs.shared(onDesktop, selfName: "hub-mac"), onLaptop)

        desktop.setIcon(nil, tint: "#AA5500", for: onDesktop)
        desktop.layout.setPinned(onDesktop, true)
        sync(desktop)
        XCTAssertEqual(hub.list?.lanes.map(\.id), [onLaptop], "one entry, under the one id")
        XCTAssertEqual(hub.list?.lanes.first?.overlay, true)
        sync(laptop)
        XCTAssertNotNil(laptop.layout.tints[onLaptop])
        XCTAssertEqual(laptop.layout.tints[onLaptop], desktop.layout.tints[onDesktop])
        XCTAssertTrue(laptop.layout.pinned.contains(onLaptop))

        laptop.layout.setPinned(onLaptop, false)
        laptop.layout.move(onLaptop, to: "Work")
        sync(laptop)
        listSession(desktop, me: "hub-mac")
        sync(desktop)
        XCTAssertFalse(desktop.layout.pinned.contains(onDesktop), "the laptop's change reached the hub's row")
        XCTAssertEqual(desktop.layout.assignments[onDesktop], "Work")
        XCTAssertEqual(desktop.lanes.count, 1)
        XCTAssertEqual(laptop.lanes.count, 1)
        nothingStarted(desktop)
        nothingStarted(laptop)
    }

    func testStylesAndEntriesSavedUnderTheOldIdStillApplyAndNothingIsRewritten() throws {
        let hub = SidebarHub()
        let (desktop, desktopDefaults) = makeStore(hub: hub, me: "hub-mac")
        let (laptop, _) = makeStore(hub: hub, me: "laptop")
        listSession(desktop, me: "hub-mac")
        listSession(laptop, me: "laptop")
        let onDesktop = try row(desktop), onLaptop = try row(laptop)
        let hidden = ["id:aaaa1111", "key:something"]
        desktopDefaults.set(hidden, forKey: desktop.keys.hiddenSessions)

        // An older build wrote this entry under the id the hub's row has.
        let old = SharedLaneList.Lane(id: onDesktop, backendID: "t", pinned: true, overlay: true, updated: past(0))
        try hub.seed(SharedLaneList(lanes: [old]))
        sync(desktop)
        XCTAssertTrue(desktop.layout.pinned.contains(onDesktop), "the hub's own row takes the entry under its own id")
        sync(laptop)
        XCTAssertTrue(laptop.layout.pinned.contains(onLaptop), "another Mac reads it as the hub's session")
        XCTAssertEqual(desktop.layout.pinned, [onDesktop], "nothing was saved under a new id on the hub")
        XCTAssertTrue(laptop.layout.pinned.subtracting([onLaptop]).isEmpty)
        XCTAssertEqual(desktopDefaults.stringArray(forKey: desktop.keys.hiddenSessions), hidden, "saved hidden entries are untouched")
        let kept = hub.list?.lanes.contains(where: { $0.id == onDesktop && $0.pinned == true })
        XCTAssertEqual(kept, true, "the old entry is left as it was")
        nothingStarted(laptop)
    }

    func testTheSharedEntryBeatsAnOldOneForTheSameSession() throws {
        let hub = SidebarHub()
        let (laptop, _) = makeStore(hub: hub, me: "laptop")
        listSession(laptop, me: "laptop")
        let onLaptop = try row(laptop)
        let onHub = SharedFoundIDs.local(onLaptop, selfName: "hub-mac")
        let old = SharedLaneList.Lane(id: onHub, backendID: "t", pinned: true, overlay: true, updated: past(0))
        let current = SharedLaneList.Lane(id: onLaptop, backendID: "t", pinned: nil, overlay: true, updated: past(10))
        try hub.seed(SharedLaneList(lanes: [old, current]))
        sync(laptop)
        XCTAssertFalse(laptop.layout.pinned.contains(onLaptop), "the old entry does not undo a newer, unpinned one")
    }

    func testSectionOrderAndSortSyncBothWaysAndFoldedSectionsStayPerMac() throws {
        let hub = SidebarHub()
        let (desktop, _) = makeStore(hub: hub, me: "hub-mac")
        let (laptop, _) = makeStore(hub: hub, me: "laptop")
        try hub.seed(SharedLaneList(layout: .init(sections: .init(names: ["Beta", "Alpha"], updated: past(0)),
                                                  sort: .init(value: "recentFirst", updated: past(0)))))
        laptop.layout.sections = ["Zed"]
        laptop.layout.collapsed = ["Alpha"]
        sync(laptop)
        XCTAssertEqual(laptop.layout.sections, ["Beta", "Alpha"], "a Mac that never synced takes the list's order")
        XCTAssertEqual(laptop.layout.sort, .recentFirst)
        XCTAssertEqual(laptop.layout.collapsed, ["Alpha"], "folded sections are this Mac's own")
        sync(desktop)
        XCTAssertEqual(desktop.layout.sections, ["Beta", "Alpha"])
        XCTAssertEqual(desktop.layout.sort, .recentFirst)
        XCTAssertTrue(desktop.layout.collapsed.isEmpty)

        laptop.layout.sections = ["Alpha", "Beta"]
        laptop.layout.sort = .manual
        sync(laptop)
        XCTAssertEqual(hub.list?.layout?.sections?.names, ["Alpha", "Beta"])
        sync(desktop)
        XCTAssertEqual(desktop.layout.sections, ["Alpha", "Beta"])
        XCTAssertEqual(desktop.layout.sort, .manual)

        desktop.layout.sort = .recentLast
        sync(desktop)
        sync(laptop)
        XCTAssertEqual(laptop.layout.sort, .recentLast)
        XCTAssertEqual(laptop.layout.sections, ["Alpha", "Beta"], "a setting nobody changed again stays")
        let writes = hub.writes
        sync(laptop)
        sync(desktop)
        XCTAssertEqual(hub.writes, writes, "a sync that changes nothing writes nothing")
        XCTAssertTrue(laptop.lanes.isEmpty)
        nothingStarted(laptop)
    }

    func testTheLaterChangeOnTwoMacsWins() throws {
        let hub = SidebarHub()
        let (laptop, _) = makeStore(hub: hub, me: "laptop")
        try hub.seed(SharedLaneList(layout: .init(sections: .init(names: ["Old"], updated: past(0)),
                                                  sort: .init(value: "manual", updated: past(0)))))
        sync(laptop)
        laptop.layout.sections = ["Mine"]
        laptop.layout.sort = .recentFirst
        sync(laptop)
        XCTAssertEqual(hub.list?.layout?.sections?.names, ["Mine"], "this Mac's change is the later one")
        XCTAssertEqual(hub.list?.layout?.sort?.value, "recentFirst")

        let future = Date(timeIntervalSince1970: SharedLaneList.now().timeIntervalSince1970 + 3600)
        try hub.seed(SharedLaneList(layout: .init(sections: .init(names: ["Theirs"], updated: future),
                                                  sort: .init(value: "recentLast", updated: future))))
        laptop.layout.sections = ["Mine", "More"]
        laptop.layout.sort = .manual
        sync(laptop)
        XCTAssertEqual(laptop.layout.sections, ["Theirs"], "the other Mac's change was later")
        XCTAssertEqual(laptop.layout.sort, .recentLast)
        XCTAssertEqual(hub.list?.layout?.sections?.updated, future)
    }

    func testAnOldFileAndAnUnknownSortChangeNothing() throws {
        let hub = SidebarHub()
        try hub.write(Data(#"{"version":1,"restore":true,"lanes":[],"closed":[]}"#.utf8))
        let (laptop, _) = makeStore(hub: hub, me: "laptop")
        sync(laptop)
        XCTAssertEqual(laptop.layout.sort, .manual)
        XCTAssertTrue(laptop.layout.sections.isEmpty)
        XCTAssertNil(hub.list?.layout, "nothing set here, so nothing is offered")

        try hub.seed(SharedLaneList(layout: .init(sort: .init(value: "someLaterMode", updated: past(0)))))
        sync(laptop)
        XCTAssertEqual(laptop.layout.sort, .manual, "a sort this build does not know is left alone")
        nothingStarted(laptop)
    }
}
