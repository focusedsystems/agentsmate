import XCTest
import AgentsMateStatus
@testable import AgentsMate

private func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + seconds) }

/// Each lane is a session of its own: lanes in one folder with one variant are one lane.
private func lane(_ id: String, title: String? = nil, variant: String? = nil, order: Int = 0,
                  updated: TimeInterval) -> SharedLaneList.Lane {
    SharedLaneList.Lane(id: id, title: title, directory: "~/work", backendID: "w", command: "lane-wrapper",
                        variantFlag: "-n", variant: variant ?? "v\(id)", order: order, updated: date(updated))
}

final class SharedLaneListTests: XCTestCase {
    func testMergeKeepsTheNewestCopyOfEachLane() {
        let a = SharedLaneList(lanes: [lane("1", title: "old", updated: 10), lane("2", order: 1, updated: 10)])
        let b = SharedLaneList(lanes: [lane("1", title: "new", updated: 20), lane("3", order: 2, updated: 5)])
        let merged = SharedLaneList.merge([a, b], now: date(100))
        XCTAssertEqual(merged.lanes.map(\.id), ["1", "2", "3"])
        XCTAssertEqual(merged.lane("1")?.title, "new")
        XCTAssertEqual(SharedLaneList.merge([b, a], now: date(100)).lane("1")?.title, "new", "order of copies does not matter")
    }

    func testMergeSortsByOrder() {
        let merged = SharedLaneList.merge([SharedLaneList(lanes: [lane("b", order: 2, updated: 1), lane("a", order: 1, updated: 1)])],
                                          now: date(100))
        XCTAssertEqual(merged.lanes.map(\.id), ["a", "b"])
    }

    func testCloseNewerThanTheLaneKeepsItClosed() {
        let open = SharedLaneList(lanes: [lane("1", updated: 10)])
        let closed = SharedLaneList(closed: [.init(id: "1", at: date(20))])
        let merged = SharedLaneList.merge([closed, open], now: date(100))
        XCTAssertTrue(merged.lanes.isEmpty)
        XCTAssertEqual(merged.closed, [.init(id: "1", at: date(20))])
        XCTAssertTrue(SharedLaneList.merge([open, closed], now: date(100)).lanes.isEmpty)
    }

    func testCloseAtTheSameSecondWins() {
        let merged = SharedLaneList.merge([SharedLaneList(lanes: [lane("1", updated: 20)], closed: [.init(id: "1", at: date(20))])],
                                          now: date(100))
        XCTAssertTrue(merged.lanes.isEmpty)
    }

    func testLaneChangedAfterItsCloseComesBackAndTheCloseGoes() {
        let merged = SharedLaneList.merge([SharedLaneList(closed: [.init(id: "1", at: date(20))]),
                                           SharedLaneList(lanes: [lane("1", updated: 30)])], now: date(100))
        XCTAssertEqual(merged.lanes.map(\.id), ["1"])
        XCTAssertTrue(merged.closed.isEmpty)
    }

    func testClosesOlderThanAWeekAreDropped() {
        let now = date(SharedLaneList.tombstoneLifetime + 1000)
        let merged = SharedLaneList.merge([SharedLaneList(closed: [.init(id: "old", at: date(0)), .init(id: "new", at: date(999 + SharedLaneList.tombstoneLifetime))])],
                                          now: now)
        XCTAssertEqual(merged.closed.map(\.id), ["new"])
    }

    func testAStaleMacCannotBringBackALaneClosedElsewhere() {
        // This Mac last synced the lane at 10; another Mac closed it at 20.
        let base = SharedLaneList(lanes: [lane("1", updated: 10)])
        let remote = SharedLaneList(closed: [.init(id: "1", at: date(20))])
        var mine = lane("1", updated: 0)
        mine.updated = .distantPast
        let merged = SharedLaneList.reconcile(local: [mine], base: base, remote: remote, closing: [], now: date(30))
        XCTAssertTrue(merged.lanes.isEmpty)
        XCTAssertEqual(merged.closed.map(\.id), ["1"])
    }

    func testReconcileStampsOnlyWhatChangedHere() {
        let base = SharedLaneList(lanes: [lane("1", title: "A", updated: 10), lane("2", title: "B", order: 1, updated: 10)])
        let remote = base
        let local = [lane("1", title: "A", updated: 0), lane("2", title: "B2", order: 1, updated: 0), lane("3", order: 2, updated: 0)]
        let merged = SharedLaneList.reconcile(local: local, base: base, remote: remote, closing: [.init(id: "4", at: date(40))],
                                              now: date(50))
        XCTAssertEqual(merged.lane("1")?.updated, date(10), "unchanged keeps its time")
        XCTAssertEqual(merged.lane("2")?.updated, date(50))
        XCTAssertEqual(merged.lane("2")?.title, "B2")
        XCTAssertEqual(merged.lane("3")?.updated, date(50), "new here")
        XCTAssertEqual(merged.closed.map(\.id), ["4"])
    }

    func testReconcileTakesARemoteChangeToALaneUnchangedHere() {
        let base = SharedLaneList(lanes: [lane("1", title: "A", updated: 10)])
        let remote = SharedLaneList(lanes: [lane("1", title: "Renamed", updated: 20)])
        let merged = SharedLaneList.reconcile(local: [lane("1", title: "A", updated: 0)], base: base, remote: remote, closing: [],
                                              now: date(30))
        XCTAssertEqual(merged.lane("1")?.title, "Renamed")
        XCTAssertEqual(merged, remote, "nothing to write back")
    }

    func testFirstMergeKeepsEveryRowFromBothMacs() {
        var mine = [lane("a", title: "Mine", order: 0, updated: 0), lane("b", order: 1, updated: 0)]
        mine[0].pinned = true
        var theirsA = lane("a", title: "Theirs", updated: 50)
        theirsA.icon = "bolt"
        let remote = SharedLaneList(lanes: [theirsA, lane("c", order: 1, updated: 50)])
        let merged = SharedLaneList.reconcile(local: mine, base: SharedLaneList(), remote: remote, closing: [],
                                              edited: date(20), now: date(100))
        XCTAssertEqual(Set(merged.lanes.map(\.id)), ["a", "b", "c"], "no row is lost")
        XCTAssertEqual(merged.lane("a")?.title, "Theirs", "the newer edit wins")
        XCTAssertEqual(merged.lane("a")?.icon, "bolt")
        XCTAssertEqual(merged.lane("a")?.pinned, true, "a pin from either Mac survives")
        XCTAssertEqual(merged.lane("b")?.updated, date(20), "a row only here is stamped with when it was edited")
        XCTAssertEqual(merged.lanes.map(\.order), [0, 1, 2])
    }

    func testFirstMergeLetsTheNewerLocalEditWin() {
        let remote = SharedLaneList(lanes: [lane("a", title: "Theirs", updated: 10)])
        let merged = SharedLaneList.reconcile(local: [lane("a", title: "Mine", updated: 0)], base: SharedLaneList(),
                                              remote: remote, closing: [], edited: date(60), now: date(100))
        XCTAssertEqual(merged.lane("a")?.title, "Mine")
        XCTAssertEqual(merged.lane("a")?.updated, date(60))
        let unknown = SharedLaneList.reconcile(local: [lane("a", title: "Mine", updated: 0)], base: SharedLaneList(),
                                               remote: remote, closing: [], edited: nil, now: date(100))
        XCTAssertEqual(unknown.lane("a")?.title, "Theirs", "with no edit time the list's copy stands")
    }

    func testFirstMergeDoesNotRewriteIdenticalRows() {
        let remote = SharedLaneList(lanes: [lane("a", title: "Same", updated: 10)])
        let merged = SharedLaneList.reconcile(local: [lane("a", title: "Same", updated: 0)], base: SharedLaneList(),
                                              remote: remote, closing: [], now: date(100))
        XCTAssertEqual(merged, remote)
    }

    func testAMoveHereReachesTheListWithoutTouchingContent() {
        let base = SharedLaneList(lanes: [lane("a", order: 0, updated: 10), lane("b", order: 1, updated: 10),
                                          lane("c", order: 2, updated: 10)])
        let local = [lane("c", order: 0, updated: 0), lane("a", order: 1, updated: 0), lane("b", order: 2, updated: 0)]
        let merged = SharedLaneList.reconcile(local: local, base: base, remote: base, closing: [], now: date(50))
        XCTAssertEqual(merged.lanes.map(\.id), ["c", "a", "b"])
        XCTAssertEqual(merged.lane("b")?.updated, date(10), "a lane that kept its neighbour is not restamped")
        XCTAssertEqual(merged.lane("c")?.updated, date(50))
    }

    func testListSaysWhetherToRestoreAndOnceFalseStaysFalse() throws {
        let off = SharedLaneList(lanes: [lane("a", updated: 1)], restore: false)
        let on = SharedLaneList(lanes: [lane("a", updated: 2)])
        XCTAssertFalse(SharedLaneList.merge([on, off], now: date(100)).restore)
        XCTAssertFalse(SharedLaneList.reconcile(local: [], base: on, remote: on, closing: [], restores: false, now: date(100)).restore)
        XCTAssertEqual(try SharedLaneList.decode(off.encoded()).restore, false)
        XCTAssertTrue(try SharedLaneList.decode(Data(#"{"version":1,"lanes":[]}"#.utf8)).restore, "files from before the flag restore")
    }

    func testFileUsesTheContractFieldNamesWithNulls() throws {
        let list = SharedLaneList(lanes: [SharedLaneList.Lane(id: "u1", backendID: "claude", order: 3, updated: date(0))],
                                  closed: [.init(id: "u2", at: date(60))])
        let object = try JSONSerialization.jsonObject(with: list.encoded()) as? [String: Any]
        XCTAssertEqual(object?["version"] as? Int, 1)
        let first = (object?["lanes"] as? [[String: Any]])?.first
        XCTAssertEqual(Set(first?.keys.map { $0 } ?? []),
                       ["id", "title", "directory", "backendID", "command", "variantFlag", "variant", "host",
                        "section", "pinned", "order", "updated", "icon", "tint", "sessionName", "agentSessionID",
                        "overlay"])
        XCTAssertEqual(object?["restore"] as? Bool, true)
        XCTAssertTrue(first?["variant"] is NSNull)
        XCTAssertEqual(first?["updated"] as? String, "2027-01-15T08:00:00Z")
        let closed = (object?["closed"] as? [[String: Any]])?.first
        XCTAssertEqual(closed?["at"] as? String, "2027-01-15T08:01:00Z")
        XCTAssertEqual(try SharedLaneList.decode(list.encoded()), list)
    }

    func testDecodingSkipsBadLanesAndReadsFractionalTimes() throws {
        let json = """
        {"version":1,"lanes":[{"id":"a","backendID":"claude","updated":"2026-11-21T17:30:00.250Z"},
         {"title":"no id"}],"closed":[{"id":"z","at":"2026-11-21T17:31:00Z"}]}
        """
        let list = try SharedLaneList.decode(Data(json.utf8))
        XCTAssertEqual(list.lanes.map(\.id), ["a"])
        XCTAssertEqual(list.lanes[0].updated, try SharedLaneDate.decode("2026-11-21T17:30:00Z"))
        XCTAssertEqual(list.closed.map(\.id), ["z"])
    }

    func testTildePaths() {
        XCTAssertEqual(SharedLaneList.tildePath("/Users/me/work/a", home: "/Users/me"), "~/work/a")
        XCTAssertEqual(SharedLaneList.tildePath("/Users/me", home: "/Users/me/"), "~")
        XCTAssertEqual(SharedLaneList.tildePath("/Users/meow/a", home: "/Users/me"), "/Users/meow/a")
        XCTAssertEqual(SharedLaneList.tildePath("/opt/x", home: "/Users/me"), "/opt/x")
    }

    func testLocalTransportWritesAtomically() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("shared-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let transport = LocalSharedLaneTransport(appID: "example.app", home: folder)
        XCTAssertNil(try transport.read())
        try transport.write(Data("{}".utf8))
        XCTAssertEqual(try transport.read(), Data("{}".utf8))
        XCTAssertEqual(transport.file.path, folder.appendingPathComponent(".local/state/agentsmate/example.app/lanes.json").path)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: transport.file.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, ["lanes.json"])
    }

    func testSSHTransportCommands() {
        let ssh = SSHSharedLaneTransport(hub: "hub-mac", appID: "example.app")
        XCTAssertEqual(ssh.arguments("x"), ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "hub-mac", "x"])
        XCTAssertEqual(ssh.readCommand,
                       "if [ -f ~/.local/state/agentsmate/example.app/lanes.json ]; then cat ~/.local/state/agentsmate/example.app/lanes.json; fi")
        XCTAssertEqual(ssh.writeCommand,
                       "mkdir -p ~/.local/state/agentsmate/example.app && cat > ~/.local/state/agentsmate/example.app/lanes.json.tmp.$$ && mv ~/.local/state/agentsmate/example.app/lanes.json.tmp.$$ ~/.local/state/agentsmate/example.app/lanes.json")
        XCTAssertFalse(SharedLanePaths.isValidAppID("a b"))
        XCTAssertFalse(SharedLanePaths.isValidAppID("../x"))
    }
}

final class AgentHostsTests: XCTestCase {
    func testParse() {
        let hosts = AgentHosts.parse("""
        # name     role    platform
        hub-mac    hub     mac
        laptop     client  mac   # comment
        mini-1     lane    mac
        win-1      lane    windows
        bad        nothing
        -x         lane
        """)
        XCTAssertEqual(hosts.map(\.name), ["hub-mac", "laptop", "mini-1", "win-1"])
        XCTAssertEqual(hosts[1].role, .client)
        XCTAssertEqual(hosts[3].platform, "windows")
        let registry = AgentHosts(hosts: hosts, selfName: "laptop")
        XCTAssertEqual(registry.hub?.name, "hub-mac")
        XCTAssertFalse(registry.isHub)
        XCTAssertEqual(registry.laneHosts.map(\.name), ["hub-mac", "mini-1", "win-1"])
    }

    func testLoadNeedsBothFilesAndAHub() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hosts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertNil(AgentHosts.load(from: folder))
        try "hub-mac hub mac\n".write(to: folder.appendingPathComponent("hosts.conf"), atomically: true, encoding: .utf8)
        XCTAssertNil(AgentHosts.load(from: folder), "no self file")
        try "hub-mac\n".write(to: folder.appendingPathComponent("self"), atomically: true, encoding: .utf8)
        XCTAssertEqual(AgentHosts.load(from: folder)?.isHub, true)
        try "laptop client mac\n".write(to: folder.appendingPathComponent("hosts.conf"), atomically: true, encoding: .utf8)
        XCTAssertNil(AgentHosts.load(from: folder), "no hub")
    }

    func testSettingsPickTheTransport() {
        let hosts = [AgentHosts.Host(name: "hub-mac", role: .hub), AgentHosts.Host(name: "mini-1", role: .lane)]
        let onHub = SharedLaneSettings(appID: "example.app", hosts: AgentHosts(hosts: hosts, selfName: "hub-mac")).resolve()
        XCTAssertTrue(onHub?.transport is LocalSharedLaneTransport)
        let elsewhere = SharedLaneSettings(appID: "example.app", hosts: AgentHosts(hosts: hosts, selfName: "mini-1")).resolve()
        XCTAssertEqual((elsewhere?.transport as? SSHSharedLaneTransport)?.hub, "hub-mac")
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("none-\(UUID().uuidString)")
        XCTAssertNil(SharedLaneSettings(appID: "example.app", hostsDirectory: missing).resolve())
    }

    func testTestRunnerIsNotAnAppSoSharingIsOff() {
        XCTAssertNil(SharedLaneSettings.automatic())
    }

    func testHostEnvironment() {
        var lane = AgentLane(id: "a", title: "A", backendID: "w")
        XCTAssertEqual(AgentLaneSession.hostEnvironment(for: lane), [:])
        lane.host = "mini-1"
        XCTAssertEqual(AgentLaneSession.hostEnvironment(for: lane),
                       ["CLAUDE_REMOTE_HOST": "mini-1", "CODEX_REMOTE_HOST": "mini-1"])
    }
}

/// A hub file in memory, shared by every store in a test.
private final class MemoryTransport: SharedLaneTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    var failing = false
    private(set) var writes = 0

    func read() throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        if failing { throw CocoaError(.fileReadUnknown) }
        return data
    }

    func write(_ data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        if failing { throw CocoaError(.fileWriteUnknown) }
        self.data = data
        writes += 1
    }

    var list: SharedLaneList? {
        lock.lock(); defer { lock.unlock() }
        return try? data.map(SharedLaneList.decode)
    }
}

private final class StopRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func record() { lock.lock(); count += 1; lock.unlock() }
    var stops: Int { lock.lock(); defer { lock.unlock() }; return count }
}

@MainActor
final class SharedLaneStoreTests: XCTestCase {
    private let stops = StopRecorder()

    private var wrapper: CommandLaneBackend {
        let stops = self.stops
        return CommandLaneBackend.tmuxLane(id: "w", displayName: "W", command: "lane-wrapper", statusAgent: "claude",
                                           stopCommand: { _ in stops.record(); return ["true"] }, variantFlag: "-n",
                                           tmuxSessions: TmuxLaneSessions(prefixes: [], sessionName: TmuxLaneSessions.folderSessionName()))
    }

    private func makeStore(workspaceFile: URL? = nil, sharing transport: MemoryTransport? = nil, me: String = "hub-mac",
                           cache: URL? = nil, defaults: UserDefaults? = nil) -> AgentLaneStore {
        let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub), .init(name: "mini-1", role: .lane),
                                       .init(name: "laptop", role: .client)], selfName: me)
        let settings = transport.map {
            SharedLaneSettings(appID: "example.app",
                               cacheFile: cache ?? FileManager.default.temporaryDirectory.appendingPathComponent("cache-\(UUID().uuidString).json"),
                               transport: $0, hosts: hosts)
        }
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, workspaceFile: workspaceFile,
                                                  findsDetachedSessions: false, sharedLanes: settings)
        return AgentLaneStore(configuration: config, backends: [wrapper], statusFeed: nil,
                              defaults: defaults ?? UserDefaults(suiteName: "agentsmate-shared-\(UUID().uuidString)")!)
    }

    private func sync(_ store: AgentLaneStore) {
        let done = expectation(description: "sync")
        store.sharedLanes?.sync { done.fulfill() }
        wait(for: [done], timeout: 10)
    }

    private func folderLane(_ id: String) -> AgentLane {
        AgentLane(id: id, title: "Work", directory: URL(fileURLWithPath: "/tmp/shared-work-\(id)"), backendID: "w", isClosable: true)
    }

    func testTwoVariantsInOneFolderSurviveSnapshotSaveAndRestore() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ws-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = makeStore(workspaceFile: file)
        store.add(folderLane("main"), open: false)
        let copy = try XCTUnwrap(store.duplicate("main", focus: false))
        let variant = try XCTUnwrap(copy.lane.variant)
        XCTAssertGreaterThanOrEqual(Int(variant) ?? 0, 1_000_000)
        store.detach(copy.id)

        let snapshot = store.snapshot(named: "Day")
        XCTAssertEqual(snapshot.lanes.map(\.id), ["main", copy.id])
        XCTAssertEqual(snapshot.lanes.map(\.variant), [nil, variant])
        XCTAssertEqual(snapshot.lanes.map(\.command), ["lane-wrapper", "lane-wrapper"])
        XCTAssertEqual(snapshot.lanes.map(\.variantFlag), ["-n", "-n"])
        store.saveWorkspace(named: "Day")

        var saved = try LaneWorkspaceFile.load(file)
        saved.restore = saved.workspaces.first
        try saved.save(file)

        let restored = makeStore(workspaceFile: file)
        XCTAssertTrue(restored.restoreAtLaunch())
        XCTAssertEqual(restored.lanes.map(\.id), ["main", copy.id], "both lanes, under their own ids")
        XCTAssertEqual(restored.lanes.map(\.variant), [nil, variant])
        restored.open(workspace: saved.workspaces[0])
        XCTAssertEqual(restored.lanes.count, 2, "opening again adds nothing")
    }

    func testRestoredLanesKeepTheirIDAndHost() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ws-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        var workspace = LaneWorkspaceFile()
        workspace.restore = LaneWorkspace(name: "Last Session", lanes: [
            .init(directory: "/tmp/shared-work", backendID: "w", id: "lane-1", host: "mini-1"),
        ])
        try workspace.save(file)
        for _ in 0..<2 {
            let store = makeStore(workspaceFile: file)
            store.restoreAtLaunch()
            XCTAssertEqual(store.lanes.map(\.id), ["lane-1"], "the same $AGENTSMATE_LANE every launch")
            XCTAssertEqual(store.lanes.first?.host, "mini-1")
        }
    }

    /// The title a lane was made with (the agent and the folder) is kept over a restart, and is not swapped for the
    /// folder's name.
    func testTheTitleALaneWasMadeWithSurvivesARestart() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ws-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = makeStore(workspaceFile: file)
        let folder = URL(fileURLWithPath: "/tmp/shared-made-title", isDirectory: true)
        let made = try XCTUnwrap(store.openNewLane(in: folder, backendID: "w", focus: false, open: false,
                                                   followsAgentChoice: false, origin: .person))
        XCTAssertEqual(made.lane.title, "W · shared-made-title")
        store.saveWorkspace(named: "Day")
        var file2 = try LaneWorkspaceFile.load(file)
        XCTAssertEqual(file2.workspaces.first?.lanes.first { $0.id == made.id }?.madeTitle, "W · shared-made-title")
        file2.restore = file2.workspaces.first
        try file2.save(file)

        let restored = makeStore(workspaceFile: file)
        XCTAssertTrue(restored.restoreAtLaunch())
        XCTAssertEqual(restored.lanes.first { $0.id == made.id }?.title, "W · shared-made-title")
        XCTAssertNil(restored.layout.names[made.id], "it is the lane's title, not a name the person gave it")
    }

    func testEveryMacShowsTheTitleALaneWasMadeWith() throws {
        let hub = MemoryTransport()
        let desktop = makeStore(sharing: hub)
        let folder = URL(fileURLWithPath: "/tmp/shared-made-title", isDirectory: true)
        let made = try XCTUnwrap(desktop.openNewLane(in: folder, backendID: "w", focus: false, open: false,
                                                     followsAgentChoice: false, origin: .person))
        desktop.add(AgentLane(id: "plain", title: "shared-work-plain", directory: URL(fileURLWithPath: "/tmp/shared-work-plain"),
                              backendID: "w", isClosable: true), open: false)
        sync(desktop)
        XCTAssertEqual(hub.list?.lane(made.id)?.madeTitle, "W · shared-made-title")
        XCTAssertNil(hub.list?.lane("plain")?.madeTitle, "a title any Mac derives the same way is not written")
        XCTAssertNil(hub.list?.lane(made.id)?.title, "and it is no name: a rename still wins over it")

        let laptop = makeStore(sharing: hub, me: "laptop")
        sync(laptop)
        XCTAssertEqual(laptop.lanes.first { $0.id == made.id }?.title, "W · shared-made-title")
        XCTAssertEqual(laptop.sessions[made.id]?.title, desktop.sessions[made.id]?.title)
        let writes = hub.writes
        sync(laptop)
        XCTAssertEqual(hub.writes, writes, "taking it writes nothing back")
    }

    func testAMacThatDerivedTheTitleTakesTheOneTheLaneWasMadeWith() throws {
        let hub = MemoryTransport()
        let laptop = makeStore(sharing: hub, me: "laptop")
        laptop.add(folderLane("x"), open: false)
        sync(laptop)
        // The Mac that made the lane writes the title it was made with, as a newer build does.
        var list = try XCTUnwrap(hub.list)
        list.lanes[0].madeTitle = "W · shared-work-x"
        list.lanes[0].updated = SharedLaneList.now().addingTimeInterval(1)
        try hub.write(list.encoded())
        sync(laptop)
        XCTAssertEqual(laptop.lanes.first?.title, "W · shared-work-x")
    }

    func testOldFilesWithoutIDsStillRestore() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ws-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(#"{"workspaces":[],"restore":{"name":"Last Session","sections":[],"lanes":[{"backendID":"w","directory":"/tmp/shared-work"}]}}"#.utf8)
            .write(to: file)
        let store = makeStore(workspaceFile: file)
        XCTAssertTrue(store.restoreAtLaunch())
        XCTAssertEqual(store.lanes.count, 1)
        store.open(workspace: store.workspaces.restore!)
        XCTAssertEqual(store.lanes.count, 1, "an id-less lane is still matched by folder")
    }

    func testNoRegistryMeansNoSharing() {
        let store = makeStore()
        XCTAssertNil(store.sharedLanes)
        XCTAssertNil(store.agentHosts)
        store.add(folderLane("a"), open: false)
        XCTAssertTrue(store.runOnHosts(for: "a").isEmpty)
    }

    func testLanesTravelBetweenMacs() throws {
        let hub = MemoryTransport()
        let first = makeStore(sharing: hub)
        first.add(folderLane("main"), open: false)
        let copy = try XCTUnwrap(first.duplicate("main", focus: false))
        let variant = try XCTUnwrap(copy.lane.variant)
        first.detach(copy.id)
        first.setHost(copy.id, to: "mini-1")
        first.rename("main", to: "Main lane")
        sync(first)
        XCTAssertEqual(hub.list?.lanes.map(\.id), ["main", copy.id])
        XCTAssertEqual(hub.list?.lane(copy.id)?.variant, variant)
        XCTAssertEqual(hub.list?.lane(copy.id)?.host, "mini-1")
        XCTAssertEqual(hub.list?.lane("main")?.directory, "/tmp/shared-work-main")

        let second = makeStore(sharing: hub, me: "laptop")
        sync(second)
        XCTAssertEqual(second.lanes.map(\.id), ["main", copy.id])
        XCTAssertEqual(second.lanes.map(\.variant), [nil, variant])
        XCTAssertEqual(second.lanes.last?.host, "mini-1")
        XCTAssertEqual(second.sessions["main"]?.title, "Main lane")
        let writes = hub.writes
        sync(second)
        XCTAssertEqual(hub.writes, writes, "a sync that changes nothing writes nothing")

        // Closed on the second Mac: gone from the first one's sidebar, session left running.
        second.close(copy.id)
        second.rename("main", to: "Renamed")
        sync(second)
        XCTAssertEqual(hub.list?.closed.map(\.id), [copy.id])
        sync(first)
        XCTAssertEqual(first.lanes.map(\.id), ["main"])
        XCTAssertEqual(first.sessions["main"]?.title, "Renamed")
        XCTAssertEqual(stops.stops, 0, "closing elsewhere never stops a session")
    }

    /// Two Macs that each made a lane called "two" before they ever synced. Which copy of the lane
    /// wins is decided by when each Mac last edited its layout, to the second: the newer copy wins
    /// the whole lane, and on the same second the hub's. The test used to leave that to the clock, and
    /// failed whenever a second boundary fell between the two Macs' edits. The edit times are set here
    /// so the outcome is the same on every run.
    private func twoMacsFirstSync(desktopEditedAt: Date? = nil, laptopEditedAt: Date? = nil) -> (desktop: AgentLaneStore, laptop: AgentLaneStore) {
        let hub = MemoryTransport()
        let desktopDefaults = UserDefaults(suiteName: "agentsmate-shared-\(UUID().uuidString)")!
        let desktop = makeStore(sharing: hub, defaults: desktopDefaults)
        desktop.add(folderLane("one"), open: false)
        desktop.add(folderLane("two"), open: false)
        desktop.layout.setPinned("one", true)
        desktop.setIcon(LaneIcon.symbol("bolt"), tint: "#112233", for: "two")
        if let desktopEditedAt { desktopDefaults.set(desktopEditedAt, forKey: desktop.keys.layoutChanged) }
        let laptopDefaults = UserDefaults(suiteName: "agentsmate-shared-\(UUID().uuidString)")!
        let laptop = makeStore(sharing: hub, me: "laptop", defaults: laptopDefaults)
        laptop.add(folderLane("three"), open: false)
        laptop.add(folderLane("two"), open: false)
        laptop.layout.setPinned("two", true)
        laptop.layout.setPinned("three", true)
        if let laptopEditedAt { laptopDefaults.set(laptopEditedAt, forKey: laptop.keys.layoutChanged) }
        sync(desktop)
        sync(laptop)
        sync(desktop)
        return (desktop, laptop)
    }

    func testFirstSyncOnTwoMacsKeepsEveryRowAndEveryPin() throws {
        let (desktop, laptop) = twoMacsFirstSync(laptopEditedAt: Date(timeIntervalSinceNow: -3600))
        for store in [desktop, laptop] {
            XCTAssertEqual(Set(store.lanes.map(\.id)), ["one", "two", "three"])
            XCTAssertEqual(store.layout.pinned, ["one", "two", "three"])
            XCTAssertEqual(store.layout.icons["two"], LaneIcon.symbol("bolt").stringValue)
            XCTAssertEqual(store.layout.tints["two"], "#112233")
        }
        XCTAssertEqual(stops.stops, 0)
        XCTAssertTrue(desktop.sessions.values.allSatisfy { !$0.isAttached }, "syncing attaches nothing")
        XCTAssertTrue(laptop.sessions.values.allSatisfy { !$0.isAttached })
    }

    /// The other side of the same rule, as the store behaves today: when the laptop edited later, its
    /// copy of the lane wins whole. Rows and pins from both Macs still survive; the desktop's icon and
    /// colour for that lane do not, because lanes are merged as a unit and not field by field.
    func testWhenTheLaptopEditedLaterItsCopyOfASharedLaneWinsWhole() throws {
        let (desktop, laptop) = twoMacsFirstSync(desktopEditedAt: Date(timeIntervalSinceNow: -3600))
        for store in [desktop, laptop] {
            XCTAssertEqual(Set(store.lanes.map(\.id)), ["one", "two", "three"])
            XCTAssertEqual(store.layout.pinned, ["one", "two", "three"])
            XCTAssertNil(store.layout.icons["two"], "the older copy's icon is not merged in")
            XCTAssertNil(store.layout.tints["two"])
        }
    }

    func testListSyncedForMirroringOnlyAsksNothingToRestoreIt() {
        let hub = MemoryTransport()
        let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub)], selfName: "hub-mac")
        let settings = SharedLaneSettings(appID: "example.app",
                                          cacheFile: FileManager.default.temporaryDirectory.appendingPathComponent("c-\(UUID().uuidString).json"),
                                          restores: false, transport: hub, hosts: hosts)
        let store = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                        sharedLanes: settings),
                                   backends: [wrapper], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-shared-\(UUID().uuidString)")!)
        store.add(folderLane("one"), open: false)
        sync(store)
        XCTAssertEqual(hub.list?.restore, false)
        XCTAssertEqual(hub.list?.lanes.map(\.id), ["one"])
    }

    func testARowTheAppListsItselfIsOnlyStyledNeverCreated() {
        let hub = MemoryTransport()
        let fixed = AgentLane(id: "registry-1", title: "Registry", directory: URL(fileURLWithPath: "/tmp/shared-work"),
                              backendID: "w", isClosable: false)
        let first = makeStore(sharing: hub)
        first.add(fixed, open: false)
        first.layout.setPinned("registry-1", true)
        first.setName("registry-1", to: "Shown as")
        sync(first)
        XCTAssertEqual(hub.list?.lane("registry-1")?.overlay, true)

        let second = makeStore(sharing: hub, me: "laptop")
        sync(second)
        XCTAssertTrue(second.lanes.isEmpty, "an overlay never makes a row")
        second.add(fixed, open: false)
        sync(second)
        XCTAssertEqual(second.layout.pinned, ["registry-1"])
        XCTAssertEqual(second.layout.names["registry-1"], "Shown as")

        first.layout.setPinned("registry-1", false)
        sync(first)
        sync(second)
        XCTAssertTrue(second.layout.pinned.isEmpty, "an unpin travels too")
    }

    func testOrderTravelsBetweenMacs() {
        let hub = MemoryTransport()
        let first = makeStore(sharing: hub)
        for id in ["a", "b", "c"] { first.add(folderLane(id), open: false) }
        sync(first)
        let second = makeStore(sharing: hub, me: "laptop")
        sync(second)
        XCTAssertEqual(second.lanes.map(\.id), ["a", "b", "c"])
        first.layout.moveLane("c", before: "a", lanes: first.lanes)
        sync(first)
        sync(second)
        XCTAssertEqual(second.displayOrder.map(\.id), ["c", "a", "b"])
    }

    /// Rows the app lists itself, once pinned, take their place in the group from the list as the person's own rows
    /// do, so the pinned group is in one order on every Mac.
    func testPinnedRowsTheAppListsTakeTheirPlaceFromTheList() {
        let hub = MemoryTransport()
        func appRow(_ id: String) -> AgentLane {
            AgentLane(id: "app:" + id, title: id, directory: URL(fileURLWithPath: "/tmp/shared-app-\(id)"), backendID: "w",
                      isClosable: false)
        }
        let first = makeStore(sharing: hub)
        let second = makeStore(sharing: hub, me: "laptop")
        for store in [first, second] {
            store.add(appRow("x"), open: false)
            store.add(appRow("y"), open: false)
        }
        first.add(folderLane("a"), open: false)
        for id in ["app:x", "a", "app:y"] { first.setPinned(id, true) }
        sync(first)
        sync(second)
        sync(second)
        let pinned = { (store: AgentLaneStore) in store.groups.first(where: \.isPinned)?.lanes.map(\.id) ?? [] }
        XCTAssertEqual(pinned(second), pinned(first))

        first.layout.moveLane("app:y", before: "app:x", lanes: first.lanes)
        sync(first)
        sync(second)
        XCTAssertEqual(pinned(first).first, "app:y")
        XCTAssertEqual(pinned(second), pinned(first), "a move of a row the app lists reaches the other Mac")
    }

    func testUnreachableHubFallsBackToTheCache() {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("cache-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cache) }
        let hub = MemoryTransport()
        let first = makeStore(sharing: hub, cache: cache)
        first.add(folderLane("main"), open: false)
        sync(first)
        first.sharedLanes?.flush()

        hub.failing = true
        let later = makeStore(sharing: hub, cache: cache)
        sync(later)
        XCTAssertNotNil(later.sharedLanes?.lastError)
        XCTAssertEqual(later.lanes.map(\.id), ["main"])
    }

    func testRunOnSetsTheHostAndTheHubIsNoHost() {
        let store = makeStore(sharing: MemoryTransport())
        store.add(folderLane("a"), open: false)
        XCTAssertEqual(store.runOnHosts(for: "a").map(\.name), ["hub-mac", "mini-1"])
        XCTAssertEqual(store.host(of: "a"), "hub-mac")
        store.setHost("a", to: "mini-1")
        XCTAssertEqual(store.lanes.first?.host, "mini-1")
        XCTAssertEqual(store.sessions["a"]?.lane.host, "mini-1")
        store.setHost("a", to: "hub-mac")
        XCTAssertNil(store.lanes.first?.host)
    }
}


/// A lane wrapper as the second Mac has it: names each lane's tmux session
/// after its folder and variant, and lists the sessions running.
private struct NamingWrapper: LaneBackend {
    var id = "w"
    var displayName = "W"
    var found: [DiscoveredSession]
    var keepsRunningWhenDetached: Bool { true }
    func launch(for lane: AgentLane, shell: String) -> TerminalLaunch {
        TerminalLaunch(executable: "/bin/sh", arguments: ["-c", "sleep 30"], directory: "/tmp")
    }
    func statusMatch(for lane: AgentLane) -> LaneStatusMatch { sessionName(for: lane).map { .lane($0) } ?? .none }
    func sessionName(for lane: AgentLane) -> String? {
        "lane-" + (lane.directory?.lastPathComponent ?? "") + (lane.variant.map { "-" + $0 } ?? "")
    }
    func discoverSessions() async -> [DiscoveredSession] { found }
}

@MainActor
final class SharedLaneDetachedTests: XCTestCase {
    private func hosts(_ me: String) -> AgentHosts {
        AgentHosts(hosts: [.init(name: "hub-mac", role: .hub), .init(name: "laptop", role: .client)], selfName: me)
    }

    private func store(_ backend: any LaneBackend, hub: MemoryTransport, me: String, finds: Bool) -> AgentLaneStore {
        let settings = SharedLaneSettings(appID: "example.app",
                                          cacheFile: FileManager.default.temporaryDirectory
                                              .appendingPathComponent("cache-\(UUID().uuidString).json"),
                                          transport: hub, hosts: hosts(me))
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil,
                                                  findsDetachedSessions: finds, sharedLanes: settings)
        return AgentLaneStore(configuration: config, backends: [backend], statusFeed: nil,
                              defaults: UserDefaults(suiteName: "agentsmate-shared-found-\(UUID().uuidString)")!)
    }

    private func sync(_ store: AgentLaneStore) async {
        let done = expectation(description: "sync")
        store.sharedLanes?.sync { done.fulfill() }
        await fulfillment(of: [done], timeout: 10)
    }

    /// Two variants in one folder, added from the hub with their saved ids:
    /// each claims its own session, and only a third session in the folder,
    /// which no row has, is listed under them.
    func testSharedVariantsClaimTheirSessionsAndListOnlyTheRest() async throws {
        let hub = MemoryTransport()
        let wrapper = CommandLaneBackend.tmuxLane(id: "w", displayName: "W", command: "lane-wrapper", statusAgent: "claude",
                                                  variantFlag: "-n",
                                                  tmuxSessions: TmuxLaneSessions(prefixes: [], sessionName: TmuxLaneSessions.folderSessionName()))
        let first = store(wrapper, hub: hub, me: "hub-mac", finds: false)
        let folder = "/tmp/shared-found-\(UUID().uuidString)/work"
        first.add(AgentLane(id: "main", title: "Work", directory: URL(fileURLWithPath: folder), backendID: "w",
                            isClosable: true, section: "Cloud"), open: false)
        let copy = try XCTUnwrap(first.duplicate("main", focus: false))
        let variant = try XCTUnwrap(copy.lane.variant)
        first.detach(copy.id)
        await sync(first)

        let running = [DiscoveredSession(kind: "tmux", name: "lane-work", directory: folder),
                       DiscoveredSession(kind: "tmux", name: "lane-work-\(variant)", directory: folder),
                       DiscoveredSession(kind: "tmux", name: "lane-work-3", directory: folder + "/.worktrees/fix")]
        let second = store(NamingWrapper(found: running), hub: hub, me: "laptop", finds: true)
        await sync(second)
        XCTAssertEqual(second.lanes.map(\.id), ["main", copy.id], "the saved ids")
        XCTAssertEqual(second.lanes.map(\.variant), [nil, variant])

        second.sweepForDetachedSessions()
        for _ in 0..<200 where second.detachedIDs.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let found = second.lanes.filter { second.isDetached($0.id) }
        XCTAssertEqual(found.map(\.sessionName), ["lane-work-3"], "each variant holds its own session")
        let ids = second.displayOrder.map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count, "no row twice")
        XCTAssertEqual(second.detachedOwners[found[0].id], "main")
        XCTAssertFalse(second.groups.contains(where: \.isDetached), "nothing left apart")
        XCTAssertFalse(second.sharedLaneEntries().contains { second.isDetached($0.id) }, "found sessions stay off the hub")
        second.detachAll()
    }
}
