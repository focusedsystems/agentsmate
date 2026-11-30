import XCTest
import AgentsMateStatus
@testable import AgentsMate

private let t0 = Date(timeIntervalSince1970: 6_000_000)

/// A queued rename that is waiting for a title says so, and types nothing.
@MainActor
final class RenameWaitingNoticeTests: XCTestCase {
    private func store(_ defaults: UserDefaults) -> AgentLaneStore {
        let backend = ClaudeBackgroundLaneBackend()
        let store = AgentLaneStore(configuration: .init(termProgram: "test", sessionFileDirectory: nil, summaryCacheFile: nil,
                                                        pullRequestLedgerFile: nil, pullRequestSeedFile: nil),
                                   backends: [backend], statusFeed: nil, defaults: defaults)
        store.sync(lanes: [AgentLane(id: "b", title: "B", backendID: backend.id)])
        return store
    }

    /// A queued rename that was measured against a title, then a relaunch.
    private func relaunched() throws -> (AgentLaneStore, AgentLaneSession) {
        let defaults = UserDefaults(suiteName: "waiting-\(UUID().uuidString)")!
        let first = store(defaults)
        first.adopt(sessionTitle: "Old", for: "b")
        first.rename("b", to: "Mine")
        let second = store(defaults)
        let session = try XCTUnwrap(second.sessions["b"])
        XCTAssertTrue(session.titleSync.isWeighingSessionTitle)
        session.showRenameNotice(nil)
        return (second, session)
    }

    func testAnUnreadableTitleAfterARelaunchLeavesTheRenameQueuedAndSaysSoOnceItHasWaitedAWhile() throws {
        let (store, session) = try relaunched()
        store.flushPendingRename("b", now: t0)
        XCTAssertNil(session.renameNotice, "no flash while the next read is simply due")
        store.flushPendingRename("b", now: t0.addingTimeInterval(30))
        XCTAssertNil(session.renameNotice)
        store.flushPendingRename("b", now: t0.addingTimeInterval(90))
        XCTAssertNotNil(session.renameNotice, "waiting for a title that is not coming")
        store.flushPendingRename("b", now: t0.addingTimeInterval(86_400))
        XCTAssertEqual(session.titleSync.pending, "Mine", "it stays queued, and nothing times out into typing it")
        XCTAssertNotNil(session.renameNotice)
    }

    func testTheNoticeEndsWhenTheTitleIsReadAgainAndNotBeforeAndAnUnreadableReadDoesNotEndIt() throws {
        let (store, session) = try relaunched()
        store.flushPendingRename("b", now: t0)
        store.flushPendingRename("b", now: t0.addingTimeInterval(90))
        XCTAssertNotNil(session.renameNotice)
        store.adopt(sessionTitle: nil, for: "b")
        XCTAssertNotNil(session.renameNotice, "an unreadable title ends nothing")
        store.adopt(sessionTitle: "Old", for: "b")
        XCTAssertFalse(session.titleSync.isWeighingSessionTitle)
        XCTAssertNil(session.renameNotice, "the baseline was read, so the wait is over")
    }

    func testOneDifferentTitleKeepsTheWaitAndItsNoticeUntilASecondDecidesIt() throws {
        let (store, session) = try relaunched()
        store.adopt(sessionTitle: "Other", for: "b")
        store.flushPendingRename("b", now: t0)
        store.flushPendingRename("b", now: t0.addingTimeInterval(90))
        XCTAssertNotNil(session.renameNotice, "one read of a different title is not yet an answer")
        store.adopt(sessionTitle: "Other", for: "b")
        XCTAssertNil(session.titleSync.pending)
        XCTAssertNil(session.renameNotice)
    }

    func testALaterRenameOrAResetEndsItWithoutHidingTheNewerNotice() throws {
        let (store, session) = try relaunched()
        store.flushPendingRename("b", now: t0)
        store.flushPendingRename("b", now: t0.addingTimeInterval(90))
        XCTAssertNotNil(session.renameNotice)
        store.rename("b", to: "Another")
        XCTAssertNotEqual(session.renameNotice, "", "the new queued name says why it waits")
        XCTAssertFalse(session.titleSync.isWeighingSessionTitle)
        store.rename("b", to: nil)
        XCTAssertNil(session.renameNotice)
    }
}
