import XCTest
import AgentsMateStatus
@testable import AgentsMate

private let t0 = Date(timeIntervalSince1970: 5_000_000)

/// Changing the agent queues and sends nothing: only a rename made afterwards goes to the new session.
@MainActor
final class AgentSwitchSendsNothingTests: XCTestCase {
    private func make(_ defaults: UserDefaults? = nil) -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "agentswitch.\(UUID().uuidString)."
        let a = CommandLaneBackend(id: "a", displayName: "A", command: "true", statusAgent: "claude")
        let b = CommandLaneBackend(id: "b", displayName: "B", command: "true", statusAgent: "codex")
        return AgentLaneStore(configuration: config, backends: [a, b], statusFeed: nil,
                              defaults: defaults ?? UserDefaults(suiteName: "agentswitch-\(UUID().uuidString)")!)
    }

    private func row(_ store: AgentLaneStore) {
        var lane = AgentLane(id: "r", title: "R", directory: URL(fileURLWithPath: "/w/r"), backendID: "a", isClosable: true)
        lane.sessionName = "folder-session"
        store.add(lane, focus: false, open: false, origin: .system)
    }

    private enum Way: CaseIterable { case reopen, switchBackend, prepare }

    private func switchAgent(_ way: Way, _ store: AgentLaneStore) {
        switch way {
        case .reopen: store.reopen("r", as: "b")
        case .switchBackend: store.switchBackend("r", to: "b")
        case .prepare:
            store.willStartLane = { lane in var lane = lane; lane.backendID = "b"; return lane }
            store.open("r", focus: false, origin: .system)
        }
    }

    func testNoWayOfChangingTheAgentQueuesOrSendsAnything() throws {
        for way in Way.allCases {
            for kind in ["typed", "taken from the old session", "old queued name"] {
                let store = make()
                row(store)
                let session = try XCTUnwrap(store.sessions["r"])
                switch kind {
                case "typed": store.setName("r", to: "A typed name")
                case "taken from the old session":
                    store.adopt(sessionTitle: "Old session title", for: "r")
                    store.adopt(sessionTitle: "Old session title", for: "r")
                default: store.rename("r", to: "Queued for the old one")
                }
                XCTAssertEqual(session.customTitle != nil, true)
                switchAgent(way, store)
                XCTAssertEqual(session.titleSync, LaneTitleSync(), "\(way) \(kind): nothing queued, settled or waiting")
                store.flushPendingRenames()
                XCTAssertEqual(session.titleSync, LaneTitleSync(), "\(way) \(kind): and a sweep sends nothing")
                XCTAssertNotNil(session.customTitle, "the row keeps showing its name meanwhile")
            }
        }
    }

    func testOnlyARenameMadeAfterTheSwitchIsQueuedAndTheNewSessionsTitleMayTakeTheRowAfterTwoReads() throws {
        let store = make()
        row(store)
        let session = try XCTUnwrap(store.sessions["r"])
        store.rename("r", to: "Old row name")
        store.switchBackend("r", to: "b")
        XCTAssertNil(session.titleSync.pending)
        for _ in 1...3 { store.adopt(sessionTitle: "Target session's own title", for: "r") }
        XCTAssertEqual(session.customTitle, "Target session's own title")
        XCTAssertNil(session.titleSync.pending, "taking its title queues nothing back")
        store.rename("r", to: "Named after the switch")
        XCTAssertEqual(session.titleSync.pending, "Named after the switch")
    }

    func testARelaunchBetweenTheSwitchAndTheFirstReadQueuesNothingAndSwitchingBackDoesNotEither() throws {
        let defaults = UserDefaults(suiteName: "agentswitch-relaunch-\(UUID().uuidString)")!
        let first = make(defaults)
        row(first)
        first.rename("r", to: "Queued for the old one")
        first.switchBackend("r", to: "b")
        let second = make(defaults)
        row(second)
        let session = try XCTUnwrap(second.sessions["r"])
        XCTAssertNil(session.titleSync.pending, "what was saved is empty")
        second.switchBackend("r", to: "a")
        XCTAssertEqual(session.titleSync, LaneTitleSync())
    }

    func testABackgroundAttachStartedBeforeTheSwitchCannotTypeOrQueueAfterIt() async throws {
        let backend = ClaudeBackgroundLaneBackend()
        let other = CommandLaneBackend(id: "b", displayName: "B", command: "true", statusAgent: "codex")
        let store = AgentLaneStore(configuration: .init(termProgram: "test", sessionFileDirectory: nil, summaryCacheFile: nil,
                                                        pullRequestLedgerFile: nil, pullRequestSeedFile: nil),
                                   backends: [backend, other], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentswitch-bg-\(UUID().uuidString)")!)
        store.sync(lanes: [AgentLane(id: "r", title: "R", backendID: backend.id)])
        let release = AsyncGate()
        store.headlessRun = { _, _, _ in await release.wait(); return true }
        let listed = LaneStatus(agent: "claude", state: .running, lane: "Old", directory: "/work",
                                sessionID: "zztest01-295a-489f-ba55-67beb2d1de68",
                                event: ClaudeAgentsList.event, agentID: "zztest01", workerRunning: true)
        let session = try XCTUnwrap(store.sessions["r"])
        session.update(record: listed, polled: listed)
        store.rename("r", to: "Mine")
        let deadline = Date().addingTimeInterval(3)
        while release.started == 0, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        store.reopen("r", as: "b")
        release.open()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(session.titleSync, LaneTitleSync(), "the old attach's success changed nothing")
    }

    func testAnExistingTargetThatLooksLikeAFixedSessionGetsNothing() throws {
        let store = make()
        row(store)
        var existing = AgentLane(id: "fixed", title: "Fixed", directory: URL(fileURLWithPath: "/w/fixed"), backendID: "b", isClosable: true)
        existing.sessionName = "folder-session"
        store.add(existing, focus: false, open: false, origin: .system)
        store.rename("r", to: "Row name")
        store.reopen("r", as: "b")
        for id in ["r", "fixed"] {
            XCTAssertNil(store.sessions[id]?.titleSync.pending, "\(id): nothing is queued to go to a session nobody renamed")
        }
    }
}

final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    private var count = 0
    var started: Int { lock.lock(); defer { lock.unlock() }; return count }
    private func note() { lock.lock(); count += 1; lock.unlock() }
    func wait() async {
        note()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if opened { lock.unlock(); c.resume() } else { continuation = c; lock.unlock() }
        }
    }
    func open() { lock.lock(); opened = true; let c = continuation; continuation = nil; lock.unlock(); c?.resume() }
}

/// A nil host is not always this Mac: a lane wrapper's means the hub.
@MainActor
final class RunPlaceTests: XCTestCase {
    private func store(selfName: String, hub: String = "hub-mac", registry: Bool = true) -> AgentLaneStore {
        let wrapper = CommandLaneBackend(id: "wrap", displayName: "Wrapper", command: "claude-remote", passesDirectory: true, statusAgent: "claude")
        let bg = ClaudeBackgroundLaneBackend()
        let shell = CommandLaneBackend(id: "sh", displayName: "Shell", command: "true", statusAgent: "claude")
        let store = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                        liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil),
                                   backends: [wrapper, bg, shell], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "runplace-\(UUID().uuidString)")!)
        if registry {
            store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: hub, role: .hub, platform: "mac"),
                                                             .init(name: "laptop", role: .client, platform: "mac")], selfName: selfName))
            store.liveSelfNameOverride = selfName
        }
        return store
    }

    private func add(_ store: AgentLaneStore, backend: String, host: String? = nil) -> AgentLaneSession {
        var lane = AgentLane(id: "r", title: "R", directory: URL(fileURLWithPath: "/w/r"), backendID: backend, isClosable: true)
        lane.host = host
        store.add(lane, focus: false, open: false, origin: .system)
        store.rename("r", to: "Mine")
        return store.sessions["r"]!
    }

    func testAWrapperRowMovedFromTheHubToTheLaptopIsASwitchOnTheLaptopButNotOnTheHub() {
        let onLaptop = store(selfName: "laptop")
        let row = add(onLaptop, backend: "wrap")
        onLaptop.setHost("r", to: "laptop", reattach: false)
        XCTAssertNil(row.titleSync.pending, "nil is the hub, another Mac, so moving to the laptop is a move")
        row.titleSync.rowRenamed(to: "Mine")
        onLaptop.setHost("r", to: nil, reattach: false)
        XCTAssertNil(row.titleSync.pending, "and back to the hub is one too")

        let onHub = store(selfName: "hub-mac")
        let hubRow = add(onHub, backend: "wrap")
        onHub.setHost("r", to: "hub-mac", reattach: false)
        XCTAssertEqual(hubRow.titleSync.pending, "Mine", "on the hub, nil and the hub's own name are one place")
        onHub.setHost("r", to: "laptop", reattach: false)
        XCTAssertNil(hubRow.titleSync.pending)
    }

    func testAClaudeBackgroundRowWithNoHostIsThisMacOnBothMacs() {
        for me in ["laptop", "hub-mac"] {
            let store = store(selfName: me)
            let row = add(store, backend: ClaudeBackgroundLaneBackend().id)
            store.setHost("r", to: me, reattach: false)
            XCTAssertEqual(row.titleSync.pending, "Mine", "\(me): nil is this Mac")
            store.setHost("r", to: "other-mac", reattach: false)
            XCTAssertNil(row.titleSync.pending)
        }
    }

    func testAPlainProgramStaysWhereItIs() {
        let store = store(selfName: "laptop")
        let row = add(store, backend: "sh")
        store.setHost("r", to: "laptop", reattach: false)
        XCTAssertEqual(row.titleSync.pending, "Mine")
    }

    func testAMissingRegistryOrAChangedHubCannotConfirmAWrapperRow() {
        let none = store(selfName: "laptop", registry: false)
        let row = add(none, backend: "wrap")
        none.setHost("r", to: "laptop", reattach: false)
        XCTAssertNil(row.titleSync.pending, "unknown is treated as a switch")
        XCTAssertEqual(none.recordMac(of: row), .unknown)

        let changed = store(selfName: "laptop", hub: "new-hub")
        let moved = add(changed, backend: "wrap")
        changed.setHost("r", to: "hub-mac", reattach: false)
        XCTAssertNil(moved.titleSync.pending)
    }

    func testARefreshOfTheRowDropsNothing() {
        let store = store(selfName: "laptop")
        let row = add(store, backend: "wrap")
        row.update(lane: store.lanes[0])
        XCTAssertEqual(row.titleSync.pending, "Mine")
    }

    func testAWrapperRowWithNothingToProveWhereItsRecordCameFromIsNotThisMac() {
        let store = store(selfName: "laptop")
        let row = add(store, backend: "wrap")
        XCTAssertEqual(store.recordMac(of: row), .unknown, "its nil host is the hub, not this Mac")
        let hub = self.store(selfName: "hub-mac")
        XCTAssertEqual(hub.recordMac(of: add(hub, backend: "wrap")), .thisMac)
    }
}

/// A retry is measured against the title just read, here and after a relaunch.
final class RetryBaselineTests: XCTestCase {
    func testASessionRenamedAfterAFailedAttemptWinsOnTheSecondReadAtEveryAttempt() {
        for attempt in 1...LaneTitleSync.maxAttempts {
            var sync = LaneTitleSync(acknowledged: "Old")
            sync.rowRenamed(to: "Mine")
            XCTAssertNil(sync.observe(title: "Old", rowName: "Mine", now: t0))
            var now = t0
            for _ in 1..<attempt {
                sync.typed(now: now)
                now = now.addingTimeInterval(LaneTitleSync.awaitingWindow + 1)
                XCTAssertNil(sync.observe(title: "Old", rowName: "Mine", now: now))
            }
            sync.typed(now: now)
            now = now.addingTimeInterval(LaneTitleSync.awaitingWindow + 1)
            XCTAssertNil(sync.observe(title: "Old", rowName: "Mine", now: now))
            if attempt == LaneTitleSync.maxAttempts { XCTAssertTrue(sync.gaveUp); continue }
            XCTAssertTrue(sync.hasPending, "attempt \(attempt): queued again")
            XCTAssertNil(sync.observe(title: "Theirs", rowName: "Mine", now: now))
            XCTAssertTrue(sync.isWeighingSessionTitle, "attempt \(attempt): nothing is typed between the reads")
            XCTAssertEqual(sync.observe(title: "Theirs", rowName: "Mine", now: now), "Theirs", "attempt \(attempt)")
            XCTAssertFalse(sync.hasPending)
        }
    }

    func testASingleWrongTitleAfterARetryChangesNothing() {
        var sync = LaneTitleSync(acknowledged: "Old")
        sync.rowRenamed(to: "Mine")
        _ = sync.observe(title: "Old", rowName: "Mine", now: t0)
        sync.typed(now: t0)
        let later = t0.addingTimeInterval(LaneTitleSync.awaitingWindow + 1)
        _ = sync.observe(title: "Old", rowName: "Mine", now: later)
        XCTAssertNil(sync.observe(title: "Passing", rowName: "Mine", now: later))
        XCTAssertNil(sync.observe(title: "Old", rowName: "Mine", now: later))
        XCTAssertTrue(sync.hasPending)
        XCTAssertFalse(sync.isWeighingSessionTitle)
    }

    func testARelaunchBetweenTheRetryAndTheNextReadCannotTypeOverANewerName() {
        var sync = LaneTitleSync(acknowledged: "Old")
        sync.rowRenamed(to: "Mine")
        _ = sync.observe(title: "Old", rowName: "Mine", now: t0)
        sync.typed(now: t0)
        _ = sync.observe(title: "Old", rowName: "Mine", now: t0.addingTimeInterval(LaneTitleSync.awaitingWindow + 1))
        var restored = LaneTitleSync(acknowledged: "Old", pending: sync.pending, baseline: sync.savedBaseline)
        XCTAssertEqual(sync.savedBaseline, "Old")
        XCTAssertTrue(restored.isWeighingSessionTitle, "no title has been read since: nothing is typed yet")
        XCTAssertNil(restored.observe(title: "Newer", rowName: "Mine", now: t0))
        XCTAssertTrue(restored.isWeighingSessionTitle)
        XCTAssertEqual(restored.observe(title: "Newer", rowName: "Mine", now: t0), "Newer")
        var again = LaneTitleSync(acknowledged: "Old", pending: "Mine", baseline: "Old")
        XCTAssertNil(again.observe(title: "Old", rowName: "Mine", now: t0))
        XCTAssertFalse(again.isWeighingSessionTitle, "the baseline is read again, so typing may go on")
    }

    func testARenameWithNoSavedBaselineIsNotBlockedWhenTitlesCannotBeRead() {
        let sync = LaneTitleSync(acknowledged: nil, pending: "Mine", baseline: nil)
        XCTAssertFalse(sync.isWeighingSessionTitle)
    }
}

/// Only a conversation the row is proved to hold keeps a queued name through a merge.
@MainActor
final class ConversationProofTests: XCTestCase {
    func testARecordMatchedByFolderIsNotProofOfTheRowsConversation() throws {
        let backend = ClaudeBackgroundLaneBackend()
        let store = AgentLaneStore(configuration: .init(termProgram: "test", sessionFileDirectory: nil, summaryCacheFile: nil,
                                                        pullRequestLedgerFile: nil, pullRequestSeedFile: nil),
                                   backends: [backend], statusFeed: nil, defaults: UserDefaults(suiteName: "proof-\(UUID().uuidString)")!)
        store.sync(lanes: [AgentLane(id: "b", title: "B", backendID: backend.id)])
        let session = try XCTUnwrap(store.sessions["b"])
        let foldersRecord = LaneStatus(agent: "claude", state: .done, lane: "x", directory: "/work",
                                       sessionID: "aaaa1111-0000-4000-8000-000000000001", event: ClaudeAgentsList.event, agentID: "aaaa1111")
        session.update(record: foldersRecord, polled: foldersRecord)
        XCTAssertFalse(store.isBoundBySession(session), "matched by folder")
        XCTAssertEqual(AgentLaneStore.sameConversation("aaaa1111-0000-4000-8000-000000000001", "AAAA1111-0000-4000-8000-000000000001"), true)
        XCTAssertFalse(AgentLaneStore.sameConversation(nil, "aaaa1111-0000-4000-8000-000000000001"))
        XCTAssertFalse(AgentLaneStore.sameConversation("not-valid", "not-valid"))
    }
}

/// Undo and folding never send a queued rename to a session it was not for.
@MainActor
final class UndoAndFoldSafetyTests: XCTestCase {
    private func store(hub: Bool = true) -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "undosafety.\(UUID().uuidString)."
        let codex = CommandLaneBackend.tmuxLane(
            id: "codex", displayName: "Codex", command: "codex-remote", statusAgent: "codex",
            tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-")))
        let store = AgentLaneStore(configuration: config, backends: [codex], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-undosafety-\(UUID().uuidString)")!)
        store.bringSession.startsTerminals = false
        if hub {
            store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac")], selfName: "hub-mac"))
            store.liveSelfNameOverride = "hub-mac"
        }
        for (id, name) in [("a", "cx-one"), ("b", "cx-two")] {
            var lane = AgentLane(id: id, title: id, directory: URL(fileURLWithPath: "/w/" + id), backendID: "codex", isClosable: true)
            lane.sessionName = name
            store.add(lane, focus: false, open: false, origin: .system)
        }
        return store
    }

    func testARowStillOnTheBroughtSessionDoesNotGetTheQueuedRenameBack() throws {
        let store = store()
        store.rename("a", to: "Mine")
        let session = try XCTUnwrap(store.sessions["a"])
        store.bringSession.undo = try XCTUnwrap(store.attachRow("a", toTmuxSession: "cx-two", host: nil))
        session.markStartedForTests()
        store.undoBringHere()
        XCTAssertNil(session.titleSync.pending, "its terminal was never replaced, so it is still on the brought session")
        XCTAssertNotNil(session.renameNotice)
        XCTAssertEqual(session.customTitle, "Mine", "the name is back")
    }

    func testARowNotAttachedGetsItBack() throws {
        let store = store()
        store.rename("a", to: "Mine")
        let session = try XCTUnwrap(store.sessions["a"])
        let bindingBefore = session.renameBinding
        store.bringSession.undo = try XCTUnwrap(store.attachRow("a", toTmuxSession: "cx-two", host: nil))
        store.undoBringHere()
        XCTAssertEqual(session.titleSync.pending, "Mine")
        XCTAssertGreaterThan(session.renameBinding, bindingBefore, "a run started before cannot change what came back")
    }

    func testAnOldUndoDoesNotApplyToARowThatWasClosedAndOpenedAgainUnderTheSameId() throws {
        let store = store()
        store.rename("a", to: "Mine")
        let undo = try XCTUnwrap(store.attachRow("a", toTmuxSession: "cx-two", host: nil))
        store.close("a", origin: .system)
        var lane = AgentLane(id: "a", title: "a", directory: URL(fileURLWithPath: "/w/a"), backendID: "codex", isClosable: true)
        lane.sessionName = "cx-one"
        store.add(lane, focus: false, open: false, origin: .system)
        let again = try XCTUnwrap(store.sessions["a"])
        // Same binding count and same name as when the move was made; only the row object differs.
        store.rowSessionChanged("a")
        XCTAssertEqual(again.renameBinding, undo.bindingAfter)
        XCTAssertEqual(store.layout.names["a"], undo.nameAfter)
        again.titleSync.rowRenamed(to: "Typed on the new row")
        store.bringSession.undo = undo
        store.undoBringHere()
        XCTAssertNotEqual(again.titleSync.pending, "Mine", "the old undo's queued name is not put on the new row")
        XCTAssertNil(again.titleSync.pending)
    }

    func testARowFoldedInCarriesItsQueuedNameOnlyWhenBothRanTheSameSessionInAPlaceThatIsKnown() throws {
        for known in [true, false] {
            let store = store(hub: known)
            var viewer = AgentLane(id: "viewer", title: "viewer", directory: URL(fileURLWithPath: "/w/v"), backendID: "codex", isClosable: true)
            viewer.sessionName = "cx-view"
            store.add(viewer, focus: false, open: false, origin: .system)
            store.rename("b", to: "Folded name")
            XCTAssertEqual(store.sessions["b"]?.titleSync.pending, "Folded name")
            store.bringSession.undo = try XCTUnwrap(store.attachRow("viewer", toTmuxSession: "cx-two", host: nil))
            let row = try XCTUnwrap(store.sessions["viewer"])
            XCTAssertEqual(row.titleSync.pending, known ? "Folded name" : nil, "known place \(known)")
            if !known { XCTAssertNotNil(row.renameNotice, "dropped, and said") }
        }
    }
}
