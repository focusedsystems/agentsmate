import XCTest
@testable import AgentsMate

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

/// The hub's file, in memory, with faults a test can switch on.
final class FakeHub: OpenLaneTransport, @unchecked Sendable {
    let lock = NSLock()
    var data: Data?
    var unreachable = false
    var conflictsToInject = 0
    /// When set, a read waits on it (off the main actor), to hold a round in flight.
    var blockReads: DispatchSemaphore?
    private(set) var writes = 0
    private(set) var reads = 0

    func read() throws -> Data? {
        if let blockReads { blockReads.wait() }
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
    mutating func sync(_ now: Date = t0, attached: [OpenLaneKey] = []) -> OpenLaneSyncEngine.Outcome {
        engine.sync(&replica, now: now) { $0.seed(confirmedOpen: attached) }
    }
    mutating func act(_ body: (inout OpenLaneReplica) -> Void) { body(&replica); engine.persist(replica) }
    /// SIGKILL and relaunch: only what was saved comes back.
    mutating func relaunch() { replica = cache.snapshot?.replica ?? OpenLaneReplica(actor: replica.installID)! }
    var hubBoard: OpenLaneBoard? { hub.data.flatMap { try? OpenLaneBoard.decode($0) } }
}

private func rows(_ keys: [OpenLaneKey], attached: Bool) -> [OpenLaneRow] {
    keys.map { OpenLaneRow(key: $0, laneID: "L-" + ($0.session ?? ""), isAttached: attached) }
}

final class OpenLaneSyncTests: XCTestCase {
    func testDesktopToLaptopAndBackWithSelection() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        let a = laneKey("inventory-2"), b = laneKey("cx-sample"), c = laneKey("claude-found", kind: "claude-bg")
        desk.act { for k in [a, b, c] { $0.recordOpen(k) }; $0.recordSelection(b) }
        desk.sync(); laptop.sync()
        XCTAssertEqual(Set(laptop.replica.board.openKeys), [a, b, c])
        XCTAssertEqual(laptop.replica.board.selection?.key, b)
        laptop.act { $0.recordClose(c); $0.recordSelection(a) }
        laptop.sync(); desk.sync()
        XCTAssertEqual(Set(desk.replica.board.openKeys), [a, b])
        XCTAssertEqual(desk.replica.board.selection?.key, a)
    }

    func testAnOpenMadeOfflineIsNotUndoneByAnOlderCloseFromTheOtherMac() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        let x = laneKey("x")
        desk.act { $0.recordOpen(x) }; desk.sync(); laptop.sync()
        hub.unreachable = true
        desk.act { $0.recordClose(x) }
        laptop.act { $0.recordClose(x); $0.recordOpen(x) }       // The person closes and reopens it on the offline laptop
        hub.unreachable = false
        desk.sync(); laptop.sync()
        XCTAssertEqual(hub.data.flatMap { try? OpenLaneBoard.decode($0) }?.openKeys, [x])
        let plan = laptop.replica.catchUp(rows: rows([x], attached: true), canSwitchSelection: true)
        XCTAssertTrue(plan.actions.isEmpty, "the view the person just opened is not closed")
        desk.sync()
        XCTAssertEqual(desk.replica.board.openKeys, [x])
    }

    func testARealLaterCloseStillClosesTheOtherMacsView() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        let x = laneKey("x")
        laptop.act { $0.recordOpen(x) }; laptop.sync(); desk.sync()
        desk.act { $0.recordClose(x) }; desk.sync(); laptop.sync()
        XCTAssertEqual(laptop.replica.catchUp(rows: rows([x], attached: true), canSwitchSelection: true).actions,
                       [.closeView(laneID: "L-x", key: x)])
    }

    func testACloseMadeOfflineLosesToANewerChangeOnTheHubAndTheLaneStaysOpen() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        let x = laneKey("x")
        desk.act { $0.recordOpen(x) }; desk.sync(); laptop.sync()
        hub.unreachable = true
        laptop.act { $0.recordClose(x) }
        desk.act { $0.recordClose(x); $0.recordOpen(x) }        // closed and reopened meanwhile: a newer change
        hub.unreachable = false
        desk.sync(); laptop.sync()
        XCTAssertEqual(hub.data.flatMap { try? OpenLaneBoard.decode($0) }?.openKeys, [x], "staying open is the harmless direction")
    }

    func testALongOfflineMacClosesViewsTheHubNoLongerListsAndCannotBringBackAClosedLane() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        let x = laneKey("x"), y = laneKey("y")
        desk.act { $0.recordOpen(x); $0.recordOpen(y) }; desk.sync(); laptop.sync()
        for _ in 0..<200 { desk.act { $0.recordClose(x) }; desk.sync(); desk.act { $0.recordOpen(x) }; desk.sync() }
        desk.act { $0.recordClose(x) }; desk.sync()
        let later = t0.addingTimeInterval(400 * 86_400)
        laptop.sync(later)
        let plan = laptop.replica.catchUp(rows: rows([x, y], attached: true), canSwitchSelection: true)
        XCTAssertEqual(plan.actions, [.closeView(laneID: "L-x", key: x)])
        XCTAssertEqual(hub.data.flatMap { try? OpenLaneBoard.decode($0) }?.openKeys, [y], "x was not brought back")
    }

    func testAMacThatLostItsStateOpensWhatTheHubListsAndClosesNothing() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub)
        let x = laneKey("x"), y = laneKey("y")
        desk.act { $0.recordOpen(x) }; desk.sync()
        var fresh = SimMac("laptop-reinstalled", hub: hub)
        fresh.sync(attached: [y])
        let plan = fresh.replica.catchUp(rows: [OpenLaneRow(key: x, laneID: "L-x", isAttached: false), OpenLaneRow(key: y, laneID: "L-y", isAttached: true)],
                                         canSwitchSelection: true)
        XCTAssertEqual(plan.actions, [.attach(laneID: "L-x", key: x)], "y, which it had open, was added to the hub, not closed")
        XCTAssertEqual(Set(hub.data.flatMap { try? OpenLaneBoard.decode($0) }?.openKeys ?? []), [x, y])
    }

    func testFirstRunOnEitherMacFirstNeverReplacesTheOthersLanes() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        laptop.sync(attached: [laneKey("l1")])
        desk.sync(attached: [laneKey("d1"), laneKey("d2")])
        laptop.sync(); desk.sync()
        XCTAssertEqual(Set(desk.replica.board.openKeys), [laneKey("l1"), laneKey("d1"), laneKey("d2")])
        XCTAssertEqual(desk.replica.board.openKeys, laptop.replica.board.openKeys)
    }

    func testAnEmptyLaptopLaunchWritesAndClosesNothing() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        desk.act { $0.recordOpen(laneKey("a")) }; desk.sync()
        let before = hub.data
        laptop.sync(attached: [])
        XCTAssertEqual(hub.data, before)
        XCTAssertEqual(laptop.replica.catchUp(rows: [], canSwitchSelection: true).actions, [])
        XCTAssertTrue(laptop.replica.queue.isEmpty)
    }

    func testACrashAtEveryStepLosesNothingAndRepeatsHarmlessly() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub)
        let a = laneKey("a")
        desk.act { $0.recordOpen(a) }
        desk.relaunch()                                         // SIGKILL before any sync: the queue was saved with the action
        XCTAssertEqual(desk.replica.queue.count, 1)
        desk.sync()
        XCTAssertEqual(desk.hubBoard?.openKeys, [a])
        // A crash after the hub was written but before the cache was: the action is replayed.
        var again = SimMac("desk", hub: hub)
        again.act { $0.recordOpen(a) }
        let stale = again.cache.snapshot
        again.sync()
        again.cache.snapshot = stale
        again.relaunch()
        again.sync()
        XCTAssertEqual(again.hubBoard?.openKeys, [a])
        XCTAssertEqual(again.hubBoard?.lanes.count, 1)
    }

    func testAnUnreadableOrNewerFileIsNeverMovedRepairedOrOverwritten() {
        let bad: [(String, Data)] = [
            ("corrupt", Data("{{{".utf8)),
            ("oversized", Data(repeating: 0x20, count: OpenLaneBoard.maximumBytes + 5)),
            ("empty", Data()),
            ("implausible", Data("{\"version\":1,\"revision\":3,\"lanes\":[{\"key\":{\"kind\":\"tmux\",\"host\":\"h\",\"session\":\"x\"},\"n\":900}]}".utf8)),
        ]
        for (name, content) in bad {
            let hub = FakeHub()
            var desk = SimMac("desk", hub: hub)
            desk.act { $0.recordOpen(laneKey("a")) }
            hub.data = content
            if case .paused = desk.sync() {} else { XCTFail("\(name) should pause") }
            XCTAssertEqual(hub.data, content, "\(name): left exactly as it was")
            XCTAssertEqual(desk.replica.queue.count, 1, "\(name): the person's action is kept to publish later")
        }
        let hub = FakeHub()
        hub.data = Data("{\"version\":2,\"revision\":1,\"lanes\":[{\"key\":{\"kind\":\"tmux\",\"host\":\"hub-mac\",\"session\":\"x\"},\"n\":1}]}".utf8)
        var older = SimMac("laptop", hub: hub)
        older.act { $0.recordOpen(laneKey("y")) }
        let before = hub.data
        XCTAssertEqual(older.sync(), .readOnly)
        XCTAssertEqual(hub.data, before)
        XCTAssertEqual(older.replica.board.openKeys, [laneKey("x")])
    }

    func testAMissingFileIsCreatedFromLocalOpensAndAVanishedOneClosesNoViews() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub)
        let a = laneKey("a")
        XCTAssertEqual(desk.sync(), .synced(wrote: false), "nothing to write: no file is made")
        XCTAssertNil(hub.data)
        desk.act { $0.recordOpen(a) }
        XCTAssertEqual(desk.sync(), .synced(wrote: true))
        hub.data = nil                                          // the file is deleted
        desk.sync(attached: [a])
        XCTAssertEqual(desk.hubBoard?.openKeys, [a], "made again from what this Mac has open")
        XCTAssertTrue(desk.replica.catchUp(rows: rows([a], attached: true), canSwitchSelection: true).actions.isEmpty)
    }

    func testAHubAtTheRevisionLimitPausesAndKeepsTheQueueAndTheCache() throws {
        for revision in [OpenLaneBoard.maximumRevision - 1, OpenLaneBoard.maximumRevision] {
            let hub = FakeHub()
            var desk = SimMac("desk", hub: hub)
            desk.act { $0.recordOpen(laneKey("a")); $0.recordSelection(laneKey("a")) }
            let queued = desk.replica.queue
            let raw = Data("{\"version\":1,\"revision\":\(revision),\"lanes\":[]}".utf8)
            hub.data = raw
            if case .paused = desk.sync() {} else { return XCTFail("paused at \(revision)") }
            XCTAssertEqual(hub.data, raw)
            XCTAssertEqual(desk.replica.queue, queued, "the queue in memory is intact")
            XCTAssertEqual(desk.cache.snapshot?.queue, queued, "and the one saved")
            XCTAssertEqual(desk.replica.effective.openKeys, [laneKey("a")], "the lanes shown still reflect what the person did")
        }
        var board = OpenLaneBoard(revision: OpenLaneBoard.maximumRevision - 1)
        XCTAssertFalse(board.canBeChanged)
        XCTAssertFalse(board.replay([.init(.open, laneKey("a"))]))
    }

    func testAnUnreachableHubKeepsTheLastGoodCopy() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub)
        desk.act { $0.recordOpen(laneKey("a")) }; desk.sync()
        hub.unreachable = true
        desk.act { $0.recordOpen(laneKey("b")) }
        if case .offline = desk.sync() {} else { XCTFail() }
        XCTAssertEqual(desk.replica.board.openKeys, [laneKey("a")])
        XCTAssertEqual(desk.replica.queue.count, 1)
        hub.unreachable = false
        desk.sync()
        XCTAssertEqual(desk.hubBoard?.openKeys.count, 2)
    }

    func testCompetingWritesRetryAndAnActionIsNeverLostToAFailedWrite() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        desk.act { $0.recordOpen(laneKey("a")) }
        laptop.act { $0.recordOpen(laneKey("b")) }
        hub.conflictsToInject = 2
        desk.sync(); laptop.sync(); desk.sync()
        XCTAssertEqual(Set(desk.replica.board.openKeys), [laneKey("a"), laneKey("b")])
        hub.conflictsToInject = 100
        desk.act { $0.recordClose(laneKey("a")); $0.recordOpen(laneKey("c")) }
        XCTAssertEqual(desk.sync(), .contended)
        XCTAssertEqual(desk.replica.queue.count, 2, "both actions are still queued, to publish later")
    }

    func testApplyingTheHubsListIsNeverQueuedAsThePersonsAction() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        desk.act { $0.recordOpen(laneKey("a")) }; desk.sync(); laptop.sync()
        XCTAssertTrue(laptop.replica.queue.isEmpty)
        let writes = hub.writes
        for _ in 0..<5 { laptop.sync(); desk.sync() }
        XCTAssertEqual(hub.writes, writes)
    }

    func testWhatTheSyncCarriedIsNotLostWhenThePersonActsWhileItRuns() {
        let hub = FakeHub()
        let x = laneKey("x"), y = laneKey("y")
        var mac = SimMac("laptop", hub: hub)
        mac.act { $0.recordOpen(x) }
        // A sync starts on a copy that carries the open; meanwhile the person takes x back and opens y.
        var copy = mac.replica
        let carried = copy.queue
        mac.act { $0.recordClose(x); $0.recordOpen(y) }
        XCTAssertEqual(mac.replica.queue.map(\.kind), [.open], "the unpublished open was simply taken back")
        XCTAssertEqual(mac.engine.sync(&copy, now: t0), .synced(wrote: true))
        mac.replica.rebase(onto: copy, carried: carried)
        XCTAssertEqual(mac.replica.queue.map(\.kind), [.open, .close],
                       "x was published, so taking it back becomes a close; y is still to send")
        mac.sync()
        XCTAssertEqual(mac.hubBoard?.openKeys, [y])
    }

    func testSharingTurnedOffDuringARoundWritesNothingAndDiscardsWhatWasUnsent() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub)
        desk.act { $0.recordOpen(laneKey("a")) }
        var copy = desk.replica
        let outcome = desk.engine.sync(&copy, now: t0, canWrite: { false })
        if case .paused = outcome {} else { XCTFail("paused, not written") }
        XCTAssertNil(hub.data)
        XCTAssertEqual(hub.writes, 0)
        desk.replica.discardUnsent()
        XCTAssertTrue(desk.replica.queue.isEmpty, "not uploaded if it is turned on again later")
        XCTAssertEqual(desk.sync(), .synced(wrote: false))
        XCTAssertNil(hub.data)
    }

    func testASessionRecordIsKeptForAnOpenLaneOnlyAndReachesTheOtherMac() {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        let x = laneKey("x")
        let rec = OpenLaneBoard.SessionRecord(id: "$3", created: 1_700_000_000, serverPID: 55, serverStart: 1_699_000_000, columns: 100, rows: 40)!
        desk.act { XCTAssertFalse($0.recordIdentity(x, rec), "a lane that is not open has none") }
        desk.act { $0.recordOpen(x) }
        desk.act { XCTAssertTrue($0.recordIdentity(x, rec)); XCTAssertFalse($0.recordIdentity(x, rec)) }
        desk.sync(); laptop.sync()
        XCTAssertEqual(laptop.replica.board.lane(x)?.session, rec)
    }

    // MARK: A file that went backwards or was replaced closes nothing

    private func twoMacsWithTwoOpenLanes() -> (hub: FakeHub, desk: SimMac, laptop: SimMac, x: OpenLaneKey, y: OpenLaneKey) {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        let x = laneKey("x"), y = laneKey("y")
        desk.act { $0.recordOpen(x); $0.recordOpen(y) }
        desk.sync(); laptop.sync()
        desk.act { $0.recordClose(y); $0.recordOpen(y) }; desk.sync(); laptop.sync()
        return (hub, desk, laptop, x, y)
    }

    func testAFileRolledBackToAnOlderRevisionClosesNothingAndIsReseededFromWhatIsOpen() throws {
        var (hub, desk, laptop, x, y) = twoMacsWithTwoOpenLanes()
        XCTAssertGreaterThan(laptop.replica.knownRevision, 1)
        hub.data = try OpenLaneBoard(revision: 1, lanes: [], epoch: laptop.replica.knownEpoch).encoded()
        laptop.sync(attached: [x, y])
        let plan = laptop.replica.catchUp(rows: rows([x, y], attached: true), canSwitchSelection: true)
        XCTAssertTrue(plan.actions.isEmpty, "nothing closes because the file went backwards")
        XCTAssertEqual(Set(laptop.hubBoard?.openKeys ?? []), [x, y], "and what this Mac has open is added back")
        _ = desk
    }

    func testAnEmptyReplacementFileUnderANewIdClosesNothing() throws {
        var (hub, _, laptop, x, y) = twoMacsWithTwoOpenLanes()
        hub.data = try OpenLaneBoard(revision: 9, lanes: [], epoch: OpenLaneBoard.newEpoch()).encoded()
        laptop.sync(attached: [x, y])
        XCTAssertTrue(laptop.replica.catchUp(rows: rows([x, y], attached: true), canSwitchSelection: true).actions.isEmpty)
        XCTAssertEqual(Set(laptop.hubBoard?.openKeys ?? []), [x, y])
    }

    func testANewIdWithLanesAddsToWhatThisMacHasAndClosesNothing() throws {
        var (hub, _, laptop, x, y) = twoMacsWithTwoOpenLanes()
        let z = laneKey("z")
        var other = OpenLaneBoard(epoch: OpenLaneBoard.newEpoch())
        other.replay([.init(.open, z)])
        hub.data = try other.encoded()
        laptop.sync(attached: [x, y])
        XCTAssertTrue(laptop.replica.catchUp(rows: rows([x, y, z], attached: true), canSwitchSelection: true).actions.isEmpty)
        XCTAssertEqual(Set(laptop.hubBoard?.openKeys ?? []), [x, y, z])
    }

    func testAnOrdinaryNewerFileStillClosesWhatAnotherMacClosed() {
        var (_, desk, laptop, x, y) = twoMacsWithTwoOpenLanes()
        desk.act { $0.recordClose(x) }; desk.sync(); laptop.sync(attached: [x, y])
        XCTAssertEqual(laptop.replica.catchUp(rows: rows([x, y], attached: true), canSwitchSelection: true).actions, [.closeView(laneID: "L-x", key: x)])
    }

    // MARK: Catch-up planning

    func testCatchUpMatchesByKeyOnlyAndIgnoresAmbiguousUnknownAndOutOfScopeRows() {
        var desk = OpenLaneReplica(actor: "desk")!
        for k in ["a", "b", "c", "d"] { desk.recordOpen(laneKey(k)) }
        var hub = OpenLaneBoard(); hub.replay(desk.queue)
        var laptop = OpenLaneReplica(actor: "laptop")!
        laptop.take(hub)
        let rs = [
            OpenLaneRow(key: laneKey("a"), laneID: "A", isAttached: false),
            OpenLaneRow(key: laneKey("b"), laneID: "B1", isAttached: false),
            OpenLaneRow(key: laneKey("b"), laneID: "B2", isAttached: false),
            OpenLaneRow(key: nil, laneID: "N", isAttached: false),
            OpenLaneRow(key: laneKey("c", host: "other"), laneID: "C", isAttached: false),
        ]
        let plan = laptop.catchUp(rows: rs, canSwitchSelection: true)
        XCTAssertEqual(plan.actions, [.attach(laneID: "A", key: laneKey("a"))])
        XCTAssertEqual(Set(plan.ignored), [laneKey("b"), laneKey("c"), laneKey("d")])
    }

    func testAFoundRowMatchesASavedRowOnlyThroughTheSameProvenSession() {
        var hub = OpenLaneBoard(); hub.replay([.init(.open, laneKey("cx-sample"))])
        var laptop = OpenLaneReplica(actor: "laptop")!
        laptop.take(hub)
        XCTAssertEqual(laptop.catchUp(rows: [OpenLaneRow(key: laneKey("cx-sample"), laneID: "detached:1", isAttached: false)], canSwitchSelection: true).actions.count, 1)
        XCTAssertTrue(laptop.catchUp(rows: [OpenLaneRow(key: laneKey("cx-sample", host: "win"), laneID: "x", isAttached: false)], canSwitchSelection: true).actions.isEmpty)
    }

    func testSelectionMovesOnceNotWhileTypingAndNotToAnUnattachedLane() {
        var hub = OpenLaneBoard()
        hub.replay([.init(.open, laneKey("a")), .init(.open, laneKey("b"))]); hub.replay([.init(.select, laneKey("b"), epoch: hub.epoch, laneToken: hub.lane(laneKey("b"))?.token)])
        var laptop = OpenLaneReplica(actor: "laptop")!
        laptop.take(hub)
        let attached = rows([laneKey("a"), laneKey("b")], attached: true)
        XCTAssertTrue(laptop.catchUp(rows: attached, canSwitchSelection: false).actions.isEmpty)
        XCTAssertTrue(laptop.catchUp(rows: rows([laneKey("a"), laneKey("b")], attached: false), canSwitchSelection: true).actions
            .allSatisfy { if case .select = $0 { return false }; return true }, "an unattached lane is not selected")
        XCTAssertEqual(laptop.catchUp(rows: attached, canSwitchSelection: true).actions, [.select(laneID: "L-b", key: laneKey("b"))])
        laptop.markSelectionApplied(hub.selection!.n)
        XCTAssertTrue(laptop.catchUp(rows: attached, canSwitchSelection: true).actions.isEmpty)
        hub.replay([.init(.select, laneKey("a"), seenN: hub.selection!.n, epoch: hub.epoch, laneToken: hub.lane(laneKey("a"))?.token)])
        laptop.take(hub)
        XCTAssertEqual(laptop.catchUp(rows: attached, canSwitchSelection: true).actions, [.select(laneID: "L-a", key: laneKey("a"))],
                       "a newer selection is not hidden by an older one being handled")
    }

    func testTheSelectedLaneIsAttachedFirst() {
        var hub = OpenLaneBoard()
        hub.replay(["a", "b", "c"].map { .init(.open, laneKey($0)) }); hub.replay([.init(.select, laneKey("c"), epoch: hub.epoch, laneToken: hub.lane(laneKey("c"))?.token)])
        var laptop = OpenLaneReplica(actor: "laptop")!
        laptop.take(hub)
        XCTAssertEqual(laptop.catchUp(rows: rows(["a", "b", "c"].map { laneKey($0) }, attached: false), canSwitchSelection: false).actions.first,
                       .attach(laneID: "L-c", key: laneKey("c")))
    }

    func testALaneThePersonOpenedHereIsNeverClosedBeforeTheHubConfirmsIt() {
        var laptop = OpenLaneReplica(actor: "laptop")!
        laptop.take(OpenLaneBoard())
        laptop.recordOpen(laneKey("x"))                         // queued, not confirmed
        XCTAssertTrue(laptop.catchUp(rows: rows([laneKey("x")], attached: true), canSwitchSelection: true).actions.isEmpty)
        // Taking the open back before it reached the hub just drops it.
        laptop.recordClose(laneKey("x"))
        XCTAssertTrue(laptop.queue.isEmpty)
    }

    // MARK: Files

    func testAppsThatShareAFolderStaySeparate() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("openlane-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let one = LocalOpenLaneTransport(file: dir.appendingPathComponent(OpenLanePaths.relativePath(appID: "app.one")))
        let two = LocalOpenLaneTransport(file: dir.appendingPathComponent(OpenLanePaths.relativePath(appID: "app.two")))
        var b = OpenLaneBoard(); b.replay([.init(.open, laneKey("a"))])
        XCTAssertTrue(try one.write(b.encoded(), replacing: nil))
        XCTAssertNil(try two.read())
    }

    func testLocalFileIsPrivateAtomicCompareAndSwapAndSharesTheSshLock() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("openlane-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("app/open-lanes.v1.json")
        let transport = LocalOpenLaneTransport(file: file, lockTimeout: 0.3)
        XCTAssertNil(try transport.read())
        XCTAssertTrue(try transport.write(Data("one".utf8), replacing: nil))
        XCTAssertFalse(try transport.write(Data("two".utf8), replacing: nil))
        XCTAssertTrue(try transport.write(Data("two".utf8), replacing: Data("one".utf8)))
        XCTAssertEqual(try transport.read(), Data("two".utf8))
        let mode = { (p: String) in ((try? FileManager.default.attributesOfItem(atPath: p)[.posixPermissions] as? Int) ?? 0) & 0o777 }
        XCTAssertEqual(mode(file.path), 0o600)
        XCTAssertEqual(mode(file.deletingLastPathComponent().path), 0o700)
        // The ssh transport's lock directory held by another writer excludes this one too.
        let lock = file.deletingLastPathComponent().appendingPathComponent(".open-lanes.lock.d").path
        XCTAssertEqual(mkdir(lock, 0o700), 0)
        XCTAssertThrowsError(try transport.write(Data("three".utf8), replacing: Data("two".utf8)))
        rmdir(lock)
        XCTAssertTrue(try transport.write(Data("three".utf8), replacing: Data("two".utf8)))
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
        try Data(repeating: 0x20, count: OpenLaneBoard.maximumBytes + 1).write(to: target)
        XCTAssertThrowsError(try LocalOpenLaneTransport(file: target).read())
    }

    func testTheSSHCommandsAreFixedTextThatNeverInstallsAShortFile() throws {
        let t = SSHOpenLaneTransport(hub: "hub-mac", appID: "ca.example.app")
        XCTAssertTrue(t.isUsable)
        XCTAssertTrue(t.readCommand.contains("printf 'F\\n'; cat ~/.local/state/agentsmate/ca.example.app/open-lanes.v1.json"), "an empty file is told from none")
        let command = t.writeCommand(expected: Data("abc".utf8), replacement: Data("new".utf8))
        XCTAssertTrue(command.contains("umask 077") && command.contains("chmod 700"))
        XCTAssertTrue(command.contains(".open-lanes.lock.d"), "the lock directory the local transport takes")
        XCTAssertTrue(command.contains(SHA256Hex.digest(Data("abc".utf8))))
        XCTAssertTrue(command.contains("wc -c") && command.contains("'3'") && command.contains(SHA256Hex.digest(Data("new".utf8))))
        XCTAssertTrue(command.contains("rm -f") && command.contains("exit 5"))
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
        XCTAssertEqual(args.suffix(3), ["--", "hub-mac", "x"])
    }

    @MainActor
    func testTheSwitchesAreOffByDefault() {
        XCTAssertFalse(OpenLaneSync.recordingEnabled)
        XCTAssertFalse(OpenLaneSync.automaticOpeningEnabled)
        XCTAssertTrue(OpenLaneSync.automaticKinds.isEmpty)
    }
}
