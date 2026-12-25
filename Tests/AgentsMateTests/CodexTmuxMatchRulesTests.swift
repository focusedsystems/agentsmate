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

final class CodexNameHub: SharedLaneTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func read() throws -> Data? { lock.withLock { data } }
    func write(_ data: Data) throws { lock.withLock { self.data = data } }
    var list: SharedLaneList? { lock.withLock { try? data.map(SharedLaneList.decode) } }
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
        store.codexPaneTmux = FakeCodexPane().runner
        store.codexPanePause = { _ in }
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
            await store.finishBackgroundWork()
        }
    }

    /// Pumps until the row has this name, a name the app may take only after more reads than ``pump(_:times:)`` does.
    private func pump(_ store: AgentLaneStore, untilNamed name: String) async {
        for _ in 0..<66 where store.sessions["a"]?.customTitle != name { await pump(store, times: 1) }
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
        await pump(store, untilNamed: "Changed in Codex later")
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Changed in Codex later", "a later real Codex name is taken")
    }

    func testARowTakesTheStatusOfTheChatItsPaneShowsWhateverLaneOrNoneItNames() async throws {
        try writeIndex([(a1, "Name")])
        box.snapshot = held(a1, session: "cx-one", pane: 100)
        let store = store()
        await pump(store)
        let session = try XCTUnwrap(store.sessions["a"])
        let mine = LaneStatus(agent: "codex", state: .waitingForInput, lane: nil, sessionID: a1, event: "agent-turn-complete")
        let other = LaneStatus(agent: "codex", state: .done, lane: "cx-one", sessionID: a2, event: "agent-turn-complete")
        XCTAssertEqual(store.statusMatch(for: session, records: [other, mine]).find(in: [other, mine])?.sessionID, a1)
        store.codexBindings["a"] = nil
        XCTAssertEqual(store.statusMatch(for: session, records: [other, mine]).find(in: [other, mine])?.sessionID, a2,
                       "with no chat known, the lane's own record as before")
    }

    func testARowWhoseHostIsThisMacsOwnNameFollowsItsChat() async throws {
        try writeIndex([(a1, "First")])
        box.snapshot = held(a1, session: "cx-one", pane: 100)
        let store = store()
        store.liveSelfNameOverride = "this-mac"
        var lane = try XCTUnwrap(store.lanes.first { $0.id == "a" })
        lane.host = "this-mac"
        store.sessions["a"]?.update(lane: lane)
        XCTAssertNotNil(store.codexTmuxRows()["a"])
        await pump(store, untilNamed: "First")
        XCTAssertEqual(store.sessions["a"]?.customTitle, "First")
        try writeIndex([(a1, "First"), (a1, "Renamed in Codex")])
        await pump(store, untilNamed: "Renamed in Codex")
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Renamed in Codex")
        lane.host = "other-mac"
        store.sessions["a"]?.update(lane: lane)
        XCTAssertNil(store.codexTmuxRows()["a"], "a row on another Mac is still not looked at")
    }

    func testAChatStartedAfterTheRowWasNamedGivesTheRowItsName() async throws {
        // Version 7 ids: the first began in 2026, the second long before the row was named.
        let began = Date(timeIntervalSince1970: 1_797_980_000)
        let new = String(format: "%012llx", UInt64(began.timeIntervalSince1970 * 1000))
        let thread = "\(new.prefix(8))-\(new.suffix(4))-7111-8111-111111111111"
        XCTAssertEqual(CodexHolders.began(thread), began)
        XCTAssertNil(CodexHolders.began(a1))
        XCTAssertNil(CodexHolders.began("not an id"))
        try writeIndex([(thread, "New chat")])
        box.snapshot = held(thread, session: "cx-one", pane: 100)
        let older = store()
        older.setName("a", to: "Old chat’s name", at: began.addingTimeInterval(-60))
        // As a build that kept the old name left it: the new chat's title already settled.
        older.sessions["a"]?.titleSync.matchedToThread(changed: false, rowName: "Old chat’s name")
        _ = older.sessions["a"]?.titleSync.observe(title: "New chat", rowName: "Old chat’s name")
        _ = older.sessions["a"]?.titleSync.observe(title: "New chat", rowName: "Old chat’s name")
        XCTAssertEqual(older.sessions["a"]?.titleSync.acknowledged, "New chat")
        await pump(older, untilNamed: "New chat")
        XCTAssertEqual(older.sessions["a"]?.customTitle, "New chat")
        let later = store()
        later.setName("a", to: "Chosen for this chat", at: began.addingTimeInterval(60))
        await pump(later)
        XCTAssertEqual(later.sessions["a"]?.customTitle, "Chosen for this chat")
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
        await store.finishBackgroundWork()
        XCTAssertEqual(store.codexBindings["a"]?.thread, a1)
        box.snapshot = nil
        store.startCodexThreadBinding(now: t0.addingTimeInterval(10_000))
        try? await Task.sleep(nanoseconds: 200_000_000)
        await store.finishBackgroundWork()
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

    func testARowWhoseRecordNamesAThreadIsStillLookedAtAndFollowsItsPane() async throws {
        // A Codex run the lane's agent started as a tool reports under the lane with its own thread, so a record's
        // thread is not the row's: the pane decides.
        try writeIndex([(a1, "Name"), (a2, "A nested run")])
        box.snapshot = held(a1, session: "cx-one", pane: 100)
        let store = store()
        store.sessions["a"]?.update(record: LaneStatus(agent: "codex", state: .waitingForInput, lane: "cx-one",
                                                       sessionID: a2, event: "agent-turn-complete"))
        await pump(store, untilNamed: "Name")
        XCTAssertEqual(box.programs.count, 1)
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Name")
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
        await store.finishBackgroundWork()
        XCTAssertNotNil(store.codexBindings["a"])
        for seconds in [30.0, 100.0] { store.startCodexThreadBinding(now: t0.addingTimeInterval(seconds)) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        await store.finishBackgroundWork()
        XCTAssertEqual(box.programs.count, 1, "matched: not before two minutes")
        store.startCodexThreadBinding(now: t0.addingTimeInterval(121))
        try? await Task.sleep(nanoseconds: 100_000_000)
        await store.finishBackgroundWork()
        XCTAssertEqual(box.programs.count, 2)
    }

    // MARK: Which rows may match

    func testAThreadAnotherRowsOwnStatusNamesIsNotTakenByThisRow() async throws {
        try writeIndex([(a1, "Name")])
        let store = store([("a", "cx-one", "tmux"), ("b", "cx-two", "tmux")])
        // A row that is not looked at (here, one on another Mac) and whose record names the thread keeps it.
        var other = try XCTUnwrap(store.lanes.first { $0.id == "b" })
        other.host = "other-mac"
        store.sessions["b"]?.update(lane: other)
        store.sessions["b"]?.update(record: LaneStatus(agent: "codex", state: .waitingForInput, lane: "cx-two",
                                                       sessionID: a1, event: "agent-turn-complete"))
        let ask = try XCTUnwrap(store.codexTmuxRows()["a"]).ask
        XCTAssertNil(store.codexTmuxRows()["b"], "a row on another Mac is not asked about")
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
        store.codexPaneTmux = FakeCodexPane().runner
        store.codexPanePause = { _ in }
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

    private let ps = "   100     1 ttys001 Mon Nov 30 10:00:00 2026 -zsh\n   101   100 ttys001 Mon Nov 30 10:00:01 2026 /bin/codex\n"
    private var lockPath: String { CodexHolders.realPath(home.appendingPathComponent("codex/thread-writer-locks").path) }
    private var environment: [String: String] { ["CODEX_HOME": home.appendingPathComponent("codex").path] }
    private func lsofText(_ threads: [String]) -> String {
        "p101\n" + threads.map { "f3\nn\(lockPath)/\($0).lock\n" }.joined()
    }

    private func makeLockFolder() throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent("codex/thread-writer-locks"), withIntermediateDirectories: true)
    }

    private func look(_ results: [CodexHolders.LightResult?], tmux: String = "/opt/x/tmux") -> CodexHostSnapshot? {
        var ran = 0
        return CodexHolders.lightSnapshot(tmux: tmux, environment: environment) { _, _ in
            defer { ran += 1 }
            return results[ran]
        }
    }

    private func ok(_ text: String, status: Int32 = 0, stderr: String = "") -> CodexHolders.LightResult {
        .init(data: Data(text.utf8), status: status, stderr: Data(stderr.utf8))
    }

    func testTheLightLookRunsThreeProgramsWithNoShellAndTmuxWithUnicodeOn() throws {
        try makeLockFolder()
        let commands = CodexHolders.lightCommands(tmux: "/opt/x/tmux", environment: environment)
        XCTAssertEqual(commands.count, 3, "lsof, ps and tmux: three processes a look")
        for command in commands {
            XCTAssertFalse(["/bin/sh", "/bin/zsh", "/bin/bash"].contains(command.executable))
            XCTAssertFalse(command.arguments.contains("-c") || command.arguments.contains("-lc"))
        }
        XCTAssertEqual(commands[2], .init(executable: "/opt/x/tmux", arguments: ["-u", "list-panes", "-a", "-F", "#{session_name}\t#{pane_pid}\t#{pane_current_command}"]))
        XCTAssertEqual(CodexHolders.lightCommands(tmux: "tmux", environment: environment)[2].arguments.prefix(2), ["tmux", "-u"])
        XCTAssertEqual(commands[0].arguments, ["-F", "pn", "+D", home.appendingPathComponent("codex/thread-writer-locks").path])
        var ran = 0
        let snapshot = CodexHolders.lightSnapshot(tmux: "/opt/x/tmux", environment: environment) { _, left in
            XCTAssertLessThanOrEqual(left, CodexHolders.lightTimeout)
            defer { ran += 1 }
            return [self.ok(self.lsofText([a1]), status: 1), self.ok(self.ps), self.ok("cx-one\t100\tcodex\n")][ran]
        }
        XCTAssertEqual(ran, 3)
        XCTAssertEqual(CodexHolders.threads(ofSessions: ["cx-one"], in: try XCTUnwrap(snapshot)), ["cx-one": a1])
        XCTAssertEqual(CodexHolders.lightOutputLimit, 2 << 20)
    }

    func testLsofExitingOneWithSeveralLocksAndNoErrorsIsASuccessfulLook() throws {
        try makeLockFolder()
        let good = lsofText([a1, a2])
        for status: Int32 in [0, 1] {
            let snapshot = try XCTUnwrap(look([ok(good, status: status), ok(ps), ok("cx-one\t100\tcodex\n")]), "exit \(status)")
            XCTAssertEqual(Set(snapshot.holders.keys), [a1, a2])
        }
        let empty = try XCTUnwrap(look([ok("", status: 1), ok(ps), ok("")]))
        XCTAssertEqual(empty.holders, [:], "exit 1 and nothing printed: nothing open")
    }

    func testAnythingElseFromLsofIsAFailedLook() throws {
        try makeLockFolder()
        let panes = ok("cx-one\t100\tcodex\n")
        let good = lsofText([a1])
        var bad: [(String, CodexHolders.LightResult?)] = [
            ("exit 2", ok(good, status: 2)), ("exit 127", ok(good, status: 127)),
            ("stderr with valid output", ok(good, status: 1, stderr: "lsof: WARNING: can't stat() fs\n")),
            ("stderr and exit 0", ok(good, status: 0, stderr: "x")),
            ("cut off or signalled or too much", nil),
            ("no process", ok("f3\nn\(lockPath)/\(a1).lock\n", status: 1)),
            ("process with no file", ok("p101\n", status: 1)),
            ("file with no path", ok("p101\nf3\n", status: 1)),
            ("path with no descriptor", ok("p101\nn\(lockPath)/\(a1).lock\n", status: 1)),
            ("unknown field", ok("p101\nf3\na\nn\(lockPath)/\(a1).lock\n", status: 1)),
            ("bad pid", ok("pxyz\nf3\nn\(lockPath)/\(a1).lock\n", status: 1)),
            ("zero pid", ok("p0\nf3\nn\(lockPath)/\(a1).lock\n", status: 1)),
            ("partial last record", ok(good + "p102\nf4\n", status: 1)),
            ("blank line in the middle", ok("p101\n\nf3\nn\(lockPath)/\(a1).lock\n", status: 1)),
        ]
        bad.append(("a record of garbage after good ones", ok(good + "garbage\n", status: 1)))
        for (name, result) in bad {
            XCTAssertNil(look([result, ok(ps), panes]), name)
        }
    }

    func testOnlyAnExactLockNameDirectlyInTheFolderCanMatch() throws {
        try makeLockFolder()
        let text = "p101\nf3\nn\(lockPath)\nf4\nn\(lockPath)/\(a1).lock.bak\nf5\nn\(lockPath)/sub/\(a2).lock\nf6\nn\(lockPath)/not-an-id.lock\n"
        let snapshot = try XCTUnwrap(look([ok(text, status: 1), ok(ps), ok("")]))
        XCTAssertEqual(snapshot.holders, [:], "normal paths are read and never match")
    }

    func testAMissingLinkedOrUnreadableLockFolderIsAFailedLookBeforeAnythingRuns() throws {
        var ran = 0
        let results = [ok(lsofText([a1]), status: 1), ok(ps), ok("")]
        func attempt() -> CodexHostSnapshot? {
            ran = 0
            return CodexHolders.lightSnapshot(tmux: "tmux", environment: environment) { _, _ in defer { ran += 1 }; return results[ran] }
        }
        XCTAssertNil(attempt(), "missing")
        XCTAssertEqual(ran, 0, "lsof is not even run")
        let target = home.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("codex"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("codex/thread-writer-locks"), withDestinationURL: target)
        XCTAssertNil(attempt(), "a link")
        try FileManager.default.removeItem(at: home.appendingPathComponent("codex/thread-writer-locks"))
        try makeLockFolder()
        XCTAssertNotNil(attempt())
        let folder = home.appendingPathComponent("codex/thread-writer-locks").path
        chmod(folder, 0o000)
        defer { chmod(folder, 0o755) }
        XCTAssertNil(attempt(), "not readable")
        XCTAssertEqual(ran, 0)
    }

    func testAFailedPsOrTmuxOrCutOffCommandIsAFailedLookWhateverItPrinted() throws {
        try makeLockFolder()
        let good: [CodexHolders.LightResult?] = [ok(lsofText([a1]), status: 1), ok(ps), ok("cx-one\t100\tcodex\n")]
        XCTAssertNotNil(look(good))
        for index in 1..<3 {
            var nonzero = good
            nonzero[index] = ok(String(decoding: good[index]!.data, as: UTF8.self), status: 1)
            XCTAssertNil(look(nonzero), "command \(index) exited 1 with its partial output")
        }
        for index in 0..<3 {
            var cut = good
            cut[index] = nil
            XCTAssertNil(look(cut), "command \(index) ran out of time")
        }
        XCTAssertNil(look([good[0], ok(""), good[2]]), "an empty process list is not an answer")
    }

    func testAValidEmptyPaneListIsASuccessfulLookThatFoundNothing() throws {
        try makeLockFolder()
        let snapshot = try XCTUnwrap(look([ok(lsofText([a1]), status: 1), ok(ps), ok("")]))
        XCTAssertEqual(snapshot.panes, [])
        XCTAssertEqual(CodexHolders.threads(ofSessions: ["cx-one"], in: snapshot), [:])
    }

    func testOneBadPaneLineAmongGoodOnesFailsTheWholeLook() throws {
        try makeLockFolder()
        for bad in ["cx-two\t101", "cx-two\tx\tcodex", "cx-two\t0\tcodex", "cx_two\u{1F}101\tcodex", "\t101\tcodex", "cx\ttwo\t101\tcodex", "cx-two\t101\tco\tdex"] {
            XCTAssertNil(look([ok(lsofText([a1]), status: 1), ok(ps), ok("cx-one\t100\tcodex\n" + bad + "\n")]), bad)
        }
    }

    /// A stand-in tmux that prints tabs and U+001F as underscores unless given -u, as tmux does without a UTF-8 locale.
    private func standInTmux() throws -> String {
        let path = home.appendingPathComponent("tmux").path
        let script = """
        #!/bin/bash
        u=0; fmt=""
        while [ $# -gt 0 ]; do case "$1" in -u) u=1;; -F) shift; fmt="$1";; esac; shift; done
        out="${fmt//'#{session_name}'/cx-one}"; out="${out//'#{pane_pid}'/100}"; out="${out//'#{pane_current_command}'/codex}"
        if [ $u = 0 ]; then out="$(printf '%s' "$out" | tr '\\037\\t' '__')"; fi
        printf '%s\\n' "$out"
        """
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    func testWithNoLocaleTheRealCommandReadsTheExactPaneBecauseOfDashU() throws {
        try makeLockFolder()
        let tmux = try standInTmux()
        func runCommand(_ command: CodexHolders.LightCommand, _ left: TimeInterval) -> CodexHolders.LightResult? {
            guard command.executable == tmux else { return ok(command.executable.hasSuffix("lsof") ? self.lsofText([a1]) : self.ps, status: command.executable.hasSuffix("lsof") ? 1 : 0) }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: command.executable)
            process.arguments = command.arguments
            process.environment = ["PATH": "/usr/bin:/bin"]
            let out = Pipe()
            process.standardOutput = out
            try? process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return .init(data: data, status: process.terminationStatus)
        }
        let snapshot = try XCTUnwrap(CodexHolders.lightSnapshot(tmux: tmux, environment: environment, run: runCommand))
        XCTAssertEqual(CodexHolders.threads(ofSessions: ["cx-one"], in: snapshot), ["cx-one": a1])
        let without = CodexHolders.LightCommand(executable: tmux, arguments: ["list-panes", "-a", "-F", CodexHolders.lightPaneFormat])
        XCTAssertEqual(String(decoding: runCommand(without, 1)?.data ?? Data(), as: UTF8.self), "cx-one_100_codex\n",
                       "without -u the stand-in prints underscores, which is what the app saw before")
    }

    func testTheRunnerReadsBothStreamsAndBoundsThem() {
        let both = CodexHolders.runLight(.init(executable: "/bin/sh", arguments: ["-c", "echo out; echo err >&2; exit 3"]), timeout: 5)
        XCTAssertEqual(both, .init(data: Data("out\n".utf8), status: 3, stderr: Data("err\n".utf8)))
        XCTAssertNil(CodexHolders.runLight(.init(executable: "/usr/bin/yes", arguments: []), timeout: 5, outputLimit: 1000), "too much output")
        XCTAssertNil(CodexHolders.runLight(.init(executable: "/bin/sh", arguments: ["-c", "yes >&2"]), timeout: 1, errorLimit: 1000), "too much on stderr")
        XCTAssertNil(CodexHolders.runLight(.init(executable: "/bin/sleep", arguments: ["5"]), timeout: 0.3), "ran out of time")
        XCTAssertNil(CodexHolders.runLight(.init(executable: "/bin/sh", arguments: ["-c", "kill -9 $$"]), timeout: 5), "ended by a signal")
        XCTAssertNil(CodexHolders.runLight(.init(executable: "/nonexistent/program", arguments: []), timeout: 5))
    }

    /// The real `lsof`, on a temporary folder of made-up locks, with a process of this test holding some open
    /// and others closed. It shows only what this Mac's `lsof` did with such a folder: nothing about Codex or tmux.
    func testTheRealLsofOnATemporaryFolderOfMadeUpLocks() throws {
        try makeLockFolder()
        let folder = home.appendingPathComponent("codex/thread-writer-locks")
        let ids = [a1, a2, "33333333-3333-4333-8333-333333333333"]
        for id in ids { FileManager.default.createFile(atPath: folder.appendingPathComponent("\(id).lock").path, contents: Data()) }
        let command = try XCTUnwrap(CodexHolders.lightCommands(tmux: "tmux", environment: environment).first)
        let none = try XCTUnwrap(CodexHolders.runLight(command, timeout: 10))
        XCTAssertEqual(none.status, 1, "nothing open")
        XCTAssertEqual(CodexHolders.lsofHolders(none, folder: folder.path), [:])
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/bin/sh")
        holder.arguments = ["-c", "exec sleep 60 3<\"$0\" 4<\"$1\"", folder.appendingPathComponent("\(ids[0]).lock").path, folder.appendingPathComponent("\(ids[1]).lock").path]
        try holder.run()
        defer { holder.terminate(); holder.waitUntilExit() }
        var found: [String: [Int32]]?
        var last: CodexHolders.LightResult?
        for _ in 0..<30 {
            last = CodexHolders.runLight(command, timeout: 10)
            found = last.flatMap { CodexHolders.lsofHolders($0, folder: folder.path) }
            if found?.isEmpty == false { break }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTAssertEqual(found, [ids[0]: [holder.processIdentifier], ids[1]: [holder.processIdentifier]],
                       "only the open locks, held by this test's process; status \(String(describing: last?.status))")
        XCTAssertEqual(last?.stderr, Data(), "no errors printed")
    }

    // MARK: Which title is used

    func testOnlyTheMatchedThreadsOwnTitleIsEverTaken() async throws {
        try writeIndex([(a2, "Other thread's name")])
        let store = store()
        let polled = LaneStatus(agent: "codex", state: .waitingForInput, lane: "A name from another record", event: ClaudeAgentsList.event)
        store.sessions["a"]?.update(record: polled, polled: polled)
        XCTAssertEqual(store.sessions["a"]?.polledName, "A name from another record")
        let ask = try XCTUnwrap(store.codexTmuxRows()["a"]).ask
        store.finishCodexThreadBinding(asked: ["a": ask], snapshot: held(a1, session: "cx-one", pane: 100), now: t0)
        let binding = try XCTUnwrap(store.codexBindings["a"])
        for _ in 0..<3 { store.adoptBoundTitle("a", binding: binding, title: nil, now: t0) }
        XCTAssertNil(store.sessions["a"]?.sessionTitle)
        XCTAssertNil(store.sessions["a"]?.customTitle)
    }

    // MARK: Clients of Codex's daemon

    private func drawn(_ name: String, notice: String = "", cursorY: Int = 3, mode: Int = 0) -> String {
        "%1\t200\t\(mode)\tcodex\t1\t2\t\(cursorY)\t0\t120\n"
            + "  an answer\n  m · ~/w · Fake\n\n› \u{1B}[2mAsk Codex to do anything\u{1B}[0m\n\n  GPT-9 medium · ~/w/app · \(name)\(notice)\n  ? for shortcuts\n\n"
    }
    private func shown(_ output: String, _ names: [String: String]) throws -> String? {
        CodexHolders.shownThread(on: try XCTUnwrap(CodexPaneRename.parseScreen(output)), names: names)
    }

    func testAScreenNamesItsThreadOnlyByTheWholeNameInCodexsFooter() throws {
        let names = [a1: "Compare sources", a2: "Area · Compare sources"]
        XCTAssertEqual(try shown(drawn("Compare sources"), names), a1)
        XCTAssertEqual(try shown(drawn("Area · Compare sources"), names), a2)
        XCTAssertEqual(try shown(drawn("Compare sources", notice: "      3 warnings · f2 to view"), names), a1)
        XCTAssertEqual(try shown(drawn("Compare sources · Main [default]"), names), a1, "the agent's label is not the name")
        XCTAssertNil(try shown(drawn("Compare sources · more"), names))
        XCTAssertNil(try shown(drawn("Compare sour"), names), "a cut name")
        XCTAssertNil(try shown(drawn("Same"), [a1: "Same", a2: "Same"]), "two threads have the name")
    }

    func testAChatsOwnWordsNeverPassForTheFooter() throws {
        let names = [a1: "Fake", a2: "Real"]
        XCTAssertEqual(try shown(drawn("Real"), names), a2)
        XCTAssertNil(try shown(drawn("Fake", cursorY: 0), names), "the cursor is not in the box")
        XCTAssertNil(try shown(drawn("Fake", mode: 1), names), "copy mode shows old lines")
        let head = "%1\t200\t0\tcodex\t1\t2\t1\t0\t120\n"
        XCTAssertNil(try shown(head + "  an answer\n  m · ~/w · Fake\n", names), "no input box above it")
        XCTAssertNil(try shown(head + "  m · ~/w · Fake\n› 1. Yes, proceed\n  2. No\n  Press enter\n", names), "a question has the screen")
    }

    private func daemonLook(_ screen: CodexHolders.LightResult?, holder: String = "/x/bin/codex app-server --listen unix:// --managed-daemon") throws
        -> (snapshot: CodexHostSnapshot, commands: [CodexHolders.LightCommand]) {
        try makeLockFolder()
        let index = home.appendingPathComponent("codex/session_index.jsonl")
        try Data("{\"id\":\"\(a1)\",\"thread_name\":\"Compare sources\"}\n".utf8).write(to: index)
        let start = "Mon Dec 21 11:56:47 2026"
        let processes = "101 1 ?? \(start) \(holder)\n200 1 ttys001 \(start) /x/bin/codex\n"
        let results = [ok(lsofText([a1]), status: 1), ok(processes), ok("cx-one\t200\tcodex\n"), screen]
        var commands: [CodexHolders.LightCommand] = []
        let snapshot = CodexHolders.lightSnapshot(tmux: "/opt/x/tmux", environment: environment) { command, _ in
            commands.append(command)
            return results[commands.count - 1]
        }
        return (try XCTUnwrap(snapshot), commands)
    }

    func testALookReadsTheScreenOfADaemonsClientAndOnlyThen() throws {
        let look = try daemonLook(ok(drawn("Compare sources")))
        XCTAssertEqual(look.commands.last?.arguments, CodexPaneRename.describeArguments("=cx-one:"))
        XCTAssertEqual(look.snapshot.shownThreads, ["cx-one": a1])
        XCTAssertEqual(try daemonLook(nil).snapshot.shownThreads, [:], "a screen that cannot be read fails nothing else")
        let app = try daemonLook(nil, holder: "/Applications/ChatGPT.app/x/codex app-server")
        XCTAssertEqual(app.commands.count, 3, "ChatGPT's threads are never a pane's")
    }

    func testACodexHoldingItsChatAndHelpersIsMatchedToTheChatOnItsScreen() throws {
        var snapshot = held(a1, session: "cx-one", pane: 100)
        XCTAssertEqual(CodexHolders.screenCandidates(in: snapshot), [:], "one thread needs no screen")
        snapshot.holders[a2] = [101]
        XCTAssertEqual(CodexHolders.threads(ofSessions: ["cx-one"], in: snapshot), [:])
        XCTAssertEqual(CodexHolders.screenCandidates(in: snapshot), ["cx-one": [a1, a2]])
        snapshot.panes.append(CodexTmuxPane(session: "cx-one", pid: 300, command: "zsh"))
        XCTAssertEqual(CodexHolders.screenCandidates(in: snapshot), [:], "with two panes the screen read may be the other one")
    }

    func testARowOnADaemonsClientFollowsItsSessionsName() async throws {
        try writeIndex([(a1, "Codex's own name")])
        var snapshot = try daemonLook(ok(drawn("Compare sources"))).snapshot
        snapshot.shownThreads = ["cx-one": a1]
        box.snapshot = snapshot
        let store = store()
        store.setName("a", to: "Amazon 4")
        await pump(store)
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Codex's own name", "a numbered name the app made gives way")
        XCTAssertEqual(store.codexBindings["a"]?.fromScreen, true)
        XCTAssertEqual(store.codexDaemonPanes["a"]?.panePID, 200, "a name from the row is typed there, not written to the thread")
        try writeIndex([(a1, "Codex's own name"), (a1, "Renamed in the session")])
        await pump(store)
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Renamed in the session")
    }

    // MARK: A name that is only the tmux session name

    private func match(_ store: AgentLaneStore, thread: String = a1, now: Date) throws {
        let ask = try XCTUnwrap(store.codexTmuxRows()["a"]).ask
        store.finishCodexThreadBinding(asked: ["a": ask], snapshot: held(thread, session: "cx-one", pane: 100), now: now)
    }

    private func read(_ store: AgentLaneStore, _ title: String, times: Int = 2, now: Date) throws {
        let binding = try XCTUnwrap(store.codexBindings["a"])
        for _ in 0..<times { store.adoptBoundTitle("a", binding: binding, title: title, now: now) }
    }

    func testTheTmuxNameIsReplacedByCodexsTitleAfterTwoReadsWithOrWithoutASettledTitle() throws {
        for settled in [nil, "Codex's own name"] {
            try writeIndex([])
            let store = store()
            store.setName("a", to: "cx-one")
            store.sessions["a"]?.titleSync = LaneTitleSync(acknowledged: settled)
            try match(store, now: t0)
            try read(store, "Codex's own name", times: 1, now: t0)
            XCTAssertEqual(store.sessions["a"]?.customTitle, "cx-one", "one read is not enough: \(String(describing: settled))")
            try read(store, "Codex's own name", times: 1, now: t0)
            XCTAssertEqual(store.sessions["a"]?.customTitle, "Codex's own name", "\(String(describing: settled))")
        }
    }

    func testAnyOtherNameKeepsTheSaferRule() throws {
        for name in ["CX-ONE", "cx-one-2", "cx-", "cx-one notes", "one", "Mine"] {
            let store = store()
            store.setName("a", to: name)
            try match(store, now: t0)
            try read(store, "Codex name", times: 3, now: t0)
            XCTAssertEqual(store.sessions["a"]?.customTitle, name, name)
        }
    }

    func testAWaitingOrRecentlySentNameIsNotReplacedEvenIfItsTheTmuxName() throws {
        let store = store()
        store.rename("a", to: "cx-one")
        XCTAssertEqual(store.sessions["a"]?.titleSync.pending, "cx-one")
        try match(store, now: t0)
        try read(store, "Codex name", times: 3, now: t0)
        XCTAssertEqual(store.sessions["a"]?.customTitle, "cx-one")
        XCTAssertEqual(store.sessions["a"]?.titleSync.pending, "cx-one", "still waiting, untouched")
        var sent = LaneTitleSync()
        sent.rowRenamed(to: "cx-one")
        sent.typed(now: t0)
        sent.matchedToThread(changed: false, rowName: "cx-one", replacesTmuxName: true)
        XCTAssertNil(sent.observe(title: "Codex name", rowName: "cx-one", now: t0))
        XCTAssertNil(sent.observe(title: "Codex name", rowName: "cx-one", now: t0), "a rename typed and not yet seen is not replaced")
    }

    // MARK: The shared list

    private func sharedStore(_ hub: CodexNameHub, me: String) -> AgentLaneStore {
        let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub), .init(name: "laptop", role: .client)], selfName: me)
        let settings = SharedLaneSettings(appID: "example.app",
                                          cacheFile: home.appendingPathComponent("cache-\(UUID().uuidString).json"),
                                          transport: hub, hosts: hosts)
        let backend = CommandLaneBackend.tmuxLane(
            id: "codex", displayName: "Codex", command: "codex-remote", statusAgent: "codex",
            tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-"), tmux: "tmux"))
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, workspaceFile: nil,
                                                  findsDetachedSessions: false, sharedLanes: settings)
        return AgentLaneStore(configuration: config, backends: [backend], statusFeed: nil,
                              defaults: UserDefaults(suiteName: "agentsmate-codexshared-\(UUID().uuidString)")!)
    }

    private func sync(_ store: AgentLaneStore) {
        let done = expectation(description: "sync")
        store.sharedLanes?.sync { done.fulfill() }
        wait(for: [done], timeout: 10)
    }

    private func firstMac(_ hub: CodexNameHub) -> AgentLaneStore {
        let store = sharedStore(hub, me: "hub-mac")
        var lane = AgentLane(id: "a", title: "cx-one", directory: URL(fileURLWithPath: "/tmp/shared-one"), backendID: "codex", isClosable: true)
        lane.sessionName = "cx-one"
        store.add(lane, focus: false, open: false, origin: .system)
        store.setName("a", to: "cx-one")
        sync(store)
        XCTAssertEqual(hub.list?.lane("a")?.title, "cx-one", "the shared list holds the exact tmux name")
        return store
    }

    func testTheExactTmuxNameIsReplacedEvenThoughTheSharedListHoldsItAndTheOtherMacGetsCodexsName() throws {
        let hub = CodexNameHub()
        let first = firstMac(hub)
        let second = sharedStore(hub, me: "laptop")
        sync(second)
        XCTAssertEqual(second.sessions["a"]?.customTitle, "cx-one")
        try match(first, now: t0)
        try read(first, "Real", now: t0)
        XCTAssertEqual(first.sessions["a"]?.customTitle, "Real")
        sync(first)
        sync(second)
        XCTAssertEqual(second.sessions["a"]?.customTitle, "Real", "the normal code gives it a new time and shares it")
    }

    func testADifferentNameFromTheOtherMacIsNotReplaced() throws {
        let hub = CodexNameHub()
        let first = firstMac(hub)
        let second = sharedStore(hub, me: "laptop")
        sync(second)
        second.setName("a", to: "Other")
        sync(second)
        sync(first)
        XCTAssertEqual(first.sessions["a"]?.customTitle, "Other")
        try match(first, now: t0)
        try read(first, "Real", times: 3, now: t0)
        XCTAssertEqual(first.sessions["a"]?.customTitle, "Other")
    }

    func testADifferentSharedTitleLoadedBeforeTheChangeKeepsTheNameAndSoDoesOneThatArrivesBetweenReads() throws {
        let hub = CodexNameHub()
        let first = firstMac(hub)
        let second = sharedStore(hub, me: "laptop")
        sync(second)
        second.setName("a", to: "Other")
        sync(second)
        sync(first)
        // This Mac names the row with its tmux name again; the list it last loaded still says "Other".
        first.setName("a", to: "cx-one")
        XCTAssertEqual(first.sharedListTitles(for: "a"), ["Other"])
        try match(first, now: t0)
        try read(first, "Real", times: 3, now: t0)
        XCTAssertEqual(first.sessions["a"]?.customTitle, "cx-one", "kept, the list holds a different title")

        let hub2 = CodexNameHub()
        let third = firstMac(hub2)
        let fourth = sharedStore(hub2, me: "laptop")
        sync(fourth)
        try match(third, now: t0)
        try read(third, "Real", times: 1, now: t0)
        fourth.setName("a", to: "Newer")
        sync(fourth)
        sync(third)
        // The newer name is to go to the chat here, which asks for a fresh look first.
        try match(third, now: t0)
        try read(third, "Real", times: 2, now: t0)
        XCTAssertEqual(third.sessions["a"]?.customTitle, "Newer", "a newer title that arrived first is kept")
    }

    func testAChangedThreadIsCheckedAgainstTheCurrentExactSessionName() throws {
        let store = store()
        store.setName("a", to: "cx-one")
        try match(store, now: t0)
        try read(store, "First thread", now: t0)
        XCTAssertEqual(store.sessions["a"]?.customTitle, "First thread")
        try match(store, thread: a2, now: t0.addingTimeInterval(1))
        try read(store, "Second thread", times: 3, now: t0.addingTimeInterval(1))
        XCTAssertEqual(store.sessions["a"]?.customTitle, "First thread", "no longer the tmux name, so the safer rule applies")
    }

    func testANameIsSentOnlyToTheThreadALookHasJustConfirmedAndNothingIsTyped() async throws {
        let store = store()
        let sent = SentNames()
        store.codexThreadRenamer = { thread, name in sent.add(thread, name); return .indexOnly }
        let session = try XCTUnwrap(store.sessions["a"])
        session.markStartedForTests()
        session.update(record: LaneStatus(agent: "codex", state: .running, lane: "cx-one", event: "e"))
        try match(store, thread: a2, now: Date().addingTimeInterval(-60))
        store.rename("a", to: "Mine")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(sent.all.count, 0, "a match a minute old is not enough")
        XCTAssertEqual(session.titleSync.pending, "Mine")
        try match(store, thread: a1, now: Date())
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(sent.all.map(\.thread), [a1], "written once, busy or not, to the thread just seen")
        XCTAssertFalse(session.titleSync.hasPending)
        XCTAssertEqual(session.renameNotice, CodexPaneRename.Wait.busy.notice, "and typed into the open chat only after its turn")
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

    func testATmuxCodexRowNeverSaysItsAgentIsNotRunningAndSaysWhatItWaitsFor() async throws {
        let cases: [(String, LaneState, CodexHostSnapshot?, String?)] = [
            ("look failed", .running, nil, "Rename queued: couldn’t see which Codex chat this row holds, trying again"),
            ("no chat open", .running, CodexHostSnapshot(), "Rename queued: no Codex chat is open in this row’s tmux session yet"),
            ("found while asking permission", .permissionRequested, held(a1, session: "cx-one", pane: 100), CodexPaneRename.Wait.busy.notice),
        ]
        for (name, state, snapshot, notice) in cases {
            let store = store()
            store.codexThreadRenamer = { _, _ in .indexOnly }
            let session = try XCTUnwrap(store.sessions["a"])
            session.markStartedForTests()
            box.snapshot = snapshot
            session.update(record: LaneStatus(agent: "codex", state: state, lane: "cx-one", event: "e"))
            store.rename("a", to: name)
            try? await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(session.renameNotice, notice, name)
        }
    }
}

final class SentNames: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(thread: String, name: String)] = []
    func add(_ thread: String, _ name: String) { lock.withLock { items.append((thread, name)) } }
    var all: [(thread: String, name: String)] { lock.withLock { items } }
}
