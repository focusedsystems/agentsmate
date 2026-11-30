import XCTest
import AgentsMateStatus
@testable import AgentsMate

private let t0 = Date(timeIntervalSince1970: 4_000_000)

/// The session's own rename takes the row only after two matching reads in a row.
final class TwoReadTests: XCTestCase {
    private func queued() -> LaneTitleSync {
        var sync = LaneTitleSync(acknowledged: "Old")
        sync.rowRenamed(to: "Mine")
        XCTAssertNil(sync.observe(title: "Old", rowName: "Mine", now: t0))
        return sync
    }

    func testOldNewOldKeepsTheRenameQueued() {
        var sync = queued()
        XCTAssertNil(sync.observe(title: "New", rowName: "Mine", now: t0))
        XCTAssertTrue(sync.hasPending, "one read of another title does not drop it")
        XCTAssertNil(sync.observe(title: "Old", rowName: "Mine", now: t0))
        XCTAssertTrue(sync.hasPending, "the old title came back, so it is still wanted")
        XCTAssertNil(sync.observe(title: "New", rowName: "Mine", now: t0))
        XCTAssertTrue(sync.hasPending, "the two reads start again")
    }

    func testOldNewNewDropsItAndTheRowTakesTheSessionsName() {
        var sync = queued()
        XCTAssertNil(sync.observe(title: "New", rowName: "Mine", now: t0))
        XCTAssertEqual(sync.observe(title: "New", rowName: "Mine", now: t0), "New")
        XCTAssertFalse(sync.hasPending)
        XCTAssertEqual(sync.acknowledged, "New")
    }

    func testTwoDifferentNewTitlesDoNotCountAsTwoReads() {
        var sync = queued()
        XCTAssertNil(sync.observe(title: "New one", rowName: "Mine", now: t0))
        XCTAssertNil(sync.observe(title: "New two", rowName: "Mine", now: t0))
        XCTAssertTrue(sync.hasPending)
        XCTAssertEqual(sync.observe(title: "New two", rowName: "Mine", now: t0), "New two")
    }

    func testAnUnreadableTitleBetweenIsNeitherReadAndDoesNotBlockForever() {
        var sync = queued()
        XCTAssertNil(sync.observe(title: "New", rowName: "Mine", now: t0))
        XCTAssertNil(sync.observe(title: nil, rowName: "Mine", now: t0))
        XCTAssertNil(sync.observe(title: "New", rowName: "Mine", now: t0))
        XCTAssertTrue(sync.hasPending, "not in a row")
        XCTAssertEqual(sync.observe(title: "New", rowName: "Mine", now: t0), "New")
    }

    func testTheOldBaselineIsClearedWhenARenameSettlesOrTheRowResets() {
        var settled = queued()
        settled.typed(now: t0)
        XCTAssertNil(settled.observe(title: "Mine", rowName: "Mine", now: t0))
        settled.rowRenamed(to: "Later")
        XCTAssertNil(settled.observe(title: "Elsewhere", rowName: "Later", now: t0))
        XCTAssertNil(settled.observe(title: "Elsewhere", rowName: "Later", now: t0))
        XCTAssertTrue(settled.hasPending, "a baseline from the earlier rename does not apply to the new one")
        var reset = queued()
        reset.rowReset(sessionTitle: "Old")
        reset.rowRenamed(to: "Again")
        XCTAssertNil(reset.observe(title: "X", rowName: "Again", now: t0))
        XCTAssertNil(reset.observe(title: "X", rowName: "Again", now: t0))
        XCTAssertTrue(reset.hasPending)
    }
}

/// How a row's session can change, and what a queued rename does in each case.
@MainActor
final class SwitchSiteTests: XCTestCase {
    private func store(_ id: String = "bring") -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "switch.\(id).\(UUID().uuidString)."
        let codex = CommandLaneBackend.tmuxLane(
            id: "codex", displayName: "Codex", command: "codex-remote", statusAgent: "codex",
            tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-")))
        let other = CommandLaneBackend(id: "other", displayName: "Other", command: "true")
        let claudelike = CommandLaneBackend(id: "claudelike", displayName: "Claude-like", command: "true", statusAgent: "claude")
        let store = AgentLaneStore(configuration: config, backends: [codex, other, claudelike], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-switch-\(UUID().uuidString)")!)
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

    func testThisMacUnderAnotherOfItsNamesIsNotAnotherMac() throws {
        let store = store()
        store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "mac-a", role: .hub, platform: "mac")], selfName: "mac-a"))
        store.liveSelfNameOverride = "mac-a"
        store.add(lane("a", "one", session: "cx-one"), focus: false, open: false, origin: .system)
        let session = try queued(store)
        store.setHost("a", to: "mac-a", reattach: false)
        XCTAssertEqual(session.titleSync.pending, "Mine", "nil and this Mac's own name are one place")
        store.setHost("a", to: "mac-b", reattach: false)
        XCTAssertNil(session.titleSync.pending, "another Mac is another session")
    }

    func testReopeningAsAnotherAgentQueuesNothingForTheNewSession() throws {
        let store = store()
        store.add(lane("a", "one", session: "cx-one"), focus: false, open: false, origin: .system)
        let session = try queued(store)
        let before = session.renameBinding
        store.reopen("a", as: "other")
        XCTAssertGreaterThan(session.renameBinding, before, "anything started for the old agent no longer applies")
        XCTAssertNil(session.titleSync.pending, "the old queued rename is not for the new session")
        XCTAssertEqual(session.titleSync, LaneTitleSync(), "and nothing settled or queued is left")
    }

    func testSwitchingBackendDoesTheSame() throws {
        let store = store()
        store.add(lane("a", "one", session: "cx-one"), focus: false, open: false, origin: .system)
        let session = try queued(store)
        let before = session.renameBinding
        store.switchBackend("a", to: "other")
        XCTAssertGreaterThan(session.renameBinding, before)
        XCTAssertNil(session.titleSync.acknowledged)
    }

    func testAppPreparingALaneForAnotherSessionDropsTheQueuedNameButFillingInTheFirstOneDoesNot() throws {
        let store = store()
        var plain = lane("a", "one")
        plain.backendID = "claudelike"
        store.add(plain, focus: false, open: false, origin: .system)
        let session = try queued(store)
        store.willStartLane = { lane in var lane = lane; lane.sessionName = "cx-first"; return lane }
        store.open("a", focus: false, origin: .system)
        XCTAssertEqual(session.titleSync.pending, "Mine", "a name it did not have is not a switch")
        store.detachAll()
        store.willStartLane = { lane in var lane = lane; lane.sessionName = "cx-second"; return lane }
        store.open("a", focus: false, origin: .system)
        XCTAssertNil(session.titleSync.pending, "another session than the row had")
    }

    func testFoldingARowNeverCarriesItsQueuedNameAndSaysItWasDropped() throws {
        let store = store()
        store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac")], selfName: "hub-mac"))
        store.liveSelfNameOverride = "hub-mac"
        store.add(lane("viewer", "view", session: "cx-view"), focus: false, open: false, origin: .system)
        store.add(lane("ownerA", "a", session: "cx-owner"), focus: false, open: false, origin: .system)
        store.add(lane("ownerB", "b", session: "cx-owner"), focus: false, open: false, origin: .system)
        store.rename("ownerA", to: "From A")
        store.rename("ownerB", to: "From B")
        let undo = try XCTUnwrap(store.attachRow("viewer", toTmuxSession: "cx-owner", host: nil))
        store.bringSession.undo = undo
        let viewer = try XCTUnwrap(store.sessions["viewer"])
        XCTAssertEqual(viewer.customTitle, store.layout.names["viewer"], "the name is taken as before")
        XCTAssertNil(viewer.titleSync.pending, "but a queued rename is not carried: the same name is not proof of the same session")
        XCTAssertNotNil(viewer.renameNotice, "and it is said to be dropped")
    }

    func testRenamingStraightAfterASwitchIsQueuedForTheNewSessionAndNotReplacedByItsOldTitle() throws {
        let store = store()
        store.add(lane("a", "one", session: "cx-one"), focus: false, open: false, origin: .system)
        store.add(lane("b", "two", session: "cx-two"), focus: false, open: false, origin: .system)
        let session = try XCTUnwrap(store.sessions["a"])
        _ = try XCTUnwrap(store.attachRow("a", toTmuxSession: "cx-two", host: nil))
        store.rename("a", to: "Mine")
        for _ in 1...4 { store.adopt(sessionTitle: "The new session's old title", for: "a") }
        XCTAssertEqual(session.customTitle, "Mine")
        XCTAssertEqual(session.titleSync.pending, "Mine")
    }

    func testAConfirmedSwitchLetsTheNewSessionsTitleTakeTheRow() throws {
        let store = store()
        store.add(lane("a", "one", session: "cx-one"), focus: false, open: false, origin: .system)
        store.add(lane("b", "two", session: "cx-two"), focus: false, open: false, origin: .system)
        store.setName("a", to: "Typed earlier")
        let session = try XCTUnwrap(store.sessions["a"])
        _ = try XCTUnwrap(store.attachRow("a", toTmuxSession: "cx-two", host: nil))
        store.adopt(sessionTitle: "Their title", for: "a")
        XCTAssertEqual(session.customTitle, "Typed earlier", "once is not enough")
        store.adopt(sessionTitle: "Their title", for: "a")
        XCTAssertEqual(session.customTitle, "Their title")
    }
}

/// Undo puts the name and the rename state of that session back, not a clean slate.
@MainActor
final class UndoRenameStateTests: XCTestCase {
    private func store() -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "undo.\(UUID().uuidString)."
        let codex = CommandLaneBackend.tmuxLane(
            id: "codex", displayName: "Codex", command: "codex-remote", statusAgent: "codex",
            tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-")))
        let store = AgentLaneStore(configuration: config, backends: [codex], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-undo-\(UUID().uuidString)")!)
        store.bringSession.startsTerminals = false
        for (id, session) in [("a", "cx-one"), ("b", "cx-two")] {
            var lane = AgentLane(id: id, title: id, directory: URL(fileURLWithPath: "/w/" + id), backendID: "codex", isClosable: true)
            lane.sessionName = session
            store.add(lane, focus: false, open: false, origin: .system)
        }
        return store
    }

    func testUndoKeepsTheTypedNameAndItsSettledTitleSoTheOldTitleDoesNotReplaceIt() throws {
        let store = store()
        store.setName("a", to: "Typed")
        let session = try XCTUnwrap(store.sessions["a"])
        store.adopt(sessionTitle: "Session title", for: "a")
        store.adopt(sessionTitle: "Session title", for: "a")
        XCTAssertEqual(session.customTitle, "Session title")
        store.setName("a", to: "Typed")
        session.titleSync.acknowledged = "Session title"
        store.bringSession.undo = try XCTUnwrap(store.attachRow("a", toTmuxSession: "cx-two", host: nil))
        store.undoBringHere()
        XCTAssertEqual(session.customTitle, "Typed")
        for _ in 1...4 { store.adopt(sessionTitle: "Session title", for: "a") }
        XCTAssertEqual(session.customTitle, "Session title".isEmpty ? nil : "Typed", "the settled title does not replace the typed name")
    }

    func testUndoPutsTheQueuedRenameBackForThatSessionWhenNothingChangedSince() throws {
        let store = store()
        store.rename("a", to: "Mine")
        let session = try XCTUnwrap(store.sessions["a"])
        store.bringSession.undo = try XCTUnwrap(store.attachRow("a", toTmuxSession: "cx-two", host: nil))
        XCTAssertNil(session.titleSync.pending)
        store.undoBringHere()
        XCTAssertEqual(session.titleSync.pending, "Mine")
        XCTAssertEqual(session.customTitle, "Mine")
    }

    func testUndoAfterTheRowWasRenamedSinceKeepsTheNewerRenameOutOfTheOldSessionAndSaysSo() throws {
        let store = store()
        store.rename("a", to: "Mine")
        let session = try XCTUnwrap(store.sessions["a"])
        store.bringSession.undo = try XCTUnwrap(store.attachRow("a", toTmuxSession: "cx-two", host: nil))
        store.rename("a", to: "Typed since")
        store.undoBringHere()
        XCTAssertNotEqual(session.titleSync.pending, "Typed since", "never typed into the old session")
        XCTAssertNotNil(session.renameNotice, "and it says why")
    }
}

/// A result belongs to the exact run that produced it.
@MainActor
final class RunTokenTests: XCTestCase {
    func testABindingChangedWhileAnAttachRunsStopsItsResultEvenWithTheSameNameStillQueued() async throws {
        let store = store()
        let gates = Gates()
        store.headlessRun = { _, _, _ in await gates.wait(); return true }
        let session = try XCTUnwrap(store.sessions["b"])
        session.update(record: listed, polled: listed)
        store.rename("b", to: "Mine")
        try await waitFor(gates, runs: 1)
        session.renameBinding += 1   // the count alone, with the run's own entry still in place
        gates.release(0)
        try await settle()
        XCTAssertEqual(session.titleSync.pending, "Mine", "the result is for the binding it was started for")
    }

    private final class Gates: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [CheckedContinuation<Void, Never>?] = []
        private var released: Set<Int> = []
        private var count = 0
        var started: Int { lock.lock(); defer { lock.unlock() }; return count }
        private func register() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; waiting.append(nil); return count - 1 }
        func wait() async {
            let n = register()
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock()
                if released.contains(n) { lock.unlock(); c.resume() } else { waiting[n] = c; lock.unlock() }
            }
        }
        func release(_ n: Int) {
            lock.lock(); released.insert(n); let c = n < waiting.count ? waiting[n] : nil; if n < waiting.count { waiting[n] = nil }; lock.unlock()
            c?.resume()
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
                                   defaults: UserDefaults(suiteName: "token-\(UUID().uuidString)")!)
        store.sync(lanes: [AgentLane(id: "b", title: "B", backendID: backend.id)])
        return store
    }

    private func settle() async throws { try await Task.sleep(nanoseconds: 300_000_000) }

    private func waitFor(_ gates: Gates, runs: Int) async throws {
        let deadline = Date().addingTimeInterval(3)
        while gates.started < runs, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(gates.started, runs)
    }

    func testARowClosedAndBroughtBackBeforeTheOldRunEndsCanStartItsRenameAgain() async throws {
        for sameName in [true, false] {
            let store = store()
            let gates = Gates()
            store.headlessRun = { _, _, _ in await gates.wait(); return true }
            try XCTUnwrap(store.sessions["b"]).update(record: listed, polled: listed)
            store.rename("b", to: "Mine")
            try await waitFor(gates, runs: 1)
            let backendID = try XCTUnwrap(store.sessions["b"]).lane.backendID
            store.sync(lanes: [])
            XCTAssertNil(store.sessions["b"])
            store.sync(lanes: [AgentLane(id: "b", title: "B", backendID: backendID)])
            let again = try XCTUnwrap(store.sessions["b"])
            again.update(record: listed, polled: listed)
            if sameName {
                // The same name queued for the restored row.
                again.titleSync.rowRenamed(to: "Mine")
                store.saveTitleSync("b")
            } else {
                store.rename("b", to: "Different")
            }
            store.flushPendingRenames()
            try await waitFor(gates, runs: 2)   // the old row's run is still going, and does not hold the new row back
            gates.release(0)
            try await settle()
            XCTAssertEqual(again.titleSync.pending, sameName ? "Mine" : "Different", "the old run's result did not type or clear anything")
            gates.release(1)
        }
    }

    func testTwoRunsFinishingInEitherOrderNeverClearOrDelayTheOther() async throws {
        for firstEndsFirst in [true, false] {
            let store = store()
            let gates = Gates()
            store.headlessRun = { _, _, _ in await gates.wait(); return true }
            let session = try XCTUnwrap(store.sessions["b"])
            session.update(record: listed, polled: listed)
            store.rename("b", to: "Mine")
            try await waitFor(gates, runs: 1)
            store.rowSessionChanged("b")
            store.rename("b", to: "Second")
            try await waitFor(gates, runs: 2)
            gates.release(firstEndsFirst ? 0 : 1)
            try await settle()
            store.flushPendingRenames()
            try await settle()
            XCTAssertEqual(gates.started, 2, "the run still going is still counted, so no third one starts")
            gates.release(firstEndsFirst ? 1 : 0)
            try await settle()
        }
    }
}

/// Rows matched to one record: only the confirmed owner reads it.
@MainActor
final class SharedHostTests: XCTestCase {
    private func store() -> AgentLaneStore {
        let backend = CommandLaneBackend(id: "claude", displayName: "Claude", command: "claude", statusAgent: "claude")
        let store = AgentLaneStore(configuration: .init(termProgram: "test", sessionFileDirectory: nil, summaryCacheFile: nil,
                                                        pullRequestLedgerFile: nil, pullRequestSeedFile: nil),
                                   backends: [backend], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "shared-host-\(UUID().uuidString)")!)
        store.liveSelfNameOverride = "mac-a"
        return store
    }

    private func status(host: String?, known: Bool = true) -> AgentLaneSession.RemoteStatus? {
        host.map { .init(host: $0, at: known ? Date() : nil, known: known, alive: known) }
    }

    private func rows(_ store: AgentLaneStore, mine host: String?, theirs other: String?, mineKnown: Bool = true, theirsKnown: Bool = true) {
        var bound = AgentLane(id: "bound", title: "bound", backendID: "claude")
        bound.statusMatch = .session("full-id-1")
        store.sync(lanes: [bound, AgentLane(id: "folder", title: "folder", backendID: "claude")])
        let record = LaneStatus(agent: "claude", state: .done, lane: "x", directory: "/work", sessionID: "full-id-1", event: "Stop", agentID: "abcd1234")
        store.sessions["bound"]?.update(record: record, polled: nil, remote: status(host: host, known: mineKnown))
        store.sessions["folder"]?.update(record: record, polled: nil, remote: status(host: other, known: theirsKnown))
    }

    func testARowReadHereAndOneReadOverSshOfThisMacAreOneSession() {
        let store = store()
        rows(store, mine: nil, theirs: "mac-a")
        XCTAssertFalse(store.sharesBackendSession("bound"), "the bound row reads it")
        XCTAssertTrue(store.sharesBackendSession("folder"), "the other cannot take it or confirm a rename from it")
    }

    func testAnExpiredOrMissingRemoteStatusIsNotTakenAsAnotherMac() {
        let store = store()
        rows(store, mine: nil, theirs: "mac-b", theirsKnown: false)
        XCTAssertTrue(store.sharesBackendSession("folder"))
        let again = self.store()
        rows(again, mine: "mac-b", theirs: nil, mineKnown: false)
        XCTAssertTrue(again.sharesBackendSession("bound"), "an owner whose Mac is not confirmed owns nothing")
    }

    func testRowsOnTwoConfirmedMacsAreTwoSessions() {
        let store = store()
        rows(store, mine: nil, theirs: "mac-b")
        XCTAssertFalse(store.sharesBackendSession("bound"))
        XCTAssertFalse(store.sharesBackendSession("folder"))
    }

    func testAnOldRecordMatchedByAPrefixDoesNotProveABinding() {
        let store = store()
        var bound = AgentLane(id: "bound", title: "bound", backendID: "claude")
        bound.statusMatch = .session("full")
        store.sync(lanes: [bound, AgentLane(id: "folder", title: "folder", backendID: "claude")])
        let record = LaneStatus(agent: "claude", state: .done, lane: "x", directory: "/work", sessionID: "full-id-1", event: "Stop", agentID: "abcd1234")
        store.sessions["bound"]?.update(record: record)
        store.sessions["folder"]?.update(record: record)
        XCTAssertTrue(store.sharesBackendSession("bound"), "a prefix of the id is not the id")
    }
}

/// A "didn't take" message belongs to the name it was about.
@MainActor
final class GaveUpOwnershipTests: XCTestCase {
    func testAnotherNameFromTheSharedListOrUndoOrRestoreClearsIt() throws {
        let backend = ClaudeBackgroundLaneBackend()
        let store = AgentLaneStore(configuration: .init(termProgram: "test", sessionFileDirectory: nil, summaryCacheFile: nil,
                                                        pullRequestLedgerFile: nil, pullRequestSeedFile: nil),
                                   backends: [backend], statusFeed: nil, defaults: UserDefaults(suiteName: "own-\(UUID().uuidString)")!)
        store.sync(lanes: [AgentLane(id: "b", title: "B", backendID: backend.id)])
        let session = try XCTUnwrap(store.sessions["b"])
        store.rename("b", to: "Mine")
        var now = Date()
        store.adopt(sessionTitle: "Old", for: "b")
        for _ in 1...LaneTitleSync.maxAttempts {
            session.titleSync.typed(now: now)
            now = now.addingTimeInterval(LaneTitleSync.awaitingWindow + 1)
            _ = session.titleSync.observe(title: "Old", rowName: "Mine", now: now)
        }
        store.adopt(sessionTitle: "Old", for: "b")
        XCTAssertEqual(session.renameNoticeKind, .gaveUp)
        store.setName("b", to: "Arrived from another Mac")
        XCTAssertFalse(session.titleSync.gaveUp)
        XCTAssertNil(session.renameNotice)
    }
}

/// A real /rename before the part of a long file that was read.
final class PartlyReadTitleTests: XCTestCase {
    func testALaterFullerReadFixesARealRenameThatWasLeftOut() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("partly-\(UUID().uuidString).jsonl")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let custom = #"{"type":"custom-title","customTitle":"Typed name","sessionId":"s"}"# + "\n"
        let agent = #"{"type":"agent-name","agentName":"Typed name","sessionId":"s"}"# + "\n"
        let filler = #"{"type":"queue-operation","operation":"x"}"# + "\n"
        try (custom + agent + String(repeating: filler, count: 30)).write(to: url, atomically: true, encoding: .utf8)
        // A window that starts after the title records, so the first read cannot see them.
        var transcript = LaneTranscript(path: url.path, window: UInt64(filler.utf8.count * 10))
        XCTAssertTrue(transcript.update())
        XCTAssertNil(transcript.sessionTitle)
        // Claude writes the pair again as the conversation goes on.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((custom + agent).utf8))
        try handle.close()
        XCTAssertTrue(transcript.update())
        XCTAssertEqual(transcript.sessionTitle, "Typed name", "a later read finds it, in the real order")
    }
}

@MainActor
final class QueuedRenameRelaunchTests: XCTestCase {
    private func store(_ defaults: UserDefaults) -> AgentLaneStore {
        let backend = ClaudeBackgroundLaneBackend()
        let store = AgentLaneStore(configuration: .init(termProgram: "test", sessionFileDirectory: nil, summaryCacheFile: nil,
                                                        pullRequestLedgerFile: nil, pullRequestSeedFile: nil),
                                   backends: [backend], statusFeed: nil, defaults: defaults)
        store.sync(lanes: [AgentLane(id: "b", title: "B", backendID: backend.id)])
        return store
    }

    func testAQueuedRenameKeepsTheTitleItWasMeasuredAgainstAcrossARelaunch() throws {
        let defaults = UserDefaults(suiteName: "relaunch-baseline-\(UUID().uuidString)")!
        let first = store(defaults)
        first.adopt(sessionTitle: "Old", for: "b")
        first.rename("b", to: "Mine")
        let second = store(defaults)
        let session = try XCTUnwrap(second.sessions["b"])
        XCTAssertEqual(session.titleSync.pending, "Mine")
        XCTAssertTrue(session.titleSync.isWeighingSessionTitle, "no title has been read since: nothing is typed")
        second.adopt(sessionTitle: "Renamed meanwhile", for: "b")
        XCTAssertEqual(session.titleSync.pending, "Mine", "one read")
        second.adopt(sessionTitle: "Renamed meanwhile", for: "b")
        XCTAssertNil(session.titleSync.pending, "the session was renamed after the row, and wins")
        XCTAssertEqual(session.customTitle, "Renamed meanwhile")
    }

    func testNothingIsTypedBetweenTheTwoReads() throws {
        let store = store(UserDefaults(suiteName: "weighing-\(UUID().uuidString)")!)
        let session = try XCTUnwrap(store.sessions["b"])
        store.adopt(sessionTitle: "Old", for: "b")
        store.rename("b", to: "Mine")
        store.adopt(sessionTitle: "Old", for: "b")
        store.adopt(sessionTitle: "Other", for: "b")
        XCTAssertTrue(session.titleSync.isWeighingSessionTitle)
        session.showRenameNotice(nil)
        store.flushPendingRenames()
        XCTAssertNil(session.renameNotice, "flushing does nothing at all between the reads, so it says nothing either")
        store.adopt(sessionTitle: "Old", for: "b")
        XCTAssertFalse(session.titleSync.isWeighingSessionTitle)
        XCTAssertEqual(session.titleSync.pending, "Mine")
    }
}
