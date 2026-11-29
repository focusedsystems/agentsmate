import XCTest
@testable import AgentsMate

/// A hub file that was replaced, restored or lost must close nothing, carry no stale numbers, and be seeded again;
/// and every replica transition sets every field that has to move with it.
final class OpenLaneReplacementTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func key(_ s: String) -> OpenLaneKey { laneKey(s) }

    private func contactedReplica(_ keys: [OpenLaneKey]) -> (OpenLaneReplica, OpenLaneBoard) {
        var board = OpenLaneBoard()
        board.replay(keys.map { .init(.open, $0) })
        var r = OpenLaneReplica(actor: "laptop")!
        r.take(board)
        return (r, board)
    }

    // MARK: 1. a replaced file in a newer format

    func testAReplacedNewerFormatFileIsNotAContinuationAndIsSeededOnceWritable() throws {
        let hub = FakeHub()
        var laptop = SimMac("laptop", hub: hub)
        let x = key("x")
        laptop.act { $0.recordOpen(x) }
        laptop.sync(attached: [x])
        XCTAssertFalse(laptop.replica.needsSeed)
        var replaced = OpenLaneBoard(revision: 7, lanes: [], epoch: OpenLaneBoard.newEpoch())
        replaced.version = OpenLaneBoard.currentVersion + 1
        hub.data = try replaced.encoded()
        XCTAssertEqual(laptop.sync(attached: [x]), .readOnly)
        XCTAssertEqual(laptop.replica.knownEpoch, replaced.epoch)
        XCTAssertTrue(laptop.replica.confirmed.isEmpty, "nothing is closed for what the old file listed")
        XCTAssertTrue(laptop.replica.needsSeed, "the re-seed waits for the file to be writable")
        XCTAssertTrue(laptop.replica.catchUp(rows: [OpenLaneRow(key: x, laneID: "L-x", isAttached: true)], canSwitchSelection: true).actions.isEmpty)
        var writable = OpenLaneBoard(revision: 7, lanes: [], epoch: replaced.epoch)
        writable.version = OpenLaneBoard.currentVersion
        hub.data = try writable.encoded()
        XCTAssertEqual(laptop.sync(attached: [x]), .synced(wrote: true))
        XCTAssertEqual(laptop.hubBoard?.openKeys, [x])
        XCTAssertFalse(laptop.replica.needsSeed)
    }

    // MARK: 2. cache generation gate

    func testASaveFromARoundStartedBeforeDisableCannotLandAfterIt() throws {
        let base = MemoryCache()
        let gate = OpenLaneCacheGate(base: base)
        let round = gate.cache()
        let (r, _) = contactedReplica([key("x")])
        var cleared = r; cleared.discardUnsent()
        try gate.disable(saving: OpenLaneSnapshot(cleared))
        try round.save(OpenLaneSnapshot(r))
        XCTAssertEqual(base.snapshot, OpenLaneSnapshot(cleared), "the stale round's save is refused")
        try gate.cache().save(OpenLaneSnapshot(r))
        XCTAssertEqual(base.snapshot, OpenLaneSnapshot(r), "a round started after is saved")
    }

    func testARoundBoundToAnOlderGenerationSavesNothingAfterAdvance() {
        let hub = FakeHub()
        let base = MemoryCache()
        let gate = OpenLaneCacheGate(base: base)
        var r = OpenLaneReplica(actor: "laptop")!
        let round = gate.cache()
        gate.advance()
        XCTAssertEqual(OpenLaneSyncEngine(transport: hub, cache: nil).sync(&r, now: t0, cache: round), .synced(wrote: false))
        XCTAssertNil(base.snapshot, "the engine saved into the round's cache, which is refused")
        var fresh = OpenLaneReplica(actor: "laptop")!
        _ = OpenLaneSyncEngine(transport: hub, cache: nil).sync(&fresh, now: t0, cache: gate.cache())
        XCTAssertNotNil(base.snapshot)
    }

    func testDisableAndSavesAreSerialisedUnderOneLock() async throws {
        let base = MemoryCache()
        let gate = OpenLaneCacheGate(base: base)
        let (r, _) = contactedReplica([key("x")])
        var discarded = r; discarded.discardUnsent()
        let cleared = discarded
        let round = gate.cache()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<200 { group.addTask { try? round.save(OpenLaneSnapshot(r)) } }
            group.addTask { _ = try? gate.disable(saving: OpenLaneSnapshot(cleared)) }
        }
        try round.save(OpenLaneSnapshot(r))
        XCTAssertNotEqual(base.snapshot, OpenLaneSnapshot(r), "after the disable returns, the old round never lands")
    }

    // MARK: 3. queued close from another file

    func testAQueuedCloseFromTheOldFileDoesNotHitAReusedNumberInTheNewOne() {
        var (r, board) = contactedReplica([key("x"), key("y")])
        r.recordClose(key("x"))
        let n = board.lane(key("x"))!.n
        r.hubWasReplaced()
        XCTAssertTrue(r.queue.filter(\.dependsOnFile).isEmpty)
        // The new file has a different lane under the same number, and a close that survived would hit it.
        var fresh = OpenLaneBoard(epoch: OpenLaneBoard.newEpoch())
        fresh.replay([.init(.open, key("x"))])
        XCTAssertEqual(fresh.lane(key("x"))?.n, n == 1 ? 1 : fresh.lane(key("x"))?.n)
        var next = fresh
        next.replay([.init(.close, key("x"), seenN: fresh.lane(key("x"))!.n, epoch: board.epoch)])
        XCTAssertNotNil(next.lane(key("x")), "a close stamped with another file's id is refused by replay")
        r.take(fresh)
        XCTAssertNotNil(r.effective.lane(key("x")))
    }

    func testOpensCarryOverAReplacementButSelectionsAndClosesDoNot() {
        var (r, _) = contactedReplica([key("x")])
        r.recordOpen(key("n")); r.recordSelection(key("x")); r.recordClose(key("x"))
        r.hubWasMissing()
        XCTAssertEqual(r.queue.map(\.kind), [.open])
    }

    // MARK: 4. rebase

    func testAReplacementIsDetectedAfterSyncOnACopyAndRebase() throws {
        let hub = FakeHub()
        var desk = SimMac("desk", hub: hub), laptop = SimMac("laptop", hub: hub)
        let x = key("x")
        desk.act { $0.recordOpen(x) }; desk.sync()
        for _ in 0..<4 { desk.act { $0.recordClose(x) }; desk.sync(); desk.act { $0.recordOpen(x) }; desk.sync() }
        var copy = laptop.replica
        _ = laptop.engine.sync(&copy, now: t0)
        laptop.replica.rebase(onto: copy, carried: laptop.replica.queue)
        XCTAssertEqual(laptop.replica.knownRevision, copy.knownRevision)
        XCTAssertGreaterThan(laptop.replica.knownRevision, 4)
        let epoch = laptop.replica.knownEpoch
        hub.data = try OpenLaneBoard(revision: 2, lanes: [], epoch: epoch).encoded()
        XCTAssertTrue(laptop.replica.isReplacement(by: try OpenLaneBoard.decode(hub.data!)), "a lower revision under the same id is seen")
    }

    func testAnAcceptedReplacementIsNotDetectedASecondTimeAfterRebase() throws {
        let hub = FakeHub()
        var laptop = SimMac("laptop", hub: hub)
        let x = key("x")
        laptop.act { $0.recordOpen(x) }; laptop.sync(attached: [x])
        let old = laptop.replica
        hub.data = try OpenLaneBoard(revision: 1, lanes: [], epoch: OpenLaneBoard.newEpoch()).encoded()
        var copy = laptop.replica
        _ = laptop.engine.sync(&copy, now: t0) { $0.seed(confirmedOpen: [x]) }
        laptop.replica.rebase(onto: copy, carried: old.queue)
        XCTAssertEqual(laptop.replica.knownEpoch, copy.knownEpoch)
        XCTAssertEqual(laptop.replica.lineage, copy.lineage)
        let current = try OpenLaneBoard.decode(hub.data!)
        XCTAssertFalse(laptop.replica.isReplacement(by: current))
        XCTAssertEqual(laptop.sync(attached: [x]), .synced(wrote: false))
    }

    func testAnOlderSnapshotThatHadContactStartsFromItsSavedBoard() throws {
        let (r, board) = contactedReplica([key("x")])
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(OpenLaneSnapshot(r))) as! [String: Any]
        json.removeValue(forKey: "knownEpoch"); json.removeValue(forKey: "knownRevision"); json.removeValue(forKey: "needsSeed")
        let loaded = try JSONDecoder().decode(OpenLaneSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(loaded.knownEpoch, board.epoch)
        XCTAssertEqual(loaded.knownRevision, board.revision)
        XCTAssertFalse(loaded.needsSeed)
    }

    // MARK: every transition sets every field

    private struct Fields: Equatable {
        var board: OpenLaneBoard; var confirmed: [String: UInt64]; var queue: [OpenLaneReplica.Action]
        var applied: UInt64?; var contacted: Bool; var epoch: String?; var revision: UInt64; var needsSeed: Bool; var lineage: UInt64; var person: Set<String>
        init(_ r: OpenLaneReplica) {
            board = r.board; confirmed = r.confirmed; queue = r.queue; applied = r.appliedSelectionN; contacted = r.contacted
            epoch = r.knownEpoch; revision = r.knownRevision; needsSeed = r.needsSeed; lineage = r.lineage; person = r.openedByPerson
        }
    }

    private func busyReplica() -> OpenLaneReplica {
        var (r, _) = contactedReplica([key("x"), key("y")])
        r.markSelectionApplied(5)
        r.recordClose(key("x")); r.recordSelection(key("y")); r.recordOpen(key("z"))
        return r
    }

    func testTakingAContinuationSetsEveryField() {
        var r = busyReplica()
        var hub = r.board; hub.replay([.init(.open, key("q"))])
        let before = Fields(r); XCTAssertFalse(r.take(hub)); let f = Fields(r)
        XCTAssertEqual(f.board, hub); XCTAssertEqual(f.confirmed[key("q").canonical], hub.lane(key("q"))!.n)
        XCTAssertEqual(f.queue.map(\.id), before.queue.map(\.id)); XCTAssertEqual(f.applied, before.applied)
        XCTAssertTrue(f.contacted); XCTAssertEqual(f.epoch, hub.epoch); XCTAssertEqual(f.revision, max(before.revision, hub.revision))
        XCTAssertEqual(f.needsSeed, before.needsSeed); XCTAssertEqual(f.lineage, before.lineage); XCTAssertEqual(f.person, before.person)
    }

    /// Every board read from the hub goes through `take`, which drops a replaced file first; nothing else can absorb one.
    func testTakingAReplacedFileForgetsTheOldOneFirstWhoeverReadIt() {
        var r = busyReplica()
        let replacement = OpenLaneBoard(revision: 9, lanes: [], epoch: OpenLaneBoard.newEpoch())
        let before = Fields(r)
        XCTAssertTrue(r.take(replacement))
        XCTAssertTrue(r.confirmed.isEmpty, "no lane is remembered from the old file, so no view is closed for it")
        XCTAssertEqual(r.knownEpoch, replacement.epoch)
        XCTAssertTrue(r.needsSeed)
        XCTAssertEqual(r.lineage, before.lineage + 1)
        XCTAssertTrue(r.queue.filter(\.dependsOnFile).isEmpty)
        // And then it is not a replacement a second time.
        XCTAssertFalse(r.take(replacement))
        XCTAssertEqual(r.lineage, before.lineage + 1)
    }

    func testNothingOutsideTheReplicaCallsAbsorb() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        var offenders: [String] = []
        for case let file as URL in FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)! where file.pathExtension == "swift" {
            guard file.lastPathComponent != "OpenLaneReplica.swift" else { continue }
            let text = try String(contentsOf: file, encoding: .utf8)
            if text.contains(".absorb(") || text.contains(" absorb(") { offenders.append(file.lastPathComponent) }
        }
        XCTAssertEqual(offenders, [], "a board read from the hub must go through take")
    }

    func testConfirmSetsEveryField() {
        var r = busyReplica()
        var written = r.effective; _ = written.replay([]); var w = r.board; w.replay(r.queue)
        let before = Fields(r); r.confirm(written: w); let f = Fields(r)
        XCTAssertEqual(f.board, w); XCTAssertTrue(f.queue.isEmpty); XCTAssertTrue(f.contacted)
        XCTAssertEqual(f.epoch, w.epoch ?? before.epoch); XCTAssertEqual(f.revision, max(before.revision, w.revision))
        XCTAssertEqual(f.needsSeed, before.needsSeed); XCTAssertEqual(f.lineage, before.lineage)
        for lane in w.lanes.values { XCTAssertEqual(f.confirmed[lane.key.canonical], lane.n) }
        _ = written
    }

    func testReplacedAndMissingSetEveryField() {
        for replaced in [true, false] {
            var r = busyReplica()
            let before = Fields(r)
            defer { XCTAssertEqual(Fields(r).person, before.person, "what the person opened is theirs, whatever happens to the file") }
            if replaced { r.hubWasReplaced() } else { r.hubWasMissing() }
            let f = Fields(r)
            XCTAssertEqual(f.board, OpenLaneBoard()); XCTAssertTrue(f.confirmed.isEmpty)
            XCTAssertEqual(f.queue.map(\.kind), [.open]); XCTAssertNil(f.applied); XCTAssertEqual(f.contacted, before.contacted)
            XCTAssertNil(f.epoch); XCTAssertEqual(f.revision, 0); XCTAssertTrue(f.needsSeed); XCTAssertEqual(f.lineage, before.lineage + 1)
        }
    }

    func testOnlyAPersonsOpenIsInTheSetAndTheirCloseTakesItOut() {
        var r = OpenLaneReplica(actor: "laptop")!
        r.seed(confirmedOpen: [key("restored")])        // a restored or synced view is seeded as an open but is not the person's
        XCTAssertTrue(r.openedByPerson.isEmpty)
        r.recordOpen(key("mine"))
        XCTAssertEqual(r.openedByPerson, [key("mine").canonical])
        r.recordClose(key("mine"))
        XCTAssertTrue(r.openedByPerson.isEmpty)
        // It survives a restart through the saved copy.
        r.recordOpen(key("again"))
        let loaded = try? JSONDecoder().decode(OpenLaneSnapshot.self, from: JSONEncoder().encode(OpenLaneSnapshot(r))).replica
        XCTAssertEqual(loaded?.openedByPerson, [key("again").canonical])
    }

    /// Turning sharing off withdraws everything: after a discard, a reload and turning it back on, what was opened before is
    /// never seeded or written.
    func testADiscardedOpenIsNeverSeededWhenSharingIsTurnedBackOn() throws {
        let hub = FakeHub(), cache = MemoryCache()
        let engine = OpenLaneSyncEngine(transport: hub, cache: cache)
        var r = OpenLaneReplica(actor: "laptop")!
        r.recordOpen(key("before"))
        r.discardUnsent()
        XCTAssertTrue(r.openedByPerson.isEmpty)
        engine.persist(r)
        var reloaded = try XCTUnwrap(cache.snapshot?.replica)
        XCTAssertTrue(reloaded.openedByPerson.isEmpty)
        let candidates = [key("before"), key("after")]
        // Sharing back on: the seed callback publishes what is in the person's set.
        reloaded.recordOpen(key("after"))
        _ = engine.sync(&reloaded, now: t0, seed: { replica in
            replica.seed(confirmedOpen: candidates.filter { replica.openedByPerson.contains($0.canonical) })
        })
        let written = hub.data.flatMap { try? OpenLaneBoard.decode($0) }
        XCTAssertEqual(written?.openKeys ?? [], [key("after")], "only what was opened after, never the discarded one")
    }

    func testDiscardAndSeededSetEveryField() {
        var r = busyReplica(); r.hubWasMissing()
        let before = Fields(r); r.seeded(); let s = Fields(r)
        XCTAssertFalse(s.needsSeed); XCTAssertEqual(s.board, before.board); XCTAssertEqual(s.queue, before.queue); XCTAssertEqual(s.lineage, before.lineage)
        var d = busyReplica(); let b = Fields(d); d.discardUnsent(); let f = Fields(d)
        XCTAssertTrue(f.queue.isEmpty); XCTAssertTrue(f.confirmed.isEmpty)
        XCTAssertEqual(f.board, b.board); XCTAssertEqual(f.applied, b.applied); XCTAssertEqual(f.contacted, b.contacted)
        XCTAssertEqual(f.epoch, b.epoch); XCTAssertEqual(f.revision, b.revision); XCTAssertEqual(f.needsSeed, b.needsSeed); XCTAssertEqual(f.lineage, b.lineage)
        XCTAssertTrue(f.person.isEmpty, "turning sharing off withdraws what the person had opened")
    }

    func testRebaseSetsEveryFieldFromTheResultAndDropsFileBoundActionsOnAReplacement() {
        var r = busyReplica()
        var copy = r
        copy.hubWasReplaced()
        var fresh = OpenLaneBoard(revision: 0, epoch: OpenLaneBoard.newEpoch()); fresh.replay([.init(.open, key("q"))])
        copy.take(fresh)
        let carried = r.queue
        r.recordSelection(key("z"))
        r.rebase(onto: copy, carried: carried)
        let f = Fields(r), c = Fields(copy)
        XCTAssertEqual(f.board, c.board); XCTAssertEqual(f.confirmed, c.confirmed); XCTAssertEqual(f.epoch, c.epoch)
        XCTAssertEqual(f.revision, c.revision); XCTAssertEqual(f.lineage, c.lineage); XCTAssertEqual(f.applied, c.applied)
        XCTAssertTrue(f.queue.filter(\.dependsOnFile).allSatisfy { $0.epoch == fresh.epoch }, "nothing bound to the old file survives")
    }
}
