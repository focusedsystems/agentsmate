import XCTest
@testable import AgentsMate

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ days: Double) -> Date { t0.addingTimeInterval(days * 86_400) }

func laneKey(_ session: String, host: String = "hub-mac", kind: String = "tmux") -> OpenLaneKey {
    OpenLaneKey(kind: kind, host: host, session: session)!
}

private func replica(_ actor: String) -> OpenLaneReplica { OpenLaneReplica(actor: actor)! }

final class OpenLaneSetTests: XCTestCase {
    // MARK: Keys

    func testKeysNeedAConfirmedHostAndASessionOrLane() {
        XCTAssertNil(OpenLaneKey(kind: "tmux", host: "", session: "a"))
        XCTAssertNil(OpenLaneKey(kind: "tmux", host: "hub-mac"))
        XCTAssertNil(OpenLaneKey(kind: "tmux", host: "hub mac", session: "a"))
        XCTAssertNil(OpenLaneKey(kind: "tmux", host: "hub-mac", session: "a b"))
        XCTAssertNil(OpenLaneKey(kind: "tmux", host: "hub-mac", session: "$(touch x)"))
        XCTAssertNil(OpenLaneKey(kind: "tmux", host: "hub-mac", session: "-rf"))
        XCTAssertNil(OpenLaneKey(kind: "Tmux", host: "hub-mac", session: "a"))
        XCTAssertNil(OpenLaneKey(kind: "tmux", host: "hub-mac", session: String(repeating: "a", count: 101)))
        XCTAssertNotNil(OpenLaneKey(kind: "tmux", host: "hub-mac", lane: "6F1C-22"))
    }

    func testTheSameIdOnTwoHostsOrKindsIsTwoLanes() {
        XCTAssertNotEqual(laneKey("work", host: "a").canonical, laneKey("work", host: "b").canonical)
        XCTAssertNotEqual(laneKey("work", kind: "tmux").canonical, laneKey("work", kind: "claude-bg").canonical)
        let lane = OpenLaneKey(kind: "tmux", host: "a", lane: "work")!
        XCTAssertNotEqual(lane.canonical, laneKey("work", host: "a").canonical, "a lane id is not a session name")
    }

    // MARK: Merge rules

    func testNewerChangeWinsWhateverTheOrder() {
        var a = replica("laptop"), b = replica("desk")
        a.recordOpen(laneKey("x"), now: t0)
        var merged = a
        merged.merge(remote: b.set)
        b.merge(remote: a.set)
        b.recordClose(laneKey("x"), now: t0)
        XCTAssertEqual(a.set.merged(with: b.set).entry(laneKey("x"))?.state, .closed)
        XCTAssertEqual(b.set.merged(with: a.set).entry(laneKey("x"))?.state, .closed)
    }

    func testSimultaneousOpenAndCloseTieGoesToClose() {
        let k = laneKey("x")
        let open = OpenLaneEntry(key: k, state: .open, stamp: .init(counter: 5, actor: "zzz"), at: 1)
        let close = OpenLaneEntry(key: k, state: .closed, stamp: .init(counter: 5, actor: "aaa"), at: 1)
        let a = OpenLaneSet(entries: [open]), b = OpenLaneSet(entries: [close])
        XCTAssertEqual(a.merged(with: b).entry(k)?.state, .closed)
        XCTAssertEqual(b.merged(with: a).entry(k)?.state, .closed)
    }

    func testSameStateSameCounterTieGoesToTheLargerActor() {
        let k = laneKey("x")
        let one = OpenLaneEntry(key: k, state: .open, stamp: .init(counter: 5, actor: "aaa"), at: 1)
        let two = OpenLaneEntry(key: k, state: .open, stamp: .init(counter: 5, actor: "bbb"), at: 1)
        XCTAssertEqual(OpenLaneSet(entries: [one]).merged(with: OpenLaneSet(entries: [two])).entry(k)?.stamp.actor, "bbb")
        XCTAssertEqual(OpenLaneSet(entries: [two]).merged(with: OpenLaneSet(entries: [one])).entry(k)?.stamp.actor, "bbb")
    }

    func testAWallClockInThePastOrFutureDecidesNothing() {
        var skewedAhead = replica("laptop"), skewedBehind = replica("desk")
        skewedAhead.recordOpen(laneKey("x"), now: at(3650))
        skewedBehind.merge(remote: skewedAhead.set)
        skewedBehind.recordClose(laneKey("x"), now: at(-3650))
        skewedAhead.merge(remote: skewedBehind.set)
        XCTAssertEqual(skewedAhead.set.entry(laneKey("x"))?.state, .closed, "a close made after hearing of the open wins")
    }

    func testMergeIsCommutativeAssociativeAndIdempotentOverManyRandomSets() {
        var rng = SeededGenerator(seed: 42)
        for _ in 0..<300 {
            let sets = (0..<3).map { _ in randomSet(&rng) }
            let (a, b, c) = (sets[0], sets[1], sets[2])
            XCTAssertEqual(a.merged(with: b), b.merged(with: a))
            XCTAssertEqual(a.merged(with: a), a)
            XCTAssertEqual(a.merged(with: b).merged(with: c), a.merged(with: b.merged(with: c)))
            XCTAssertEqual(a.merged(with: b).merged(with: b), a.merged(with: b), "a repeated change adds nothing")
        }
    }

    func testAChangeHeardTwiceChangesNothing() {
        var a = replica("laptop")
        a.recordOpen(laneKey("x"), now: t0)
        var b = replica("desk")
        b.merge(remote: a.set)
        let once = b.set
        b.merge(remote: a.set)
        XCTAssertEqual(b.set, once)
    }

    // MARK: Closed lanes stay closed

    func testAMacOfflineForALongTimeCannotBringAClosedLaneBack() {
        var laptop = replica("laptop"), desk = replica("desk")
        laptop.recordOpen(laneKey("x"), now: t0)
        desk.merge(remote: laptop.set)
        let stale = laptop
        desk.recordClose(laneKey("x"), now: t0)
        var hub = desk.set
        hub = hub.compacted(now: at(60))
        XCTAssertNil(hub.entry(laneKey("x")), "the old close was forgotten")
        XCTAssertGreaterThan(hub.floor, 0)
        var back = stale
        back.merge(remote: hub)
        XCTAssertNil(back.set.entry(laneKey("x")), "the stale open is dropped, not revived")
        XCTAssertTrue(back.set.openKeys.isEmpty)
        XCTAssertEqual(stale.set.absorbing(hub).openKeys, [])
    }

    func testAnOpenLaneIsNeverForgottenByAge() {
        var a = replica("laptop")
        a.recordOpen(laneKey("x"), now: t0)
        a.recordOpen(laneKey("y"), now: t0)
        a.recordClose(laneKey("y"), now: t0)
        let compacted = a.set.compacted(now: at(400))
        XCTAssertEqual(compacted.openKeys, [laneKey("x")])
        XCTAssertNil(compacted.entry(laneKey("y")))
    }

    func testALaneLeftOpenForMonthsStaysOpenWhateverTheFloor() {
        var desk = replica("desk")
        desk.recordOpen(laneKey("long"), now: t0)
        desk.recordOpen(laneKey("brief"), now: t0)
        desk.recordClose(laneKey("brief"), now: t0)
        let hub = desk.set.compacted(now: at(60))
        XCTAssertGreaterThan(hub.floor, desk.set.entry(laneKey("long"))!.stamp.counter)
        var fresh = replica("laptop")
        fresh.merge(remote: hub)
        XCTAssertEqual(fresh.set.openKeys, [laneKey("long")])
        XCTAssertEqual(desk.set.absorbing(hub).openKeys, [laneKey("long")])
    }

    func testAFutureDatedCloseIsNotForgottenEarly() {
        var a = replica("laptop")
        a.recordOpen(laneKey("x"), now: at(3000))
        a.recordClose(laneKey("x"), now: at(3000))
        XCTAssertNotNil(a.set.compacted(now: at(1)).entry(laneKey("x")))
    }

    func testTheSetStaysWithinItsLimit() {
        var a = replica("laptop")
        for i in 0..<(OpenLaneSet.maximumEntries + 40) {
            a.recordOpen(laneKey("lane-\(i)"), now: t0)
            if i % 2 == 0 { a.recordClose(laneKey("lane-\(i)"), now: t0) }
        }
        let small = a.set.compacted(now: t0)
        XCTAssertLessThanOrEqual(small.count, OpenLaneSet.maximumEntries)
        XCTAssertNoThrow(try small.encoded())
    }

    // MARK: Reading and writing

    func testUnknownFieldsSurviveARoundTrip() throws {
        let json = """
        {"version":1,"floor":3,"future":{"a":[1,2,{"b":null}]},
         "entries":[{"key":{"kind":"tmux","host":"hub-mac","session":"x"},"state":"open","counter":4,"actor":"desk","at":10,"note":"kept"}],
         "selection":{"key":{"kind":"tmux","host":"hub-mac","session":"x"},"stamp":{"counter":6,"actor":"desk"},"at":11}}
        """
        let set = try OpenLaneSet.decode(Data(json.utf8))
        let again = try OpenLaneSet.decode(set.encoded())
        XCTAssertEqual(again, set)
        XCTAssertEqual(again.extra["future"], set.extra["future"])
        XCTAssertEqual(again.entry(laneKey("x"))?.extra["note"], .string("kept"))
        XCTAssertEqual(set.merged(with: OpenLaneSet()).extra["future"], set.extra["future"])
    }

    func testHostileFilesOpenNothingAndAreNeverReadAsEmpty() {
        let huge = Data(repeating: 0x20, count: OpenLaneSet.maximumBytes + 1)
        XCTAssertThrowsError(try OpenLaneSet.decode(huge))
        XCTAssertThrowsError(try OpenLaneSet.decode(Data("not json".utf8)))
        XCTAssertThrowsError(try OpenLaneSet.decode(Data("[]".utf8)))
        XCTAssertThrowsError(try OpenLaneSet.decode(Data("{\"version\":0}".utf8)))
        let hostile = """
        {"version":1,"entries":[
         {"key":{"kind":"tmux","host":"h","session":"a b; rm -rf ~"},"state":"open","counter":1,"actor":"d","at":1},
         {"key":{"kind":"tmux","host":"h;x","session":"ok"},"state":"open","counter":1,"actor":"d","at":1},
         {"key":{"kind":"tmux","host":"h","session":"ok"},"state":"open","counter":99999999999999999,"actor":"d","at":1},
         {"key":{"kind":"tmux","host":"h","session":"ok2"},"state":"open","counter":1,"actor":"../d","at":1},
         {"key":{"kind":"tmux","host":"h","session":"fine"},"state":"open","counter":2,"actor":"d","at":1}]}
        """
        let set = try? OpenLaneSet.decode(Data(hostile.utf8))
        XCTAssertEqual(set?.openKeys.map(\.canonical), ["tmux|h|s:fine"], "only the one valid record is read")
    }

    func testANewerVersionIsReadButMarkedSoItIsNeverWritten() throws {
        let set = try OpenLaneSet.decode(Data("{\"version\":2,\"entries\":[]}".utf8))
        XCTAssertTrue(set.isNewerThanKnown)
    }

    func testTheFileHoldsNoTitlePathPromptOrCommand() throws {
        var a = replica("laptop")
        a.recordOpen(laneKey("cx-munki"), now: t0)
        a.recordSelection(laneKey("cx-munki"), now: t0)
        let text = String(decoding: try a.set.encoded(), as: UTF8.self)
        for word in ["title", "path", "directory", "prompt", "command", "env", "/Users"] {
            XCTAssertFalse(text.contains(word), word)
        }
    }

    // MARK: Replica

    func testRecordsMadeWhileApplyingARemoteChangeAreRefused() {
        var a = replica("laptop")
        a.applyingRemote { r in
            XCTAssertFalse(r.recordOpen(laneKey("x"), now: t0))
            XCTAssertFalse(r.recordSelection(laneKey("x"), now: t0))
        }
        XCTAssertEqual(a.set.count, 0)
        XCTAssertFalse(a.unpublished)
        XCTAssertEqual(a.suppressedRecords, 2)
    }

    func testAnEmptyReplicaHasNothingToPublish() {
        var empty = replica("laptop")
        var hubSet = replica("desk")
        hubSet.recordOpen(laneKey("x"), now: t0)
        empty.merge(remote: hubSet.set)
        XCTAssertEqual(empty.set.openKeys, [laneKey("x")])
        XCTAssertFalse(empty.unpublished, "merging records nothing as the laptop's own")
        XCTAssertEqual(hubSet.set.merged(with: empty.set), hubSet.set)
    }

    func testFirstRunOnlyAddsAndNeverReplaces() {
        var hub = replica("desk")
        hub.recordOpen(laneKey("kept"), now: t0)
        hub.recordOpen(laneKey("gone"), now: t0)
        hub.recordClose(laneKey("gone"), now: t0)
        var laptop = replica("laptop")
        laptop.merge(remote: hub.set)
        let added = laptop.seed(confirmedOpen: [laneKey("gone"), laneKey("mine")], selected: laneKey("mine"), now: t0)
        XCTAssertEqual(added, 1, "a lane the set already has a record of is not seeded")
        XCTAssertEqual(Set(laptop.set.openKeys), [laneKey("kept"), laneKey("mine")])
        XCTAssertEqual(laptop.set.entry(laneKey("gone"))?.state, .closed)
    }

    func testTheCounterRisesPastEverythingSeen() {
        var a = replica("laptop"), b = replica("desk")
        for _ in 0..<5 { a.recordOpen(laneKey("x"), now: t0); a.recordClose(laneKey("x"), now: t0) }
        b.merge(remote: a.set)
        b.recordOpen(laneKey("x"), now: t0)
        XCTAssertGreaterThan(b.set.entry(laneKey("x"))!.stamp.counter, a.set.entry(laneKey("x"))!.stamp.counter)
    }
}

// MARK: Helpers

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        return z ^ (z >> 31)
    }
}

private func randomSet(_ rng: inout SeededGenerator) -> OpenLaneSet {
    var entries: [OpenLaneEntry] = []
    for _ in 0..<Int.random(in: 0...6, using: &rng) {
        let key = laneKey("lane-\(Int.random(in: 0..<4, using: &rng))", host: ["a", "b"].randomElement(using: &rng)!)
        entries.append(OpenLaneEntry(key: key, state: Bool.random(using: &rng) ? .open : .closed,
                                     stamp: .init(counter: UInt64.random(in: 1...8, using: &rng),
                                                  actor: ["x", "y", "z"].randomElement(using: &rng)!), at: 1))
    }
    var selection: OpenLaneSelection?
    if Bool.random(using: &rng) {
        selection = OpenLaneSelection(key: Bool.random(using: &rng) ? laneKey("lane-0", host: "a") : nil,
                                      stamp: .init(counter: UInt64.random(in: 1...8, using: &rng),
                                                   actor: ["x", "y"].randomElement(using: &rng)!), at: 1)
    }
    return OpenLaneSet(entries: entries, selection: selection, floor: Bool.random(using: &rng) ? UInt64.random(in: 0...6, using: &rng) : 0)
}
