import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A rename this Mac made and that is on its way (typed, or being sent by a background run) must not come back
/// as the row's name when the agent reports it after a newer name arrived from another Mac.
/// Every session, record and clock here is a stand-in; nothing is sent anywhere.
@MainActor
final class RenameLateTitleTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 6_000_000)
    private let tB = Date(timeIntervalSince1970: 6_000_100)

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
                                   defaults: UserDefaults(suiteName: "late-title-\(UUID().uuidString)")!)
        store.sync(lanes: [AgentLane(id: "b", title: "B", backendID: backend.id)])
        return store
    }

    private func settle() async throws { try await Task.sleep(nanoseconds: 300_000_000) }

    private func waitFor(_ gates: Gates, runs: Int) async throws {
        let deadline = Date().addingTimeInterval(3)
        while gates.started < runs, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(gates.started, runs)
    }

    /// The name another Mac gave the row, as the shared list carries it.
    private func arrives(_ store: AgentLaneStore, _ name: String, at time: Date) {
        store.takeName(SharedLaneList.Lane(id: "b", title: name, backendID: "claude-bg", titleUpdated: time))
    }

    private func reads(_ store: AgentLaneStore, _ titles: [String]) {
        for title in titles { store.adopt(sessionTitle: title, for: "b") }
    }

    private func assertStillB(_ store: AgentLaneStore, _ what: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let session = try XCTUnwrap(store.sessions["b"], file: file, line: line)
        XCTAssertEqual(session.customTitle, "B", "\(what): the row keeps the newer name", file: file, line: line)
        XCTAssertEqual(store.layout.names["b"], "B", what, file: file, line: line)
        XCTAssertEqual(store.nameChangedAt["b"], tB, "\(what): and its time is the time B was given", file: file, line: line)
        XCTAssertFalse(session.titleSync.hasPending, "\(what): nothing is queued", file: file, line: line)
    }

    // MARK: Typed here

    func testATypedRenameReportedLateAfterANewerNameFromAnotherMacNeverReplacesIt() throws {
        for known in [true, false] {
            let store = store()
            let session = try XCTUnwrap(store.sessions["b"])
            if known { reads(store, ["Old", "Old"]) }
            store.rename("b", to: "A")
            session.titleSync.typed(now: Date())
            arrives(store, "B", at: tB)
            reads(store, ["A", "A", "A", "A"])
            try assertStillB(store, "typed A, \(known ? "known" : "unknown") starting title")
        }
    }

    func testSeveralReadsOfTheTypedNameAndTheOldTitleBetweenNeverBringItBack() throws {
        let store = store()
        let session = try XCTUnwrap(store.sessions["b"])
        reads(store, ["Old", "Old"])
        store.rename("b", to: "A")
        session.titleSync.typed(now: Date())
        arrives(store, "B", at: tB)
        reads(store, ["A", "Old", "A", "A", "Old", "Old", "A"])
        try assertStillB(store, "A with the old title between")
    }

    // MARK: Being sent by a background run

    func testANameBeingSentByAnActiveRunAndReportedLateNeverReplacesTheNewerName() async throws {
        for known in [true, false] {
            let store = store()
            let gates = Gates()
            store.headlessRun = { _, _, _ in await gates.wait() }
            let session = try XCTUnwrap(store.sessions["b"])
            session.update(record: listed, polled: listed)
            if known { reads(store, ["Old", "Old"]) }
            store.rename("b", to: "A")
            try await waitFor(gates, runs: 1)
            arrives(store, "B", at: tB)
            reads(store, ["A", "A", "A", "A"])
            try assertStillB(store, "the run for A is still going, \(known ? "known" : "unknown") title")
            XCTAssertEqual(session.titleSync.ignoredEnds.count, 1)
            XCTAssertNil(session.titleSync.ignoredEnds[0] ?? nil, "no limit runs while the run is going")
            gates.release(0)
            try await settle()
            let end = try XCTUnwrap(session.titleSync.ignoredEnds.first ?? nil, "the limit starts when the run ends")
            XCTAssertEqual(end.timeIntervalSinceNow, LaneTitleSync.lateTitleWindow, accuracy: 10)
            reads(store, ["A", "A", "A"])
            try assertStillB(store, "after the run ended with A read late")
        }
    }

    func testARunThatEndsBeforeBArrivesLeavesTheTypedNameToTheWaitAndAFailedOneIsNotRemembered() async throws {
        let store = store()
        let gates = Gates()
        store.headlessRun = { _, _, _ in await gates.wait() }
        let session = try XCTUnwrap(store.sessions["b"])
        session.update(record: listed, polled: listed)
        reads(store, ["Old", "Old"])
        store.rename("b", to: "A")
        try await waitFor(gates, runs: 1)
        gates.release(0, true)
        try await settle()
        XCTAssertFalse(session.titleSync.hasPending, "the run typed A, so it is waiting for its title")
        arrives(store, "B", at: tB)
        reads(store, ["A", "A", "A"])
        try assertStillB(store, "a run that ended before B arrived")
    }

    func testAnOldRunsLateResultNeverStartsExtendsOrClearsWhatIsIgnoredForAnotherSession() async throws {
        let store = store()
        let gates = Gates()
        store.headlessRun = { _, _, _ in await gates.wait() }
        let session = try XCTUnwrap(store.sessions["b"])
        session.update(record: listed, polled: listed)
        reads(store, ["Old", "Old"])
        store.rename("b", to: "A")
        try await waitFor(gates, runs: 1)
        arrives(store, "B", at: tB)
        store.rowSessionChanged("b")
        XCTAssertNil(session.titleSync.acknowledged)
        gates.release(0)
        try await settle()
        // The row now shows another session: its own reads of "A" are what they are there.
        reads(store, ["A", "A"])
        XCTAssertEqual(session.customTitle, "A", "the old run ended for another session and left nothing ignored")
    }

    func testARunOfAnEarlierSessionIsNotRememberedWhenTheNewerNameArrives() async throws {
        let store = store()
        let gates = Gates()
        store.headlessRun = { _, _, _ in await gates.wait() }
        let session = try XCTUnwrap(store.sessions["b"])
        session.update(record: listed, polled: listed)
        store.rename("b", to: "A")
        try await waitFor(gates, runs: 1)
        arrives(store, "B", at: tB)
        XCTAssertEqual(session.titleSync.ignoredCount, 1, "a run sending A for this session is remembered")
        let again = self.store()
        let other = try XCTUnwrap(again.sessions["b"])
        other.update(record: listed, polled: listed)
        again.headlessRun = { _, _, _ in await gates.wait() }
        again.rename("b", to: "A")
        try await waitFor(gates, runs: 2)
        other.renameBinding += 1   // the row has since been pointed at another session
        arrives(again, "B", at: tB)
        XCTAssertEqual(other.titleSync.ignoredCount, 0, "a run for the earlier session sends nothing to this one")
        gates.release(0)
        gates.release(1)
    }

    // MARK: A plain A that was only waiting

    func testANameThatWasOnlyWaitingAndNoRunCouldSendIsNotRemembered() throws {
        let store = store()
        let session = try XCTUnwrap(store.sessions["b"])
        reads(store, ["Old", "Old"])
        store.rename("b", to: "A")
        XCTAssertTrue(session.titleSync.hasPending)
        arrives(store, "B", at: tB)
        XCTAssertFalse(session.titleSync.hasPending, "the newer name replaced the waiting one")
        reads(store, ["A", "A"])
        XCTAssertEqual(session.customTitle, "A", "A was never on its way, so a session that really shows it is followed")
    }

    // MARK: Other titles, expiry and clearing

    func testADifferentTitleIsStillTakenAfterTwoReadsWhileAIsIgnored() throws {
        let store = store()
        let session = try XCTUnwrap(store.sessions["b"])
        reads(store, ["Old", "Old"])
        store.rename("b", to: "A")
        session.titleSync.typed(now: Date())
        arrives(store, "B", at: tB)
        reads(store, ["A", "C", "A", "C"])
        XCTAssertEqual(session.customTitle, "C", "C was read twice in a row apart from A")
    }

    // MARK: Two Macs

    func testTheOtherMacKeepsItsNameAndItsWaitingRenameWhenThisOneIsAskedForItsList() throws {
        let mac1 = store()
        let mac2 = store()
        let one = try XCTUnwrap(mac1.sessions["b"])
        reads(mac1, ["Old", "Old"])
        mac1.rename("b", to: "A")
        one.titleSync.typed(now: Date())
        // The other Mac names the row B, and its own rename is waiting there.
        mac2.rename("b", to: "B")
        let two = try XCTUnwrap(mac2.sessions["b"])
        XCTAssertTrue(two.titleSync.hasPending)
        let entry = SharedLaneList.Lane(id: "b", title: "B", backendID: "claude-bg", titleUpdated: tB)
        mac1.takeName(entry)
        reads(mac1, ["A", "A", "A"])
        let offered = try XCTUnwrap(mac1.sharedLaneEntries().first { $0.id == "b" })
        XCTAssertEqual(offered.title, "B", "this Mac offers B back, not A")
        XCTAssertEqual(offered.titleUpdated, tB, "with the time B was given, so nothing here is newer")
        XCTAssertTrue(two.titleSync.hasPending, "the other Mac still has its waiting rename")
        XCTAssertEqual(two.customTitle, "B")
    }
}
