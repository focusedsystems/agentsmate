import XCTest
@testable import AgentsMate

private let base = Date(timeIntervalSince1970: 1_800_000_000)
private let ident = AttachOnly.TmuxIdentity(name: "a", id: "$1", created: 1_800_000_000, serverPID: 4242, serverStart: 1_799_999_000)!

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = base
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

@MainActor
final class FakeHost: OpenLaneHost {
    var rows: [OpenLaneRow] = []
    var outOfScope: Set<String> = []
    var hasUnsentText = false
    var isLoadingRows = false
    var reopensLanes = true
    var syncsOpenLanes = true
    var attached: [String] = []
    var closedViews: [String] = []
    var selections: [String] = []
    var rowReads = 0
    /// How many times the app would publish: one per batch, and one per call made outside a batch.
    var publishes = 0
    var batching = false
    func performBatch(_ changes: () -> Void) { batching = true; changes(); batching = false; publishes += 1 }
    var closeResult = true
    var duringAttach: ((String) -> Void)?
    var selectResult = true
    /// Called inside closeView / selectLane, as a store whose own hooks fire would.
    var closedBy: [String: OpenLaneOperation?] = [:]
    var startedBy: [String: OpenLaneOperation] = [:]
    var duringClose: ((String, OpenLaneOperation) -> Void)?
    var duringSelect: ((String, OpenLaneOperation) -> Void)?
    func openLaneRows() -> [OpenLaneRow] { rowReads += 1; return rows }
    func openLaneKey(forLane id: String) -> OpenLaneKey? { rows.first { $0.laneID == id }?.key }
    func laneIsInScope(_ id: String) -> Bool { !outOfScope.contains(id) }
    var lines: [String] = []
    var sizes: [(columns: Int, rows: Int)?] = []
    func startAttach(laneID: String, line: String, size: (columns: Int, rows: Int)?, operation: OpenLaneOperation) -> Bool {
        sizes.append(size)
        duringAttach?(laneID)
        attached.append(laneID)
        lines.append(line)
        startedBy[laneID] = operation
        if let i = rows.firstIndex(where: { $0.laneID == laneID }) { rows[i].isAttached = true }
        return true
    }
    func closeView(laneID: String, operation: OpenLaneOperation, ifStartedBy: OpenLaneOperation?) -> Bool {
        if let ifStartedBy, startedBy[laneID] != ifStartedBy { return false }
        closedBy[laneID] = ifStartedBy
        if !batching { publishes += 1 }
        duringClose?(laneID, operation)
        guard closeResult else { return false }
        closedViews.append(laneID)
        if let i = rows.firstIndex(where: { $0.laneID == laneID }) { rows[i].isAttached = false }
        return true
    }
    func selectLane(_ id: String, operation: OpenLaneOperation) -> Bool {
        duringSelect?(id, operation)
        guard selectResult else { return false }
        selections.append(id)
        if !batching { publishes += 1 }
        return true
    }
}

/// A probe the test holds shut until it says so, and that can run a change at the moment it answers.
actor GatedRead {
    private var gates: [CheckedContinuation<Void, Never>] = []
    private(set) var waiting = 0
    private var held = true
    func wait() async { waiting += 1; if held { await withCheckedContinuation { gates.append($0) } } }
    func release() { held = false; let w = gates; gates = []; w.forEach { $0.resume() } }
    func waitUntilWaiting() async { for _ in 0..<2000 where waiting == 0 { try? await Task.sleep(for: .milliseconds(1)) } }
}

actor GatedProbe: SessionProbe {
    private var answer: SessionLiveness
    private var gates: [CheckedContinuation<Void, Never>] = []
    private(set) var asked = 0
    private var held = false
    private var afterAnswer: (@Sendable () async -> Void)?
    init(_ answer: SessionLiveness) { self.answer = answer }
    func hold() { held = true }
    func onAnswer(_ body: @escaping @Sendable () async -> Void) { afterAnswer = body }
    func release() { held = false; let waiting = gates; gates = []; waiting.forEach { $0.resume() } }
    func liveness(kind: String, host: String, session: String) async -> SessionLiveness {
        asked += 1
        if held { await withCheckedContinuation { gates.append($0) } }
        if let afterAnswer { await afterAnswer() }
        return answer
    }
    /// Waits up to two seconds, so a check that never starts fails the test instead of hanging it.
    func waitUntilAsked(_ n: Int) async {
        for _ in 0..<2000 where asked < n { try? await Task.sleep(for: .milliseconds(1)) }
    }
}

final class SharedHub: @unchecked Sendable {
    let transport = FakeHub()
    var gate: GatedRead?
    /// A fresh copy of the set, as a bounded read of the hub's file.
    func read() async -> OpenLaneBoard? {
        if let gate { await gate.wait() }
        guard let data = try? transport.read() else { return nil }
        return try? OpenLaneBoard.decode(data)
    }
    func io(cache: MemoryCache) -> @Sendable (OpenLaneReplica, Date, [OpenLaneKey], @escaping @Sendable () -> Bool, (any OpenLaneCache)?) async -> (replica: OpenLaneReplica?, outcome: OpenLaneSyncEngine.Outcome) {
        { [transport] replica, now, seed, canWrite, roundCache in
            await Task.detached {
                var copy = replica
                let outcome = OpenLaneSyncEngine(transport: transport, cache: cache).sync(&copy, now: now, seed: { $0.seed(confirmedOpen: seed) }, canWrite: canWrite, cache: roundCache)
                return (copy, outcome)
            }.value
        }
    }
}

@MainActor
final class OpenLaneCoordinatorTests: XCTestCase {
    let clock = TestClock()

    override func setUp() {
        OpenLaneSync.recordingEnabled = true
        OpenLaneSync.automaticOpeningEnabled = true
        OpenLaneSync.automaticKinds = ["tmux"]
    }
    override func tearDown() {
        OpenLaneSync.recordingEnabled = false
        OpenLaneSync.automaticOpeningEnabled = false
        OpenLaneSync.automaticKinds = []
    }

    private func key(_ s: String) -> OpenLaneKey { laneKey(s) }
    private func row(_ s: String, attached: Bool) -> OpenLaneRow { OpenLaneRow(key: key(s), laneID: "L-" + s, isAttached: attached) }

    private func mac(_ actor: String, hub: SharedHub, host: FakeHost, probe: (any SessionProbe)? = nil,
                     live: [String] = []) -> OpenLaneCoordinator {
        let probe = probe ?? FakeProbe(answers: Dictionary(uniqueKeysWithValues: live.map { ($0, SessionLiveness.live(ident)) }))
        let clock = self.clock
        return OpenLaneCoordinator(host: host, replica: OpenLaneReplica(actor: actor)!, probe: probe, thisMac: ["hub-mac"],
                                   now: { clock.now }, readIO: { await hub.read() }, syncIO: hub.io(cache: MemoryCache()))
    }

    /// Desktop opens `names`; the laptop synced and is ready to be caught up, with its rows not attached.
    private func pair(_ names: [String], probe: (any SessionProbe)? = nil, laptopAttached: Bool = false)
        async -> (desk: OpenLaneCoordinator, laptop: OpenLaneCoordinator, laptopHost: FakeHost, deskHost: FakeHost, hub: SharedHub) {
        let hub = SharedHub(), deskHost = FakeHost(), laptopHost = FakeHost()
        deskHost.rows = names.map { row($0, attached: true) }
        laptopHost.rows = names.map { row($0, attached: laptopAttached) }
        let desk = mac("desk", hub: hub, host: deskHost, live: names)     // the desk sees the sessions, so it records their identity
        let laptop = mac("laptop", hub: hub, host: laptopHost, probe: probe, live: names)
        for n in names { desk.personOpened("L-" + n) }
        for _ in 0..<4 { await desk.waitUntilIdle() }      // the opens, then each session's recorded identity
        return (desk, laptop, laptopHost, deskHost, hub)
    }

    // MARK: Behaviour

    func testNothingIsRecordedOrOpenedWithTheSwitchesOff() async {
        OpenLaneSync.recordingEnabled = false
        OpenLaneSync.automaticOpeningEnabled = false
        let hub = SharedHub(), host = FakeHost()
        host.rows = [row("a", attached: true)]
        let c = mac("laptop", hub: hub, host: host)
        c.personOpened("L-a"); c.personSelected("L-a"); c.sync(); c.catchUp()
        await c.waitUntilIdle()
        XCTAssertEqual(hub.transport.reads, 0)
        XCTAssertNil(hub.transport.data)
        XCTAssertEqual(host.rowReads, 0)
        XCTAssertEqual(c.hostCalls, 0)
    }

    func testDesktopOpensLanesAndTheLaptopAttachesThemAndSelectsOne() async {
        let p = await pair(["a", "b"])
        p.desk.personSelected("L-b"); await p.desk.waitUntilIdle()
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        XCTAssertEqual(Set(p.laptopHost.attached), ["L-a", "L-b"])
        XCTAssertEqual(p.laptopHost.selections, ["L-b"])
        XCTAssertFalse(p.laptop.replica.unpublished)
    }

    func testClosingOnTheLaptopClosesTheDesktopViewAtItsNextCatchUp() async {
        let p = await pair(["a"])
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        p.laptop.personClosed("L-a"); await p.laptop.waitUntilIdle()
        p.desk.sync(); await p.desk.waitUntilIdle()
        XCTAssertEqual(p.deskHost.closedViews, ["L-a"])
        XCTAssertTrue(p.deskHost.attached.isEmpty)
    }

    private func replacedFile() throws -> Data { try OpenLaneBoard(revision: 3, lanes: [], epoch: OpenLaneBoard.newEpoch()).encoded() }

    /// The file is replaced while an attempt runs: its fresh read is a replacement, so nothing is attached from the old copy.
    func testAFileReplacedDuringAnAttemptAttachesAndClosesNothing() async throws {
        let probe = GatedProbe(.live(ident))
        let p = await pair(["a"], probe: probe)
        await probe.hold()
        p.laptop.sync()
        await probe.waitUntilAsked(1)
        let before = p.laptop.replica.knownEpoch
        XCTAssertNotNil(before)
        p.hub.transport.data = try replacedFile()
        await probe.release()
        await p.laptop.waitUntilIdle()
        await p.laptop.waitUntilIdle()
        XCTAssertTrue(p.laptopHost.attached.isEmpty)
        XCTAssertTrue(p.laptopHost.closedViews.isEmpty)
        XCTAssertNotEqual(p.laptop.replica.knownEpoch, before)
        XCTAssertTrue(p.laptop.replica.confirmed.isEmpty, "no lane is remembered from the old file")
    }

    /// The same, found by the read after an attach: a view that was just attached is not closed because the file changed under it.
    func testAFileReplacedAfterAnAttachDoesNotCloseTheViewJustAttached() async throws {
        let p = await pair(["a"])
        let data = try replacedFile()
        p.laptopHost.duringAttach = { _ in p.hub.transport.data = data }
        p.laptop.sync(); await p.laptop.waitUntilIdle(); await p.laptop.waitUntilIdle()
        for _ in 0..<50 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(100))      // the read after an attach runs on its own task
        await p.laptop.waitUntilIdle()
        XCTAssertEqual(p.laptopHost.attached, ["L-a"])
        XCTAssertTrue(p.laptopHost.closedViews.isEmpty, "a replaced file closes nothing")
        XCTAssertTrue(p.laptop.replica.confirmed.isEmpty)
        XCTAssertEqual(p.laptop.replica.knownEpoch, (try? OpenLaneBoard.decode(data))?.epoch, "and the replacement is not forgotten")
    }

    /// Only a view that was really closed stops being watched.
    func testAViewThatWasNotClosedIsStillWatchedAndClosedOnTheNextCatchUp() async {
        let p = await pair(["a"])
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        p.desk.personClosed("L-a"); await p.desk.waitUntilIdle()
        p.laptopHost.closeResult = false
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        XCTAssertNotNil(p.laptop.replica.confirmed[key("a").canonical], "closeView refused: still watched")
        p.laptopHost.closeResult = true
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        XCTAssertNil(p.laptop.replica.confirmed[key("a").canonical])
    }

    /// A hub file that was lost is made again from what the person opened here: not from views a sync attached, a restore
    /// showed, or an automatic open made.
    func testTheReSeedPublishesOnlyLanesThePersonOpenedHere() async {
        let p = await pair(["a"])
        p.laptop.sync(); await p.laptop.waitUntilIdle()          // "a" was attached by the sync
        p.laptopHost.rows.append(OpenLaneRow(key: key("c"), laneID: "L-c", isAttached: true))
        p.laptop.personOpened("L-c")                              // The person opened this one here
        p.laptopHost.rows.append(OpenLaneRow(key: key("d"), laneID: "L-d", isAttached: true))   // restored at launch: never the person's act
        p.laptopHost.rows.append(OpenLaneRow(key: key("e"), laneID: "L-e", isAttached: true))
        for _ in 0..<50 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(100))
        await p.laptop.waitUntilIdle()
        p.hub.transport.data = nil
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        let board = p.hub.transport.data.flatMap { try? OpenLaneBoard.decode($0) }
        XCTAssertEqual(board?.openKeys ?? [], [key("c")], "only the lane the person opened")
        // The same after the file was replaced rather than lost.
        p.hub.transport.data = try? OpenLaneBoard(revision: 9, lanes: [], epoch: OpenLaneBoard.newEpoch()).encoded()
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        XCTAssertEqual((p.hub.transport.data.flatMap { try? OpenLaneBoard.decode($0) })?.openKeys ?? [], [key("c")])
        // Closing it by the person takes it out of what can be published.
        p.laptop.personClosed("L-c"); await p.laptop.waitUntilIdle()
        XCTAssertFalse(p.laptop.replica.openedByPerson.contains(key("c").canonical))
    }

    /// One open of a lane is named by its token, which a reused change number cannot imitate.
    func testAnOpenIsNamedByTheLanesTokenNotItsNumber() {
        let a = OpenLaneBoard.Lane(key: key("a"), n: 4, token: "aaaaaaaaaaaaaaaa"), b = OpenLaneBoard.Lane(key: key("a"), n: 4, token: "bbbbbbbbbbbbbbbb")
        XCTAssertNotEqual(OpenLaneCoordinator.openID(a), OpenLaneCoordinator.openID(b))
        XCTAssertEqual(OpenLaneCoordinator.openID(OpenLaneBoard.Lane(key: key("a"), n: 4)), "n4", "a lane from before tokens falls back to its number")
    }

    func testAViewThePersonIsTypingInIsNotClosedByACatchUpUntilTheyStop() async {
        let p = await pair(["a"])
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        p.laptop.personClosed("L-a"); await p.laptop.waitUntilIdle()
        p.deskHost.hasUnsentText = true
        p.desk.sync(); await p.desk.waitUntilIdle()
        XCTAssertTrue(p.deskHost.closedViews.isEmpty, "typing holds the close")
        p.deskHost.hasUnsentText = false
        p.desk.sync(); await p.desk.waitUntilIdle()
        XCTAssertEqual(p.deskHost.closedViews, ["L-a"], "and it closes once they stop, the lane still being watched")
    }

    func testAHubFileThatWentMissingIsMadeAgainFromWhatThisMacHasOpen() async {
        let p = await pair(["a", "b"])
        XCTAssertNotNil(p.hub.transport.data)
        p.hub.transport.data = nil
        p.desk.sync(); await p.desk.waitUntilIdle()
        let board = p.hub.transport.data.flatMap { try? OpenLaneBoard.decode($0) }
        XCTAssertEqual(Set(board?.openKeys ?? []), [key("a"), key("b")], "not an empty file")
    }

    func testAViewThatEndedByItselfIsNeverAttachedAgainButANewOpenConnectsOnce() async {
        let p = await pair(["a"])
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        XCTAssertEqual(p.laptopHost.attached, ["L-a"])
        // The terminal ended by itself (an exit, a detach, a dropped ssh, the session ending): the row stays and shows
        // click-to-connect. Nothing connects it again, at the next activation, after a wake, or after the hub was lost.
        p.laptopHost.rows[0].isAttached = false
        for _ in 0..<3 { p.laptop.sync(); await p.laptop.waitUntilIdle() }
        p.laptop.invalidateAll(); p.laptop.sync(); await p.laptop.waitUntilIdle()
        XCTAssertEqual(p.laptopHost.attached, ["L-a"], "not attached again")
        XCTAssertTrue(p.laptopHost.closedViews.isEmpty)
        XCTAssertNotNil(p.laptop.replica.effective.lane(key("a")), "and it is not recorded as a close by the person: the other Mac is unaffected")
        // A lane newly opened on the other Mac, though, connects once.
        p.desk.personClosed("L-a"); await p.desk.waitUntilIdle(); p.desk.personOpened("L-a")
        for _ in 0..<4 { await p.desk.waitUntilIdle() }
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        XCTAssertEqual(p.laptopHost.attached, ["L-a", "L-a"], "a new open connects it once")
    }

    /// Turning sharing off withdraws everything, and an open made while it is off is never recorded or published afterwards.
    func testNothingOpenedBeforeOrWhileSharingIsOffIsPublishedWhenItIsTurnedBackOn() async {
        let p = await pair(["a"])
        p.laptopHost.rows.append(OpenLaneRow(key: key("before"), laneID: "L-before", isAttached: true))
        p.laptop.personOpened("L-before"); await p.laptop.waitUntilIdle()
        XCTAssertTrue(p.laptop.replica.openedByPerson.contains(key("before").canonical))
        p.laptopHost.syncsOpenLanes = false; p.laptop.syncSettingChanged()
        XCTAssertTrue(p.laptop.replica.openedByPerson.isEmpty, "turned off: what the person had opened is withdrawn")
        p.laptopHost.rows.append(OpenLaneRow(key: key("while"), laneID: "L-while", isAttached: true))
        p.laptop.personOpened("L-while")                          // sharing is off: not recorded at all
        XCTAssertTrue(p.laptop.replica.openedByPerson.isEmpty)
        p.laptopHost.syncsOpenLanes = true; p.laptop.syncSettingChanged(); await p.laptop.waitUntilIdle()
        p.hub.transport.data = nil
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        let written = (p.hub.transport.data.flatMap { try? OpenLaneBoard.decode($0) })?.openKeys ?? []
        XCTAssertFalse(written.contains(key("before")) || written.contains(key("while")), "neither is seeded")
    }

    /// The other Mac's close, applied here, is the person's close: the lane leaves their set, so a later re-attach by a sync
    /// cannot make it count as theirs at a re-seed.
    func testACloseAppliedFromTheOtherMacTakesTheLaneOutOfThePersonsSet() async {
        let p = await pair(["a"])
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        p.laptop.personOpened("L-a"); await p.laptop.waitUntilIdle()
        XCTAssertTrue(p.laptop.replica.openedByPerson.contains(key("a").canonical))
        p.desk.personClosed("L-a"); await p.desk.waitUntilIdle()
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        XCTAssertEqual(p.laptopHost.closedViews, ["L-a"])
        XCTAssertFalse(p.laptop.replica.openedByPerson.contains(key("a").canonical))
    }

    /// The end of a live-test launch discards what was unsent, in the saved copy too.
    func testTheEndOfALiveTestLaunchLeavesNothingUnsentInTheSavedCopy() async {
        OpenLaneSync.applyLaunchArguments(["App", OpenLaneSync.liveTestArgument])
        defer { OpenLaneSync.resetForTesting() }
        let hub = SharedHub(), host = FakeHost()
        host.rows = [OpenLaneRow(key: laneKey("a"), laneID: "L-a", isAttached: true)]
        let base = MemoryCache(), gate = OpenLaneCacheGate(base: base), clock = TestClock()
        let c = OpenLaneCoordinator(host: host, replica: OpenLaneReplica(actor: "laptop")!, probe: FakeProbe(answers: [:]), thisMac: ["hub-mac"],
                                    now: { clock.now }, gate: gate, readIO: { await hub.read() }, syncIO: hub.io(cache: base))
        hub.transport.unreachable = true
        c.personOpened("L-a"); await c.waitUntilIdle()
        XCTAssertFalse(c.replica.queue.isEmpty, "queued while the hub was down")
        c.shutdown()
        XCTAssertTrue(c.replica.queue.isEmpty)
        XCTAssertTrue(base.snapshot?.queue.isEmpty ?? false)
        XCTAssertTrue(base.snapshot?.openedByPerson.isEmpty ?? false)
    }

    func testAnEmptyLaptopLaunchNeitherErasesNorRecordsAnything() async {
        let p = await pair(["a"])
        p.laptopHost.rows = []
        let before = p.hub.transport.data
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        XCTAssertEqual(p.hub.transport.data, before)
        XCTAssertTrue(p.laptopHost.attached.isEmpty)
    }

    func testReopenOffOpensNothingAndClosesNothing() async {
        let p = await pair(["a"])
        p.laptopHost.reopensLanes = false
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        XCTAssertTrue(p.laptopHost.attached.isEmpty)
        XCTAssertNotNil(p.laptop.replica.effective.lane(key("a")))
    }

    func testRowsStillLoadingProveNothing() async {
        let p = await pair(["a"])
        p.laptopHost.isLoadingRows = true
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        XCTAssertTrue(p.laptopHost.attached.isEmpty)
        p.laptopHost.isLoadingRows = false
        p.laptop.catchUp(); await p.laptop.waitUntilIdle()
        XCTAssertEqual(p.laptopHost.attached, ["L-a"])
    }

    func testTheSelectionWaitsWhileThereIsUnsentTextThenMovesOnce() async {
        let p = await pair(["a", "b"], laptopAttached: true)
        p.desk.personSelected("L-b"); await p.desk.waitUntilIdle()
        p.laptopHost.hasUnsentText = true
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        XCTAssertTrue(p.laptopHost.selections.isEmpty)
        p.laptopHost.hasUnsentText = false
        p.laptop.catchUp(); p.laptop.catchUp(); p.laptop.catchUp()
        XCTAssertEqual(p.laptopHost.selections, ["L-b"])
    }

    func testACatchUpWithNothingToDoCallsNothingOnTheHostAndTouchesNoStore() async {
        let names = (0..<100).map { "lane-\($0)" }
        let p = await pair(names, laptopAttached: true)
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        let calls = p.laptop.hostCalls
        let started = Date()
        for _ in 0..<50 { p.laptop.catchUp() }
        XCTAssertEqual(p.laptop.hostCalls, calls)
        XCTAssertTrue(p.laptopHost.attached.isEmpty && p.laptopHost.closedViews.isEmpty && p.laptopHost.selections.isEmpty)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testRepeatedCatchUpsNeverConnectARowTwice() async {
        let p = await pair(["a"])
        for _ in 0..<5 { p.laptop.sync(); await p.laptop.waitUntilIdle() }
        XCTAssertEqual(p.laptopHost.attached, ["L-a"])
    }

    func testAKindThatIsNotProvenIsNeverAttachedAutomatically() async {
        OpenLaneSync.automaticKinds = ["tmux", "claude-bg"]
        let hub = SharedHub(), deskHost = FakeHost(), laptopHost = FakeHost()
        let claude = OpenLaneKey(kind: "claude-bg", host: "hub-mac", session: "abc123")!
        deskHost.rows = [OpenLaneRow(key: claude, laneID: "C", isAttached: true)]
        laptopHost.rows = [OpenLaneRow(key: claude, laneID: "C", isAttached: false)]
        let desk = mac("desk", hub: hub, host: deskHost)
        let laptop = mac("laptop", hub: hub, host: laptopHost, live: ["abc123"])
        desk.personOpened("C"); await desk.waitUntilIdle()
        laptop.sync(); await laptop.waitUntilIdle()
        XCTAssertTrue(laptopHost.attached.isEmpty)
        XCTAssertNotNil(laptop.replica.effective.lane(claude))
    }

    func testAnOfflineHubKeepsTheLastGoodCopyAndAttachesNothingFromIt() async {
        let p = await pair(["a"])
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        p.laptopHost.rows[0].isAttached = false
        p.laptopHost.attached.removeAll()
        p.hub.transport.unreachable = true
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        XCTAssertEqual(p.laptop.status, .offline)
        XCTAssertEqual(p.laptop.replica.effective.openKeys, [key("a")])
        p.laptop.catchUp(); await p.laptop.waitUntilIdle()
        XCTAssertTrue(p.laptopHost.attached.isEmpty, "nothing attached from a copy a newer close could have missed")
    }

    func testTwoAppsKeepSeparateSets() async {
        let hubOne = SharedHub(), hubTwo = SharedHub(), hostOne = FakeHost(), hostTwo = FakeHost()
        hostOne.rows = [row("a", attached: true)]
        hostTwo.rows = [row("a", attached: false)]
        let one = mac("desk", hub: hubOne, host: hostOne)
        let two = mac("laptop", hub: hubTwo, host: hostTwo, live: ["a"])
        one.personOpened("L-a"); await one.waitUntilIdle()
        two.sync(); await two.waitUntilIdle()
        XCTAssertTrue(hostTwo.attached.isEmpty)
    }

    // MARK: Authorisation lost, at each stage

    private enum Stage: CaseIterable { case beforeTheCheck, whileChecking, justBeforeLaunch }

    /// Run a laptop catch-up whose attach is to be void, losing authorisation by `lose` at `stage`.
    private func attempt(_ stage: Stage, lose: @escaping @MainActor (OpenLaneCoordinator, FakeHost) -> Void) async -> Int {
        OpenLaneSync.recordingEnabled = true
        OpenLaneSync.automaticOpeningEnabled = true
        OpenLaneSync.automaticKinds = ["tmux"]
        let probe = GatedProbe(.live(ident))
        let p = await pair(["a"], probe: probe)
        p.laptop.sync()
        await p.laptop.waitUntilIdle()
        // The sync already caught up; wipe that attempt and run a controlled one.
        p.laptopHost.attached.removeAll()
        p.laptopHost.rows[0].isAttached = false
        p.laptop.invalidateAll(); p.laptop.forgetConnectedForTesting()
        switch stage {
        case .beforeTheCheck:
            p.laptop.catchUp()
            lose(p.laptop, p.laptopHost)
        case .whileChecking:
            await probe.hold()
            p.laptop.catchUp()
            await probe.waitUntilAsked(2)
            lose(p.laptop, p.laptopHost)
            await probe.release()
        case .justBeforeLaunch:
            let laptop = p.laptop, host = p.laptopHost
            await probe.onAnswer { await MainActor.run { lose(laptop, host) } }
            p.laptop.catchUp()
        }
        await p.laptop.waitUntilIdle()
        return p.laptopHost.attached.count
    }

    private func assertVoid(_ name: String, lose: @escaping @MainActor (OpenLaneCoordinator, FakeHost) -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        for stage in Stage.allCases {
            let count = await attempt(stage, lose: lose)
            XCTAssertEqual(count, 0, "\(name) \(stage)", file: file, line: line)
        }
    }

    func testLosingAuthorisationLaunchesNothing() async {
        await assertVoid("the lane was closed here", lose: { c, _ in c.personClosed("L-a") })
        await assertVoid("closed and reopened", lose: { c, _ in c.personClosed("L-a"); c.personOpened("L-a") })
        await assertVoid("another row has the key", lose: { _, h in h.rows.append(OpenLaneRow(key: h.rows[0].key, laneID: "L-twin", isAttached: false)) })
        await assertVoid("the row changed identity", lose: { _, h in h.rows[0].key = laneKey("different") })
        await assertVoid("the row left scope", lose: { _, h in h.outOfScope.insert("L-a") })
        await assertVoid("the row was attached already", lose: { _, h in h.rows[0].isAttached = true })
        await assertVoid("the package switch went off", lose: { c, _ in OpenLaneSync.automaticOpeningEnabled = false; c.settingsChanged() })
        await assertVoid("the kind went off", lose: { c, _ in OpenLaneSync.automaticKinds = []; c.settingsChanged() })
        await assertVoid("the setting went off", lose: { c, h in h.reopensLanes = false; c.settingsChanged() })
        await assertVoid("rows are loading again", lose: { _, h in h.isLoadingRows = true })
        await assertVoid("the Mac went to sleep", lose: { c, _ in c.systemWillSleep() })
        await assertVoid("the app quit", lose: { c, _ in c.shutdown() })
        await assertVoid("the copy went stale", lose: { [clock] _, _ in clock.advance(OpenLaneCoordinator.maximumSyncAge + 1) })
    }

    func testTheHubGoingOfflineVoidsAWaitingAttempt() async {
        let probe = GatedProbe(.live(ident))
        let p = await pair(["a"], probe: probe)
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        p.laptopHost.attached.removeAll(); p.laptopHost.rows[0].isAttached = false; p.laptop.invalidateAll(); p.laptop.forgetConnectedForTesting()
        await probe.hold()
        p.laptop.catchUp()
        await probe.waitUntilAsked(2)
        p.hub.transport.unreachable = true
        p.laptop.sync()
        await probe.release()
        await p.laptop.waitUntilIdle()
        XCTAssertTrue(p.laptopHost.attached.isEmpty)
    }

    func testAnOldCheckFinishingAfterANewAttemptStartedLaunchesNothingForItself() async {
        let probe = GatedProbe(.live(ident))
        let p = await pair(["a"], probe: probe)
        await probe.hold()
        p.laptop.sync()
        await probe.waitUntilAsked(1)
        // Close and reopen on the other Mac's say-so: a new record, a new attempt.
        p.desk.personClosed("L-a"); await p.desk.waitUntilIdle(); p.desk.personOpened("L-a")
        for _ in 0..<4 { await p.desk.waitUntilIdle() }
        p.laptop.sync()
        await p.laptop.waitForSync()
        await probe.waitUntilAsked(2)
        await probe.release()
        await p.laptop.waitUntilIdle()
        XCTAssertEqual(p.laptopHost.attached, ["L-a"], "exactly one attach, for the new authorisation")
        XCTAssertEqual(p.laptop.scheduler.connectingCount, 0, "every slot was released once")
    }

    // MARK: Re-entrancy and echoes

    func testAnEchoOfACatchUpClosureIsNotRecordedAndPublishesNothing() async {
        let p = await pair(["a"])
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        p.deskHost.duringClose = { [weak desk = p.desk] id, op in desk?.personClosed(id, origin: .sync(op)) }
        p.laptop.personClosed("L-a"); await p.laptop.waitUntilIdle()
        let writes = p.hub.transport.writes
        p.desk.sync(); await p.desk.waitUntilIdle()
        XCTAssertEqual(p.deskHost.closedViews, ["L-a"])
        XCTAssertEqual(p.desk.echoesIgnored, 1)
        XCTAssertEqual(p.hub.transport.writes, writes, "applying a close published nothing")
    }

    func testADelayedEchoOfTheExactOperationIsRecognisedOnceAndAForgedOneIsThePersonsAction() async {
        let p = await pair(["a"])
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        var token: OpenLaneOperation?
        p.deskHost.duringClose = { _, op in token = op }
        p.laptop.personClosed("L-a"); await p.laptop.waitUntilIdle()
        p.desk.sync(); await p.desk.waitUntilIdle()
        let writes = p.hub.transport.writes
        // The echo arrives after the call returned: it is the very change, once.
        p.desk.personClosed("L-a", origin: .sync(token!))
        XCTAssertEqual(p.desk.echoesIgnored, 1)
        XCTAssertEqual(p.hub.transport.writes, writes)
        // The same token again, a token for another lane or action, and one never issued: all the person's.
        p.desk.personOpened("L-a", origin: .sync(token!))
        XCTAssertEqual(p.desk.echoesIgnored, 1, "consumed once")
        XCTAssertNotNil(p.desk.replica.effective.lane(key("a")), "recorded as the person's open")
        p.desk.personClosed("L-a", origin: .sync(OpenLaneOperation(id: 999_999)))
        XCTAssertEqual(p.desk.echoesIgnored, 1, "an operation never issued is not an echo")
    }

    func testTheSamePersonsActionDuringACatchUpIsRecordedAndDoesNotCrash() async {
        let p = await pair(["a", "b"])
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        p.laptop.personClosed("L-a"); p.laptop.personClosed("L-b"); await p.laptop.waitUntilIdle()
        // While the desktop closes its views, the person opens b again and closes nothing else.
        p.deskHost.duringClose = { [weak desk = p.desk] id, _ in if id == "L-a" { desk?.personOpened("L-b") } }
        p.desk.sync(); await p.desk.waitUntilIdle()
        XCTAssertNotNil(p.desk.replica.effective.lane(key("b")), "the person's own open during the catch-up was recorded")
        XCTAssertTrue(p.desk.replica.unpublished || p.hub.transport.writes > 0)
    }

    func testANestedCatchUpIsQueuedNotReentered() async {
        let p = await pair(["a", "b"])
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        p.laptop.personClosed("L-a"); p.laptop.personClosed("L-b"); await p.laptop.waitUntilIdle()
        var depth = 0, maxDepth = 0
        p.deskHost.duringClose = { [weak desk = p.desk] _, _ in
            depth += 1; maxDepth = max(maxDepth, depth)
            desk?.catchUp(); desk?.catchUp()
            depth -= 1
        }
        p.desk.sync(); await p.desk.waitUntilIdle()
        XCTAssertEqual(maxDepth, 1)
        XCTAssertEqual(Set(p.deskHost.closedViews), ["L-a", "L-b"])
    }

    func testAFailedHostCallIsNotRecordedAsDoneAndIsRetried() async {
        let p = await pair(["a", "b"], laptopAttached: true)
        p.desk.personSelected("L-b"); await p.desk.waitUntilIdle()
        p.laptopHost.selectResult = false
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        XCTAssertTrue(p.laptopHost.selections.isEmpty)
        p.laptopHost.selectResult = true
        p.laptop.catchUp()
        XCTAssertEqual(p.laptopHost.selections, ["L-b"])
        p.laptop.catchUp()
        XCTAssertEqual(p.laptopHost.selections, ["L-b"], "once handled it is not applied again")
    }

    func testANewerSelectionByThePersonIsNotHiddenByTheOneJustHandled() async {
        let p = await pair(["a", "b"], laptopAttached: true)
        p.desk.personSelected("L-b"); await p.desk.waitUntilIdle()
        // The person selects a on the laptop while the catch-up is selecting b.
        p.laptopHost.duringSelect = { [weak laptop = p.laptop] _, _ in laptop?.personSelected("L-a") }
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        XCTAssertEqual(p.laptop.replica.effective.selection?.key, key("a"), "the person's selection stands")
        p.laptop.catchUp()
        XCTAssertEqual(p.laptopHost.selections, ["L-b"], "the old selection is not applied again over his")
    }
    // MARK: Launch is one step; selection is as strict as attach

    func testARevokeDuringTheLastReadLaunchesNothing() async {
        let probe = GatedProbe(.live(ident))
        let p = await pair(["a"], probe: probe)
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        p.laptopHost.attached.removeAll(); p.laptopHost.rows[0].isAttached = false; p.laptop.invalidateAll(); p.laptop.forgetConnectedForTesting()
        let gate = GatedRead()
        p.hub.gate = gate
        p.laptop.catchUp()
        await gate.waitUntilWaiting()
        p.laptop.personClosed("L-a")
        await gate.release()
        await p.laptop.waitUntilIdle()
        XCTAssertTrue(p.laptopHost.attached.isEmpty)
    }

    func testAFailedOrMissingHubCopyIsAClickNotAnAttach() async {
        let p = await pair(["a"])
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        p.laptopHost.attached.removeAll(); p.laptopHost.rows[0].isAttached = false; p.laptop.invalidateAll(); p.laptop.forgetConnectedForTesting()
        p.hub.transport.unreachable = true
        // The last sync was good, so the attempt starts; the fresh read fails.
        p.laptop.catchUp()
        await p.laptop.waitUntilIdle()
        XCTAssertTrue(p.laptopHost.attached.isEmpty)
        XCTAssertEqual(p.laptop.scheduler.states["L-a"] == .connecting, false)
    }

    func testTheAttachLineIsTheAttachOnlyLineStartedOnce() async {
        let p = await pair(["a"])
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        XCTAssertEqual(p.laptopHost.lines.count, 1)
        XCTAssertTrue(p.laptopHost.lines[0].contains("if-shell"))
        XCTAssertTrue(p.laptopHost.lines[0].contains("attach-session -E"))
    }

    func testACloseFoundAfterTheAttachClosesOnlyTheViewThatAttemptStarted() async {
        let p = await pair(["a"])
        let gate = GatedRead()
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        XCTAssertEqual(p.laptopHost.attached, ["L-a"])
        let started = p.laptopHost.startedBy["L-a"]
        // The desktop closes it after the attach; the laptop's post-attach read sees it.
        p.desk.personClosed("L-a"); await p.desk.waitUntilIdle()
        _ = gate
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        XCTAssertEqual(p.laptopHost.closedViews, ["L-a"])
        XCTAssertNotNil(started)
    }

    func testARowTheLaneReopenedHereIsNotClosedByTheOlderClose() async {
        let p = await pair(["a"])
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        p.desk.personClosed("L-a"); await p.desk.waitUntilIdle()
        p.laptop.personClosed("L-a"); p.laptop.personOpened("L-a")   // The person reopens it here after the close
        await p.laptop.waitForSync()
        XCTAssertNotNil(p.laptop.replica.effective.lane(key("a")))
        XCTAssertTrue(p.laptopHost.closedViews.isEmpty)
    }

    private func selectionSetup(kind: String = "tmux", attached: Bool = true) async
        -> (p: (desk: OpenLaneCoordinator, laptop: OpenLaneCoordinator, laptopHost: FakeHost, deskHost: FakeHost, hub: SharedHub), key: OpenLaneKey) {
        OpenLaneSync.automaticKinds = ["tmux", "claude-bg"]
        let hub = SharedHub(), deskHost = FakeHost(), laptopHost = FakeHost()
        let k = OpenLaneKey(kind: kind, host: "hub-mac", session: "sel")!
        deskHost.rows = [OpenLaneRow(key: k, laneID: "S", isAttached: true)]
        laptopHost.rows = [OpenLaneRow(key: k, laneID: "S", isAttached: attached)]
        let desk = mac("desk", hub: hub, host: deskHost)
        let laptop = mac("laptop", hub: hub, host: laptopHost, live: ["sel"])
        desk.personOpened("S"); desk.personSelected("S"); await desk.waitUntilIdle()
        return ((desk, laptop, laptopHost, deskHost, hub), k)
    }

    func testASyncedSelectionOfAnUnattachedLaneNeverAttachesOrSelectsIt() async {
        for kind in ["tmux", "claude-bg"] {
            let (p, _) = await selectionSetup(kind: kind, attached: false)
            OpenLaneSync.automaticKinds = []          // no automatic attach for this check
            p.laptop.sync(); await p.laptop.waitUntilIdle()
            XCTAssertTrue(p.laptopHost.selections.isEmpty, kind)
            XCTAssertTrue(p.laptopHost.attached.isEmpty, kind)
            OpenLaneSync.automaticKinds = ["tmux"]
        }
    }

    func testASyncedSelectionIsAppliedOnlyUnderTheSameConditionsAsAnAttach() async {
        let cases: [(String, @MainActor (OpenLaneCoordinator, FakeHost, SharedHub) -> Void)] = [
            ("out of scope", { _, h, _ in h.outOfScope.insert("S") }),
            ("ambiguous", { _, h, _ in h.rows.append(OpenLaneRow(key: h.rows[0].key, laneID: "twin", isAttached: true)) }),
            ("rows loading", { _, h, _ in h.isLoadingRows = true }),
            ("setting off", { _, h, _ in h.reopensLanes = false }),
            ("switch off", { _, _, _ in OpenLaneSync.automaticOpeningEnabled = false }),
            ("stale copy", { [clock] _, _, _ in clock.advance(OpenLaneCoordinator.maximumSyncAge + 1) }),
            ("offline", { _, _, hub in hub.transport.unreachable = true }),
        ]
        for (name, change) in cases {
            OpenLaneSync.automaticOpeningEnabled = true
            let (p, _) = await selectionSetup()
            if name == "stale copy" {
                // A good sync, then time passes with no new one: the copy is too old to act on.
                p.laptopHost.hasUnsentText = true
                p.laptop.sync(); await p.laptop.waitUntilIdle()
                change(p.laptop, p.laptopHost, p.hub)
                p.laptopHost.hasUnsentText = false
                p.laptop.catchUp(); await p.laptop.waitUntilIdle()
            } else {
                change(p.laptop, p.laptopHost, p.hub)
                p.laptop.sync(); await p.laptop.waitUntilIdle()
            }
            XCTAssertTrue(p.laptopHost.selections.isEmpty, name)
        }
        OpenLaneSync.automaticOpeningEnabled = true
    }

    func testASyncedSelectionOfAClosedLaneIsNotApplied() async {
        let (p, _) = await selectionSetup()
        p.desk.personClosed("S"); p.desk.personSelected("S"); await p.desk.waitUntilIdle()
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        XCTAssertTrue(p.laptopHost.selections.isEmpty)
    }
    // MARK: The person's own open is never undone

    func testAnOpenThePersonMadeWhileOfflineSurvivesAnOlderCloseFromTheOtherMacAndTheFirstCatchUp() async {
        let hub = SharedHub(), deskHost = FakeHost(), laptopHost = FakeHost()
        deskHost.rows = [row("a", attached: true)]
        laptopHost.rows = [row("a", attached: false)]
        let desk = mac("desk", hub: hub, host: deskHost)
        let laptop = mac("laptop", hub: hub, host: laptopHost, live: ["a"])
        desk.personOpened("L-a"); await desk.waitUntilIdle()
        laptop.sync(); await laptop.waitUntilIdle()
        // The laptop goes offline. The desktop closes it and the person opens it again on the laptop, unseen by the desktop.
        hub.transport.unreachable = true
        deskHost.rows[0].isAttached = true
        desk.personClosed("L-a"); desk.personOpened("L-a"); desk.personClosed("L-a")
        laptopHost.rows[0].isAttached = true
        laptop.personClosed("L-a"); laptopHost.rows[0].isAttached = true; laptop.personOpened("L-a")
        hub.transport.unreachable = false
        await desk.waitUntilIdle()
        laptop.sync(); await laptop.waitUntilIdle()
        XCTAssertTrue(laptopHost.closedViews.isEmpty, "the view the person just opened is not closed")
        XCTAssertNotNil(laptop.replica.effective.lane(key("a")))
        desk.sync(); await desk.waitUntilIdle()
        // A real later close, made after seeing it, wins and closes the laptop's view at its next catch-up.
        desk.personClosed("L-a"); await desk.waitUntilIdle()
        laptop.sync(); await laptop.waitUntilIdle()
        XCTAssertEqual(laptopHost.closedViews, ["L-a"])
    }

    func testAnOpenWhoseKeyWasNotConfirmedYetIsRecordedWhenItIsAndItsViewIsNotClosedMeanwhile() async {
        let hub = SharedHub(), deskHost = FakeHost(), laptopHost = FakeHost()
        deskHost.rows = [row("a", attached: true)]
        laptopHost.rows = [OpenLaneRow(key: nil, laneID: "L-a", isAttached: true)]
        let desk = mac("desk", hub: hub, host: deskHost)
        let laptop = mac("laptop", hub: hub, host: laptopHost, live: ["a"])
        desk.personOpened("L-a"); await desk.waitUntilIdle()
        desk.personClosed("L-a"); await desk.waitUntilIdle()
        laptop.personOpened("L-a")                       // no key yet: nothing recorded, remembered
        XCTAssertTrue(laptop.replica.queue.isEmpty && laptop.replica.board.lane(key("a")) == nil)
        laptop.sync(); await laptop.waitUntilIdle()
        XCTAssertTrue(laptopHost.closedViews.isEmpty)
        laptopHost.rows = [row("a", attached: true)]     // the key is confirmed
        laptop.catchUp()
        XCTAssertNotNil(laptop.replica.effective.lane(key("a")), "recorded now")
        XCTAssertTrue(laptopHost.closedViews.isEmpty)
    }

    func testAHundredLaneCatchUpPublishesOnce() async {
        let names = (0..<100).map { "lane-\($0)" }
        let p = await pair(names, laptopAttached: true)
        p.laptop.sync(); await p.laptop.waitUntilIdle()
        for n in names { p.laptop.personClosed("L-" + n) }
        await p.laptop.waitUntilIdle()
        p.desk.sync(); await p.desk.waitUntilIdle()
        XCTAssertEqual(p.deskHost.closedViews.count, 100)
        XCTAssertEqual(p.deskHost.publishes, 1, "one publish for the whole catch-up, not one per lane")
    }
}

@MainActor
final class OpenLaneCoordinatorCombinedTests: XCTestCase {
    /// A probe that answers both halves in one reply, and counts how often the hub was read separately.
    struct Combined: SessionProbe {
        var hub: SharedHub
        func liveness(kind: String, host: String, session: String) async -> SessionLiveness { .unknown }
        func livenessAndBoard(kind: String, host: String, session: String) async -> CombinedAnswer? {
            guard let board = await hub.read() else { return nil }
            return CombinedAnswer(liveness: .live(AttachOnly.TmuxIdentity(name: session, id: "$1", created: 1_800_000_000, serverPID: 4242, serverStart: 1_799_999_000)!), board: board)
        }
    }

    override func setUp() {
        OpenLaneSync.recordingEnabled = true; OpenLaneSync.automaticOpeningEnabled = true; OpenLaneSync.automaticKinds = ["tmux"]
    }
    override func tearDown() {
        OpenLaneSync.recordingEnabled = false; OpenLaneSync.automaticOpeningEnabled = false; OpenLaneSync.automaticKinds = []
    }

    func testOneReplyAnswersTheSessionAndTheBoardAndTheAttachStillNeedsBoth() async {
        let hub = SharedHub(), deskHost = FakeHost(), laptopHost = FakeHost()
        let k = laneKey("a")
        deskHost.rows = [OpenLaneRow(key: k, laneID: "L-a", isAttached: true)]
        laptopHost.rows = [OpenLaneRow(key: k, laneID: "L-a", isAttached: false)]
        let clock = TestClock()
        func mac(_ actor: String, _ host: FakeHost, _ probe: any SessionProbe) -> OpenLaneCoordinator {
            OpenLaneCoordinator(host: host, replica: OpenLaneReplica(actor: actor)!, probe: probe, thisMac: ["hub-mac"], now: { clock.now },
                                readIO: { await hub.read() }, syncIO: hub.io(cache: MemoryCache()))
        }
        let desk = mac("desk", deskHost, FakeProbe(answers: ["a": .live(ident)]))
        desk.personOpened("L-a")
        for _ in 0..<4 { await desk.waitUntilIdle() }      // the open, then its session record
        let readsBefore = hub.transport.reads
        let laptop = mac("laptop", laptopHost, Combined(hub: hub))
        laptop.sync(); await laptop.waitUntilIdle()
        XCTAssertEqual(laptopHost.attached, ["L-a"])
        // One read for the sync, one for the attempt (a single reply for both halves, not two calls), and one
        // after the attach to look for a newer close.
        // The last read follows the attach on its own task, so a slow machine is given time to make it.
        for _ in 0..<200 where hub.transport.reads - readsBefore < 3 { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(hub.transport.reads - readsBefore, 3)
        // Half missing: the hub cannot be read for the combined reply, so nothing attaches.
        laptopHost.attached = []; laptopHost.rows[0].isAttached = false; laptop.invalidateAll(); laptop.forgetConnectedForTesting()
        hub.transport.unreachable = true
        laptop.catchUp(); await laptop.waitUntilIdle()
        XCTAssertTrue(laptopHost.attached.isEmpty)
    }

    /// Combined answers about a session nobody has attached, as the host would report it.
    struct Unviewed: SessionProbe {
        var hub: SharedHub
        var identity: AttachOnly.TmuxIdentity
        func liveness(kind: String, host: String, session: String) async -> SessionLiveness { .live(identity) }
        func livenessAndBoard(kind: String, host: String, session: String) async -> CombinedAnswer? {
            guard let board = await hub.read() else { return nil }
            return CombinedAnswer(liveness: .live(identity), board: board)
        }
    }

    func testASessionThePersonHadOpenIsRecordedAndConnectsWithNoClientOnlyWhileItIsStillThatSession() async {
        let hub = SharedHub(), deskHost = FakeHost(), laptopHost = FakeHost()
        let k = laneKey("a")
        deskHost.rows = [OpenLaneRow(key: k, laneID: "L-a", isAttached: true)]
        laptopHost.rows = [OpenLaneRow(key: k, laneID: "L-a", isAttached: false)]
        let clock = TestClock()
        func mac(_ actor: String, _ host: FakeHost, _ probe: any SessionProbe) -> OpenLaneCoordinator {
            OpenLaneCoordinator(host: host, replica: OpenLaneReplica(actor: actor)!, probe: probe, thisMac: ["hub-mac"], now: { clock.now },
                                readIO: { await hub.read() }, syncIO: hub.io(cache: MemoryCache()))
        }
        let seen = AttachOnly.TmuxIdentity(name: "a", id: "$4", created: 1_800_000_000, serverPID: 4242, serverStart: 1_799_999_000, attached: 1, columns: 100, rows: 40)!
        let desk = mac("desk", deskHost, FakeProbe(answers: ["a": .live(seen)]))
        desk.personOpened("L-a"); await desk.waitUntilIdle(); await desk.waitUntilIdle()
        XCTAssertEqual(desk.replica.board.lane(k)?.session?.id, "$4", "recorded while the person had it open")
        XCTAssertEqual(desk.replica.board.lane(k)?.session?.columns, 100)
        // The desktop's app quits: nobody has the session attached. The same session still matches.
        let idle = AttachOnly.TmuxIdentity(name: "a", id: "$4", created: 1_800_000_000, serverPID: 4242, serverStart: 1_799_999_000, attached: 0, columns: 100, rows: 40)!
        let laptop = mac("laptop", laptopHost, Unviewed(hub: hub, identity: idle))
        laptop.sync(); await laptop.waitUntilIdle()
        XCTAssertEqual(laptopHost.attached, ["L-a"])
        XCTAssertEqual(laptopHost.sizes.first??.columns, 100)
        XCTAssertEqual(laptopHost.sizes.first??.rows, 41)
        // The session is recreated under the same name: it is no longer the one recorded.
        laptopHost.attached = []; laptopHost.rows[0].isAttached = false; laptop.invalidateAll(); laptop.forgetConnectedForTesting()
        let recreated = AttachOnly.TmuxIdentity(name: "a", id: "$9", created: 1_800_050_000, serverPID: 4242, serverStart: 1_799_999_000, attached: 0)!
        let laptop2 = mac("laptop2", laptopHost, Unviewed(hub: hub, identity: recreated))
        laptop2.sync(); await laptop2.waitUntilIdle()
        XCTAssertTrue(laptopHost.attached.isEmpty)
        // A lane the person never had open in this app has no record, so it is not attached with no client.
        let hub2 = SharedHub(); let h1 = FakeHost(), h2 = FakeHost()
        h1.rows = [OpenLaneRow(key: k, laneID: "L-a", isAttached: true)]; h2.rows = [OpenLaneRow(key: k, laneID: "L-a", isAttached: false)]
        let d = OpenLaneCoordinator(host: h1, replica: OpenLaneReplica(actor: "d")!, probe: FakeProbe(answers: [:]), thisMac: ["hub-mac"], now: { clock.now },
                                    readIO: { await hub2.read() }, syncIO: hub2.io(cache: MemoryCache()))
        d.personOpened("L-a"); await d.waitUntilIdle()
        XCTAssertNil(d.replica.board.lane(k)?.session)
        let l = OpenLaneCoordinator(host: h2, replica: OpenLaneReplica(actor: "l")!, probe: Unviewed(hub: hub2, identity: idle), thisMac: ["hub-mac"], now: { clock.now },
                                    readIO: { await hub2.read() }, syncIO: hub2.io(cache: MemoryCache()))
        l.sync(); await l.waitUntilIdle()
        XCTAssertTrue(h2.attached.isEmpty, "no record, no client: a click")
    }

    func testAHubThatCannotBeReadIsAskedAgainQuietlyAfterAGrowingWait() async {
        let hub = SharedHub(), host = FakeHost()
        let clock = TestClock()
        let c = OpenLaneCoordinator(host: host, replica: OpenLaneReplica(actor: "laptop")!, probe: FakeProbe(answers: [:]), thisMac: ["hub-mac"],
                                    now: { clock.now }, readIO: { await hub.read() }, syncIO: hub.io(cache: MemoryCache()))
        host.rows = [OpenLaneRow(key: laneKey("a"), laneID: "L-a", isAttached: true)]
        hub.transport.unreachable = true
        c.sync(); await c.waitUntilIdle()
        XCTAssertEqual(c.status, .offline)
        let reads = hub.transport.reads
        for _ in 0..<20 { c.sync(); c.personOpened("L-a") }          // activations and actions inside the wait
        await c.waitUntilIdle()
        XCTAssertEqual(hub.transport.reads, reads, "no ssh while the hub is given time")
        XCTAssertTrue(c.isBackingOff)
        clock.advance(OpenLaneCoordinator.firstBackoff + 1)
        c.sync(); await c.waitUntilIdle()
        XCTAssertEqual(hub.transport.reads, reads + 1, "one quiet retry")
        clock.advance(OpenLaneCoordinator.firstBackoff + 1)
        c.sync(); await c.waitUntilIdle()
        XCTAssertEqual(hub.transport.reads, reads + 1, "the second wait is longer")
        clock.advance(OpenLaneCoordinator.firstBackoff * 2)
        hub.transport.unreachable = false
        c.sync(); await c.waitUntilIdle()
        XCTAssertEqual(c.status, .idle)
        XCTAssertFalse(c.isBackingOff)
        XCTAssertTrue(c.replica.queue.isEmpty, "what the person did while it was down reached the hub")
    }

    // MARK: The setting is enforced, and a missing value is off

    private func offSetup() -> (c: OpenLaneCoordinator, host: FakeHost, hub: SharedHub) {
        let hub = SharedHub(), host = FakeHost()
        host.rows = [OpenLaneRow(key: laneKey("a"), laneID: "L-a", isAttached: true)]
        let clock = TestClock()
        let c = OpenLaneCoordinator(host: host, replica: OpenLaneReplica(actor: "laptop")!, probe: FakeProbe(answers: ["a": .live(AttachOnly.TmuxIdentity(name: "a", id: "$1", created: 1_800_000_000)!)]),
                                    thisMac: ["hub-mac"], now: { clock.now }, readIO: { await hub.read() }, syncIO: hub.io(cache: MemoryCache()))
        return (c, host, hub)
    }

    func testWithTheSettingOffNothingIsRecordedReadWrittenAttachedClosedOrSelected() async {
        let (c, host, hub) = offSetup()
        host.syncsOpenLanes = false
        c.syncSettingChanged()
        c.personOpened("L-a"); c.personSelected("L-a"); c.personClosed("L-a")
        c.sync(); c.catchUp()
        await c.waitUntilIdle()
        XCTAssertTrue(c.replica.queue.isEmpty)
        XCTAssertEqual(hub.transport.reads, 0)
        XCTAssertEqual(hub.transport.writes, 0)
        XCTAssertEqual(c.hostCalls, 0)
        XCTAssertTrue(host.attached.isEmpty && host.closedViews.isEmpty && host.selections.isEmpty)
        XCTAssertEqual(host.rowReads, 0, "not even the rows are looked at")
    }

    func testTurningItOffDropsWhatWasUnsentSoItIsNotUploadedWhenTurnedOnAgain() async {
        let (c, host, hub) = offSetup()
        hub.transport.unreachable = true
        c.personOpened("L-a"); await c.waitUntilIdle()
        XCTAssertFalse(c.replica.queue.isEmpty, "queued while the hub was down")
        host.syncsOpenLanes = false; c.syncSettingChanged()
        XCTAssertTrue(c.replica.queue.isEmpty)
        hub.transport.unreachable = false
        host.syncsOpenLanes = true; c.syncSettingChanged(); await c.waitUntilIdle()
        XCTAssertNil(hub.transport.data, "what was recorded before was not uploaded")
    }

    func testTurningItOffDuringARoundInFlightWritesNothing() async {
        let (c, host, hub) = offSetup()
        c.personOpened("L-a")                                  // starts a round
        await c.waitUntilIdle()
        hub.transport.data = nil
        let writesBefore = hub.transport.writes
        let block = DispatchSemaphore(value: 0)
        hub.transport.blockReads = block
        c.personOpened("L-a")                                   // already queued: nothing new
        host.rows[0].isAttached = true
        c.personClosed("L-a"); c.personOpened("L-a")            // a new queue entry and a new round, held on its read
        for _ in 0..<50 { await Task.yield() }
        host.syncsOpenLanes = false; c.syncSettingChanged()
        hub.transport.blockReads = nil
        block.signal(); block.signal(); block.signal()
        for _ in 0..<50 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(hub.transport.writes, writesBefore, "no further write after it was turned off")
        XCTAssertNil(hub.transport.data)
        XCTAssertTrue(c.replica.queue.isEmpty)
    }

    /// A round that started before sharing was turned off must not save its newer state over the cleared one, and the
    /// saves the coordinator itself had queued must not either.
    func testARoundInFlightWhenItIsTurnedOffCannotSaveOverTheClearedCache() async {
        let hub = SharedHub(), host = FakeHost()
        host.rows = [OpenLaneRow(key: laneKey("a"), laneID: "L-a", isAttached: true)]
        var board = OpenLaneBoard(); board.replay([.init(.open, laneKey("x"))])
        hub.transport.data = try? board.encoded()
        let base = MemoryCache()
        let gate = OpenLaneCacheGate(base: base)
        let clock = TestClock()
        let c = OpenLaneCoordinator(host: host, replica: OpenLaneReplica(actor: "laptop")!, probe: FakeProbe(answers: [:]),
                                    thisMac: ["hub-mac"], now: { clock.now }, gate: gate,
                                    readIO: { await hub.read() }, syncIO: hub.io(cache: base))
        let block = DispatchSemaphore(value: 0)
        hub.transport.blockReads = block
        c.sync()                                                // the round is held on its read
        for _ in 0..<50 { await Task.yield() }
        host.syncsOpenLanes = false; c.syncSettingChanged()     // advances the generation, saves the cleared state
        for _ in 0..<50 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(100))
        let cleared = base.snapshot
        hub.transport.blockReads = nil
        block.signal()
        for _ in 0..<50 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(base.snapshot, cleared, "the round's save is refused")
        XCTAssertEqual(base.snapshot?.contacted, false)
        XCTAssertTrue(base.snapshot?.board.lanes.isEmpty ?? true)
        XCTAssertTrue(c.replica.queue.isEmpty)
    }

    func testTurningItOffVoidsAnAttachAlreadyWaitingOnItsCheck() async {
        let probe = GatedProbe(.live(AttachOnly.TmuxIdentity(name: "a", id: "$1", created: 1_800_000_000)!))
        let hub = SharedHub(), deskHost = FakeHost(), laptopHost = FakeHost()
        deskHost.rows = [OpenLaneRow(key: laneKey("a"), laneID: "L-a", isAttached: true)]
        laptopHost.rows = [OpenLaneRow(key: laneKey("a"), laneID: "L-a", isAttached: false)]
        let clock = TestClock()
        func mac(_ a: String, _ h: FakeHost, _ p: any SessionProbe) -> OpenLaneCoordinator {
            OpenLaneCoordinator(host: h, replica: OpenLaneReplica(actor: a)!, probe: p, thisMac: ["hub-mac"], now: { clock.now },
                                readIO: { await hub.read() }, syncIO: hub.io(cache: MemoryCache()))
        }
        let desk = mac("desk", deskHost, FakeProbe(answers: [:])), laptop = mac("laptop", laptopHost, probe)
        desk.personOpened("L-a"); for _ in 0..<4 { await desk.waitUntilIdle() }
        laptop.sync(); await laptop.waitUntilIdle()
        laptopHost.attached = []; laptopHost.rows[0].isAttached = false; laptop.invalidateAll(); laptop.forgetConnectedForTesting()
        await probe.hold()
        laptop.catchUp()
        await probe.waitUntilAsked(2)
        laptopHost.syncsOpenLanes = false; laptop.syncSettingChanged()
        await probe.release()
        await laptop.waitUntilIdle()
        XCTAssertTrue(laptopHost.attached.isEmpty)
    }
}
