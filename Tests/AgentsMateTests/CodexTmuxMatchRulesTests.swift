import XCTest
import AgentsMateStatus
@testable import AgentsMate

private let a1 = "11111111-1111-4111-8111-111111111111"
private let a2 = "22222222-2222-4222-8222-222222222222"

private func held(_ thread: String, session: String, pane: Int32) -> CodexHostSnapshot {
    var snap = CodexHostSnapshot()
    snap.panes = [CodexTmuxPane(session: session, pid: pane, command: "codex")]
    snap.processes[pane] = CodexHostProcess(pid: pane, parent: 1, tty: "ttys001", started: "s", command: "-zsh")
    snap.processes[pane + 1] = CodexHostProcess(pid: pane + 1, parent: pane, tty: "ttys001", started: "s", command: "/bin/codex")
    snap.holders[thread] = [pane + 1]
    return snap
}

final class RulesBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _snapshot: CodexHostSnapshot?
    private var _programs: [String] = []
    var snapshot: CodexHostSnapshot? {
        get { lock.withLock { _snapshot } }
        set { lock.withLock { _snapshot = newValue } }
    }
    var programs: [String] { lock.withLock { _programs } }
    func ask(_ program: String) -> CodexHostSnapshot? { lock.withLock { _programs.append(program); return _snapshot } }
}

/// How a row's Codex match behaves over time, for names a person may have chosen, and when it asks at all.
@MainActor
final class CodexTmuxMatchRulesTests: XCTestCase {
    private let box = RulesBox()
    private var home: URL!
    private let t0 = Date(timeIntervalSince1970: 5_000_000)
    private var prefix = ""
    private var suite = UserDefaults.standard

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("codex-rules-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: home) }

    private func writeIndex(_ names: [(String, String)]) throws {
        let text = names.map { #"{"id":"\#($0.0)","thread_name":"\#($0.1)","updated_at":"x"}"# }.joined(separator: "\n") + "\n"
        try text.write(to: home.appendingPathComponent("session_index.jsonl"), atomically: true, encoding: .utf8)
    }

    /// One row per `(id, session, tmux program)`, each program on a backend of its own.
    private func store(_ rows: [(String, String, String)] = [("a", "cx-one", "tmux")]) -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "codexrules.\(UUID().uuidString)."
        prefix = config.defaultsPrefix
        var backends: [CommandLaneBackend] = []
        for program in Set(rows.map(\.2)).sorted() {
            backends.append(CommandLaneBackend.tmuxLane(
                id: "codex-\(program)", displayName: "Codex", command: "codex-remote", statusAgent: "codex",
                tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-"), tmux: program)))
        }
        suite = UserDefaults(suiteName: "agentsmate-codexrules-\(UUID().uuidString)")!
        let store = AgentLaneStore(configuration: config, backends: backends, statusFeed: nil, defaults: suite)
        store.bringSession.startsTerminals = false
        for (id, session, program) in rows {
            var lane = AgentLane(id: id, title: session, directory: URL(fileURLWithPath: "/w/\(id)"), backendID: "codex-\(program)", isClosable: true)
            lane.sessionName = session
            store.add(lane, focus: false, open: false, origin: .system)
        }
        store.transcripts.environment = ["CODEX_HOME": home.path]
        let box = self.box
        store.codexHolderReader = { box.ask($0) }
        return store
    }

    private func pump(_ store: AgentLaneStore, times: Int = 4) async {
        for _ in 0..<times {
            store.refreshTranscripts()
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
    }

    func testTheFirstTitleFoundDoesNotReplaceANameThatMayHaveBeenChosen() async throws {
        try writeIndex([(a1, "Codex's own name")])
        box.snapshot = held(a1, session: "cx-one", pane: 100)
        let store = store()
        store.setName("a", to: "Chosen by hand")
        await pump(store)
        XCTAssertEqual(store.sessions["a"]?.sessionTitle, "Codex's own name", "it is still shown under the row")
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Chosen by hand")
        try writeIndex([(a1, "Codex's own name"), (a1, "Changed in Codex later")])
        await pump(store)
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Changed in Codex later", "a later real Codex name is taken")
    }

    func testARowWithNoNameOfItsOwnTakesTheFirstTitle() async throws {
        try writeIndex([(a1, "Codex's own name")])
        box.snapshot = held(a1, session: "cx-one", pane: 100)
        let store = store()
        await pump(store)
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Codex's own name")
    }

    func testAFailedLookDoesNotKeepAnOldMatchForever() async throws {
        try writeIndex([(a1, "Name")])
        box.snapshot = held(a1, session: "cx-one", pane: 100)
        let store = store()
        store.startCodexThreadBinding(now: t0)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(store.codexBindings["a"]?.thread, a1)
        box.snapshot = nil
        store.startCodexThreadBinding(now: t0.addingTimeInterval(10_000))
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(store.codexBindings["a"], "a match not confirmed for that long is not used")
    }

    func testDifferentTmuxProgramsAreNeverCombinedInOneLook() async throws {
        try writeIndex([(a1, "One"), (a2, "Two")])
        box.snapshot = held(a1, session: "cx-one", pane: 100)
        let store = store([("a", "cx-one", "tmux-first"), ("b", "cx-two", "tmux-second")])
        await pump(store, times: 3)
        XCTAssertEqual(box.programs, [], "rows on more than one tmux program are not matched at all")
        XCTAssertNil(store.sessions["a"]?.sessionTitle)
        XCTAssertNil(store.sessions["b"]?.sessionTitle)
    }

    func testARowThatHasItsOwnThreadIdStartsNoLook() async throws {
        try writeIndex([(a1, "Name")])
        box.snapshot = held(a1, session: "cx-one", pane: 100)
        let store = store()
        store.sessions["a"]?.update(record: LaneStatus(agent: "codex", state: .waitingForInput, lane: "cx-one",
                                                       sessionID: a2, event: "agent-turn-complete"))
        await pump(store, times: 3)
        XCTAssertEqual(box.programs, [])
    }

    // MARK: Chosen names

    func testTheFirstTitleIsSettledAfterTwoReadsAndSavedSoItCannotReplaceTheNameLater() async throws {
        try writeIndex([(a1, "Codex's own name")])
        box.snapshot = held(a1, session: "cx-one", pane: 100)
        let store = store()
        store.setName("a", to: "Chosen by hand")
        await pump(store, times: 5)
        XCTAssertEqual(store.sessions["a"]?.titleSync.acknowledged, "Codex's own name")
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Chosen by hand")
        let saved = (suite.dictionary(forKey: AgentsModeKeys(prefix: prefix).titleSync) as? [String: String])?["a"]
        XCTAssertEqual(saved, "Codex's own name", "settled and saved, so a restart cannot take it")
    }

    func testAMatchToAnotherThreadStopsTheOldOneAtOnceAndIgnoresItsUnfinishedRead() async throws {
        try writeIndex([(a1, "Old thread"), (a2, "New thread")])
        let store = store()
        store.setName("a", to: "Chosen")
        let ask = try XCTUnwrap(store.codexTmuxRows()["a"]).ask
        store.finishCodexThreadBinding(asked: ["a": ask], snapshot: held(a1, session: "cx-one", pane: 100), now: t0)
        let old = try XCTUnwrap(store.codexBindings["a"])
        store.finishCodexThreadBinding(asked: ["a": ask], snapshot: held(a2, session: "cx-one", pane: 100), now: t0.addingTimeInterval(1))
        XCTAssertEqual(store.codexBindings["a"]?.thread, a2)
        store.adoptBoundTitle("a", binding: old, title: "Old thread", now: t0.addingTimeInterval(2))
        XCTAssertNil(store.sessions["a"]?.sessionTitle, "a read for the old match is not used")
        XCTAssertNil(store.sessions["a"]?.titleSync.acknowledged)
    }

    // MARK: Old matches

    func testAMatchOlderThanItsLimitGivesNoTitleAndAFailedLookConfirmsNothing() async throws {
        try writeIndex([(a1, "Name")])
        let store = store()
        let ask = try XCTUnwrap(store.codexTmuxRows()["a"]).ask
        store.finishCodexThreadBinding(asked: ["a": ask], snapshot: held(a1, session: "cx-one", pane: 100), now: t0)
        let binding = try XCTUnwrap(store.codexBindings["a"])
        store.finishCodexThreadBinding(asked: ["a": ask], snapshot: nil, now: t0.addingTimeInterval(150))
        XCTAssertEqual(store.codexBindings["a"]?.confirmedAt, t0, "a failed look does not make a match newer")
        store.adoptBoundTitle("a", binding: binding, title: "Name", now: t0.addingTimeInterval(AgentLaneStore.codexBindingMaxAge + 1))
        XCTAssertNil(store.sessions["a"]?.sessionTitle, "too old, so no title is taken")
        store.adoptBoundTitle("a", binding: binding, title: "Name", now: t0.addingTimeInterval(AgentLaneStore.codexBindingMaxAge - 1))
        XCTAssertEqual(store.sessions["a"]?.sessionTitle, "Name")
    }

    func testAGoodLookThatFindsNothingRemovesTheMatchAndKeepsTheShownName() async throws {
        try writeIndex([(a1, "Name")])
        let store = store()
        let ask = try XCTUnwrap(store.codexTmuxRows()["a"]).ask
        store.finishCodexThreadBinding(asked: ["a": ask], snapshot: held(a1, session: "cx-one", pane: 100), now: t0)
        store.adoptBoundTitle("a", binding: try XCTUnwrap(store.codexBindings["a"]), title: "Name", now: t0)
        store.finishCodexThreadBinding(asked: ["a": ask], snapshot: CodexHostSnapshot(), now: t0.addingTimeInterval(60))
        XCTAssertNil(store.codexBindings["a"])
        XCTAssertEqual(store.sessions["a"]?.sessionTitle, "Name", "what is already shown stays")
    }

    func testAnAnswerForARowThatChangedAndChangedBackIsIgnored() async throws {
        let store = store()
        let ask = try XCTUnwrap(store.codexTmuxRows()["a"]).ask
        var lane = try XCTUnwrap(store.sessions["a"]?.lane)
        lane.sessionName = "cx-two"
        store.sessions["a"]?.update(lane: lane)
        lane.sessionName = "cx-one"
        store.sessions["a"]?.update(lane: lane)
        store.finishCodexThreadBinding(asked: ["a": ask], snapshot: held(a1, session: "cx-one", pane: 100), now: t0)
        XCTAssertNil(store.codexBindings["a"])
    }

    func testMatchedRowsAreLookedAtLessOftenThanOthersButWithinTheLimit() async throws {
        XCTAssertGreaterThan(AgentLaneStore.codexMatchedInterval, AgentLaneStore.codexUnmatchedInterval)
        XCTAssertLessThan(AgentLaneStore.codexMatchedInterval + CodexHolders.lightTimeout, AgentLaneStore.codexBindingMaxAge)
        XCTAssertGreaterThan(AgentLaneStore.codexMatchedInterval * 2, AgentLaneStore.codexBindingMaxAge, "one failed look expires a match")
        try writeIndex([(a1, "Name")])
        box.snapshot = held(a1, session: "cx-one", pane: 100)
        let store = store()
        store.startCodexThreadBinding(now: t0)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNotNil(store.codexBindings["a"])
        for seconds in [30.0, 100.0] { store.startCodexThreadBinding(now: t0.addingTimeInterval(seconds)) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(box.programs.count, 1, "matched: not before two minutes")
        store.startCodexThreadBinding(now: t0.addingTimeInterval(121))
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(box.programs.count, 2)
    }

    // MARK: Which rows may match

    func testAThreadAnotherRowsOwnStatusNamesIsNotTakenByThisRow() async throws {
        try writeIndex([(a1, "Name")])
        let store = store([("a", "cx-one", "tmux"), ("b", "cx-two", "tmux")])
        store.sessions["b"]?.update(record: LaneStatus(agent: "codex", state: .waitingForInput, lane: "cx-two",
                                                       sessionID: a1, event: "agent-turn-complete"))
        let ask = try XCTUnwrap(store.codexTmuxRows()["a"]).ask
        XCTAssertNil(store.codexTmuxRows()["b"], "a row with its own id is not asked about")
        store.finishCodexThreadBinding(asked: ["a": ask], snapshot: held(a1, session: "cx-one", pane: 100), now: t0)
        XCTAssertNil(store.codexBindings["a"])
    }

    func testARowOfAnotherAgentOnTheSameTmuxNameBlocksTheMatch() async throws {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "codexrules2.\(UUID().uuidString)."
        let sessions = TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-"), tmux: "tmux")
        let store = AgentLaneStore(configuration: config,
                                   backends: [CommandLaneBackend.tmuxLane(id: "codex", displayName: "Codex", command: "codex-remote", statusAgent: "codex", tmuxSessions: sessions),
                                              CommandLaneBackend.tmuxLane(id: "other", displayName: "Other", command: "claude-remote", statusAgent: "claude", tmuxSessions: sessions)],
                                   statusFeed: nil, defaults: UserDefaults(suiteName: "agentsmate-codexrules2-\(UUID().uuidString)")!)
        store.bringSession.startsTerminals = false
        for (id, backend) in [("a", "codex"), ("b", "other")] {
            var lane = AgentLane(id: id, title: id, directory: URL(fileURLWithPath: "/w/\(id)"), backendID: backend, isClosable: true)
            lane.sessionName = "cx-one"
            store.add(lane, focus: false, open: false, origin: .system)
        }
        XCTAssertEqual(store.codexTmuxRows().count, 0)
    }

    func testTmuxSessionsThatShareAPaneAndOddNamesBindNothing() {
        var grouped = held(a1, session: "cx-one", pane: 100)
        grouped.panes.append(CodexTmuxPane(session: "cx-one-group", pid: 100, command: "codex"))
        XCTAssertEqual(CodexHolders.threads(ofSessions: ["cx-one", "cx-one-group"], in: grouped), [:])
        for name in ["", "cx\none", "cx\u{1F}one"] {
            XCTAssertEqual(CodexHolders.threads(ofSessions: [name], in: held(a1, session: name, pane: 100)), [:], name)
        }
        XCTAssertEqual(CodexHolders.threads(ofSessions: ["cx-one"], in: held(a1, session: "cx-one", pane: 100)), ["cx-one": a1])
    }

    // MARK: The light look

    func testTheLightLookRunsThreeProgramsWithNoShellAndWithinOneTimeLimit() throws {
        let commands = CodexHolders.lightCommands(tmux: "/opt/x/tmux", environment: ["CODEX_HOME": "/tmp/h"])
        XCTAssertEqual(commands.count, 3, "lsof, ps and tmux: three processes a look")
        for command in commands {
            XCTAssertFalse(["/bin/sh", "/bin/zsh", "/bin/bash"].contains(command.executable))
            XCTAssertFalse(command.arguments.contains("-c") || command.arguments.contains("-lc"))
        }
        XCTAssertEqual(commands[2].arguments.first, "list-panes")
        XCTAssertTrue(commands[0].arguments.contains("/tmp/h/thread-writer-locks"))
        var ran = 0
        var budgets: [TimeInterval] = []
        let pane = "cx-one\u{1F}100\u{1F}codex\n"
        let ps = "   100     1 ttys001 Mon Nov 30 10:00:00 2026 -zsh\n   101   100 ttys001 Mon Nov 30 10:00:01 2026 /bin/codex\n"
        let locks = "p101\nn/tmp/h/thread-writer-locks/\(a1).lock\n"
        let snapshot = CodexHolders.lightSnapshot(tmux: "/opt/x/tmux", environment: ["CODEX_HOME": "/tmp/h"]) { command, left in
            ran += 1
            budgets.append(left)
            return Data([locks, ps, pane][ran - 1].utf8)
        }
        XCTAssertEqual(ran, 3)
        XCTAssertTrue(budgets.allSatisfy { $0 <= CodexHolders.lightTimeout })
        XCTAssertEqual(CodexHolders.threads(ofSessions: ["cx-one"], in: try XCTUnwrap(snapshot)), ["cx-one": a1])
        XCTAssertNil(CodexHolders.lightSnapshot(tmux: "tmux") { _, _ in nil }, "a command that failed or ran out of time")
        XCTAssertNil(CodexHolders.lightSnapshot(tmux: "tmux") { _, _ in Data() }, "no process list is no answer")
        XCTAssertEqual(CodexHolders.lightOutputLimit, 2 << 20)
    }

    // MARK: The title logic

    func testAMatchSettlesTheFirstTitleOnlyForARowThatAlreadyHasAName() {
        var named = LaneTitleSync()
        named.matchedToThread(changed: false, rowName: "Mine")
        XCTAssertNil(named.observe(title: "Codex", rowName: "Mine", now: t0))
        XCTAssertNil(named.observe(title: "Codex", rowName: "Mine", now: t0))
        XCTAssertEqual(named.acknowledged, "Codex")
        XCTAssertNil(named.observe(title: "Newer", rowName: "Mine", now: t0))
        XCTAssertEqual(named.observe(title: "Newer", rowName: "Mine", now: t0), "Newer")
        var unnamed = LaneTitleSync()
        unnamed.matchedToThread(changed: false, rowName: nil)
        XCTAssertNil(unnamed.observe(title: "Codex", rowName: nil, now: t0))
        XCTAssertEqual(unnamed.observe(title: "Codex", rowName: nil, now: t0), "Codex")
        var waiting = LaneTitleSync()
        waiting.rowRenamed(to: "Mine")
        waiting.matchedToThread(changed: false, rowName: "Mine")
        XCTAssertTrue(waiting.hasPending, "a waiting name is untouched")
    }

    // MARK: The row's message

    func testATmuxCodexRowThatIsAttachedSaysItCannotSendThroughTmux() throws {
        let store = store()
        let session = try XCTUnwrap(store.sessions["a"])
        let cases: [(String, Bool, LaneStatus?, String)] = [
            ("not attached", false, LaneStatus(agent: "codex", state: .waitingForInput, lane: "cx-one", event: "e"), "Agent rename waits: the session isn’t open here"),
            ("tmux codex", true, LaneStatus(agent: "codex", state: .waitingForInput, lane: "cx-one", event: "e"), "Agent rename waits: can’t safely send it through tmux yet"),
            ("busy", true, LaneStatus(agent: "codex", state: .running, lane: "cx-one", event: "e"), "Agent rename waits: it is working"),
            ("permission", true, LaneStatus(agent: "codex", state: .permissionRequested, lane: "cx-one", event: "e"), "Agent rename waits: it is asking permission"),
            ("not confirmed as codex", true, nil, "Agent rename waits: it isn’t running here"),
        ]
        for (name, attached, record, notice) in cases {
            if attached { session.markStartedForTests() }
            session.update(record: record)
            store.rename("a", to: name)
            XCTAssertEqual(session.renameNotice, notice, name)
        }
    }
}
