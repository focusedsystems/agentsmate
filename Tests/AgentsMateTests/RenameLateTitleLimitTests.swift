import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// Past the limit, and across a new short id and an Undo: a late rename of this Mac stays seen, and every remembered
/// name without an end has a run that can end it. Sessions, runs and clocks are stand-ins; nothing is sent anywhere.
@MainActor
final class RenameLateTitleLimitTests: XCTestCase {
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
                                   defaults: UserDefaults(suiteName: "late-limit-\(UUID().uuidString)")!)
        store.sync(lanes: [AgentLane(id: "b", title: "B", backendID: backend.id)])
        return store
    }

    private func settle() async throws { try await Task.sleep(nanoseconds: 300_000_000) }

    private func waitFor(_ gates: Gates, runs: Int) async throws {
        let deadline = Date().addingTimeInterval(3)
        while gates.started < runs, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(gates.started, runs)
    }

    private func arrives(_ store: AgentLaneStore, _ name: String, at time: Date) {
        store.takeName(SharedLaneList.Lane(id: "b", title: name, backendID: "claude-bg", titleUpdated: time))
    }

    /// Reads of one title every ten seconds from `from` for `length` seconds, none of them a clock wait.
    private func keeps(_ title: String, on store: AgentLaneStore, from: Date, length: TimeInterval) {
        var offset: TimeInterval = 0
        while offset <= length {
            store.adopt(sessionTitle: title, for: "b", now: from.addingTimeInterval(offset))
            offset += 10
        }
    }

    private func assertStillB(_ store: AgentLaneStore, _ what: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let session = try XCTUnwrap(store.sessions["b"], file: file, line: line)
        XCTAssertEqual(session.customTitle, "B", "\(what): the row keeps the newer name", file: file, line: line)
        XCTAssertEqual(store.layout.names["b"], "B", what, file: file, line: line)
        XCTAssertEqual(store.nameChangedAt["b"], tB, "\(what): and its time is the time B was given", file: file, line: line)
        XCTAssertFalse(session.titleSync.hasPending, "\(what): nothing is queued", file: file, line: line)
    }

    func testATypedNameThatStaysTheTitleIsNeverTakenHoweverLongItStays() throws {
        for known in [true, false] {
            let store = store()
            let session = try XCTUnwrap(store.sessions["b"])
            let start = Date()
            if known { for _ in 0..<2 { store.adopt(sessionTitle: "Old", for: "b", now: start) } }
            store.rename("b", to: "A")
            session.titleSync.typed(now: start)
            arrives(store, "B", at: tB)
            keeps("A", on: store, from: start.addingTimeInterval(10), length: 1_000)
            try assertStillB(store, "typed A kept as the title for 1000 s, \(known ? "known" : "unknown") start")
            keeps("A", on: store, from: start.addingTimeInterval(5_000), length: 100)
            try assertStillB(store, "and far past the limit")
        }
    }

    func testANameFromABackgroundRunThatEndedEarlyAndStaysTheTitleIsNeverTakenEither() async throws {
        for known in [true, false] {
            let store = store()
            let gates = Gates()
            store.headlessRun = { _, _, _ in await gates.wait() }
            let session = try XCTUnwrap(store.sessions["b"])
            session.update(record: listed, polled: listed)
            let start = Date()
            if known { for _ in 0..<2 { store.adopt(sessionTitle: "Old", for: "b", now: start) } }
            store.rename("b", to: "A")
            try await waitFor(gates, runs: 1)
            arrives(store, "B", at: tB)
            gates.release(0)
            try await settle()
            keeps("A", on: store, from: Date().addingTimeInterval(10), length: 1_000)
            try assertStillB(store, "A kept as the title after the run ended, \(known ? "known" : "unknown") start")
            keeps("Old", on: store, from: Date().addingTimeInterval(1_100), length: 30)
            keeps("A", on: store, from: Date().addingTimeInterval(1_200), length: 30)
            try assertStillB(store, "Old and A back and forth past the limit")
        }
    }

    func testTheOtherMacKeepsItsNameAndItsWaitingRenameEvenWhenTheTitleStaysAPastTheLimit() throws {
        let mac1 = store()
        let mac2 = store()
        let one = try XCTUnwrap(mac1.sessions["b"])
        let start = Date()
        for _ in 0..<2 { mac1.adopt(sessionTitle: "Old", for: "b", now: start) }
        mac1.rename("b", to: "A")
        one.titleSync.typed(now: start)
        mac2.rename("b", to: "B")
        let two = try XCTUnwrap(mac2.sessions["b"])
        arrives(mac1, "B", at: tB)
        keeps("A", on: mac1, from: start.addingTimeInterval(10), length: 1_000)
        let offered = try XCTUnwrap(mac1.sharedLaneEntries().first { $0.id == "b" })
        XCTAssertEqual(offered.title, "B", "this Mac still offers B")
        XCTAssertEqual(offered.titleUpdated, tB, "with the time B was given")
        XCTAssertTrue(two.titleSync.hasPending, "the other Mac still has its waiting rename")
        XCTAssertEqual(two.customTitle, "B")
    }

    func testARunEndingAfterTheRowsShortIdChangedStillStartsTheLimitAndNothingElseChanges() async throws {
        let store = store()
        let gates = Gates()
        store.headlessRun = { _, _, _ in await gates.wait() }
        let session = try XCTUnwrap(store.sessions["b"])
        session.update(record: listed, polled: listed)
        for _ in 0..<2 { store.adopt(sessionTitle: "Old", for: "b") }
        store.rename("b", to: "A")
        try await waitFor(gates, runs: 1)
        arrives(store, "B", at: tB)
        XCTAssertNil(session.titleSync.ignoredEnds.first ?? nil, "no end while the run is going")
        let binding = session.renameBinding
        store.rowSessionChanged("b", .sameConversation)
        XCTAssertGreaterThan(session.renameBinding, binding)
        gates.release(0)
        try await settle()
        let end = try XCTUnwrap(session.titleSync.ignoredEnds.first ?? nil, "the run ended, so the entry got its limit")
        XCTAssertEqual(end.timeIntervalSinceNow, LaneTitleSync.lateTitleWindow, accuracy: 10)
        XCTAssertEqual(session.customTitle, "B", "the binding check still keeps the old run from changing the row")
        XCTAssertFalse(session.titleSync.hasPending, "nor does it type or queue anything")
        XCTAssertNil(store.headlessRuns["b"], "and the run's own entry is gone")
        // Past the limit, A never having been read before, a real change to A is new and is taken.
        let later = Date().addingTimeInterval(LaneTitleSync.lateTitleWindow + 100)
        store.adopt(sessionTitle: "A", for: "b", now: later)
        store.adopt(sessionTitle: "A", for: "b", now: later.addingTimeInterval(1))
        XCTAssertEqual(session.customTitle, "A")
    }

    func testARunForAnotherRowObjectNeverStartsOrChangesALimit() async throws {
        let store = store()
        let gates = Gates()
        store.headlessRun = { _, _, _ in await gates.wait() }
        let session = try XCTUnwrap(store.sessions["b"])
        session.update(record: listed, polled: listed)
        store.rename("b", to: "A")
        try await waitFor(gates, runs: 1)
        let backendID = session.lane.backendID
        store.sync(lanes: [])
        store.sync(lanes: [AgentLane(id: "b", title: "B", backendID: backendID)])
        let again = try XCTUnwrap(store.sessions["b"])
        again.titleSync.rowRenamed(to: "A")
        again.titleSync.typed(now: Date())
        arrives(store, "B", at: tB)
        let ends = again.titleSync.ignoredEnds
        XCTAssertEqual(ends.count, 1)
        gates.release(0)
        try await settle()
        XCTAssertEqual(again.titleSync.ignoredEnds, ends, "the old row object's run neither starts, extends nor clears it")
    }
}

/// Undo of Bring Session Here puts an earlier rename state back; a remembered late name in it has a run that can
/// end it, or a full limit from the Undo.
@MainActor
final class RenameLateTitleUndoTests: XCTestCase {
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
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "late-undo.\(UUID().uuidString)."
        let codex = CommandLaneBackend.tmuxLane(
            id: "codex", displayName: "Codex", command: "codex-remote", statusAgent: "codex",
            tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-")))
        let store = AgentLaneStore(configuration: config, backends: [codex], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "late-undo-\(UUID().uuidString)")!)
        store.bringSession.startsTerminals = false
        var lane = AgentLane(id: "a", title: "a", directory: URL(fileURLWithPath: "/w/one"), backendID: "codex", isClosable: true)
        lane.sessionName = "cx-one"
        store.add(lane, focus: false, open: false, origin: .system)
        return store
    }

    private func settle() async throws { try await Task.sleep(nanoseconds: 300_000_000) }

    private func waitFor(_ gates: Gates, runs: Int) async throws {
        let deadline = Date().addingTimeInterval(3)
        while gates.started < runs, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(gates.started, runs)
    }

    /// A row with a background run sending A, B arrived, then Bring Session Here (the snapshot holds the entry).
    private func broughtHere(releasingBefore: Bool) async throws -> (AgentLaneStore, AgentLaneSession, Gates) {
        let store = store()
        let gates = Gates()
        store.headlessRun = { _, _, _ in await gates.wait() }
        let session = try XCTUnwrap(store.sessions["a"])
        session.update(record: listed, polled: listed)
        for _ in 0..<2 { store.adopt(sessionTitle: "Old", for: "a") }
        store.rename("a", to: "A")
        try await waitFor(gates, runs: 1)
        store.takeName(SharedLaneList.Lane(id: "a", title: "B", backendID: "codex", titleUpdated: tB))
        XCTAssertNil(session.titleSync.ignoredEnds.first ?? nil, "the run is going, so no end yet")
        store.bringSession.undo = try XCTUnwrap(store.attachRow("a", toTmuxSession: "cx-two", host: nil))
        XCTAssertEqual(session.titleSync.ignoredCount, 0, "another session clears what was remembered")
        if releasingBefore {
            gates.release(0)
            try await settle()
            XCTAssertNil(store.headlessRuns["a"], "the run ended before Undo")
        }
        return (store, session, gates)
    }

    func testUndoAfterTheRunEndedGivesTheRestoredNameAFullLimitFromTheUndo() async throws {
        let (store, session, _) = try await broughtHere(releasingBefore: true)
        store.undoBringHere()
        XCTAssertEqual(session.titleSync.ignoredCount, 1, "the earlier state came back with its entry")
        let end = try XCTUnwrap(session.titleSync.ignoredEnds.first ?? nil, "its run is over, so it must have an end")
        XCTAssertEqual(end.timeIntervalSinceNow, LaneTitleSync.lateTitleWindow, accuracy: 10, "a full limit from the Undo")
        XCTAssertTrue(session.titleSync.everyOpenEntryHasA(run: nil))
        // A real change to A afterwards: never read as A, so it is new once the limit is over.
        let later = Date().addingTimeInterval(LaneTitleSync.lateTitleWindow + 100)
        store.adopt(sessionTitle: "A", for: "a", now: later)
        store.adopt(sessionTitle: "A", for: "a", now: later.addingTimeInterval(1))
        XCTAssertEqual(session.customTitle, "A")
    }

    func testUndoWhileTheRunIsStillActiveKeepsTheEntryOpenAndTheRunEndsIt() async throws {
        let (store, session, gates) = try await broughtHere(releasingBefore: false)
        store.undoBringHere()
        XCTAssertEqual(session.titleSync.ignoredCount, 1)
        XCTAssertNil(session.titleSync.ignoredEnds.first ?? nil, "the exact run is still going, so it keeps the entry open")
        let token = try XCTUnwrap(store.headlessRuns["a"]?.token)
        XCTAssertTrue(session.titleSync.everyOpenEntryHasA(run: token))
        gates.release(0)
        try await settle()
        let end = try XCTUnwrap(session.titleSync.ignoredEnds.first ?? nil, "the run ending, after the binding changed twice, starts its limit")
        XCTAssertEqual(end.timeIntervalSinceNow, LaneTitleSync.lateTitleWindow, accuracy: 10)
    }

    func testUndoWithAnotherRunNowGoingForTheSameNameDoesNotKeepTheEarlierEntryOpen() async throws {
        let (store, session, gates) = try await broughtHere(releasingBefore: true)
        // A different run (another token) is going for this row object, sending the same name.
        store.rename("a", to: "A")
        try await waitFor(gates, runs: 2)
        let newer = try XCTUnwrap(store.headlessRuns["a"]?.token)
        store.undoBringHere()
        let state = session.titleSync
        if state.ignoredCount > 0 {
            let end = try XCTUnwrap(state.ignoredEnds.first ?? nil, "the entry belonged to the earlier run, not the one going now: it has a full limit")
            XCTAssertEqual(end.timeIntervalSinceNow, LaneTitleSync.lateTitleWindow, accuracy: 10)
        }
        XCTAssertTrue(state.everyOpenEntryHasA(run: nil), "no entry is open for a run that is not its own (\(newer))")
        gates.release(1)
    }
}
