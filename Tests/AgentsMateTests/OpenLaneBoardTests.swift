import XCTest
@testable import AgentsMate

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

func laneKey(_ session: String, host: String = "hub-mac", kind: String = "tmux") -> OpenLaneKey {
    OpenLaneKey(kind: kind, host: host, session: session)!
}

final class OpenLaneBoardTests: XCTestCase {
    func testKeysNeedAConfirmedHostAndASessionOrLane() {
        XCTAssertNil(OpenLaneKey(kind: "tmux", host: "", session: "a"))
        XCTAssertNil(OpenLaneKey(kind: "tmux", host: "hub-mac"))
        XCTAssertNil(OpenLaneKey(kind: "tmux", host: "hub mac", session: "a"))
        XCTAssertNil(OpenLaneKey(kind: "tmux", host: "hub-mac", session: "$(touch x)"))
        XCTAssertNil(OpenLaneKey(kind: "tmux", host: "hub-mac", session: "-rf"))
        XCTAssertNil(OpenLaneKey(kind: "Tmux", host: "hub-mac", session: "a"))
        XCTAssertNotEqual(laneKey("work", host: "a").canonical, laneKey("work", host: "b").canonical)
        XCTAssertNotEqual(laneKey("work", kind: "tmux").canonical, laneKey("work", kind: "claude-bg").canonical)
    }

    func testAnOpenAlwaysAppliesAndNeverDuplicates() {
        var b = OpenLaneBoard()
        XCTAssertTrue(b.replay([.init(.open, laneKey("a"))]))
        XCTAssertFalse(b.replay([.init(.open, laneKey("a"))]), "already open: nothing changes")
        XCTAssertEqual(b.openKeys, [laneKey("a")])
        XCTAssertEqual(b.revision, 1)
    }

    func testACloseAppliesOnlyIfTheLaneIsUnchangedSinceItWasSeen() {
        var b = OpenLaneBoard()
        b.replay([.init(.open, laneKey("a"))])
        let seen = b.lane(laneKey("a"))!.n
        XCTAssertTrue(OpenLaneBoard.replayed(b, [.init(.close, laneKey("a"), seenN: seen, epoch: b.epoch, laneToken: b.lane(laneKey("a"))?.token)]).openKeys.isEmpty)
        // The other Mac closed and reopened it meanwhile: this close is stale and loses.
        var other = b
        other.replay([.init(.close, laneKey("a"), seenN: seen, epoch: b.epoch, laneToken: b.lane(laneKey("a"))?.token)])
        other.replay([.init(.open, laneKey("a"))])
        XCTAssertNotEqual(other.lane(laneKey("a"))?.n, seen, "a change number is never reused")
        XCTAssertFalse(other.replay([.init(.close, laneKey("a"), seenN: seen, epoch: b.epoch, laneToken: b.lane(laneKey("a"))?.token)]))
        XCTAssertEqual(other.openKeys, [laneKey("a")])
    }

    func testASelectionAppliesOnlyIfTheSelectionIsUnchangedSinceItWasSeen() {
        var b = OpenLaneBoard()
        b.replay([.init(.open, laneKey("a")), .init(.open, laneKey("b"))])
        XCTAssertTrue(b.replay([.init(.select, laneKey("a"), seenN: 0, epoch: b.epoch, laneToken: b.lane(laneKey("a"))?.token)]))
        let n = b.selection!.n
        XCTAssertFalse(b.replay([.init(.select, laneKey("b"), seenN: 0, epoch: b.epoch, laneToken: b.lane(laneKey("b"))?.token)]), "stale: someone selected since")
        XCTAssertTrue(b.replay([.init(.select, laneKey("b"), seenN: n, epoch: b.epoch, laneToken: b.lane(laneKey("b"))?.token)]))
        XCTAssertFalse(b.replay([.init(.select, laneKey("zzz"), seenN: b.selection!.n, epoch: b.epoch)]), "only an open lane can be selected")
    }

    func testTheBoardStaysWithinItsLimits() {
        var b = OpenLaneBoard()
        for i in 0..<(OpenLaneBoard.maximumLanes + 20) { b.replay([.init(.open, laneKey("lane-\(i)"))]) }
        XCTAssertEqual(b.lanes.count, OpenLaneBoard.maximumLanes)
        XCTAssertNoThrow(try b.encoded())
    }

    func testUnknownFieldsSurviveARoundTripAndNothingIsRemovedByRepeat() throws {
        let json = """
        {"version":1,"revision":4,"future":{"a":[1,{"b":null}]},
         "lanes":[{"key":{"kind":"tmux","host":"hub-mac","session":"x"},"n":3,"note":"kept"}],
         "selection":{"key":{"kind":"tmux","host":"hub-mac","session":"x"},"n":4}}
        """
        let b = try OpenLaneBoard.decode(Data(json.utf8))
        let again = try OpenLaneBoard.decode(b.encoded())
        XCTAssertEqual(again, b)
        XCTAssertEqual(again.extra["future"], b.extra["future"])
        XCTAssertEqual(again.lane(laneKey("x"))?.extra["note"], .string("kept"))
    }

    func testHostileAndBuggyFilesAreRefusedNeverReadAsEmpty() {
        func decodes(_ s: String) -> Bool { (try? OpenLaneBoard.decode(Data(s.utf8))) != nil }
        XCTAssertThrowsError(try OpenLaneBoard.decode(Data()))
        XCTAssertThrowsError(try OpenLaneBoard.decode(Data(repeating: 0x20, count: OpenLaneBoard.maximumBytes + 1)))
        XCTAssertFalse(decodes("not json")); XCTAssertFalse(decodes("[]")); XCTAssertFalse(decodes("{\"version\":0,\"revision\":0}"))
        let k = "{\"kind\":\"tmux\",\"host\":\"h\",\"session\":\"x\"}"
        XCTAssertTrue(decodes("{\"version\":1,\"revision\":5,\"lanes\":[{\"key\":\(k),\"n\":5}]}"))
        XCTAssertFalse(decodes("{\"version\":1,\"revision\":5,\"lanes\":[{\"key\":\(k),\"n\":6}]}"), "a change number above the revision")
        XCTAssertFalse(decodes("{\"version\":1,\"revision\":\(UInt64(1) << 41),\"lanes\":[]}"), "an impossible revision")
        XCTAssertFalse(decodes("{\"version\":1,\"revision\":5,\"lanes\":[{\"key\":{\"kind\":\"tmux\",\"host\":\"h;x\",\"session\":\"x\"},\"n\":1}]}"), "a hostile key")
    }

    func testASessionRecordIsOnlyIdsTimesAndNumbersAndAnInvalidOneIsDropped() throws {
        XCTAssertNotNil(OpenLaneBoard.SessionRecord(id: "$7", created: 1_800_000_000, serverPID: 4242, serverStart: 1_799_999_000, columns: 120, rows: 30))
        for bad in [("7", Int64(1)), ("$7;x", Int64(1)), ("$", Int64(1)), ("$7", Int64(0)), ("$7", Int64(-5))] as [(String, Int64)] {
            XCTAssertNil(OpenLaneBoard.SessionRecord(id: bad.0, created: bad.1, serverPID: 4242, serverStart: 1), "\(bad)")
        }
        XCTAssertNil(OpenLaneBoard.SessionRecord(id: "$7", created: 1, serverPID: 1, serverStart: 1), "pid 1 is not a tmux server")
        XCTAssertNil(OpenLaneBoard.SessionRecord(id: "$7", created: 1, serverPID: 4242, serverStart: 1, columns: 99_999))
        let k = "{\"kind\":\"tmux\",\"host\":\"h\",\"session\":\"x\"}"
        let hostile = "{\"version\":1,\"revision\":2,\"lanes\":[{\"key\":\(k),\"n\":1,\"session\":{\"id\":\"$7; rm\",\"created\":1,\"serverPID\":5,\"serverStart\":1}}]}"
        let b = try OpenLaneBoard.decode(Data(hostile.utf8))
        XCTAssertEqual(b.openKeys.count, 1, "the lane survives")
        XCTAssertNil(b.lanes.values.first?.session, "the invalid record does not")
        let old = "{\"version\":1,\"revision\":2,\"lanes\":[{\"key\":\(k),\"n\":1}]}"
        XCTAssertNil(try OpenLaneBoard.decode(Data(old.utf8)).lanes.values.first?.session, "a board from before the field")
        let good = OpenLaneBoard.SessionRecord(id: "$7", created: 1_800_000_000, serverPID: 4242, serverStart: 1_799_999_000, columns: 120, rows: 30)!
        var board = OpenLaneBoard()
        board.replay([.init(.open, laneKey("x"), session: good)])
        XCTAssertEqual(try OpenLaneBoard.decode(board.encoded()).lane(laneKey("x"))?.session, good)
    }

    func testDimensionsAreOneToAThousandAndARevisionAtTheLimitWritesNothing() {
        for bad in [Int.max, Int.min, 1001, 0, -1] { XCTAssertNil(OpenLaneBoard.SessionRecord.dimension(bad), "\(bad)") }
        XCTAssertEqual(OpenLaneBoard.SessionRecord.dimension(1), 1); XCTAssertEqual(OpenLaneBoard.SessionRecord.dimension(1000), 1000)
        XCTAssertNil(OpenLaneBoard.SessionRecord(id: "$1", created: 1, serverPID: 5, serverStart: 1, columns: Int.max))
        XCTAssertNil(OpenLaneBoard.SessionRecord(id: "$1", created: 1, serverPID: 5, serverStart: 1, rows: -4))
        var b = OpenLaneBoard(revision: OpenLaneBoard.maximumRevision - 1)
        XCTAssertFalse(b.replay([.init(.open, laneKey("x"))]), "no wrap, no number a file may not hold")
        XCTAssertTrue(b.openKeys.isEmpty)
    }

    func testIdentifyChangesTheRecordWithoutChangingTheLanesNumber() {
        var b = OpenLaneBoard()
        b.replay([.init(.open, laneKey("x"))])
        let n = b.lane(laneKey("x"))!.n
        let rec = OpenLaneBoard.SessionRecord(id: "$1", created: 5, serverPID: 9, serverStart: 7)!
        XCTAssertTrue(b.replay([.init(.identify, laneKey("x"), session: rec)]))
        XCTAssertEqual(b.lane(laneKey("x"))?.n, n, "so a close that saw the open still applies")
        XCTAssertEqual(b.lane(laneKey("x"))?.session, rec)
        XCTAssertFalse(b.replay([.init(.identify, laneKey("x"), session: rec)]))
        XCTAssertFalse(b.replay([.init(.identify, laneKey("never-open"), session: rec)]), "a lane that is not open gets none")
    }

    func testTheFileHoldsNoTitlePathPromptOrCommand() throws {
        var b = OpenLaneBoard()
        b.replay([.init(.open, laneKey("cx-sample"))]); b.replay([.init(.select, laneKey("cx-sample"), epoch: b.epoch, laneToken: b.lane(laneKey("cx-sample"))?.token)])
        let text = String(decoding: try b.encoded(), as: UTF8.self)
        for word in ["title", "path", "directory", "prompt", "command", "env", "/Users"] { XCTAssertFalse(text.contains(word), word) }
    }
}

extension OpenLaneBoard {
    static func replayed(_ board: OpenLaneBoard, _ actions: [Action]) -> OpenLaneBoard { var b = board; b.replay(actions); return b }

    /// A restored file under the same id can hand a number out again. A close made against the older copy names the old
    /// lane's token, so it cannot close a different lane that has the same number now.
    func testACloseAgainstAnOlderCopyCannotHitANewLaneThatReusedItsNumber() {
        var older = OpenLaneBoard()
        older.replay([.init(.open, laneKey("a"))])
        let staleClose = OpenLaneBoard.Action(.close, laneKey("a"), seenN: older.lane(laneKey("a"))!.n, epoch: older.epoch, laneToken: older.lane(laneKey("a"))!.token)
        // The same file, restored to before that lane, then the lane opened again: same epoch, same revision number, another lane.
        var restored = OpenLaneBoard(epoch: older.epoch)
        restored.replay([.init(.open, laneKey("a"))])
        XCTAssertEqual(restored.lane(laneKey("a"))?.n, older.lane(laneKey("a"))?.n, "the number is reused")
        XCTAssertNotEqual(restored.lane(laneKey("a"))?.token, older.lane(laneKey("a"))?.token)
        XCTAssertFalse(restored.replay([staleClose]))
        XCTAssertEqual(restored.openKeys, [laneKey("a")])
    }
}
