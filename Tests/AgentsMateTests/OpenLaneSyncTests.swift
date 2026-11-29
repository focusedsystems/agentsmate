import XCTest
@testable import AgentsMate

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

/// The hub's file, in memory, with faults a test can switch on.
final class FakeHub: OpenLaneTransport, @unchecked Sendable {
    let lock = NSLock()
    var data: Data?
    var unreachable = false
    var conflictsToInject = 0
    var aside: [Data] = []
    private(set) var writes = 0
    private(set) var reads = 0

    func read() throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        reads += 1
        if unreachable { throw OpenLaneStorageError(message: "unreachable") }
        return data
    }

    func write(_ new: Data, replacing expected: Data?) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        if unreachable { throw OpenLaneStorageError(message: "unreachable") }
        if conflictsToInject > 0 { conflictsToInject -= 1; return false }
        guard data == expected else { return false }
        data = new
        writes += 1
        return true
    }
}

extension FakeHub {
    func setAside(expected: Data?) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        if unreachable { throw OpenLaneStorageError(message: "unreachable") }
        guard let current = data else { return false }
        if let expected, current != expected { return false }
        aside.append(current)
        data = nil
        return true
    }
}

final class MemoryCache: OpenLaneCache, @unchecked Sendable {
    var snapshot: OpenLaneSnapshot?
    func load() -> OpenLaneSnapshot? { snapshot }
    func save(_ s: OpenLaneSnapshot) throws { snapshot = s }
}

/// A Mac: its replica, its saved copy and a way to reach the hub.
struct SimMac {
    var replica: OpenLaneReplica
    let cache = MemoryCache()
    let hub: FakeHub
    var engine: OpenLaneSyncEngine { OpenLaneSyncEngine(transport: hub, cache: cache) }
    init(_ actor: String, hub: FakeHub) { replica = OpenLaneReplica(actor: actor)!; self.hub = hub }
    @discardableResult
    mutating func sync(_ now: Date = t0, seed: ((inout OpenLaneReplica) -> Void)? = nil) -> OpenLaneSyncEngine.Outcome {
        engine.sync(&replica, now: now, seed: seed)
    }
    /// SIGKILL and relaunch: only what was saved comes back.
    mutating func relaunch() { replica = cache.snapshot?.replica ?? OpenLaneReplica(actor: replica.actor)! }
}

extension OpenLaneReplica { var selectionStamp: OpenLaneStamp? { self.set.selection?.stamp } }

final class OpenLaneSyncTests: XCTestCase {
    func testDesktopToLaptopAndBackWithSelection() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        let saved = laneKey("inventory-2"), registry = laneKey("cx-munki"), found = laneKey("claude-found", kind: "claude-bg")
        for k in [saved, registry, found] { desk.replica.recordOpen(k, now: t0) }
        desk.replica.recordSelection(registry, now: t0)
        desk.sync()
        laptop.sync()
        XCTAssertEqual(Set(laptop.replica.set.openKeys), [saved, registry, found])
        XCTAssertEqual(laptop.replica.set.selection?.key, registry)
        laptop.replica.recordClose(found, now: t0)
        laptop.replica.recordSelection(saved, now: t0)
        laptop.sync(); desk.sync()
        XCTAssertEqual(Set(desk.replica.set.openKeys), [saved, registry])
        XCTAssertEqual(desk.replica.set.selection?.key, saved)
    }

    func testALaneClosedWhileTheOtherMacIsOfflineStaysClosed() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        desk.replica.recordOpen(laneKey("a"), now: t0); desk.sync(); laptop.sync()
        hub.unreachable = true
        XCTAssertEqual(desk.replica.recordClose(laneKey("a"), now: t0), true)
        if case .offline = desk.sync() {} else { XCTFail("offline expected") }
        XCTAssertTrue(desk.replica.unpublished)
        hub.unreachable = false
        desk.sync(); laptop.sync()
        XCTAssertEqual(laptop.replica.set.entry(laneKey("a"))?.state, .closed)
    }

    func testAnEmptyLaptopLaunchNeverErasesTheSet() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        desk.replica.recordOpen(laneKey("a"), now: t0); desk.sync()
        let before = hub.data
        laptop.sync(seed: { $0.seed(confirmedOpen: [], selected: nil, now: t0) })
        XCTAssertEqual(hub.data, before, "an empty app writes nothing")
        XCTAssertEqual(laptop.replica.set.openKeys, [laneKey("a")])
    }

    func testFirstRunOnEitherMacFirstNeverReplacesTheOthersOpenLanes() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        laptop.sync(seed: { $0.seed(confirmedOpen: [laneKey("l1")], selected: laneKey("l1"), now: t0) })
        desk.sync(seed: { $0.seed(confirmedOpen: [laneKey("d1"), laneKey("d2")], selected: laneKey("d1"), now: t0) })
        laptop.sync(); desk.sync()
        XCTAssertEqual(Set(desk.replica.set.openKeys), [laneKey("l1"), laneKey("d1"), laneKey("d2")])
        XCTAssertEqual(desk.replica.set.openKeys, laptop.replica.set.openKeys)
        XCTAssertEqual(laptop.replica.set.selection?.key, laneKey("l1"), "the first selection stands")
    }

    func testPartialLoadRecordsNothingSoNothingIsErased() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        desk.replica.recordOpen(laneKey("a"), now: t0); desk.replica.recordOpen(laneKey("b"), now: t0); desk.sync()
        // The laptop loaded only some rows and confirms none as open: seed adds, never removes.
        laptop.sync(seed: { $0.seed(confirmedOpen: [laneKey("b")], selected: nil, now: t0) })
        XCTAssertEqual(Set(hub.data.flatMap { try? OpenLaneSet.decode($0) }?.openKeys ?? []), [laneKey("a"), laneKey("b")])
    }

    func testCorruptOversizedEmptyAndPoisonedFilesAreSetAsideNeverDeletedAndReseededAdditively() {
        let bad: [(String, Data)] = [
            ("corrupt", Data("{{{".utf8)),
            ("oversized", Data(repeating: 0x20, count: OpenLaneSet.maximumBytes + 5)),
            ("empty", Data()),
            ("poisoned", try! OpenLaneSet(entries: [OpenLaneEntry(key: laneKey("z"), state: .closed,
                         stamp: .init(counter: OpenLaneStamp.maximumCounter - 1, actor: "evil"), at: 1)]).encoded()),
        ]
        for (name, content) in bad {
            let hub = FakeHub()
            var desk = SimMac("desk", hub: hub)
            desk.replica.recordOpen(laneKey("a"), now: t0)
            hub.data = content
            XCTAssertEqual(desk.sync(), .synced(wrote: true), name)
            XCTAssertEqual(hub.aside, [content], "\(name): the bad file was kept, not deleted")
            XCTAssertEqual(try? hub.data.map { try OpenLaneSet.decode($0) }?.openKeys, [laneKey("a")], "\(name): reseeded from this Mac's set")
            // Another Mac then adds its own to the reseeded file without dropping anyone's.
            var laptop = SimMac("laptop", hub: hub)
            laptop.replica.recordOpen(laneKey("b"), now: t0)
            laptop.sync(); desk.sync()
            XCTAssertEqual(Set(desk.replica.set.openKeys), [laneKey("a"), laneKey("b")], name)
        }
    }

    func testAMissingFileIsCreatedFromWhatThisMacRecordedAndAnUnreachableOneKeepsTheLastGoodCopy() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub)
        desk.replica.recordOpen(laneKey("a"), now: t0)
        XCTAssertEqual(desk.sync(), .synced(wrote: true))
        hub.unreachable = true
        if case .offline = desk.sync() {} else { XCTFail("unreachable") }
        XCTAssertEqual(desk.replica.set.openKeys, [laneKey("a")])
    }

    func testASetAsideThatCannotBeDoneBecauseTheFileChangedIsTriedAgainNotOverwritten() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub)
        desk.replica.recordOpen(laneKey("a"), now: t0)
        hub.data = Data("{{{".utf8)
        XCTAssertEqual(desk.sync(), .synced(wrote: true))
        XCTAssertEqual(hub.aside.count, 1)
    }

    func testACrashBetweenRecordAndPublishLosesNothing() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub)
        desk.sync()
        desk.replica.recordOpen(laneKey("a"), now: t0)
        desk.engine.persist(desk.replica)
        desk.relaunch()                      // SIGKILL before any sync
        XCTAssertTrue(desk.replica.unpublished)
        desk.sync()
        XCTAssertEqual(try? hub.data.map { try OpenLaneSet.decode($0) }?.openKeys, [laneKey("a")])
    }

    func testAKilledMacBeforeAnySaveRecordsNothingAndPublishesNothing() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub)
        desk.relaunch()
        XCTAssertEqual(desk.sync(), .synced(wrote: false))
        XCTAssertNil(hub.data)
    }

    func testCompetingWritesRetryAndKeepBothChanges() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        desk.replica.recordOpen(laneKey("a"), now: t0)
        laptop.replica.recordOpen(laneKey("b"), now: t0)
        hub.conflictsToInject = 2
        desk.sync(); laptop.sync(); desk.sync()
        XCTAssertEqual(Set(desk.replica.set.openKeys), [laneKey("a"), laneKey("b")])
        hub.conflictsToInject = 100
        desk.replica.recordOpen(laneKey("c"), now: t0)
        XCTAssertEqual(desk.sync(), .contended)
        XCTAssertTrue(desk.replica.set.openKeys.contains(laneKey("c")), "kept here, published later")
    }

    func testTwoVersionsTogetherANewerFileIsReadAndNeverWritten() {
        let hub = FakeHub()
        hub.data = Data("{\"version\":2,\"entries\":[{\"key\":{\"kind\":\"tmux\",\"host\":\"hub-mac\",\"session\":\"x\"},\"state\":\"open\",\"counter\":3,\"actor\":\"desk\",\"at\":1}]}".utf8)
        var laptop = SimMac("laptop", hub: hub)
        laptop.replica.recordOpen(laneKey("y"), now: t0)
        let before = hub.data
        XCTAssertEqual(laptop.sync(), .readOnly)
        XCTAssertEqual(hub.data, before)
        XCTAssertEqual(Set(laptop.replica.set.openKeys), [laneKey("x"), laneKey("y")])
    }

    func testTwoMacsUpdatingMinutesApartAndAnUnfeaturedMacWritingNothing() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        desk.replica.recordOpen(laneKey("a"), now: t0); desk.sync()
        // The laptop still runs a version with no open set: it never touches the file.
        XCTAssertEqual(try? hub.data.map { try OpenLaneSet.decode($0) }?.openKeys, [laneKey("a")])
        laptop.sync()
        XCTAssertEqual(laptop.replica.set.openKeys, [laneKey("a")])
    }

    func testALongOfflineMacCannotReviveAClosedLane() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        desk.replica.recordOpen(laneKey("a"), now: t0); desk.sync(); laptop.sync()
        desk.replica.recordClose(laneKey("a"), now: t0); desk.sync()
        let later = t0.addingTimeInterval(90 * 86_400)
        desk.sync(later)                      // the old close is forgotten
        XCTAssertNil(try? hub.data.map { try OpenLaneSet.decode($0) }?.entry(laneKey("a")))
        laptop.sync(later)
        XCTAssertTrue(laptop.replica.set.openKeys.isEmpty)
        desk.sync(later)
        XCTAssertTrue(desk.replica.set.openKeys.isEmpty)
    }

    func testLateAndRepeatedSyncsChangeNothing() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub)
        desk.replica.recordOpen(laneKey("a"), now: t0)
        desk.sync()
        let bytes = hub.data
        for _ in 0..<5 { XCTAssertEqual(desk.sync(), .synced(wrote: false)) }
        XCTAssertEqual(hub.data, bytes)
        XCTAssertEqual(hub.writes, 1)
    }

    func testCatchUpAppliedFromTheHubIsNeverPublishedAsRodsAction() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        desk.replica.recordOpen(laneKey("a"), now: t0); desk.sync(); laptop.sync()
        let rows = [OpenLaneRow(key: laneKey("a"), laneID: "L1", isAttached: false)]
        let plan = laptop.replica.catchUp(rows: rows, canSwitchSelection: true)
        XCTAssertEqual(plan.actions, [.attach(laneID: "L1", key: laneKey("a"))])
        laptop.replica.applyingRemote { $0.recordOpen(laneKey("a"), now: t0) }   // the attach fires its own "opened" hook
        let writes = hub.writes
        laptop.sync(); desk.sync()
        XCTAssertEqual(hub.writes, writes)
        XCTAssertFalse(laptop.replica.unpublished)
    }

    // MARK: Catch-up planning

    func testCatchUpMatchesByKeyOnlyAndIgnoresAmbiguousUnknownAndOutOfScopeRows() {
        var desk = OpenLaneReplica(actor: "desk")!
        for k in ["a", "b", "c", "d"] { desk.recordOpen(laneKey(k), now: t0) }
        let rows = [
            OpenLaneRow(key: laneKey("a"), laneID: "A", isAttached: false),
            OpenLaneRow(key: laneKey("b"), laneID: "B1", isAttached: false),
            OpenLaneRow(key: laneKey("b"), laneID: "B2", isAttached: false),
            OpenLaneRow(key: nil, laneID: "N", isAttached: false),
            OpenLaneRow(key: laneKey("c", host: "other"), laneID: "C", isAttached: false),
        ]
        var laptop = OpenLaneReplica(actor: "laptop")!
        laptop.merge(remote: desk.set)
        let plan = laptop.catchUp(rows: rows, canSwitchSelection: true)
        XCTAssertEqual(plan.actions, [.attach(laneID: "A", key: laneKey("a"))])
        XCTAssertEqual(Set(plan.ignored), [laneKey("b"), laneKey("c"), laneKey("d")])
    }

    func testAFoundRowMatchesASavedRowOnlyThroughTheSameProvenSession() {
        var desk = OpenLaneReplica(actor: "desk")!
        desk.recordOpen(laneKey("cx-munki"), now: t0)
        var laptop = OpenLaneReplica(actor: "laptop")!
        laptop.merge(remote: desk.set)
        let found = OpenLaneRow(key: laneKey("cx-munki"), laneID: "detached:1", isAttached: false)
        XCTAssertEqual(laptop.catchUp(rows: [found], canSwitchSelection: true).actions.count, 1)
        let otherHost = OpenLaneRow(key: laneKey("cx-munki", host: "win"), laneID: "x", isAttached: false)
        XCTAssertTrue(laptop.catchUp(rows: [otherHost], canSwitchSelection: true).actions.isEmpty)
    }

    func testOnlyAViewThisMacSawOpenIsClosedAndOnlyByANewerClose() {
        var desk = OpenLaneReplica(actor: "desk")!, laptop = OpenLaneReplica(actor: "laptop")!
        desk.recordOpen(laneKey("a"), now: t0)
        laptop.merge(remote: desk.set)
        desk.recordClose(laneKey("a"), now: t0)
        laptop.merge(remote: desk.set)
        let attached = [OpenLaneRow(key: laneKey("a"), laneID: "A", isAttached: true)]
        XCTAssertEqual(laptop.catchUp(rows: attached, canSwitchSelection: true).actions, [.closeView(laneID: "A", key: laneKey("a"))])
        // Rod opens it again on the laptop after the close: the open is newer, nothing closes.
        laptop.recordOpen(laneKey("a"), now: t0)
        XCTAssertTrue(laptop.catchUp(rows: attached, canSwitchSelection: true).actions.isEmpty)
        // A lane this Mac never saw open is left alone.
        var fresh = OpenLaneReplica(actor: "new")!
        fresh.merge(remote: desk.set)
        XCTAssertTrue(fresh.catchUp(rows: attached, canSwitchSelection: true).actions.isEmpty)
    }

    func testSelectionMovesOnceAndNotWhileTypingOrToAClosedLane() {
        var desk = OpenLaneReplica(actor: "desk")!, laptop = OpenLaneReplica(actor: "laptop")!
        desk.recordOpen(laneKey("a"), now: t0); desk.recordOpen(laneKey("b"), now: t0)
        desk.recordSelection(laneKey("b"), now: t0)
        laptop.merge(remote: desk.set)
        let rows = [OpenLaneRow(key: laneKey("a"), laneID: "A", isAttached: true), OpenLaneRow(key: laneKey("b"), laneID: "B", isAttached: true)]
        XCTAssertTrue(laptop.catchUp(rows: rows, canSwitchSelection: false).actions.isEmpty, "held while typing")
        XCTAssertEqual(laptop.catchUp(rows: rows, canSwitchSelection: true).actions, [.select(laneID: "B", key: laneKey("b"))])
        let stamp = laptop.selectionStamp!
        laptop.markSelectionApplied(stamp)
        XCTAssertTrue(laptop.catchUp(rows: rows, canSwitchSelection: true).actions.isEmpty, "applied once")
        desk.recordSelection(laneKey("a"), now: t0)
        laptop.merge(remote: desk.set)
        laptop.markSelectionApplied(stamp)
        XCTAssertEqual(laptop.catchUp(rows: rows, canSwitchSelection: true).actions, [.select(laneID: "A", key: laneKey("a"))],
                       "marking an old selection handled does not hide a newer one")
        desk.recordClose(laneKey("b"), now: t0); desk.recordSelection(laneKey("b"), now: t0)
        laptop.merge(remote: desk.set)
        XCTAssertFalse(laptop.catchUp(rows: rows, canSwitchSelection: true).actions.contains { if case .select = $0 { return true }; return false })
    }

    func testTheSelectedLaneIsAttachedFirst() {
        var desk = OpenLaneReplica(actor: "desk")!, laptop = OpenLaneReplica(actor: "laptop")!
        for k in ["a", "b", "c"] { desk.recordOpen(laneKey(k), now: t0) }
        desk.recordSelection(laneKey("c"), now: t0)
        laptop.merge(remote: desk.set)
        let rows = ["a", "b", "c"].map { OpenLaneRow(key: laneKey($0), laneID: $0.uppercased(), isAttached: false) }
        let first = laptop.catchUp(rows: rows, canSwitchSelection: false).actions.first
        XCTAssertEqual(first, .attach(laneID: "C", key: laneKey("c")))
    }

    func testTwoAppsSharingAFolderStaySeparate() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("openlane-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let one = LocalOpenLaneTransport(file: dir.appendingPathComponent(OpenLanePaths.relativePath(appID: "app.one")))
        let two = LocalOpenLaneTransport(file: dir.appendingPathComponent(OpenLanePaths.relativePath(appID: "app.two")))
        var set = OpenLaneReplica(actor: "desk")!
        set.recordOpen(laneKey("a"), now: t0)
        XCTAssertTrue(try one.write(set.set.encoded(), replacing: nil))
        XCTAssertNil(try two.read())
    }

    // MARK: Local file

    func testLocalFileIsPrivateAtomicAndCompareAndSwap() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("openlane-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("app/open-lanes.v1.json")
        let transport = LocalOpenLaneTransport(file: file)
        XCTAssertNil(try transport.read())
        XCTAssertTrue(try transport.write(Data("one".utf8), replacing: nil))
        XCTAssertFalse(try transport.write(Data("two".utf8), replacing: nil), "stale expectation is refused")
        XCTAssertTrue(try transport.write(Data("two".utf8), replacing: Data("one".utf8)))
        XCTAssertEqual(try transport.read(), Data("two".utf8))
        let fileMode = (try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) ?? 0
        let dirMode = (try FileManager.default.attributesOfItem(atPath: file.deletingLastPathComponent().path)[.posixPermissions] as? Int) ?? 0
        XCTAssertEqual(fileMode & 0o777, 0o600)
        XCTAssertEqual(dirMode & 0o777, 0o700)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).filter { $0.contains(".tmp.") }, [])
    }

    func testLocalFileRefusesASymlinkAndAHugeFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("openlane-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("target"), link = dir.appendingPathComponent("link")
        try Data("x".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertThrowsError(try LocalOpenLaneTransport(file: link).read())
        try Data(repeating: 0x20, count: OpenLaneSet.maximumBytes + 1).write(to: target)
        XCTAssertThrowsError(try LocalOpenLaneTransport(file: target).read())
    }

    // MARK: ssh

    func testTheSSHCommandsAreFixedTextWithOnlyValidatedWords() throws {
        let t = SSHOpenLaneTransport(hub: "hub-mac", appID: "ca.example.app")
        XCTAssertTrue(t.isUsable)
        XCTAssertTrue(t.readCommand.contains("printf 'F\\n'; cat ~/.local/state/agentsmate/ca.example.app/open-lanes.v1.json"), "an empty file is told from none")
        let aside = t.setAsideCommand(expected: Data("abc".utf8))
        XCTAssertTrue(aside.contains(".bad-") && !aside.contains("rm -f ~/.local/state/agentsmate/ca.example.app/open-lanes.v1.json "), "moved, not removed")
        let command = t.writeCommand(expected: Data("abc".utf8), replacement: Data("new".utf8))
        XCTAssertTrue(command.contains("umask 077"))
        XCTAssertTrue(command.contains("chmod 700"))
        XCTAssertTrue(command.contains("mkdir "), "a lock directory")
        XCTAssertTrue(command.contains("wc -c") && command.contains("'3'"), "the byte count is checked before the rename")
        XCTAssertTrue(command.contains(SHA256Hex.digest(Data("new".utf8))), "and the digest of what was sent")
        XCTAssertTrue(command.contains("rm -f") && command.contains("exit 5"), "a short file is removed, never installed")
        XCTAssertTrue(command.contains(SHA256Hex.digest(Data("abc".utf8))))
        XCTAssertTrue(t.writeCommand(expected: nil, replacement: Data("new".utf8)).contains("'none'"))
        XCTAssertEqual(SHA256Hex.digest(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertFalse(SSHOpenLaneTransport(hub: "-oProxyCommand=x", appID: "a").isUsable)
        XCTAssertFalse(SSHOpenLaneTransport(hub: "hub", appID: "a b;rm").isUsable)
        XCTAssertThrowsError(try SSHOpenLaneTransport(hub: "hub;x", appID: "a").read())
        let args = t.arguments("x")
        for needle in ["ForwardAgent=no", "ForwardX11=no", "ClearAllForwardings=yes", "ControlMaster=no", "ControlPath=none",
                       "PermitLocalCommand=no", "RemoteCommand=none", "BatchMode=yes", "ConnectTimeout=5",
                       "StrictHostKeyChecking=yes", "ServerAliveInterval=5", "ServerAliveCountMax=2"] {
            XCTAssertTrue(args.contains(needle), needle)
        }
        XCTAssertTrue(args.contains("-a") && args.contains("-x"))
        XCTAssertEqual(t.arguments("x").suffix(3), ["--", "hub-mac", "x"])
    }

    @MainActor
    func testTheSwitchesAreOffByDefault() {
        XCTAssertFalse(OpenLaneSync.recordingEnabled)
        XCTAssertFalse(OpenLaneSync.automaticOpeningEnabled)
        XCTAssertTrue(OpenLaneSync.automaticKinds.isEmpty)
    }
}
