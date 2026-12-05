import XCTest
import AgentsMateStatus
@testable import AgentsMate

private let t0 = Date(timeIntervalSince1970: 3_000_000)
private func later(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

/// A waiting name is not replaced by a title that is not the one wanted.
final class TitleOrderTests: XCTestCase {
    func testATitleNeverReadBeforeTheRenameIsNotTakenOverTheRow() {
        var sync = LaneTitleSync()
        sync.rowRenamed(to: "Mine")
        for _ in 1...3 { XCTAssertNil(sync.observe(title: "Something", rowName: "Mine", now: t0)) }
        XCTAssertTrue(sync.hasPending, "it may be older than the rename, so the row keeps its name")
    }
}

/// A refresh, or a row learning what it already is, is not a switch to another session.
@MainActor
final class RebindTests: XCTestCase {
    private func store() -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "rebind.\(UUID().uuidString)."
        let codex = CommandLaneBackend.tmuxLane(
            id: "codex", displayName: "Codex", command: "codex-remote", statusAgent: "codex",
            tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-")))
        let store = AgentLaneStore(configuration: config, backends: [codex], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-rebind-\(UUID().uuidString)")!)
        store.bringSession.startsTerminals = false
        return store
    }

    private func lane(_ id: String, _ folder: String, session: String? = nil) -> AgentLane {
        var lane = AgentLane(id: id, title: id, directory: URL(fileURLWithPath: "/w/" + folder), backendID: "codex", isClosable: true)
        lane.sessionName = session
        return lane
    }

    private func queued(_ store: AgentLaneStore, _ id: String = "a") throws -> AgentLaneSession {
        store.rename(id, to: "Mine")
        let session = try XCTUnwrap(store.sessions[id])
        XCTAssertEqual(session.titleSync.pending, "Mine")
        return session
    }

    func testNoRefreshOfTheRowDropsAQueuedRename() throws {
        let store = store()
        store.add(lane("a", "one", session: "cx-one"), focus: false, open: false, origin: .system)
        let session = try queued(store)
        var changed = try XCTUnwrap(store.lanes.first { $0.id == "a" })
        // This Mac named by another of its names; an id the row only now learns; a name it only now has.
        changed.host = "this-mac.local"
        session.update(lane: changed)
        changed.host = nil
        changed.agentSessionID = "abcd1234"
        session.update(lane: changed)
        changed.sessionName = "cx-one"
        session.update(lane: changed)
        changed.title = "A new app title"
        session.update(lane: changed)
        XCTAssertEqual(session.titleSync.pending, "Mine", "a refresh never drops it")
    }

    func testBringingAnotherSessionHereClearsTheQueuedRenameAndItsNoticeAndUndoDoesToo() throws {
        let store = store()
        store.add(lane("a", "one", session: "cx-one"), focus: false, open: false, origin: .system)
        store.add(lane("b", "two", session: "cx-two"), focus: false, open: false, origin: .system)
        let session = try queued(store)
        session.showRenameNotice("Rename queued: it applies once the session is open here", for: nil)
        let undo = try XCTUnwrap(store.attachRow("a", toTmuxSession: "cx-two", host: nil))
        store.bringSession.undo = undo
        XCTAssertNil(session.titleSync.pending, "the name was for the old session")
        XCTAssertNil(session.renameNotice, "and so was the notice")
        XCTAssertNil(session.titleSync.acknowledged)
        store.rename("a", to: "Again")
        session.showRenameNotice("Rename queued: it applies once the session is open here", for: nil)
        store.undoBringHere()
        XCTAssertNil(session.titleSync.pending)
        XCTAssertNotNil(session.renameNotice, "a rename made since is not sent to the old session, and the row says so")
    }

    func testChangingWhereARowRunsIsASwitch() throws {
        let store = store()
        store.add(lane("a", "one", session: "cx-one"), focus: false, open: false, origin: .system)
        let session = try queued(store)
        store.setHost("a", to: "other-mac", reattach: false)
        XCTAssertNil(session.titleSync.pending)
    }
}

/// A line written between a generated title and its agent-name is never the first thing a read sees.
final class WindowedTitleTests: XCTestCase {
    func testAnAgentNameWhoseGeneratedTitleIsCutOffByTheWindowIsNotTakenAsTyped() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("window-\(UUID().uuidString).jsonl")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let filler = #"{"type":"queue-operation","operation":"x"}"# + "\n"
        let ai = #"{"type":"ai-title","aiTitle":"Generated name","sessionId":"s"}"# + "\n"
        let agent = #"{"type":"agent-name","agentName":"Generated name","sessionId":"s"}"# + "\n"
        try (filler + filler + ai + agent).write(to: url, atomically: true, encoding: .utf8)
        // A window that begins inside the generated title's line.
        var transcript = LaneTranscript(path: url.path, window: UInt64(agent.utf8.count + 5))
        XCTAssertTrue(transcript.update())
        XCTAssertNil(transcript.sessionTitle, "it cannot be told from a typed one, so it is left alone")
    }

    func testTheNamesInEitherOrderAndATypedNameThatMatchesAGeneratedOne() {
        func title(_ lines: [String]) -> String? {
            var transcript = LaneTranscript(path: "", window: nil)
            transcript.consume(Data((lines.joined(separator: "\n") + "\n").utf8))
            return transcript.sessionTitle
        }
        let ai = #"{"type":"ai-title","aiTitle":"Same","sessionId":"s"}"#
        let agent = #"{"type":"agent-name","agentName":"Same","sessionId":"s"}"#
        let custom = #"{"type":"custom-title","customTitle":"Same","sessionId":"s"}"#
        XCTAssertNil(title([ai, agent]))
        XCTAssertEqual(title([ai, custom, agent]), "Same", "typed the same text, the custom title first")
        XCTAssertEqual(title([custom, ai, agent]), "Same", "typed first, then generated the same text")
        XCTAssertEqual(title([ai, agent, custom]), "Same", "typed afterwards")
        XCTAssertEqual(title([agent, ai]), "Same", "an agent-name with no generated title before it in a whole file is a name")
    }
}

/// Rows matched to one record: names never swap, and the row bound to it by id keeps reading it.
@MainActor
final class SharedRecordTests: XCTestCase {
    private func store() -> AgentLaneStore {
        let backend = CommandLaneBackend(id: "claude", displayName: "Claude", command: "claude", statusAgent: "claude")
        return AgentLaneStore(configuration: .init(termProgram: "test", sessionFileDirectory: nil, summaryCacheFile: nil,
                                                   pullRequestLedgerFile: nil, pullRequestSeedFile: nil),
                              backends: [backend], statusFeed: nil,
                              defaults: UserDefaults(suiteName: "shared-record-\(UUID().uuidString)")!)
    }

    private func record(_ id: String = "full-id-1", short: String? = nil) -> LaneStatus {
        LaneStatus(agent: "claude", state: .done, lane: "x", directory: "/work", sessionID: id, event: "Stop", agentID: short)
    }

    private func rows(_ store: AgentLaneStore, bound: [String], unbound: [String], host: [String: String] = [:],
                      record: LaneStatus? = nil) {
        var lanes: [AgentLane] = []
        for id in bound {
            var lane = AgentLane(id: id, title: id, backendID: "claude")
            lane.statusMatch = .session("full-id-1")
            lanes.append(lane)
        }
        for id in unbound { lanes.append(AgentLane(id: id, title: id, backendID: "claude")) }
        store.sync(lanes: lanes)
        for id in bound + unbound {
            let session = store.sessions[id]!
            session.update(record: record ?? self.record(), polled: nil,
                           remote: host[id].map { .init(host: $0, at: Date(), known: true, alive: true) })
        }
    }

    func testOnlyTheRowBoundByIdReadsTheRecordItSharesWithRowsMatchedByFolder() {
        let store = store()
        rows(store, bound: ["bound"], unbound: ["byFolder1", "byFolder2"])
        XCTAssertFalse(store.sharesBackendSession("bound"), "the bound row reads it, so a sent rename is confirmed")
        XCTAssertTrue(store.sharesBackendSession("byFolder1"))
        XCTAssertTrue(store.sharesBackendSession("byFolder2"))
    }

    func testTwoBoundRowsOrNoBoundRowKeepTheSafeChoice() {
        let two = store()
        rows(two, bound: ["a", "b"], unbound: ["c"])
        XCTAssertTrue(two.sharesBackendSession("a"))
        XCTAssertTrue(two.sharesBackendSession("b"))
        XCTAssertTrue(two.sharesBackendSession("c"))
        let none = store()
        rows(none, bound: [], unbound: ["a", "b"])
        XCTAssertTrue(none.sharesBackendSession("a"))
        XCTAssertTrue(none.sharesBackendSession("b"))
    }

    func testRowsOnTwoMacsWithTheSameIdsAreNotSharingARecord() {
        let store = store()
        rows(store, bound: [], unbound: ["here", "there"], host: ["there": "other-mac"])
        XCTAssertFalse(store.sharesBackendSession("here"))
        XCTAssertFalse(store.sharesBackendSession("there"))
    }

    func testAShortIdSharedByTwoRowsStillStopsBothUnlessOneIsBound() {
        let store = store()
        rows(store, bound: [], unbound: ["a", "b"], record: record("other-full", short: "abcd1234"))
        XCTAssertTrue(store.sharesBackendSession("a"))
        XCTAssertTrue(store.sharesBackendSession("b"))
    }

    func testWhenTheBoundRowIsClosedTheRowLeftHoldsTheRecordAsItDidBefore() {
        let store = store()
        rows(store, bound: ["bound"], unbound: ["byFolder"])
        store.sync(lanes: [AgentLane(id: "byFolder", title: "byFolder", backendID: "claude")])
        store.sessions["byFolder"]?.update(record: record(), polled: nil)
        XCTAssertFalse(store.sharesBackendSession("byFolder"), "one row on the record, as before this change")
    }
}

private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    private var _runs = 0
    var runs: Int { lock.lock(); defer { lock.unlock() }; return _runs }
    private func count() { lock.lock(); _runs += 1; lock.unlock() }
    func wait() async {
        count()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if opened { lock.unlock(); c.resume() } else { continuation = c; lock.unlock() }
        }
    }
    func open() { lock.lock(); opened = true; let c = continuation; continuation = nil; lock.unlock(); c?.resume() }
}

/// What the row says, for how long, and what a late result for the old session cannot do.
@MainActor
final class RenameNoticeTests: XCTestCase {
    private func store(defaults: UserDefaults? = nil) -> AgentLaneStore {
        let backend = ClaudeBackgroundLaneBackend()
        let store = AgentLaneStore(configuration: .init(termProgram: "test", sessionFileDirectory: nil, summaryCacheFile: nil,
                                                        pullRequestLedgerFile: nil, pullRequestSeedFile: nil),
                                   backends: [backend], statusFeed: nil,
                                   defaults: defaults ?? UserDefaults(suiteName: "notice-\(UUID().uuidString)")!)
        store.sync(lanes: [AgentLane(id: "b", title: "B", backendID: backend.id)])
        return store
    }

    private let listed = LaneStatus(agent: "claude", state: .running, lane: "Old", directory: "/work",
                                    sessionID: "zztest01-295a-489f-ba55-67beb2d1de68",
                                    event: ClaudeAgentsList.event, agentID: "zztest01", workerRunning: true)

    func testAResultForTheOldSessionNeverTouchesTheNewOneEvenWithTheSameNameQueued() async throws {
        let store = store()
        let gate = Gate()
        store.headlessRun = { _, _, _ in await gate.wait(); return true }
        let session = try XCTUnwrap(store.sessions["b"])
        session.update(record: listed, polled: listed)
        store.rename("b", to: "Same")
        let deadline = Date().addingTimeInterval(3)
        while gate.runs == 0, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(gate.runs, 1)
        // The row is pointed at another session, and the person names that one the same.
        store.rowSessionChanged("b")
        store.rename("b", to: "Other")
        store.rename("b", to: "Same")
        XCTAssertEqual(session.titleSync.pending, "Same")
        gate.open()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(session.titleSync.pending, "Same", "the old attach's success is not the new session's")
    }

    func testTheNoticeEndsWhenTheRenameIsConfirmed() throws {
        let store = store()
        let session = try XCTUnwrap(store.sessions["b"])
        store.rename("b", to: "Mine")
        XCTAssertNotNil(session.renameNotice, "waiting, with nothing open here")
        XCTAssertEqual(session.renameNoticeKind, .waiting)
        store.adopt(sessionTitle: "Mine", for: "b")
        XCTAssertNil(session.renameNotice, "the session now shows the name, so nothing is waiting")
    }

    func testNoStandingNoticeShowsWhileABackgroundRenameStartsAtOnce() throws {
        let store = store()
        let gate = Gate()
        store.headlessRun = { _, _, _ in await gate.wait(); return true }
        let session = try XCTUnwrap(store.sessions["b"])
        session.update(record: listed, polled: listed)
        store.rename("b", to: "Mine")
        XCTAssertNil(session.renameNotice, "it is under way, so nothing is said yet")
        gate.open()
    }
}
