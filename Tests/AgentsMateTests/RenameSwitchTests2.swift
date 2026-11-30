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
        let shell = CommandLaneBackend(id: "sh", displayName: "Shell", command: "", statusAgent: "claude")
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

    func testARowFoldedInNeverCarriesItsQueuedNameWhateverItsPlace() throws {
        for known in [true, false] {
            let store = store(hub: known)
            var viewer = AgentLane(id: "viewer", title: "viewer", directory: URL(fileURLWithPath: "/w/v"), backendID: "codex", isClosable: true)
            viewer.sessionName = "cx-view"
            store.add(viewer, focus: false, open: false, origin: .system)
            store.rename("b", to: "Folded name")
            XCTAssertEqual(store.sessions["b"]?.titleSync.pending, "Folded name")
            store.bringSession.undo = try XCTUnwrap(store.attachRow("viewer", toTmuxSession: "cx-two", host: nil))
            let row = try XCTUnwrap(store.sessions["viewer"])
            XCTAssertNil(row.titleSync.pending, "known place \(known): not carried")
            XCTAssertNotNil(row.renameNotice, "dropped, and said")
        }
    }
}

/// A wrapper without a lane host runs where its own rules put it, not always on the hub.
@MainActor
final class WrapperHostTests: XCTestCase {
    private func store(selfName: String, registry: Bool = true, appEnvironment: [String: String] = [:]) -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.environment = appEnvironment
        let claude = CommandLaneBackend(id: "claude-wrap", displayName: "Claude", command: "claude-remote", passesDirectory: true, statusAgent: "claude")
        let codex = CommandLaneBackend(id: "codex-wrap", displayName: "Codex", command: "codex-remote", passesDirectory: true, statusAgent: "codex")
        let store = AgentLaneStore(configuration: config, backends: [claude, codex], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "wrapperhost-\(UUID().uuidString)")!)
        if registry {
            store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"),
                                                             .init(name: "laptop", role: .client, platform: "mac")], selfName: selfName))
            store.liveSelfNameOverride = selfName
        }
        return store
    }

    private func lane(_ backend: String, host: String? = nil, environment: [String: String] = [:]) -> AgentLane {
        var lane = AgentLane(id: "r", title: "R", directory: URL(fileURLWithPath: "/w/r"), backendID: backend, isClosable: true)
        lane.host = host
        lane.environment = environment
        return lane
    }

    func testNoOverrideMeansTheHubAndAMatchingOverrideTheSame() {
        for backend in ["claude-wrap", "codex-wrap"] {
            let key = backend == "claude-wrap" ? "CLAUDE_REMOTE_HOST" : "CODEX_REMOTE_HOST"
            let onHub = store(selfName: "hub-mac")
            XCTAssertEqual(onHub.runPlace(of: lane(backend)), .thisMac, backend)
            XCTAssertEqual(onHub.runPlace(of: lane(backend, environment: [key: "hub-mac"])), .thisMac, backend)
            let onLaptop = store(selfName: "laptop")
            XCTAssertEqual(onLaptop.runPlace(of: lane(backend)), .host("hub-mac"), "\(backend): the hub is another Mac here")
            XCTAssertEqual(onLaptop.runPlace(of: lane(backend, environment: [key: "laptop"])), .thisMac, "\(backend): an override to this Mac")
        }
    }

    func testAnOverrideToTheOtherMacAndOneWithAnUnknownName() {
        let onHub = store(selfName: "hub-mac")
        XCTAssertEqual(onHub.runPlace(of: lane("claude-wrap", environment: ["CLAUDE_REMOTE_HOST": "laptop"])), .host("laptop"))
        XCTAssertEqual(onHub.runPlace(of: lane("claude-wrap", environment: ["CLAUDE_REMOTE_HOST": "ghost"])), .unknown,
                       "a name the registry does not have cannot be confirmed")
        XCTAssertEqual(onHub.runPlace(of: lane("claude-wrap", environment: ["AGENT_HOSTS_DIR": "/elsewhere"])), .unknown,
                       "the wrapper would read another registry")
    }

    func testEachWrapperReadsItsOwnVariablesInItsOwnOrder() {
        let onHub = store(selfName: "hub-mac")
        XCTAssertEqual(onHub.runPlace(of: lane("claude-wrap", environment: ["CODEX_REMOTE_HOST": "laptop"])), .thisMac,
                       "the Claude wrapper ignores the Codex variable")
        XCTAssertEqual(onHub.runPlace(of: lane("codex-wrap", environment: ["CLAUDE_REMOTE_HOST": "laptop"])), .host("laptop"),
                       "the Codex wrapper falls back to the Claude variable")
        XCTAssertEqual(onHub.runPlace(of: lane("codex-wrap", environment: ["CODEX_REMOTE_HOST": "hub-mac", "CLAUDE_REMOTE_HOST": "laptop"])),
                       .thisMac, "and prefers its own")
    }

    func testALaneHostAndAnOverrideThatDisagreeFollowTheOrderTheAppSetsThem() {
        let onHub = store(selfName: "hub-mac")
        // The lane's host is set first, the lane's own environment after it, so the environment wins.
        XCTAssertEqual(onHub.runPlace(of: lane("claude-wrap", host: "laptop", environment: ["CLAUDE_REMOTE_HOST": "hub-mac"])), .thisMac)
        XCTAssertEqual(onHub.runPlace(of: lane("claude-wrap", host: "laptop")), .host("laptop"))
    }

    func testTheAppsEnvironmentAndTheProcessEnvironmentBothCount() {
        setenv("CLAUDE_REMOTE_HOST", "laptop", 1)
        defer { unsetenv("CLAUDE_REMOTE_HOST") }
        let inherited = store(selfName: "hub-mac")
        XCTAssertEqual(inherited.runPlace(of: lane("claude-wrap")), .host("laptop"), "inherited by the terminal")
        let configured = store(selfName: "hub-mac", appEnvironment: ["CLAUDE_REMOTE_HOST": "hub-mac"])
        XCTAssertEqual(configured.runPlace(of: lane("claude-wrap")), .thisMac, "the app's own setting is added after it")
    }

    func testAMissingHubOrRegistryCannotConfirmAnything() {
        XCTAssertEqual(store(selfName: "hub-mac", registry: false).runPlace(of: lane("claude-wrap")), .unknown)
        let noHub = store(selfName: "laptop")
        noHub.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "laptop", role: .client, platform: "mac")], selfName: "laptop"))
        XCTAssertEqual(noHub.runPlace(of: lane("claude-wrap")), .unknown)
    }

    func testMovingFromAnOverriddenHostToAnExplicitOneIsASwitchOnlyWhenThePlaceChanges() throws {
        let store = store(selfName: "hub-mac")
        var l = lane("claude-wrap", environment: ["CLAUDE_REMOTE_HOST": "hub-mac"])
        l.id = "r"
        store.add(l, focus: false, open: false, origin: .system)
        store.rename("r", to: "Mine")
        let session = try XCTUnwrap(store.sessions["r"])
        XCTAssertEqual(session.titleSync.pending, "Mine")
        store.setHost("r", to: "hub-mac", reattach: false)
        XCTAssertEqual(session.titleSync.pending, "Mine", "an explicit name for the Mac it already ran on")
        session.update(lane: store.lanes[0])
        XCTAssertEqual(session.titleSync.pending, "Mine", "and a refresh")
        store.setHost("r", to: "laptop", reattach: false)
        XCTAssertEqual(session.titleSync.pending, "Mine", "the lane's own environment still names the hub, which wins as it does when it starts")
        if let at = store.lanes.firstIndex(where: { $0.id == "r" }) {
            store.lanes[at].environment = [:]
            session.update(lane: store.lanes[at])
        }
        store.setHost("r", to: "hub-mac", reattach: false)
        store.setHost("r", to: "laptop", reattach: false)
        XCTAssertNil(session.titleSync.pending, "with no override, the explicit host is where it runs")
    }

    func testARecordOfAWrapperRowIsOnlyThisMacWhenItsHostIsConfirmedAsThis() {
        let onLaptop = store(selfName: "laptop")
        let row = AgentLaneSession(lane: lane("claude-wrap"), backend: CommandLaneBackend.shell)
        XCTAssertEqual(onLaptop.recordMac(of: row), .unknown)
        let overridden = AgentLaneSession(lane: lane("claude-wrap", environment: ["CLAUDE_REMOTE_HOST": "laptop"]),
                                          backend: CommandLaneBackend.shell)
        XCTAssertEqual(onLaptop.recordMac(of: overridden), .thisMac)
    }
}

/// Rows folded into a tmux session carry a queued name only when they really held that tmux session.
@MainActor
final class FoldedTmuxSessionTests: XCTestCase {
    private func store(socket: String = "tmux") -> (AgentLaneStore, String) {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "foldedtmux.\(UUID().uuidString)."
        func tmuxBackend(_ id: String, tmux: String) -> CommandLaneBackend {
            var sessions = TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-"))
            sessions.tmux = tmux
            return CommandLaneBackend.tmuxLane(id: id, displayName: id, command: "true", statusAgent: "claude", tmuxSessions: sessions)
        }
        let store = AgentLaneStore(configuration: config,
                                   backends: [tmuxBackend("same", tmux: "tmux"), tmuxBackend("other-socket", tmux: socket),
                                              ClaudeBackgroundLaneBackend()],
                                   statusFeed: nil, defaults: UserDefaults(suiteName: "foldedtmux-\(UUID().uuidString)")!)
        store.bringSession.startsTerminals = false
        store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac")], selfName: "hub-mac"))
        store.liveSelfNameOverride = "hub-mac"
        return (store, ClaudeBackgroundLaneBackend().id)
    }

    private func attach(_ store: AgentLaneStore, foldedBackend: String, bg: String) throws -> AgentLaneSession {
        var viewer = AgentLane(id: "viewer", title: "v", directory: URL(fileURLWithPath: "/w/v"), backendID: "same", isClosable: true)
        viewer.sessionName = "cx-view"
        store.add(viewer, focus: false, open: false, origin: .system)
        var folded = AgentLane(id: "folded", title: "f", directory: URL(fileURLWithPath: "/w/two"), backendID: foldedBackend, isClosable: true)
        folded.sessionName = "cx-two"
        store.add(folded, focus: false, open: false, origin: .system)
        store.rename("folded", to: "Queued on the folded row")
        XCTAssertEqual(store.sessions["folded"]?.titleSync.pending, "Queued on the folded row")
        store.bringSession.undo = try XCTUnwrap(store.attachRow("viewer", toTmuxSession: "cx-two", host: nil))
        return try XCTUnwrap(store.sessions["viewer"])
    }

    func testNoMatchOfNamesCarriesAQueuedRenameNotEvenOnTheSameTmuxProgram() throws {
        let (real, bg) = store()
        let same = try attach(real, foldedBackend: "same", bg: bg)
        XCTAssertNil(same.titleSync.pending, "the same name and tmux program are not proof of one server")
        XCTAssertNotNil(same.renameNotice)

        let (socket, bg2) = store(socket: "tmux -L another")
        let sockets = try attach(socket, foldedBackend: "other-socket", bg: bg2)
        XCTAssertNil(sockets.titleSync.pending)
        XCTAssertNotNil(sockets.renameNotice)

        let (mixed, bg3) = store()
        var folded = AgentLane(id: "folded", title: "f", directory: URL(fileURLWithPath: "/w/two"), backendID: bg3, isClosable: true)
        folded.sessionName = "cx-two"
        var viewer = AgentLane(id: "viewer", title: "v", directory: URL(fileURLWithPath: "/w/v"), backendID: "same", isClosable: true)
        viewer.sessionName = "cx-view"
        mixed.add(viewer, focus: false, open: false, origin: .system)
        mixed.add(folded, focus: false, open: false, origin: .system)
        mixed.rename("folded", to: "Queued on a Claude background row")
        _ = try XCTUnwrap(mixed.attachRow("viewer", toTmuxSession: "cx-two", host: nil))
        XCTAssertNil(mixed.sessions["viewer"]?.titleSync.pending)
    }
}

/// A rename that was typed before the move and is still waiting for its confirmation.
@MainActor
final class RestoredAwaitingTests: XCTestCase {
    func testUndoDoesNotLetAnExpiredWaitRetryBeforeTheOldSessionsTitleIsReadAgain() throws {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "awaiting.\(UUID().uuidString)."
        let codex = CommandLaneBackend.tmuxLane(
            id: "codex", displayName: "Codex", command: "codex-remote", statusAgent: "codex",
            tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-")))
        let store = AgentLaneStore(configuration: config, backends: [codex], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "awaiting-\(UUID().uuidString)")!)
        store.bringSession.startsTerminals = false
        for (id, name) in [("a", "cx-one"), ("b", "cx-two")] {
            var lane = AgentLane(id: id, title: id, directory: URL(fileURLWithPath: "/w/" + id), backendID: "codex", isClosable: true)
            lane.sessionName = name
            store.add(lane, focus: false, open: false, origin: .system)
        }
        let session = try XCTUnwrap(store.sessions["a"])
        store.adopt(sessionTitle: "Old", for: "a")
        store.rename("a", to: "Mine")
        session.titleSync.typed(now: Date().addingTimeInterval(-3_600))   // typed long ago, never confirmed
        store.bringSession.undo = try XCTUnwrap(store.attachRow("a", toTmuxSession: "cx-two", host: nil))
        store.undoBringHere()
        XCTAssertFalse(session.titleSync.hasPending)
        store.adopt(sessionTitle: "Old", for: "a")
        XCTAssertFalse(session.titleSync.hasPending, "the wait starts again from the undo; no retry is queued by this first read")
        XCTAssertEqual(session.titleSync.pending, nil)
    }
}


/// Rows whose program is not a recognised wrapper or agent have no confirmed place.
@MainActor
final class UnconfirmedPlaceTests: XCTestCase {
    private func store(_ commands: [String: String]) -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "unconfirmed.\(UUID().uuidString)."
        let backends = commands.map { CommandLaneBackend(id: $0.key, displayName: $0.key, command: $0.value, statusAgent: "claude") }
        let store = AgentLaneStore(configuration: config, backends: backends, statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "unconfirmed-\(UUID().uuidString)")!)
        store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac")], selfName: "hub-mac"))
        store.liveSelfNameOverride = "hub-mac"
        return store
    }

    private func lane(_ backend: String) -> AgentLane {
        AgentLane(id: "r", title: "R", directory: URL(fileURLWithPath: "/w/r"), backendID: backend, isClosable: true)
    }

    func testWhichProgramsHaveAPlaceAndWhichDoNot() {
        let store = store(["plain": "claude", "path": "/opt/tools/claude --model fast", "agent2": "codex",
                           "chain": "claude && echo hi", "other": "aider", "custom": "my-wrapper", "empty": ""])
        XCTAssertEqual(store.runPlace(of: lane("plain")), .thisMac)
        XCTAssertEqual(store.runPlace(of: lane("path")), .thisMac, "a full path and plain arguments are still the program")
        XCTAssertEqual(store.runPlace(of: lane("agent2")), .thisMac)
        XCTAssertEqual(store.runPlace(of: lane("empty")), .thisMac, "a shell")
        for unknown in ["chain", "other", "custom"] {
            XCTAssertEqual(store.runPlace(of: lane(unknown)), .unknown, unknown)
        }
    }

    func testTwoUnknownPlacesAreNeverTheSamePlace() {
        let store = store(["custom": "my-wrapper"])
        XCTAssertFalse(store.samePlace(lane("custom"), lane("custom")))
    }

    func testAnOrdinaryRefreshOrRestartOfAnUnconfirmedRowKeepsItsQueuedRename() throws {
        let store = store(["custom": "my-wrapper"])
        store.add(lane("custom"), focus: false, open: false, origin: .system)
        store.rename("r", to: "Mine")
        let session = try XCTUnwrap(store.sessions["r"])
        XCTAssertEqual(session.titleSync.pending, "Mine")
        session.update(lane: store.lanes[0])
        store.sync(lanes: store.lanes)
        store.willStartLane = { lane in var lane = lane; lane.environment = ["APP_NOTE": "x"]; return lane }
        store.open("r", focus: false, origin: .system)
        XCTAssertEqual(session.titleSync.pending, "Mine", "nothing about where it runs changed, so nothing is dropped")
        store.setHost("r", to: "other-mac", reattach: false)
        XCTAssertNil(session.titleSync.pending, "an explicit move of a row whose place cannot be confirmed is treated as a switch")
    }
}

/// What a restored rename does when no title had been read before it was queued: the same as main.
final class NoBaselineRestoredRenameTests: XCTestCase {
    func testWithNoSavedBaselineTheRestoredRenameIsNotHeldBackAndCanReplaceANewerName_thisIsNotASafetyGuarantee() {
        var sync = LaneTitleSync(acknowledged: nil, pending: "Mine", baseline: nil)
        XCTAssertFalse(sync.isWeighingSessionTitle, "nothing waits for a title: it is typed as soon as the row can take it, as on main")
        // A different title read now does not stop it either: with no baseline the title is not
        // known to have changed after the rename.
        XCTAssertNil(sync.observe(title: "Newer name set elsewhere", rowName: "Mine", now: Date(timeIntervalSince1970: 7_000_000)))
        XCTAssertNil(sync.observe(title: "Newer name set elsewhere", rowName: "Mine", now: Date(timeIntervalSince1970: 7_000_000)))
        XCTAssertTrue(sync.hasPending, "so it is still queued, and typing it replaces that title")
    }
}
