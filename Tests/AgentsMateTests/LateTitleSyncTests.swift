import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// The state that ignores a late title for a rename this Mac sent, as values and a controlled clock.
@MainActor
final class LateTitleSyncTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 6_000_000)

    func testANewAAfterTheLimitIsTakenAndOneInsideItIsNot() throws {
        var sync = LaneTitleSync(acknowledged: "Old")
        sync.rowRenamed(to: "A")
        sync.typed(now: t0)
        sync.nameSetElsewhere(sessionTitle: "Old", newName: "B", now: t0.addingTimeInterval(5))
        for offset in [10.0, 60, 150, LaneTitleSync.lateTitleWindow - 1] {
            XCTAssertNil(sync.observe(title: "A", rowName: "B", now: t0.addingTimeInterval(offset)), "inside the limit, \(offset) s")
            XCTAssertNil(sync.observe(title: "A", rowName: "B", now: t0.addingTimeInterval(offset)))
        }
        let after = t0.addingTimeInterval(LaneTitleSync.lateTitleWindow + 1)
        XCTAssertNil(sync.observe(title: "A", rowName: "B", now: after))
        XCTAssertEqual(sync.observe(title: "A", rowName: "B", now: after), "A", "after the limit, a title is followed as any other")
    }

    func testThePersonRenamingTheRowOrResettingItOrChangingItsSessionEndsIt() throws {
        func ignoring() -> LaneTitleSync {
            var sync = LaneTitleSync(acknowledged: "Old")
            sync.rowRenamed(to: "A")
            sync.typed(now: t0)
            sync.nameSetElsewhere(sessionTitle: "Old", newName: "B", now: t0.addingTimeInterval(5))
            return sync
        }
        var control = ignoring()
        XCTAssertNil(control.observe(title: "A", rowName: "B", now: t0.addingTimeInterval(10)))
        XCTAssertNil(control.observe(title: "A", rowName: "B", now: t0.addingTimeInterval(10)))
        XCTAssertEqual(control.acknowledged, "Old", "still ignored")
        var renamed = ignoring()
        renamed.rowRenamed(to: "Mine")
        XCTAssertNil(renamed.observe(title: "A", rowName: "Mine", now: t0.addingTimeInterval(10)))
        XCTAssertNil(renamed.observe(title: "A", rowName: "Mine", now: t0.addingTimeInterval(10)))
        XCTAssertTrue(renamed.hasPending, "the person's new name is what waits")
        renamed.typed(now: t0.addingTimeInterval(11))
        XCTAssertNil(renamed.observe(title: "Mine", rowName: "Mine", now: t0.addingTimeInterval(12)))
        XCTAssertNil(renamed.observe(title: "A", rowName: "Mine", now: t0.addingTimeInterval(13)))
        XCTAssertEqual(renamed.observe(title: "A", rowName: "Mine", now: t0.addingTimeInterval(13)), "A",
                       "a rename by the person ends it: A is followed like any other title")
        var reset = ignoring()
        reset.rowReset(sessionTitle: "Old")
        XCTAssertNil(reset.observe(title: "A", rowName: nil, now: t0.addingTimeInterval(10)))
        XCTAssertEqual(reset.observe(title: "A", rowName: nil, now: t0.addingTimeInterval(10)), "A")
        var moved = ignoring()
        moved.sessionChanged()
        XCTAssertNil(moved.observe(title: "A", rowName: "B", now: t0.addingTimeInterval(10)))
        XCTAssertEqual(moved.observe(title: "A", rowName: "B", now: t0.addingTimeInterval(10)), "A")
    }

    func testASecondNewerNameFromAnotherMacDoesNotLetTheFirstOneThroughAndTheListStaysSmall() throws {
        var sync = LaneTitleSync(acknowledged: "Old")
        sync.rowRenamed(to: "A")
        sync.typed(now: t0)
        sync.nameSetElsewhere(sessionTitle: "Old", newName: "B", now: t0.addingTimeInterval(5))
        sync.nameSetElsewhere(sessionTitle: "Old", newName: "B2", now: t0.addingTimeInterval(8))
        for _ in 0..<3 { XCTAssertNil(sync.observe(title: "A", rowName: "B2", now: t0.addingTimeInterval(20))) }
        XCTAssertEqual(sync.acknowledged, "Old", "A is still not a change")
        for n in 0..<20 { sync.nameSetElsewhere(sessionTitle: "Old", newName: "N\(n)", sending: "S\(n)", now: t0.addingTimeInterval(9)) }
        XCTAssertLessThanOrEqual(sync.ignoredCount, LaneTitleSync.maximumIgnored)
    }

    func testTheNameTheOtherMacAlreadyHasIsNotIgnored() {
        var sync = LaneTitleSync(acknowledged: "Old")
        sync.rowRenamed(to: "B")
        sync.typed(now: t0)
        sync.nameSetElsewhere(sessionTitle: "Old", newName: "B", now: t0.addingTimeInterval(5))
        XCTAssertEqual(sync.ignoredCount, 0, "A and B are the same name: nothing to ignore")
    }

    func testTheWindowCoversTheWaitTheAgeOfATitleAndTheNextCheck() {
        XCTAssertGreaterThanOrEqual(LaneTitleSync.lateTitleWindow,
                                    LaneTitleSync.awaitingWindow + AgentLaneStore.remoteTitleMaxAge + AgentLaneStore.remoteStatusInterval)
    }

    func testTheLateNameIsIgnoredBeforeTheFirstTitleIsLearnedAndAnOldTitleReadAroundItStaysOld() {
        var sync = LaneTitleSync()
        sync.rowRenamed(to: "A")
        sync.typed(now: t0)
        sync.nameSetElsewhere(sessionTitle: nil, newName: "B", now: t0.addingTimeInterval(5))
        let at = t0.addingTimeInterval(10)
        XCTAssertNil(sync.observe(title: "A", rowName: "B", now: at))
        XCTAssertNil(sync.observe(title: "Old", rowName: "B", now: at))
        XCTAssertNil(sync.observe(title: "A", rowName: "B", now: at), "A between two reads of the old title does not break the two")
        XCTAssertNil(sync.observe(title: "Old", rowName: "B", now: at))
        XCTAssertEqual(sync.acknowledged, "Old", "the first title learned is the old one, not A")
        for _ in 0..<3 {
            XCTAssertNil(sync.observe(title: "A", rowName: "B", now: at))
            XCTAssertNil(sync.observe(title: "Old", rowName: "B", now: at), "the old title is not taken as a new one after A")
        }
    }

    func testARunsLateNameIsIgnoredWhileItRunsAndForTheLimitAfterItEnds() {
        var sync = LaneTitleSync(acknowledged: "Old")
        sync.rowRenamed(to: "A")
        sync.nameSetElsewhere(sessionTitle: "Old", newName: "B", sending: "A", now: t0)
        let long = t0.addingTimeInterval(10_000)
        XCTAssertNil(sync.observe(title: "A", rowName: "B", now: long))
        XCTAssertNil(sync.observe(title: "A", rowName: "B", now: long), "no limit runs while the run is going")
        sync.sendEnded(name: "A", now: long)
        XCTAssertNil(sync.observe(title: "A", rowName: "B", now: long.addingTimeInterval(LaneTitleSync.lateTitleWindow - 1)))
        let after = long.addingTimeInterval(LaneTitleSync.lateTitleWindow + 1)
        XCTAssertNil(sync.observe(title: "A", rowName: "B", now: after))
        XCTAssertEqual(sync.observe(title: "A", rowName: "B", now: after), "A", "the limit runs from when the run ended")
        var other = LaneTitleSync(acknowledged: "Old")
        other.nameSetElsewhere(sessionTitle: "Old", newName: "B", sending: "A", now: t0)
        other.sendEnded(name: "Z", now: t0)
        XCTAssertNil(other.observe(title: "A", rowName: "B", now: long.addingTimeInterval(1_000_000)), "another name's run ending starts nothing")
    }

    func testAnotherMacGivingTheRowTheIgnoredNameItselfEndsIgnoringIt() {
        var sync = LaneTitleSync(acknowledged: "Old")
        sync.rowRenamed(to: "A")
        sync.typed(now: t0)
        sync.nameSetElsewhere(sessionTitle: "Old", newName: "B", now: t0.addingTimeInterval(5))
        XCTAssertEqual(sync.ignoredCount, 1)
        sync.nameSetElsewhere(sessionTitle: "Old", newName: "A", now: t0.addingTimeInterval(8))
        XCTAssertEqual(sync.ignoredCount, 0, "the row's own name is not a late title")
    }
}
