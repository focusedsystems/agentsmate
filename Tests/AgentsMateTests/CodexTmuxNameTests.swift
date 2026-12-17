import XCTest
import AgentsMateStatus
@testable import AgentsMate

private let t1 = "11111111-1111-4111-8111-111111111111"
private let t2 = "22222222-2222-4222-8222-222222222222"

private func process(_ pid: Int32, parent: Int32, _ command: String) -> CodexHostProcess {
    CodexHostProcess(pid: pid, parent: parent, tty: "ttys001", started: "s", command: command)
}

/// A snapshot with one tmux pane per entry, a shell as the pane's process, and a Codex below it holding the thread.
private func snapshot(_ held: [(thread: String, session: String, pane: Int32, codex: String)]) -> CodexHostSnapshot {
    var snap = CodexHostSnapshot()
    for item in held {
        let codexPID = item.pane + 1
        snap.panes.append(CodexTmuxPane(session: item.session, pid: item.pane, command: "codex"))
        snap.processes[item.pane] = process(item.pane, parent: 1, "-zsh")
        snap.processes[codexPID] = process(codexPID, parent: item.pane, item.codex)
        snap.holders[item.thread, default: []].append(codexPID)
    }
    return snap
}

final class CodexThreadBindingTests: XCTestCase {
    func testOneCodexBelowAPaneOfTheExactSessionGivesItsThread() {
        let snap = snapshot([(t1, "cx-one", 100, "/bin/codex --flag")])
        XCTAssertEqual(CodexHolders.threads(ofSessions: ["cx-one"], in: snap), ["cx-one": t1])
    }

    func testAnotherSessionOrANameThatOnlyStartsTheSameGivesNothing() {
        let snap = snapshot([(t1, "cx-one-2", 100, "/bin/codex")])
        XCTAssertEqual(CodexHolders.threads(ofSessions: ["cx-one"], in: snap), [:])
        XCTAssertEqual(CodexHolders.threads(ofSessions: ["CX-ONE-2"], in: snap), [:])
    }

    func testAnythingButOneInteractiveCodexGivesNothing() {
        for command in ["/bin/codex app-server", "/bin/codex exec go", "/Applications/ChatGPT.app/x/codex", "/bin/node tool", "/bin/codex-remote"] {
            let snap = snapshot([(t1, "cx-one", 100, command)])
            XCTAssertEqual(CodexHolders.threads(ofSessions: ["cx-one"], in: snap), [:], command)
        }
        var two = snapshot([(t1, "cx-one", 100, "/bin/codex")])
        two.holders[t1] = [101, 999]
        two.processes[999] = process(999, parent: 100, "/bin/codex")
        XCTAssertEqual(CodexHolders.threads(ofSessions: ["cx-one"], in: two), [:], "several processes hold the thread")
    }

    func testTwoThreadsInOneSessionGiveNothing() {
        let snap = snapshot([(t1, "cx-one", 100, "/bin/codex"), (t2, "cx-one", 200, "/bin/codex")])
        XCTAssertEqual(CodexHolders.threads(ofSessions: ["cx-one"], in: snap), [:])
    }

    func testAThreadHeldUnderAnotherSessionsPaneIsNotThisOnes() {
        let snap = snapshot([(t1, "cx-one", 100, "/bin/codex"), (t2, "cx-two", 200, "/bin/codex")])
        XCTAssertEqual(CodexHolders.threads(ofSessions: ["cx-one", "cx-two"], in: snap), ["cx-one": t1, "cx-two": t2])
        XCTAssertEqual(CodexHolders.threads(ofSessions: ["cx-three"], in: snap), [:])
    }

    func testAnEmptySnapshotGivesNothing() {
        XCTAssertEqual(CodexHolders.threads(ofSessions: ["cx-one"], in: CodexHostSnapshot()), [:])
    }
}

final class AskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _snapshot: CodexHostSnapshot?
    private var _asked = 0
    var snapshot: CodexHostSnapshot? {
        get { lock.withLock { _snapshot } }
        set { lock.withLock { _snapshot = newValue } }
    }
    var asked: Int { lock.withLock { _asked } }
    func ask() -> CodexHostSnapshot? { lock.withLock { _asked += 1; return _snapshot } }
}

/// A Codex row found in a tmux session takes the name Codex shows for the thread that session holds.
@MainActor
final class CodexTmuxNameTests: XCTestCase {
    private let box = AskBox()
    private var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("codex-names-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: home) }

    private func writeIndex(_ names: [(String, String)]) throws {
        let text = names.map { #"{"id":"\#($0.0)","thread_name":"\#($0.1)","updated_at":"x"}"# }.joined(separator: "\n") + "\n"
        try text.write(to: home.appendingPathComponent("session_index.jsonl"), atomically: true, encoding: .utf8)
    }

    private func store(rows: [(id: String, session: String)] = [("a", "cx-one")], agent: String = "codex") -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "codextmux.\(UUID().uuidString)."
        let backend = CommandLaneBackend.tmuxLane(
            id: "codex", displayName: "Codex", command: agent == "codex" ? "codex-remote" : "claude-remote", statusAgent: agent,
            tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-")))
        let store = AgentLaneStore(configuration: config, backends: [backend], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-codextmux-\(UUID().uuidString)")!)
        store.bringSession.startsTerminals = false
        for row in rows {
            var lane = AgentLane(id: row.id, title: row.session, directory: URL(fileURLWithPath: "/w/\(row.id)"), backendID: "codex", isClosable: true)
            lane.sessionName = row.session
            store.add(lane, focus: false, open: false, origin: .system)
        }
        store.transcripts.environment = ["CODEX_HOME": home.path]
        let box = self.box
        store.codexHolderReader = { _ in box.ask() }
        return store
    }

    private func pump(_ store: AgentLaneStore, times: Int = 4) async {
        for _ in 0..<times {
            store.refreshTranscripts()
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
    }

    func testAFoundRowTakesTheNameCodexShowsForItsSessionsThread() async throws {
        try writeIndex([(t1, "Real name")])
        box.snapshot = snapshot([(t1, "cx-one", 100, "/bin/codex")])
        let store = store()
        await pump(store)
        XCTAssertEqual(store.sessions["a"]?.sessionTitle, "Real name")
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Real name", "a name only tmux gave the row is not one the person chose")
    }

    func testAnotherNameCodexLaterShowsIsTaken() async throws {
        try writeIndex([(t1, "First")])
        box.snapshot = snapshot([(t1, "cx-one", 100, "/bin/codex")])
        let store = store()
        await pump(store)
        XCTAssertEqual(store.sessions["a"]?.customTitle, "First")
        try writeIndex([(t1, "First"), (t1, "Changed in Codex")])
        await pump(store)
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Changed in Codex")
    }

    func testNothingBindsWhenTheSessionIsNotProvedToHoldOneThread() async throws {
        try writeIndex([(t1, "One"), (t2, "Two")])
        let cases: [(String, CodexHostSnapshot?)] = [
            ("nothing held", CodexHostSnapshot()),
            ("another session", snapshot([(t1, "cx-other", 100, "/bin/codex")])),
            ("two threads", snapshot([(t1, "cx-one", 100, "/bin/codex"), (t2, "cx-one", 200, "/bin/codex")])),
            ("not interactive", snapshot([(t1, "cx-one", 100, "/bin/codex exec x")])),
            ("failed look", nil),
        ]
        for (name, snap) in cases {
            box.snapshot = snap
            let store = store()
            await pump(store, times: 3)
            XCTAssertNil(store.sessions["a"]?.sessionTitle, name)
            XCTAssertNil(store.sessions["a"]?.customTitle, name)
        }
    }

    func testAThreadWithNoSavedNameChangesNothing() async throws {
        try writeIndex([(t2, "Other thread")])
        box.snapshot = snapshot([(t1, "cx-one", 100, "/bin/codex")])
        let store = store()
        await pump(store, times: 3)
        XCTAssertNil(store.sessions["a"]?.customTitle)
        XCTAssertNil(store.sessions["a"]?.sessionTitle)
    }

    func testTwoRowsOnOneTmuxSessionBindNothing() async throws {
        try writeIndex([(t1, "Shared")])
        box.snapshot = snapshot([(t1, "cx-one", 100, "/bin/codex")])
        let store = store(rows: [("a", "cx-one"), ("b", "cx-one")])
        await pump(store, times: 3)
        XCTAssertEqual(box.asked, 0, "not even asked")
        XCTAssertNil(store.sessions["a"]?.sessionTitle)
        XCTAssertNil(store.sessions["b"]?.sessionTitle)
    }

    func testAClaudeRowIsNeverAskedAbout() async throws {
        try writeIndex([(t1, "Name")])
        box.snapshot = snapshot([(t1, "cx-one", 100, "/bin/codex")])
        let store = store(agent: "claude")
        await pump(store, times: 3)
        XCTAssertEqual(box.asked, 0)
        XCTAssertNil(store.sessions["a"]?.sessionTitle)
    }

    func testARowTakesTheThreadItsPaneHoldsNotTheOneItsRecordNames() async throws {
        // The record is a nested `codex exec` the lane's agent ran: same lane name, its own thread.
        try writeIndex([(t1, "From the holder"), (t2, "From the record")])
        box.snapshot = snapshot([(t1, "cx-one", 100, "/bin/codex")])
        let store = store()
        store.sessions["a"]?.update(record: LaneStatus(agent: "codex", state: .waitingForInput, lane: "cx-one",
                                                       sessionID: t2, event: "agent-turn-complete"))
        await pump(store, times: 3)
        XCTAssertEqual(store.sessions["a"]?.sessionTitle, "From the holder")
    }

    func testTheLookIsSpacedOut() async throws {
        try writeIndex([(t1, "Name")])
        box.snapshot = snapshot([(t1, "cx-one", 100, "/bin/codex")])
        let store = store()
        await pump(store, times: 5)
        XCTAssertEqual(box.asked, 1, "one look a minute")
    }

    func testALookForARowThatChangedMeanwhileIsIgnored() async throws {
        try writeIndex([(t1, "Name")])
        let store = store()
        let asked = store.codexTmuxRows().mapValues(\.ask)
        var lane = try XCTUnwrap(store.lanes.first)
        lane.sessionName = "cx-two"
        store.sessions["a"]?.update(lane: lane)
        store.finishCodexThreadBinding(asked: asked, snapshot: snapshot([(t1, "cx-one", 100, "/bin/codex")]))
        XCTAssertNil(store.codexBindings["a"])
    }

    func testASidebarNameIsWrittenToTheHeldThreadAndHeldAgainstATitleCodexMakesJustAfter() async throws {
        try writeIndex([(t1, "Old Codex name")])
        box.snapshot = snapshot([(t1, "cx-one", 100, "/bin/codex")])
        let store = store()
        await pump(store)
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Old Codex name")
        store.rename("a", to: "Mine")
        await pump(store, times: 4)
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Mine")
        XCTAssertEqual(SessionTitle.codexNames(in: home.appendingPathComponent("session_index.jsonl"))[t1], "Mine",
                       "written to the thread the pane holds, with nothing typed")
        XCTAssertFalse(store.sessions["a"]?.titleSync.hasPending ?? true)
        XCTAssertEqual(store.sessions["a"]?.titleSync.acknowledged, "Mine", "Codex shows it")
        // A title Codex makes up just after is its own, not the person's: the row keeps its name and Codex gets it again.
        try writeIndex([(t1, "Old Codex name"), (t1, "Mine"), (t1, "Generated Title")])
        await pump(store, times: 4)
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Mine")
        XCTAssertEqual(SessionTitle.codexNames(in: home.appendingPathComponent("session_index.jsonl"))[t1], "Mine")
        // Once the hold is over, a different title is a name the person gave it in Codex, and the row follows.
        let later = Date().addingTimeInterval(AgentLaneStore.codexNameHold + 5)
        for _ in 0..<2 { store.adopt(sessionTitle: "Renamed In Codex", for: "a", now: later) }
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Renamed In Codex")
    }
}
