import XCTest
import AgentsMateStatus
@testable import AgentsMate

private let t0 = Date(timeIntervalSince1970: 5_000_000)

/// A typed rename that never shows is not typed again, and a title that is not the wanted one never
/// changes a waiting name. Every state here is a stand-in value; no session is touched.
final class RenameNoRetryTests: XCTestCase {
    func testATypedRenameWhoseOldTitleIsStillShownIsNotQueuedAgain() {
        var sync = LaneTitleSync(acknowledged: "Old")
        sync.rowRenamed(to: "Mine")
        XCTAssertNil(sync.observe(title: "Old", rowName: "Mine", now: t0))
        sync.typed(now: t0)
        for offset in [31.0, 40, 90, 3_600, 86_400] {
            XCTAssertNil(sync.observe(title: "Old", rowName: "Mine", now: t0.addingTimeInterval(offset)))
            XCTAssertNil(sync.pending, "the old title read \(offset) s later does not queue the name again")
            XCTAssertFalse(sync.hasPending)
        }
    }

    func testATypedRenameThatShowsLateStillSettlesAndTheRowKeepsItsName() {
        var sync = LaneTitleSync(acknowledged: "Old")
        sync.rowRenamed(to: "Mine")
        sync.typed(now: t0)
        XCTAssertNil(sync.observe(title: "Old", rowName: "Mine", now: t0.addingTimeInterval(60)))
        XCTAssertNil(sync.observe(title: "Mine", rowName: "Mine", now: t0.addingTimeInterval(61)))
        XCTAssertEqual(sync.acknowledged, "Mine")
        XCTAssertNil(sync.pending)
    }

    func testADifferentTitleReadTwiceNeverDropsAWaitingName() {
        var sync = LaneTitleSync(acknowledged: "Old")
        sync.rowRenamed(to: "Mine")
        XCTAssertNil(sync.observe(title: "Old", rowName: "Mine", now: t0))
        XCTAssertNil(sync.observe(title: "Old", rowName: "Mine", now: t0))
        for read in 1...4 {
            XCTAssertNil(sync.observe(title: "Theirs", rowName: "Mine", now: t0), "read \(read) does not replace the row's name")
            XCTAssertEqual(sync.pending, "Mine", "read \(read) does not drop the waiting name")
        }
        XCTAssertEqual(sync.acknowledged, "Old", "and nothing is settled with the different title")
    }

    func testADifferentTitleReadTwiceAfterARelaunchNeverDropsTheWaitingName() {
        var sync = LaneTitleSync(acknowledged: "Old", pending: "Mine")
        for read in 1...3 {
            XCTAssertNil(sync.observe(title: "Theirs", rowName: "Mine", now: t0))
            XCTAssertEqual(sync.pending, "Mine", "read \(read)")
        }
    }

    func testTheWaitingNameStillSettlesWhenTheSessionShowsIt() {
        var sync = LaneTitleSync(acknowledged: "Old")
        sync.rowRenamed(to: "Mine")
        XCTAssertNil(sync.observe(title: "Theirs", rowName: "Mine", now: t0))
        XCTAssertNil(sync.observe(title: "Mine", rowName: "Mine", now: t0))
        XCTAssertNil(sync.pending)
        XCTAssertEqual(sync.acknowledged, "Mine")
    }
}

/// One background run per row at a time, whatever happens to the row's session meanwhile.
@MainActor
final class OneRunPerRowTests: XCTestCase {
    private final class Gates: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [CheckedContinuation<Bool, Never>?] = []
        private var released: [Int: Bool] = [:]
        private var count = 0
        var started: Int { lock.lock(); defer { lock.unlock() }; return count }
        private func register() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; waiting.append(nil); return count - 1 }
        func wait() async -> Bool {
            let n = register()
            return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                lock.lock()
                if let result = released[n] { lock.unlock(); c.resume(returning: result) } else { waiting[n] = c; lock.unlock() }
            }
        }
        func release(_ n: Int, _ result: Bool = true) {
            lock.lock(); released[n] = result; let c = n < waiting.count ? waiting[n] : nil; if n < waiting.count { waiting[n] = nil }; lock.unlock()
            c?.resume(returning: result)
        }
    }

    private let listed = LaneStatus(agent: "claude", state: .running, lane: "Old", directory: "/work",
                                    sessionID: "zztest01-295a-489f-ba55-67beb2d1de68",
                                    event: ClaudeAgentsList.event, agentID: "zztest01", workerRunning: true)

    private func store() -> AgentLaneStore {
        let backend = ClaudeBackgroundLaneBackend()
        let store = AgentLaneStore(configuration: .init(termProgram: "test", sessionFileDirectory: nil, summaryCacheFile: nil,
                                                        pullRequestLedgerFile: nil, pullRequestSeedFile: nil),
                                   backends: [backend], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "one-run-\(UUID().uuidString)")!)
        store.sync(lanes: [AgentLane(id: "b", title: "B", backendID: backend.id)])
        return store
    }

    private func settle() async throws { try await Task.sleep(nanoseconds: 300_000_000) }

    private func waitFor(_ gates: Gates, runs: Int) async throws {
        let deadline = Date().addingTimeInterval(3)
        while gates.started < runs, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(gates.started, runs)
    }

    func testAChangedSessionKeyStartsNoSecondRunWhileTheFirstIsActiveAndItsEndLetsTheRowSendAgain() async throws {
        let store = store()
        let gates = Gates()
        store.headlessRun = { _, _, _ in await gates.wait() }
        let session = try XCTUnwrap(store.sessions["b"])
        session.update(record: listed, polled: listed)
        store.rename("b", to: "Mine")
        try await waitFor(gates, runs: 1)
        store.rowSessionChanged("b")
        store.rename("b", to: "Second")
        store.flushPendingRenames()
        try await settle()
        XCTAssertEqual(gates.started, 1, "the first run is still going, so no second one starts")
        gates.release(0)
        try await settle()
        XCTAssertNil(store.headlessRuns["b"], "the first run ended and left no entry")
        XCTAssertEqual(session.titleSync.pending, "Second", "its result did not type or clear the newer name")
        session.update(record: listed, polled: listed)   // the store's own polling has nothing to say in a test
        store.flushPendingRenames()
        try await waitFor(gates, runs: 2)
        gates.release(1)
        try await settle()
        XCTAssertNil(session.titleSync.pending, "the second run, once started, settles its own name")
    }

    func testARowClosedAndBroughtBackStartsNoSecondRunWhileTheFirstIsActive() async throws {
        let store = store()
        let gates = Gates()
        store.headlessRun = { _, _, _ in await gates.wait() }
        try XCTUnwrap(store.sessions["b"]).update(record: listed, polled: listed)
        store.rename("b", to: "Mine")
        try await waitFor(gates, runs: 1)
        let backendID = try XCTUnwrap(store.sessions["b"]).lane.backendID
        store.sync(lanes: [])
        store.sync(lanes: [AgentLane(id: "b", title: "B", backendID: backendID)])
        let again = try XCTUnwrap(store.sessions["b"])
        again.update(record: listed, polled: listed)
        store.rename("b", to: "Different")
        store.flushPendingRenames()
        try await settle()
        XCTAssertEqual(gates.started, 1, "the old row's run still counts for the row")
        gates.release(0)
        try await settle()
        XCTAssertEqual(again.titleSync.pending, "Different")
        XCTAssertNil(store.headlessRuns["b"])
        again.update(record: listed, polled: listed)   // the store's own polling has nothing to say in a test
        store.flushPendingRenames()
        try await waitFor(gates, runs: 2)
        gates.release(1)
    }

    func testAFalseResultKeepsTheShortDelayForTheSameSessionAndSaysItCouldNotConfirm() async throws {
        let store = store()
        let gates = Gates()
        store.headlessRun = { _, _, _ in await gates.wait() }
        let session = try XCTUnwrap(store.sessions["b"])
        session.update(record: listed, polled: listed)
        store.rename("b", to: "Mine")
        try await waitFor(gates, runs: 1)
        gates.release(0, false)
        try await settle()
        XCTAssertEqual(session.titleSync.pending, "Mine", "a result that did not confirm keeps the name queued")
        let notice = try XCTUnwrap(session.renameNotice)
        XCTAssertTrue(notice.contains("couldn’t confirm"), notice)
        XCTAssertFalse(notice.lowercased().contains("didn’t take"), "it does not say the rename failed")
        store.flushPendingRenames()
        try await settle()
        XCTAssertEqual(gates.started, 1, "main's short delay before another run for this session is unchanged")
    }

    func testARunThatEndsAfterTheRowsSessionChangedFalseLeavesNoDelayBehind() async throws {
        let store = store()
        let gates = Gates()
        store.headlessRun = { _, _, _ in await gates.wait() }
        try XCTUnwrap(store.sessions["b"]).update(record: listed, polled: listed)
        store.rename("b", to: "Mine")
        try await waitFor(gates, runs: 1)
        let backendID = try XCTUnwrap(store.sessions["b"]).lane.backendID
        store.sync(lanes: [])
        store.sync(lanes: [AgentLane(id: "b", title: "B", backendID: backendID)])
        gates.release(0, false)
        try await settle()
        XCTAssertNil(store.headlessRuns["b"], "the old run's end clears its entry, so the new row is not delayed by it")
    }
}
