import XCTest
@testable import AgentsMate

/// A title the agent keeps after a rename of this Mac was ignored stays seen: the limit ending never turns the
/// same title into a change. Values and a controlled clock only.
final class LateTitleLimitTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 7_000_000)
    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }
    private var past: TimeInterval { LaneTitleSync.lateTitleWindow + 20 }

    /// This Mac typed A; B arrives at 5 s. `known`: the title was Old; otherwise it was not read yet.
    private func typedThenNewer(known: Bool) -> LaneTitleSync {
        var sync = LaneTitleSync(acknowledged: known ? "Old" : nil)
        sync.rowRenamed(to: "A")
        sync.typed(now: t0)
        sync.nameSetElsewhere(sessionTitle: known ? "Old" : nil, newName: "B", now: at(5))
        return sync
    }

    func testATitleThatStaysAIsNeverTakenHoweverLongItStays() {
        for known in [true, false] {
            var sync = typedThenNewer(known: known)
            var time: TimeInterval = 10
            while time < 10_000 {
                XCTAssertNil(sync.observe(title: "A", rowName: "B", now: at(time)), "known \(known), \(time) s")
                time += 10
            }
            XCTAssertNotEqual(sync.acknowledged, "A", "known \(known): A is never settled as the row's title")
            XCTAssertNil(sync.observe(title: "A", rowName: "B", now: at(20_000)))
        }
    }

    func testOldAndABackAndForthOnBothSidesOfTheLimitChangeNothing() {
        for known in [true, false] {
            var sync = typedThenNewer(known: known)
            if !known { for _ in 0..<2 { XCTAssertNil(sync.observe(title: "Old", rowName: "B", now: at(10))) } }
            var time: TimeInterval = 20
            for step in 0..<40 {
                let title = step % 2 == 0 ? "A" : "Old"
                XCTAssertNil(sync.observe(title: title, rowName: "B", now: at(time)), "\(title) at \(time) s, known \(known)")
                time += past / 12
            }
            XCTAssertEqual(sync.acknowledged, "Old", "known \(known): the settled title is still the old one")
        }
    }

    func testADifferentTitleIsTakenAfterTwoReadsDuringTheLimitAndAfterIt() {
        for when in [20.0, past + 100] {
            var sync = typedThenNewer(known: true)
            XCTAssertNil(sync.observe(title: "A", rowName: "B", now: at(10)))
            XCTAssertNil(sync.observe(title: "C", rowName: "B", now: at(when)))
            XCTAssertNil(sync.observe(title: "A", rowName: "B", now: at(when + 1)), "A is already seen: it is neither a change nor a read of C")
            XCTAssertEqual(sync.observe(title: "C", rowName: "B", now: at(when + 2)), "C", "the second read of C, when \(when)")
        }
    }

    func testATitleThatReallyChangedToCAndBackToAIsTakenAsANewAAfterTheLimit() {
        var sync = typedThenNewer(known: true)
        XCTAssertNil(sync.observe(title: "A", rowName: "B", now: at(10)))
        XCTAssertNil(sync.observe(title: "C", rowName: "B", now: at(20)))
        XCTAssertEqual(sync.observe(title: "C", rowName: "B", now: at(21)), "C")
        let later = past + 100
        XCTAssertNil(sync.observe(title: "A", rowName: "C", now: at(later)))
        XCTAssertEqual(sync.observe(title: "A", rowName: "C", now: at(later + 1)), "A", "the title changed, so A is new again")
    }

    func testAFirstSeenAfterTheLimitIsHandledAsAnyOtherTitle() {
        var sync = typedThenNewer(known: true)
        XCTAssertNil(sync.observe(title: "Old", rowName: "B", now: at(10)))
        XCTAssertNil(sync.observe(title: "A", rowName: "B", now: at(past + 10)))
        XCTAssertEqual(sync.observe(title: "A", rowName: "B", now: at(past + 11)), "A", "stated limit: never seen during the limit")
    }

    func testAgentTakingTheRowsNewNameEndsWhatWasSeenSoALaterAIsNew() {
        var sync = typedThenNewer(known: true)
        XCTAssertNil(sync.observe(title: "A", rowName: "B", now: at(10)), "A is seen")
        XCTAssertNil(sync.observe(title: "B", rowName: "B", now: at(20)), "the agent now has the row's name: a real change from A")
        XCTAssertNil(sync.observe(title: "A", rowName: "B", now: at(past + 5)))
        XCTAssertEqual(sync.observe(title: "A", rowName: "B", now: at(past + 6)), "A", "so A coming back is new")
    }
}
