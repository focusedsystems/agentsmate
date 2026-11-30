import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// The state that ignores a late title for a rename this Mac sent, as values and a controlled clock.
@MainActor
final class LateTitleSyncTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 6_000_000)

    func testAnAThatWasNotSeenInsideTheLimitIsTakenAfterItAndOneSeenInsideIsNot() throws {
        for seenInside in [false, true] {
            var sync = LaneTitleSync(acknowledged: "Old")
            sync.rowRenamed(to: "A")
            sync.typed(now: t0)
            sync.nameSetElsewhere(sessionTitle: "Old", newName: "B", now: t0.addingTimeInterval(5))
            if seenInside {
                for offset in [10.0, 60, 150, LaneTitleSync.lateTitleWindow - 1] {
                    XCTAssertNil(sync.observe(title: "A", rowName: "B", now: t0.addingTimeInterval(offset)), "inside the limit, \(offset) s")
                }
            }
            let after = t0.addingTimeInterval(LaneTitleSync.lateTitleWindow + 1)
            XCTAssertNil(sync.observe(title: "A", rowName: "B", now: after))
            let taken = sync.observe(title: "A", rowName: "B", now: after)
            XCTAssertEqual(taken, seenInside ? nil : "A", "seen inside: \(seenInside)")
        }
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
        for n in 0..<20 { sync.nameSetElsewhere(sessionTitle: "Old", newName: "N\(n)", sending: ("S\(n)", UUID()), now: t0.addingTimeInterval(9)) }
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
        for seenWhileRunning in [false, true] {
            let run = UUID()
            var sync = LaneTitleSync(acknowledged: "Old")
            sync.rowRenamed(to: "A")
            sync.nameSetElsewhere(sessionTitle: "Old", newName: "B", sending: ("A", run), now: t0)
            XCTAssertTrue(sync.everyOpenEntryHasA(run: run))
            let long = t0.addingTimeInterval(10_000)
            if seenWhileRunning {
                XCTAssertNil(sync.observe(title: "A", rowName: "B", now: long))
                XCTAssertNil(sync.observe(title: "A", rowName: "B", now: long), "no limit runs while the run is going")
            }
            sync.sendEnded(run: run, now: long)
            XCTAssertTrue(sync.everyOpenEntryHasA(run: nil), "ended, so no entry is left without an end")
            if seenWhileRunning { XCTAssertNil(sync.observe(title: "A", rowName: "B", now: long.addingTimeInterval(LaneTitleSync.lateTitleWindow - 1))) }
            let after = long.addingTimeInterval(LaneTitleSync.lateTitleWindow + 1)
            XCTAssertNil(sync.observe(title: "A", rowName: "B", now: after))
            XCTAssertEqual(sync.observe(title: "A", rowName: "B", now: after), seenWhileRunning ? nil : "A",
                           "the limit runs from when the run ended; a title seen is still seen: \(seenWhileRunning)")
        }
    }

    func testOnlyTheRunWithTheTokenEndsItsEntryAndTwoRunsOfTheSameNameStayApart() {
        let first = UUID(), second = UUID()
        var sync = LaneTitleSync(acknowledged: "Old")
        sync.nameSetElsewhere(sessionTitle: "Old", newName: "B", sending: ("A", first), now: t0)
        sync.sendEnded(run: second, now: t0.addingTimeInterval(1))
        XCTAssertEqual(sync.ignoredEnds.count, 1)
        XCTAssertNil(sync.ignoredEnds[0] ?? nil, "another run ending starts no limit")
        sync.sendEnded(run: first, now: t0.addingTimeInterval(2))
        let end = sync.ignoredEnds[0]
        XCTAssertEqual(end, t0.addingTimeInterval(2 + LaneTitleSync.lateTitleWindow))
        // The second run sends the same name later: its entry is its own, and the first run ending again changes nothing.
        sync.nameSetElsewhere(sessionTitle: "Old", newName: "B2", sending: ("A", second), now: t0.addingTimeInterval(50))
        XCTAssertEqual(sync.ignoredEnds.count, 1, "one entry for the name")
        sync.sendEnded(run: first, now: t0.addingTimeInterval(60))
        XCTAssertNil(sync.ignoredEnds[0] ?? nil, "the older run cannot start, extend or clear the newer run's entry")
        sync.sendEnded(run: second, now: t0.addingTimeInterval(70))
        XCTAssertEqual(sync.ignoredEnds[0], t0.addingTimeInterval(70 + LaneTitleSync.lateTitleWindow))
    }

    func testAStateThatCameBackFromACopyGivesEveryEntryWithoutARunItsFullLimit() {
        let run = UUID(), other = UUID()
        var sync = LaneTitleSync(acknowledged: "Old")
        sync.nameSetElsewhere(sessionTitle: "Old", newName: "B", sending: ("A", run), now: t0)
        var kept = sync
        kept.limitEntriesWithoutARun(active: run, now: t0.addingTimeInterval(100))
        XCTAssertNil(kept.ignoredEnds[0] ?? nil, "the same run is still going: it will end the entry")
        var gone = sync
        gone.limitEntriesWithoutARun(active: nil, now: t0.addingTimeInterval(100))
        XCTAssertEqual(gone.ignoredEnds[0], t0.addingTimeInterval(100 + LaneTitleSync.lateTitleWindow))
        var another = sync
        another.limitEntriesWithoutARun(active: other, now: t0.addingTimeInterval(100))
        XCTAssertEqual(another.ignoredEnds[0], t0.addingTimeInterval(100 + LaneTitleSync.lateTitleWindow), "the same name is not the same run")
        XCTAssertTrue(another.everyOpenEntryHasA(run: other))
    }

    func testASeenTitleSurvivesAnotherNewerNameAndTheFourNameLimitAndEndsWhenTheRowTakesTheName() {
        var sync = LaneTitleSync(acknowledged: "Old")
        sync.rowRenamed(to: "A")
        sync.typed(now: t0)
        sync.nameSetElsewhere(sessionTitle: "Old", newName: "B", now: t0.addingTimeInterval(5))
        XCTAssertNil(sync.observe(title: "A", rowName: "B", now: t0.addingTimeInterval(10)))
        XCTAssertEqual(sync.seenCount, 1)
        for title in [nil, "Old"] as [String?] {
            var next = sync
            next.nameSetElsewhere(sessionTitle: title, newName: "B2", now: t0.addingTimeInterval(20))
            for n in 0..<8 { next.nameSetElsewhere(sessionTitle: title, newName: "Other\(n)", sending: ("S\(n)", UUID()), now: t0.addingTimeInterval(21)) }
            XCTAssertLessThanOrEqual(next.ignoredCount, LaneTitleSync.maximumIgnored)
            let long = t0.addingTimeInterval(LaneTitleSync.lateTitleWindow + 500)
            for _ in 0..<3 { XCTAssertNil(next.observe(title: "A", rowName: "Other7", now: long), "title \(title ?? "missing"): A is still seen") }
            XCTAssertNotEqual(next.acknowledged, "A")
        }
        var named = sync
        named.nameSetElsewhere(sessionTitle: "Old", newName: "A", now: t0.addingTimeInterval(30))
        XCTAssertEqual(named.seenCount, 0, "another Mac gave the row A itself")
        var many = LaneTitleSync(acknowledged: "Old")
        many.rowRenamed(to: "S")
        many.typed(now: t0)
        many.nameSetElsewhere(sessionTitle: "Old", newName: "B", sending: ("A0", UUID()), now: t0.addingTimeInterval(1))
        for n in 0..<10 {
            many.nameSetElsewhere(sessionTitle: "Old", newName: "B\(n)", sending: ("A\(n)", UUID()), now: t0.addingTimeInterval(2))
            XCTAssertNil(many.observe(title: "A\(n)", rowName: "B\(n)", now: t0.addingTimeInterval(3)))
        }
        XCTAssertLessThanOrEqual(many.seenCount, LaneTitleSync.maximumIgnored, "the list of seen titles is small too")
    }

    func testAnotherMacSendingAAndThenANewerNameCannotBringAThatWasSeenBack() {
        var sync = LaneTitleSync(acknowledged: "Old")
        sync.rowRenamed(to: "A")
        sync.typed(now: t0)
        sync.nameSetElsewhere(sessionTitle: "Old", newName: "B", now: t0.addingTimeInterval(5))
        XCTAssertNil(sync.observe(title: "A", rowName: "B", now: t0.addingTimeInterval(10)))
        sync.nameSetElsewhere(sessionTitle: "A", newName: "A", now: t0.addingTimeInterval(20))
        sync.nameSetElsewhere(sessionTitle: "A", newName: "B3", now: t0.addingTimeInterval(30))
        let long = t0.addingTimeInterval(LaneTitleSync.lateTitleWindow + 500)
        for _ in 0..<3 { XCTAssertNil(sync.observe(title: "A", rowName: "B3", now: long)) }
        XCTAssertEqual(sync.acknowledged, "A", "the title is A and was settled so; reading it changes nothing")
    }

    func testThePersonRenamingResettingOrChangingSessionClearsWhatWasSeen() {
        func seen() -> LaneTitleSync {
            var sync = LaneTitleSync(acknowledged: "Old")
            sync.rowRenamed(to: "A")
            sync.typed(now: t0)
            sync.nameSetElsewhere(sessionTitle: "Old", newName: "B", now: t0.addingTimeInterval(5))
            _ = sync.observe(title: "A", rowName: "B", now: t0.addingTimeInterval(10))
            return sync
        }
        let long = t0.addingTimeInterval(LaneTitleSync.lateTitleWindow + 500)
        var reset = seen(); reset.rowReset(sessionTitle: "Old")
        XCTAssertEqual(reset.seenCount, 0)
        XCTAssertNil(reset.observe(title: "A", rowName: nil, now: long))
        XCTAssertEqual(reset.observe(title: "A", rowName: nil, now: long), "A")
        var moved = seen(); moved.sessionChanged()
        XCTAssertEqual(moved.seenCount, 0)
        var renamed = seen(); renamed.rowRenamed(to: "Mine")
        XCTAssertEqual(renamed.seenCount, 0)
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
