import XCTest
import AgentsMateStatus
@testable import AgentsMate

private final class HideHub: SharedLaneTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func read() throws -> Data? { lock.lock(); defer { lock.unlock() }; return data }
    func write(_ data: Data) throws { lock.lock(); defer { lock.unlock() }; self.data = data }
    var list: SharedLaneList? { lock.lock(); defer { lock.unlock() }; return try? data.map(SharedLaneList.decode) }
    func seed(_ list: SharedLaneList) throws { try write(list.encoded()) }
}

/// Hiding a found row on one Mac hides it on the others, and showing the session again brings it back everywhere.
/// Stand-ins only: a hub file, private preferences, no ssh, tmux, Claude or Codex.
@MainActor
final class SharedFoundHideTests: XCTestCase {
    private func hosts(me: String) -> AgentHosts {
        AgentHosts(hosts: [.init(name: "hub-mac", role: .hub), .init(name: "laptop", role: .client)], selfName: me)
    }

    private func makeStore(hub: HideHub, me: String) -> (AgentLaneStore, UserDefaults) {
        let registry = hosts(me: me)
        let settings = SharedLaneSettings(
            appID: "example.app",
            cacheFile: FileManager.default.temporaryDirectory.appendingPathComponent("hide-\(UUID().uuidString).json"),
            transport: hub, hosts: registry)
        let tmux = CommandLaneBackend.tmuxLane(id: "t", displayName: "T", command: "wrapper", statusAgent: "claude",
                                               tmuxSessions: TmuxLaneSessions(prefixes: ["lane-"], tmux: "/usr/bin/true"))
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, workspaceFile: nil,
                                                  sharedLanes: settings,
                                                  hostSessions: HostSessionsConfiguration(ssh: "/usr/bin/false", hosts: registry))
        let defaults = UserDefaults(suiteName: "agentsmate-hide-\(UUID().uuidString)")!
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

    private func listSession(_ store: AgentLaneStore, me: String, name: String = "lane-two") {
        if me == "hub-mac" {
            store.received(found: [.init(backendID: "t", session: DiscoveredSession(kind: TmuxLaneSessions.kind, name: name))])
        } else {
            store.received(HostSessionListing(claude: [], tmux: [name]), from: "hub-mac", hosts: hosts(me: me))
        }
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

    func testHidingAFoundRowHidesItOnTheOtherMacWithoutTouchingTheSession() throws {
        let hub = HideHub()
        let (desktop, _) = makeStore(hub: hub, me: "hub-mac")
        let (laptop, laptopDefaults) = makeStore(hub: hub, me: "laptop")
        listSession(desktop, me: "hub-mac")
        listSession(laptop, me: "laptop")
        let onDesktop = try XCTUnwrap(desktop.detachedIDs.first)
        let onLaptop = try XCTUnwrap(laptop.detachedIDs.first)

        desktop.close(onDesktop, origin: .person)
        sync(desktop)
        XCTAssertEqual(hub.list?.closed.map(\.id), [onLaptop], "recorded once, under the id every Mac shares")
        XCTAssertTrue(desktop.detachedIDs.isEmpty)

        sync(laptop)
        XCTAssertTrue(laptop.detachedIDs.isEmpty, "the other Mac hides its row for the same session")
        XCTAssertTrue(laptop.hiddenSessions.isEmpty, "the hide is read from the list, never saved as a per-Mac hide")
        XCTAssertNil(laptopDefaults.stringArray(forKey: laptop.keys.hiddenSessions))
        nothingStarted(desktop)
        nothingStarted(laptop)
    }

    func testAHideThatLeavesTheListBringsTheRowBack() throws {
        let hub = HideHub()
        let (desktop, _) = makeStore(hub: hub, me: "hub-mac")
        let (laptop, _) = makeStore(hub: hub, me: "laptop")
        listSession(desktop, me: "hub-mac")
        listSession(laptop, me: "laptop")
        let onDesktop = try XCTUnwrap(desktop.detachedIDs.first)
        desktop.close(onDesktop, origin: .person)
        sync(desktop)
        sync(laptop)
        XCTAssertTrue(laptop.detachedIDs.isEmpty)

        // Opening a row on the session again, on the Mac that hid it.
        var again = AgentLane(id: "saved-two", title: "Two", directory: URL(fileURLWithPath: "/w/two"), backendID: "t")
        again.sessionName = "lane-two"
        desktop.unhide(again)
        sync(desktop)
        XCTAssertEqual(hub.list?.closed.count, 0, "the list forgets the hide")
        XCTAssertTrue(desktop.hiddenSessions.isEmpty, "undone here the way it always was")
        sync(laptop)
        XCTAssertEqual(laptop.detachedIDs.count, 1, "the row is back on the other Mac")
        nothingStarted(laptop)
    }

    func testAClosedFoundRowComesBackOnlyWhenTheSessionNeedsYouAfterTheClose() throws {
        let hub = HideHub()
        let (desktop, _) = makeStore(hub: hub, me: "hub-mac")
        let (laptop, _) = makeStore(hub: hub, me: "laptop")
        listSession(desktop, me: "hub-mac")
        listSession(laptop, me: "laptop")
        desktop.close(try XCTUnwrap(desktop.detachedIDs.first), origin: .person)
        sync(desktop)
        sync(laptop)
        XCTAssertTrue(laptop.detachedIDs.isEmpty)

        func need(at time: Date) {
            let record = LaneStatus(agent: "claude", state: .waitingForInput, lane: "lane-two", event: "Notification", updatedAt: time)
            laptop.receivedStatus(HostSessionListing(records: [record]), from: "hub-mac")
        }
        need(at: Date().addingTimeInterval(-3600))
        XCTAssertTrue(laptop.detachedIDs.isEmpty, "a need from before the close does not bring it back")
        need(at: Date().addingTimeInterval(3600))
        XCTAssertEqual(laptop.detachedIDs.count, 1, "a newer need does")
        sync(laptop)
        XCTAssertEqual(hub.list?.closed.count, 0, "and the list forgets the close")
    }

    func testUndoingOnTheOtherMacClearsItEverywhere() throws {
        let hub = HideHub()
        let (desktop, _) = makeStore(hub: hub, me: "hub-mac")
        let (laptop, _) = makeStore(hub: hub, me: "laptop")
        listSession(desktop, me: "hub-mac")
        listSession(laptop, me: "laptop")
        let onLaptop = try XCTUnwrap(laptop.detachedIDs.first)
        laptop.close(onLaptop, origin: .person)
        sync(laptop)
        sync(desktop)
        XCTAssertTrue(desktop.detachedIDs.isEmpty, "hidden on the hub too")

        var again = AgentLane(id: "saved-two", title: "Two", directory: URL(fileURLWithPath: "/w/two"), backendID: "t")
        again.sessionName = "lane-two"
        again.host = "hub-mac"
        laptop.unhide(again)
        sync(laptop)
        XCTAssertEqual(hub.list?.closed.count, 0)
        sync(desktop)
        XCTAssertEqual(desktop.detachedIDs.count, 1, "the other Mac lists the row again")
        XCTAssertTrue(laptop.sharedHiddenFound.isEmpty, "and the Mac that undid it no longer hides it")
        XCTAssertTrue(laptop.hiddenSessions.isEmpty)
    }

    func testHidesKeptOnAMacForSessionsNotListedAreLeftAsTheyAreAndNothingIsWrittenForThem() throws {
        let hub = HideHub()
        let (desktop, defaults) = makeStore(hub: hub, me: "hub-mac")
        let hidden = ["id:aaaa1111", "key:something"]
        defaults.set(hidden, forKey: desktop.keys.hiddenSessions)
        listSession(desktop, me: "hub-mac")
        sync(desktop)
        sync(desktop)
        XCTAssertEqual(defaults.stringArray(forKey: desktop.keys.hiddenSessions), hidden)
        XCTAssertTrue(hub.list?.closed.isEmpty ?? true, "a hide whose session is not listed is not written into the list")
    }

    func testAHideKeptOnlyOnTheHubIsWrittenToTheListAndHidesTheRowOnTheOtherMacToo() throws {
        let hub = HideHub()
        let (desktop, _) = makeStore(hub: hub, me: "hub-mac")
        let (laptop, _) = makeStore(hub: hub, me: "laptop")
        let session = DiscoveredSession(kind: TmuxLaneSessions.kind, name: "lane-two")
        desktop.setHiddenForTests(["key:" + session.key], times: [:])
        listSession(desktop, me: "hub-mac")
        listSession(laptop, me: "laptop")
        XCTAssertTrue(desktop.detachedIDs.isEmpty, "hidden on the hub, as before")
        let onLaptop = try XCTUnwrap(laptop.detachedIDs.first)

        sync(desktop)
        sync(desktop)
        XCTAssertEqual(hub.list?.closed.map(\.id), [onLaptop], "the hub's own hide goes into the list, under the shared id")
        sync(laptop)
        XCTAssertTrue(laptop.detachedIDs.isEmpty, "and the other Mac hides the row too")
        nothingStarted(desktop)
        nothingStarted(laptop)
    }

    func testOpeningTheRowOnTheOtherMacDropsTheHubsOwnHideSoItIsNotWrittenBack() throws {
        let hub = HideHub()
        let (desktop, _) = makeStore(hub: hub, me: "hub-mac")
        let (laptop, _) = makeStore(hub: hub, me: "laptop")
        let session = DiscoveredSession(kind: TmuxLaneSessions.kind, name: "lane-two")
        desktop.setHiddenForTests(["key:" + session.key], times: [:])
        listSession(desktop, me: "hub-mac")
        listSession(laptop, me: "laptop")
        sync(desktop)
        sync(desktop)
        sync(laptop)
        XCTAssertTrue(laptop.detachedIDs.isEmpty)

        var again = AgentLane(id: "saved-two", title: "Two", directory: URL(fileURLWithPath: "/w/two"), backendID: "t")
        again.sessionName = "lane-two"
        again.host = "hub-mac"
        laptop.unhide(again)
        sync(laptop)
        XCTAssertEqual(hub.list?.closed.count, 0)
        sync(desktop)
        sync(desktop)
        XCTAssertTrue(desktop.hiddenSessions.isEmpty, "the hub forgets its own hide of the session")
        XCTAssertEqual(hub.list?.closed.count, 0, "and does not write it back")
        XCTAssertEqual(desktop.detachedIDs.count, 1, "the row is back on the hub")
    }

    func testAClosedSavedLaneOrOtherIDNeverHidesAFoundRow() throws {
        let hub = HideHub()
        let (laptop, _) = makeStore(hub: hub, me: "laptop")
        listSession(laptop, me: "laptop")
        try hub.seed(SharedLaneList(closed: [.init(id: "some-saved-lane", at: SharedLaneList.now())]))
        sync(laptop)
        XCTAssertEqual(laptop.detachedIDs.count, 1)
        XCTAssertTrue(laptop.sharedHiddenFound.isEmpty)
    }

    func testAFoundRowHideIsRememberedLongerThanOtherCloses() {
        let now = SharedLaneList.now()
        let old = now.addingTimeInterval(-30 * 24 * 60 * 60)
        let found = "agentsmate.detached:t:tmux\u{1}hub-mac\u{1}lane-two"
        let merged = SharedLaneList.merge([SharedLaneList(closed: [.init(id: found, at: old), .init(id: "saved", at: old)])], now: now)
        XCTAssertEqual(merged.closed.map(\.id), [found])
    }

    func testReopeningDropsTheListsHideBeforeTheMerge() {
        let now = SharedLaneList.now()
        let found = "agentsmate.detached:t:tmux\u{1}hub-mac\u{1}lane-two"
        let remote = SharedLaneList(closed: [.init(id: found, at: now.addingTimeInterval(-5))])
        let kept = SharedLaneList.reconcile(local: [], base: remote, remote: remote, closing: [], now: now)
        XCTAssertEqual(kept.closed.map(\.id), [found])
        let reopened = SharedLaneList.reconcile(local: [], base: remote, remote: remote, closing: [], now: now, reopening: [found])
        XCTAssertTrue(reopened.closed.isEmpty)
    }

    func testAHideTheHubRecordedUnderTheOldIDHidesTheRowOnTheOtherMacToo() throws {
        let hub = HideHub()
        let legacy = "agentsmate.detached:t:tmux\u{1}\u{1}lane-two"
        try hub.seed(SharedLaneList(lanes: [], closed: [.init(id: legacy, at: SharedLaneList.now())]))
        let (desktop, _) = makeStore(hub: hub, me: "hub-mac")
        let (laptop, _) = makeStore(hub: hub, me: "laptop")
        listSession(desktop, me: "hub-mac")
        listSession(laptop, me: "laptop")
        sync(desktop)
        sync(laptop)
        XCTAssertTrue(desktop.detachedIDs.isEmpty, "the hub reads the old id as its own row, as before")
        XCTAssertTrue(laptop.detachedIDs.isEmpty, "the other Mac reads it as the hub's session and hides the row too")
        nothingStarted(laptop)

        // Opening a row on the session again on the other Mac forgets the hide under either id.
        var again = AgentLane(id: "saved-two", title: "Two", directory: URL(fileURLWithPath: "/w/two"), backendID: "t")
        again.sessionName = "lane-two"
        again.host = "hub-mac"
        laptop.unhide(again)
        sync(laptop)
        XCTAssertEqual(hub.list?.closed.count, 0, "the list forgets the hide")
        sync(desktop)
        XCTAssertEqual(desktop.detachedIDs.count, 1, "the row is back on the hub")
    }
}
