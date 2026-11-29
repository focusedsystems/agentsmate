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
        XCTAssertTrue(OpenLaneBoard.replayed(b, [.init(.close, laneKey("a"), seenN: seen)]).openKeys.isEmpty)
        // The other Mac closed and reopened it meanwhile: this close is stale and loses.
        var other = b
        other.replay([.init(.close, laneKey("a"), seenN: seen)])
        other.replay([.init(.open, laneKey("a"))])
        XCTAssertNotEqual(other.lane(laneKey("a"))?.n, seen, "a change number is never reused")
        XCTAssertFalse(other.replay([.init(.close, laneKey("a"), seenN: seen)]))
        XCTAssertEqual(other.openKeys, [laneKey("a")])
    }

    func testASelectionAppliesOnlyIfTheSelectionIsUnchangedSinceItWasSeen() {
        var b = OpenLaneBoard()
        b.replay([.init(.open, laneKey("a")), .init(.open, laneKey("b"))])
        XCTAssertTrue(b.replay([.init(.select, laneKey("a"), seenN: 0)]))
        let n = b.selection!.n
        XCTAssertFalse(b.replay([.init(.select, laneKey("b"), seenN: 0)]), "stale: someone selected since")
        XCTAssertTrue(b.replay([.init(.select, laneKey("b"), seenN: n)]))
        XCTAssertFalse(b.replay([.init(.select, laneKey("zzz"), seenN: b.selection!.n)]), "only an open lane can be selected")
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

    func testTheFileHoldsNoTitlePathPromptOrCommand() throws {
        var b = OpenLaneBoard()
        b.replay([.init(.open, laneKey("cx-munki"))]); b.replay([.init(.select, laneKey("cx-munki"))])
        let text = String(decoding: try b.encoded(), as: UTF8.self)
        for word in ["title", "path", "directory", "prompt", "command", "env", "/Users"] { XCTAssertFalse(text.contains(word), word) }
    }
}

extension OpenLaneBoard {
    static func replayed(_ board: OpenLaneBoard, _ actions: [Action]) -> OpenLaneBoard { var b = board; b.replay(actions); return b }
}
