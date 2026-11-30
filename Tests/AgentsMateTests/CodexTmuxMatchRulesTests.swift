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

    private let ps = "   100     1 ttys001 Mon Nov 30 10:00:00 2026 -zsh\n   101   100 ttys001 Mon Nov 30 10:00:01 2026 /bin/codex\n"
    private var locks: String { "p101\nn/tmp/h/thread-writer-locks/\(a1).lock\n" }
    private let environment = ["CODEX_HOME": "/tmp/h"]

    private func look(_ results: [CodexHolders.LightResult?], tmux: String = "/opt/x/tmux") -> (CodexHostSnapshot?, Int) {
        var ran = 0
        let snapshot = CodexHolders.lightSnapshot(tmux: tmux, environment: environment) { _, _ in
            defer { ran += 1 }
            return results[ran]
        }
        return (snapshot, ran)
    }

    private func ok(_ text: String) -> CodexHolders.LightResult { .init(data: Data(text.utf8), status: 0) }

    func testTheLightLookRunsThreeProgramsWithNoShellAndTmuxWithUnicodeOn() throws {
        let commands = CodexHolders.lightCommands(tmux: "/opt/x/tmux", environment: environment)
        XCTAssertEqual(commands.count, 3, "lsof, ps and tmux: three processes a look")
        for command in commands {
            XCTAssertFalse(["/bin/sh", "/bin/zsh", "/bin/bash"].contains(command.executable))
            XCTAssertFalse(command.arguments.contains("-c") || command.arguments.contains("-lc"))
        }
        XCTAssertEqual(commands[2], .init(executable: "/opt/x/tmux", arguments: ["-u", "list-panes", "-a", "-F", "#{session_name}\t#{pane_pid}\t#{pane_current_command}"]))
        XCTAssertEqual(CodexHolders.lightCommands(tmux: "tmux", environment: environment)[2].arguments.prefix(2), ["tmux", "-u"])
        XCTAssertTrue(commands[0].arguments.contains("/tmp/h/thread-writer-locks"))
        var budgets: [TimeInterval] = []
        let snapshot = CodexHolders.lightSnapshot(tmux: "/opt/x/tmux", environment: environment) { command, left in
            budgets.append(left)
            return self.ok([self.locks, self.ps, "cx-one\t100\tcodex\n"][budgets.count - 1])
        }
        XCTAssertEqual(budgets.count, 3)
        XCTAssertTrue(budgets.allSatisfy { $0 <= CodexHolders.lightTimeout })
        XCTAssertEqual(CodexHolders.threads(ofSessions: ["cx-one"], in: try XCTUnwrap(snapshot)), ["cx-one": a1])
        XCTAssertEqual(CodexHolders.lightOutputLimit, 2 << 20)
    }

    func testAFailedOrCutOffCommandIsAFailedLookWhateverItPrinted() {
        let good: [CodexHolders.LightResult?] = [ok(locks), ok(ps), ok("cx-one\t100\tcodex\n")]
        XCTAssertNotNil(look(good).0)
        for index in 0..<3 {
            var nonzero = good
            nonzero[index] = .init(data: good[index]!.data, status: 1)
            XCTAssertNil(look(nonzero).0, "command \(index) exited 1 with its partial output")
            var cut = good
            cut[index] = nil
            XCTAssertNil(look(cut).0, "command \(index) ran out of time")
        }
        XCTAssertNil(look([ok(locks), ok(""), ok("")]).0, "an empty process list is not an answer")
    }

    func testAValidEmptyPaneListIsASuccessfulLookThatFoundNothing() throws {
        let snapshot = try XCTUnwrap(look([ok(locks), ok(ps), ok("")]).0)
        XCTAssertEqual(snapshot.panes, [])
        XCTAssertEqual(CodexHolders.threads(ofSessions: ["cx-one"], in: snapshot), [:])
    }

    func testOneBadPaneLineAmongGoodOnesFailsTheWholeLook() {
        for bad in ["cx-two\t101", "cx-two\tx\tcodex", "cx-two\t0\tcodex", "cx_two\u{1F}101\tcodex", "\t101\tcodex", "cx\ttwo\t101\tcodex", "cx-two\t101\tco\tdex"] {
            XCTAssertNil(look([ok(locks), ok(ps), ok("cx-one\t100\tcodex\n" + bad + "\n")]).0, bad)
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
        let tmux = try standInTmux()
        func runCommand(_ command: CodexHolders.LightCommand, _ left: TimeInterval) -> CodexHolders.LightResult? {
            guard command.executable == tmux else { return ok(command.arguments.first == "-F" ? self.locks : self.ps) }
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
        // Without -u the same stand-in prints underscores: that is what the app saw before.
        let without = CodexHolders.LightCommand(executable: tmux, arguments: ["list-panes", "-a", "-F", CodexHolders.lightPaneFormat])
        let text = String(decoding: runCommand(without, 1)?.data ?? Data(), as: UTF8.self)
        XCTAssertEqual(text, "cx-one_100_codex\n")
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

    func testANameTheSharedListHoldsIsKept() throws {
        let store = store()
        store.setName("a", to: "cx-one")
        store.sharedListNames = { ["a"] }
        try match(store, now: t0)
        try read(store, "Codex name", times: 3, now: t0)
        XCTAssertEqual(store.sessions["a"]?.customTitle, "cx-one", "it may be a newer name from another Mac")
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

    func testAThreadMatchAloneNeverTypesAndAWaitingNameStaysWaiting() throws {
        let store = store()
        let session = try XCTUnwrap(store.sessions["a"])
        var typed: [String] = []
        session.commandSink = { typed.append($0) }
        session.markStartedForTests()
        session.update(record: LaneStatus(agent: "codex", state: .waitingForInput, lane: "cx-one", event: "e"))
        store.rename("a", to: "Mine")
        try match(store, now: t0)
        try match(store, thread: a2, now: t0.addingTimeInterval(1))
        store.flushPendingRenames()
        XCTAssertEqual(typed, [], "a match, and a match to another thread, send nothing")
        XCTAssertEqual(session.titleSync.pending, "Mine")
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
