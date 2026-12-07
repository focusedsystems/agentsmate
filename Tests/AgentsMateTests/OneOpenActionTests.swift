import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// One lifecycle for every Claude row, whatever started it: open attaches a running session or continues a stopped one in the
/// background by its exact id; `/exit` closes the row (or puts a fixed one away); close never leaves an error bar; a row's
/// state follows the agent's own list. Wrapper rows come first, then background, bound and found rows. Stand-ins only: no real
/// session is started, stopped or attached.
@MainActor
final class OneOpenActionTests: XCTestCase {
    private var folder: URL!
    private var launches: [String] = []
    private let full = "11111111-2222-4333-8444-555555555555"

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("one-open-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder!
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    }

    private var cache: URL { folder.appendingPathComponent("agents.json") }

    private func writeList(_ entries: [[String: Any]]) throws {
        try JSONSerialization.data(withJSONObject: entries).write(to: cache)
    }

    private func listed(_ id: String) -> [String: Any] {
        ["id": id, "kind": "background", "state": "working", "pid": 4242, "name": "docs", "cwd": "/w/docs", "sessionId": full]
    }

    /// `claude agents --json --all` as the agent prints it for a session that is over, and for one with a worker.
    private func allList(_ id: String, running: Bool) -> Data {
        let entry: [String: Any] = running
            ? ["id": id, "kind": "background", "state": "working", "pid": 4242, "sessionId": full]
            : ["id": id, "kind": "background", "state": "done", "sessionId": full]
        return (try? JSONSerialization.data(withJSONObject: [entry])) ?? Data()
    }

    /// A wrapper row's backend: a tmux lane running a wrapper that execs `claude attach`.
    private func wrapper() -> CommandLaneBackend {
        CommandLaneBackend.tmuxLane(id: "wrap", displayName: "Claude Remote", command: "claude-remote", statusAgent: "claude",
                                    tmuxSessions: TmuxLaneSessions(sessionName: TmuxLaneSessions.folderSessionName()))
    }

    private func makeStore(configuration: AgentLaneStore.Configuration? = nil, list: Data? = nil) -> AgentLaneStore {
        var claude = ClaudeBackgroundLaneBackend(id: "bg", claude: "/usr/bin/true")
        claude.agentsListCache = cache
        claude.startedIDDirectory = folder.appendingPathComponent("started", isDirectory: true)
        let jobs = folder.appendingPathComponent("jobs/aaaa1111", isDirectory: true)
        try? FileManager.default.createDirectory(at: jobs, withIntermediateDirectories: true)
        try? "{\"daemonShort\":\"aaaa1111\",\"resumeSessionId\":\"\(full)\"}".write(to: jobs.appendingPathComponent("state.json"), atomically: true, encoding: .utf8)
        claude.jobsFolder = folder.appendingPathComponent("jobs", isDirectory: true)
        let config = configuration ?? AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil)
        let store = AgentLaneStore(configuration: config, backends: [claude, wrapper()], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-one-open-\(UUID().uuidString)")!)
        store.sessionStartProbeForTests = { [unowned self] _, launch in
            self.launches.append(launch?.arguments.joined(separator: " ") ?? "<backend's own>")
        }
        store.claudeListForTests = { _ in list }
        return store
    }

    /// A background-backend row.
    private func addRow(_ store: AgentLaneStore, id: String = "row", short: String? = "aaaa1111", closable: Bool = true) {
        var lane = AgentLane(id: id, title: "Docs", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg", isClosable: closable)
        lane.agentSessionID = short
        lane.agentConversationID = full
        store.add(lane, open: false)
    }

    /// A wrapper row: it records no id, and its terminal's own process told the store which session it attached.
    @discardableResult
    private func addWrapperRow(_ store: AgentLaneStore, id: String = "wrow", attached: String? = "aaaa1111", closable: Bool = true) -> AgentLaneSession? {
        let lane = AgentLane(id: id, title: "Docs", directory: URL(fileURLWithPath: "/w/docs"), backendID: "wrap", isClosable: closable)
        store.add(lane, open: false)
        store.sessions[id]?.attachedClaudeID = attached
        return store.sessions[id]
    }

    private func waitForLaunches(_ count: Int = 1) async {
        for _ in 0..<250 where launches.count < count { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func assertResumed(_ line: String?, file: StaticString = #filePath, line number: UInt = #line) {
        let text = line ?? ""
        XCTAssertTrue(text.contains("--bg '--resume' '\(full)'"), text, file: file, line: number)
        XCTAssertFalse(text.contains("exec claude --resume"), "a resume that dies with its pane is not one", file: file, line: number)
        XCTAssertTrue(text.contains("attach"), "the resumed session is attached by the id it printed", file: file, line: number)
    }

    // MARK: Wrapper rows: one open action

    func testAWrapperRowWhoseSessionIsStoppedContinuesItInTheBackgroundOnOpen() async throws {
        let store = makeStore(list: allList("aaaa1111", running: false))
        addWrapperRow(store)
        XCTAssertTrue(store.canResumeBackground("wrow"), "Resume is offered on a wrapper row")
        store.openAction("wrow")
        await waitForLaunches()
        XCTAssertEqual(launches.count, 1)
        assertResumed(launches.first)
    }

    func testAWrapperRowWhoseSessionRunsIsAttachedNotResumed() async throws {
        let store = makeStore(list: allList("aaaa1111", running: true))
        addWrapperRow(store)
        store.openAction("wrow")
        await waitForLaunches()
        XCTAssertEqual(launches, ["<backend's own>"])
    }

    func testReattachOnAWrapperRowIsTheSameAction() async throws {
        let store = makeStore(list: allList("aaaa1111", running: false))
        addWrapperRow(store)
        store.reattach("wrow", origin: .person)
        await waitForLaunches()
        assertResumed(launches.first)
    }

    func testAnAutomaticReattachNeverResumesAWrapperRow() async throws {
        let store = makeStore(list: allList("aaaa1111", running: false))
        addWrapperRow(store)
        store.reattach("wrow", origin: .system)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(launches.contains { $0.contains("--resume") }, "only the person's command wakes a stopped session")
    }

    func testAWrapperRowWhoseListCannotBeReadAttachesUnlessTheSharedListSaysStopped() async throws {
        let store = makeStore(list: nil)
        addWrapperRow(store)
        store.openAction("wrow")
        await waitForLaunches()
        XCTAssertEqual(launches, ["<backend's own>"], "an unreadable list is not proof")
        launches = []
        try writeList([listed("cccc3333")])
        let stopped = makeStore(list: nil)
        addWrapperRow(stopped)
        stopped.openAction("wrow")
        await waitForLaunches()
        assertResumed(launches.first)
    }

    func testAWrapperRowThatNeverAttachedHasNoIDAndIsNeverResumedByNameOrFolder() async throws {
        let store = makeStore(list: allList("aaaa1111", running: false))
        addWrapperRow(store, attached: nil)
        XCTAssertFalse(store.canResumeBackground("wrow"))
        store.openAction("wrow")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(launches.contains { $0.contains("--resume") })
    }

    func testAnEndedWrapperPaneResumesOnReattachInsteadOfStayingDead() async throws {
        let store = makeStore(list: allList("aaaa1111", running: false))
        let session = try XCTUnwrap(addWrapperRow(store))
        session.claudeEndedID = "aaaa1111"
        session.endedSession = .stillRunning
        store.reattach("wrow", origin: .person)
        await waitForLaunches()
        assertResumed(launches.first)
        XCTAssertNil(session.endedSession, "the guarded start the person chose is allowed, and the row is live again")
    }

    func testAnEndedWrapperPaneWhoseSessionRunsIsAttachedByTheExactID() async throws {
        let store = makeStore(list: allList("aaaa1111", running: true))
        let session = try XCTUnwrap(addWrapperRow(store))
        session.claudeEndedID = "aaaa1111"
        session.endedSession = .stillRunning
        store.reattach("wrow", origin: .person)
        await waitForLaunches()
        XCTAssertTrue(launches.first?.contains("attach 'aaaa1111'") == true, launches.first ?? "")
        XCTAssertFalse(launches.first?.contains("--resume") == true)
    }

    // MARK: Background, bound and found rows

    func testABackgroundRowContinuesAStoppedSessionOnReattachOrOpen() async throws {
        for act in [{ (store: AgentLaneStore) in store.reattach("row", origin: .person) }, { $0.openAction("row") }] {
            launches = []
            let store = makeStore(list: allList("aaaa1111", running: false))
            addRow(store)
            act(store)
            await waitForLaunches()
            assertResumed(launches.first)
        }
    }

    func testABackgroundRowWithARunningSessionAttachesIt() async throws {
        let store = makeStore(list: allList("aaaa1111", running: true))
        addRow(store)
        store.reattach("row", origin: .person)
        await waitForLaunches()
        XCTAssertEqual(launches, ["<backend's own>"])
    }

    func testAFixedRowOfTheAppResumesToo() async throws {
        let store = makeStore(list: allList("aaaa1111", running: false))
        addRow(store, closable: false)
        store.openAction("row")
        await waitForLaunches()
        assertResumed(launches.first)
    }

    func testARowWithoutAnIDIsNeverResumedByNameOrFolder() async throws {
        let store = makeStore(list: allList("aaaa1111", running: false))
        addRow(store, short: nil)
        XCTAssertFalse(store.canResumeBackground("row"))
        store.openAction("row")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(launches.contains { $0.contains("--resume") })
    }

    func testTheOpenPlanFollowsTheAgentThenTheCache() {
        XCTAssertEqual(AgentLaneStore.openPlan(verdict: .ended, cached: .live), .resume, "the agent's own list wins over a stale cache")
        XCTAssertEqual(AgentLaneStore.openPlan(verdict: .running, cached: .stopped), .attach)
        XCTAssertEqual(AgentLaneStore.openPlan(verdict: .unconfirmed, cached: .stopped), .resume)
        XCTAssertEqual(AgentLaneStore.openPlan(verdict: .unconfirmed, cached: .live), .attach)
        XCTAssertEqual(AgentLaneStore.openPlan(verdict: .unconfirmed, cached: .unknown), .attach)
    }

    func testAResumeRecordsTheNewIDOnTheRow() throws {
        let store = makeStore()
        addRow(store)
        let backend = try XCTUnwrap(store.backends["bg"] as? ClaudeBackgroundLaneBackend)
        let lane = try XCTUnwrap(store.lanes.first)
        try FileManager.default.createDirectory(at: backend.startedIDDirectory, withIntermediateDirectories: true)
        try "eeee5555\n".write(to: backend.startedIDFile(for: lane), atomically: true, encoding: .utf8)
        store.recordBackgroundSessionIDs([])
        XCTAssertEqual(store.lanes.first?.agentSessionID, "eeee5555", "the row follows its session to its new id")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backend.startedIDFile(for: lane).path), "the record is consumed")
    }

    func testTheStoppedPaneNoLongerSendsThePersonToAnotherCommand() {
        let line = ClaudeBackgroundLaneBackend.stoppedLine(name: "Docs", id: "aaaa1111")
        XCTAssertFalse(line.contains("Choose Resume"))
        XCTAssertTrue(line.contains("Reattach"))
    }

    func testNoMenuListsResumeAndResumeHereOnlyForARunningSession() {
        var state = LaneMenuState()
        state.canResume = false
        XCTAssertFalse(LaneMenuPlan.commands(state).contains(.resume))
        XCTAssertFalse(LaneMenuPlan.commands(state).contains(.resumeHere))
        state.canResume = true
        XCTAssertFalse(LaneMenuPlan.commands(state).contains(.resume))
        XCTAssertTrue(LaneMenuPlan.commands(state).contains(.resumeHere))
        state.isDetached = true
        XCTAssertFalse(LaneMenuPlan.commands(state).contains(.resume))
    }

    func testTheMenuCommandsReattachAndOpenAreEnabledForAStoppedRowThatWasNeverOpened() async throws {
        let store = makeStore(list: allList("aaaa1111", running: false))
        addWrapperRow(store)
        let session = try XCTUnwrap(store.sessions["wrow"])
        XCTAssertFalse(session.isStarted)
        XCTAssertTrue(store.isEnabled(.reattach, for: session))
        XCTAssertTrue(store.isEnabled(.open, for: session))
        store.perform(.open, on: session, openWindow: nil)
        await waitForLaunches()
        XCTAssertTrue(launches.first?.contains("--resume") ?? false)
    }

    func testStopOnAWrapperRowIsOfferedOnlyForTheExactSessionItsProcessAttached() throws {
        let store = makeStore()
        let session = try XCTUnwrap(addWrapperRow(store))
        XCTAssertEqual(store.exactStopID(session), "aaaa1111")
        XCTAssertTrue(store.canStop("wrow"))
        session.attachedClaudeID = nil
        XCTAssertNil(store.exactStopID(session), "never by name or folder")
        var remote = AgentLane(id: "far", title: "Far", directory: URL(fileURLWithPath: "/w/far"), backendID: "wrap", isClosable: true)
        remote.host = "other-mac"
        store.add(remote, open: false)
        store.sessions["far"]?.attachedClaudeID = "bbbb2222"
        XCTAssertNil(store.sessions["far"].flatMap { store.exactStopID($0) }, "another Mac's session is not stopped from here")
    }

    func testAWrapperRowSavesTheIDItsPaneAttachedAndStopEndsThatExactIDWithNoPaneOpen() throws {
        let store = makeStore()
        let session = try XCTUnwrap(addWrapperRow(store))
        XCTAssertNil(store.lanes.first { $0.id == "wrow" }?.agentSessionID)
        store.recordBackgroundSessionIDs([])
        XCTAssertEqual(store.lanes.first { $0.id == "wrow" }?.agentSessionID, "aaaa1111", "the id the pane's process attached is saved on the row")
        session.attachedClaudeID = nil
        XCTAssertEqual(store.claudeRowID(session), "aaaa1111", "it outlives the pane")
        XCTAssertEqual(store.exactStopID(session), "aaaa1111")
        XCTAssertTrue(store.canStop("wrow"))
    }

    func testARowNeverTakesAnIDAnotherRowHoldsOrOneItsPaneDidNotAttach() throws {
        let store = makeStore()
        addRow(store, id: "other", short: "aaaa1111")
        addWrapperRow(store)
        store.recordBackgroundSessionIDs([])
        XCTAssertNil(store.lanes.first { $0.id == "wrow" }?.agentSessionID, "one session per row")
        let second = makeStore()
        addWrapperRow(second, attached: nil)
        second.recordBackgroundSessionIDs([LaneStatus(agent: "claude", state: .running, lane: "docs", directory: "/w/docs", sessionID: "11111111-2222-4333-8444-555555555555", message: "background session", event: ClaudeAgentsList.event, agentID: "cccc3333")])
        XCTAssertNil(second.lanes.first?.agentSessionID, "never bound by name or folder")
    }

    func testAWrapperRowWithNoIDAndNoTmuxSessionStopsNothingAndReportsNothing() throws {
        let store = makeStore()
        let session = try XCTUnwrap(addWrapperRow(store, attached: nil))
        XCTAssertNil(store.exactStopID(session))
        XCTAssertTrue(store.hasNothingToStop(session))
        XCTAssertFalse(store.canStop("wrow"))
        store.stop("wrow")
        XCTAssertTrue(store.sessions["wrow"] === session, "nothing was detached or changed")
    }

    // MARK: /exit, session end and close

    func testExitClosesAWrapperRowAndHidesTheSessionThatKeepsRunning() throws {
        let store = makeStore()
        let session = try XCTUnwrap(addWrapperRow(store))
        session.leftClaudeSession = true
        XCTAssertTrue(store.closeAfterLeavingClaude(session))
        XCTAssertNil(store.lanes.first { $0.id == "wrow" })
        XCTAssertNil(store.sessions["wrow"])
        XCTAssertTrue(store.hiddenSessions.contains(AgentLaneStore.hiddenID(host: nil, id: "aaaa1111")),
                      "the session keeps running and must not come back as a found row")
    }

    func testExitClosesABackgroundRowAndHidesItsSession() throws {
        let store = makeStore()
        addRow(store)
        let session = try XCTUnwrap(store.sessions["row"])
        session.leftClaudeSession = true
        XCTAssertTrue(store.closeAfterLeavingClaude(session))
        XCTAssertNil(store.lanes.first { $0.id == "row" })
        XCTAssertTrue(store.hiddenSessions.contains(AgentLaneStore.hiddenID(host: nil, id: "aaaa1111")))
    }

    func testExitPutsAFixedRowAwayWithoutAnErrorBar() throws {
        let store = makeStore()
        let session = try XCTUnwrap(addWrapperRow(store, closable: false))
        session.leftClaudeSession = true
        XCTAssertTrue(store.closeAfterLeavingClaude(session))
        let fresh = try XCTUnwrap(store.sessions["wrow"], "the row stays")
        XCTAssertFalse(fresh === session)
        XCTAssertFalse(fresh.isStarted)
        XCTAssertFalse(fresh.hasExited, "nothing says an error happened")
        XCTAssertNil(fresh.endedSession)
    }

    func testClosingAFixedRowPutsItAwayAndCommandWNeverFallsToTheWindow() throws {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil)
        config.shortcuts = .all
        let store = makeStore(configuration: config)
        let session = try XCTUnwrap(addWrapperRow(store, closable: false))
        XCTAssertTrue(store.handle(.closeLane, from: "wrow"), "the key is the lane's, so the window stays")
        let fresh = try XCTUnwrap(store.sessions["wrow"])
        XCTAssertFalse(fresh === session)
        XCTAssertFalse(fresh.hasExited)
        XCTAssertNotNil(store.lanes.first { $0.id == "wrow" })
    }

    func testClosingAWrapperRowHidesTheSessionItsProcessAttached() throws {
        let store = makeStore()
        addWrapperRow(store)
        store.close("wrow", origin: .person)
        XCTAssertNil(store.lanes.first { $0.id == "wrow" })
        XCTAssertTrue(store.hiddenSessions.contains(AgentLaneStore.hiddenID(host: nil, id: "aaaa1111")))
    }

    func testARowThatBoundItsSessionOnlyByTheIDItsStartPrintedIsHiddenToo() throws {
        try writeList([listed("dddd4444")])
        let store = makeStore()
        addRow(store, short: nil)
        let backend = try XCTUnwrap(store.backends["bg"] as? ClaudeBackgroundLaneBackend)
        let lane = try XCTUnwrap(store.lanes.first)
        try FileManager.default.createDirectory(at: backend.startedIDDirectory, withIntermediateDirectories: true)
        try "dddd4444\n".write(to: backend.startedIDFile(for: lane), atomically: true, encoding: .utf8)
        store.close("row", origin: .person)
        XCTAssertTrue(store.hiddenSessions.contains(AgentLaneStore.hiddenID(host: nil, id: "dddd4444")))
    }

    func testAnEndedSessionClosesAWrapperRowAfterOneCheckOfTheAgentsList() async throws {
        let store = makeStore(list: allList("aaaa1111", running: false))
        let session = try XCTUnwrap(addWrapperRow(store))
        session.processTerminated(source: session.view, exitCode: 0)
        for _ in 0..<250 where store.lanes.contains(where: { $0.id == "wrow" }) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(store.lanes.first { $0.id == "wrow" })
    }

    func testAPaneThatEndedOnItsOwnIsNotTakenForALeave() throws {
        let store = makeStore()
        addRow(store)
        let session = try XCTUnwrap(store.sessions["row"])
        XCTAssertFalse(store.closeAfterLeavingClaude(session))
        XCTAssertNotNil(store.lanes.first { $0.id == "row" })
    }

    func testAnAppThatDoesNotCloseClaudeRowsKeepsTheRow() throws {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil)
        config.closesClaudeLaneWhenSessionEnds = false
        let store = makeStore(configuration: config)
        addRow(store)
        let session = try XCTUnwrap(store.sessions["row"])
        session.leftClaudeSession = true
        XCTAssertFalse(store.closeAfterLeavingClaude(session))
        XCTAssertNotNil(store.lanes.first { $0.id == "row" })
    }

    // MARK: State from the agent's own list

    func testAHookRecordOlderThanTheListIsEndedWhenTheListNoLongerShowsTheSession() throws {
        let store = makeStore()
        addWrapperRow(store)
        let lane = try XCTUnwrap(store.lanes.first)
        let backend = try XCTUnwrap(store.backends["wrap"])
        let now = Date()
        let hook = LaneStatus(agent: "claude", state: .running, sessionID: full, event: "PreToolUse", updatedAt: now.addingTimeInterval(-60))
        let list = ClaudeBackgroundLaneBackend.ListedLive(ids: ["bbbb2222"], readAt: now)
        XCTAssertEqual(AgentLaneStore.endedIfUnlisted(hook, lane: lane, backend: backend, list: list, short: "aaaa1111")?.state, .ended)
        let listedToo = ClaudeBackgroundLaneBackend.ListedLive(ids: ["aaaa1111"], readAt: now)
        XCTAssertEqual(AgentLaneStore.endedIfUnlisted(hook, lane: lane, backend: backend, list: listedToo, short: "aaaa1111")?.state, .running)
        var newer = hook
        newer.updatedAt = now.addingTimeInterval(5)
        XCTAssertEqual(AgentLaneStore.endedIfUnlisted(newer, lane: lane, backend: backend, list: list, short: "aaaa1111")?.state, .running,
                       "a hook that fired after the list was read stands")
        XCTAssertEqual(AgentLaneStore.endedIfUnlisted(hook, lane: lane, backend: backend, list: nil, short: "aaaa1111")?.state, .running,
                       "an unreadable list proves nothing")
    }

    func testTheListedLiveIDsComeFromTheSharedListAndAnUnreadableOneIsNil() throws {
        let store = makeStore()
        let backend = try XCTUnwrap(store.backends["bg"] as? ClaudeBackgroundLaneBackend)
        XCTAssertNil(backend.listedLive())
        try writeList([listed("aaaa1111")])
        XCTAssertEqual(backend.listedLive()?.ids, ["aaaa1111"])
    }

    func testARowFollowsItsSessionToItsNewConversationByTheExactID() throws {
        let store = makeStore()
        let session = try XCTUnwrap(addWrapperRow(store))
        let newer = "99999999-8888-4777-8666-555555555555"
        let polled = LaneStatus(agent: "claude", state: .running, lane: "docs", sessionID: newer, event: ClaudeAgentsList.event, agentID: "aaaa1111")
        XCTAssertEqual(store.statusMatch(for: session, records: [polled]), .firstOf([.session(newer), .lane("docs")]))
        XCTAssertNotNil(LaneStatusMatch.session("aaaa1111").find(in: [polled]), "a short id also finds its own record, not only a prefix")
        var other = polled
        other.agentID = "bbbb2222"
        XCTAssertNil(LaneStatusMatch.session("aaaa1111").find(in: [other]))
    }
}

/// The sessions screen that Claude Code 2.1.337 runs in the attach's own process, through exec.
final class ClaudeAttachExecInPlaceTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("exec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    /// A script that stands for `claude`, waiting 30 seconds whatever it is asked.
    private func fakeClaude() throws -> URL {
        let script = folder.appendingPathComponent("claude")
        try "#!/bin/sh\nsleep 30\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    /// A terminal that, after a moment, becomes `claude <word>` through exec, as `claude attach` does on detaching.
    private func terminal(becoming word: String) throws -> Process {
        let script = try fakeClaude()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 0.4; exec /bin/sh \"$0\" \(word)", script.path]
        try process.run()
        addTeardownBlock { if process.isRunning { process.terminate() } }
        return process
    }

    func testTheSessionsScreenRunInThePanesOwnProcessIsEndedAndReported() throws {
        let process = try terminal(becoming: "agents")
        let told = expectation(description: "told")
        let box = Box()
        let watcher = ClaudeAttachWatcher(pid: process.processIdentifier) { pid in
            box.pids.append(pid)
            told.fulfill()
        }
        defer { watcher.stop() }
        wait(for: [told], timeout: 5)
        let end = Date().addingTimeInterval(5)
        while process.isRunning, Date() < end { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertFalse(process.isRunning, "the pane's own process, now the sessions screen, was ended")
        XCTAssertEqual(box.pids.first, process.processIdentifier)
    }

    func testAnAttachThatStaysAnAttachIsLeftAlone() throws {
        let process = try terminal(becoming: "attach")
        let watcher = ClaudeAttachWatcher(pid: process.processIdentifier) { _ in XCTFail("an attach is not the sessions screen") }
        defer { watcher.stop() }
        Thread.sleep(forTimeInterval: 3)
        XCTAssertTrue(process.isRunning)
        process.terminate()
    }

    /// A wrapper, as the lane wrappers are: the pane's shell starts a script, which starts `claude attach <id>` below it, and
    /// that process becomes the sessions screen when its session detaches.
    func testAWrapperPanesDescendantThatBecomesTheSessionsScreenIsEndedAndThePaneWithIt() throws {
        let script = folder.appendingPathComponent("claude")
        try "#!/bin/sh\nif [ \"$1\" = attach ]; then sleep 0.8; exec /bin/sh \"$0\" agents; fi\nsleep 30\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "/bin/sh -c '/bin/sh \"$0\" attach aaaa1111; sleep 30' \"$0\"; sleep 30", script.path]
        try process.run()
        addTeardownBlock { if process.isRunning { process.terminate() } }
        let told = expectation(description: "told")
        let box = Box()
        let watcher = ClaudeAttachWatcher(pid: process.processIdentifier, ended: { _ in told.fulfill() }, attached: { box.ids.append($0) })
        defer { watcher.stop() }
        wait(for: [told], timeout: 8)
        XCTAssertEqual(box.ids, ["aaaa1111"], "the pane learns the exact session from the process itself")
        let end = Date().addingTimeInterval(8)
        while process.isRunning, Date() < end { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertFalse(process.isRunning, "the pane ends with the session screen, not an error bar's worth of nothing")
    }

    func testTheAttachedIDIsReadOnlyFromAClaudeAttachCommandLine() {
        XCTAssertEqual(ClaudeAttachWatcher.attachedID(["/Users/x/.local/bin/claude", "attach", "4745336a"]), "4745336a")
        XCTAssertEqual(ClaudeAttachWatcher.attachedID(["claude", "attach", "4745336a", "extra"]), "4745336a")
        XCTAssertNil(ClaudeAttachWatcher.attachedID(["ssh", "-t", "host", "claude", "attach", "4745336a"]), "another Mac's attach is not here")
        XCTAssertNil(ClaudeAttachWatcher.attachedID(["claude", "agents"]))
        XCTAssertNil(ClaudeAttachWatcher.attachedID(["tmux", "attach", "claude-docs"]), "a tmux attach is not a Claude one")
        XCTAssertNil(ClaudeAttachWatcher.attachedID(["claude", "attach", "--help"]))
    }

    final class Box: @unchecked Sendable { var pids: [pid_t] = []; var ids: [String] = [] }
}
