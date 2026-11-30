import XCTest
import AgentsMateStatus
@testable import AgentsMate

private func reading(pid: Int32 = 4242, session: String = "cx-one", program: String = "codex", inMode: Bool = false,
                     dead: Bool = false, inputOff: Bool = false, readOnly: Bool = false,
                     control: Bool = false) -> TmuxPaneProof.Reading {
    .init(clientPID: pid, session: session, program: program, inMode: inMode, dead: dead, inputOff: inputOff,
          readOnly: readOnly, control: control)
}

final class AnswerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _readings: [TmuxPaneProof.Reading]? = [reading()]
    private var _asked = 0
    private var _release: CheckedContinuation<Void, Never>?
    var readings: [TmuxPaneProof.Reading]? {
        get { lock.withLock { _readings } }
        set { lock.withLock { _readings = newValue } }
    }
    var asked: Int { lock.withLock { _asked } }
    var release: CheckedContinuation<Void, Never>? {
        get { lock.withLock { _release } }
        set { lock.withLock { _release = newValue } }
    }
    func ask() -> [TmuxPaneProof.Reading]? { lock.withLock { _asked += 1; return _readings } }
}

/// What tmux's answer proves about a terminal that is itself a tmux client.
final class TmuxPaneProofTests: XCTestCase {
    private func verdict(_ readings: [TmuxPaneProof.Reading]?, pid: Int32 = 4242, session: String = "cx-one") -> TmuxPaneProof.Verdict {
        TmuxPaneProof.verdict(readings, clientPID: pid, session: session, program: "codex")
    }

    func testCodexInFrontOfThisClientsSessionIsConfirmed() {
        XCTAssertEqual(verdict([reading()]), .confirmed)
        XCTAssertEqual(verdict([reading(pid: 1, session: "other", program: "zsh"), reading()]), .confirmed)
    }

    func testAnotherProgramInFrontIsNotTheAgent() {
        for program in ["zsh", "bash", "vim", "claude", "node", "codex-remote", "Codex"] {
            XCTAssertEqual(verdict([reading(program: program)]), .notAgent, program)
        }
        XCTAssertEqual(verdict([reading(dead: true)]), .notAgent)
    }

    func testAnotherClientOrSessionIsNotConfirmed() {
        XCTAssertEqual(verdict([reading(pid: 99)]), .unconfirmed, "a client that is not this terminal's own process")
        XCTAssertEqual(verdict([reading(session: "cx-two")]), .unconfirmed, "attached to a session that is not the row's")
        XCTAssertEqual(verdict([reading(session: "cx-one-2")]), .unconfirmed, "a name that only starts the same")
        XCTAssertEqual(verdict([reading(), reading()]), .unconfirmed, "two answers for one client")
        XCTAssertEqual(verdict([]), .unconfirmed)
    }

    func testCopyModeAndAPaneThatTakesNoInputAreNotReady() {
        XCTAssertEqual(verdict([reading(inMode: true)]), .paneBusyWithMode)
        XCTAssertEqual(verdict([reading(inputOff: true)]), .unconfirmed)
        XCTAssertEqual(verdict([reading(readOnly: true)]), .unconfirmed)
        XCTAssertEqual(verdict([reading(control: true)]), .unconfirmed)
    }

    func testNoAnswerIsNotAProof() {
        XCTAssertEqual(verdict(nil), .unconfirmed, "no server, a failed or cut-off question")
    }

    func testANameTmuxCouldReadDifferentlyIsNeverAsked() {
        for name in ["a:b", "a.b", "$1", "=a", "", "a\nb"] {
            XCTAssertFalse(TmuxPaneProof.isUnambiguousSessionName(name), name)
            XCTAssertEqual(verdict([reading(session: name)], session: name), .unconfirmed)
        }
        XCTAssertTrue(TmuxPaneProof.isUnambiguousSessionName("cx-one"))
    }

    func testParsingTakesOnlyWholeLines() {
        let line = ["4242", "cx-one", "codex", "0", "0", "0", "0", "0"].joined(separator: "\t")
        XCTAssertEqual(TmuxPaneProof.parse(line + "\n"), [reading()])
        XCTAssertEqual(TmuxPaneProof.parse(""), [])
        XCTAssertNil(TmuxPaneProof.parse("4242\tcx-one\tcodex\n"))
        XCTAssertNil(TmuxPaneProof.parse("x\tcx-one\tcodex\t0\t0\t0\t0\t0\n"))
        XCTAssertNil(TmuxPaneProof.parse("no server running on /tmp/x\n"))
    }

    func testTheQuestionOnlyReadsAndNeverStartsAServer() {
        XCTAssertTrue(TmuxPaneProof.arguments.contains("list-clients"))
        for verb in ["new-session", "start-server", "attach-session", "send-keys", "kill-server"] {
            XCTAssertFalse(TmuxPaneProof.arguments.contains(verb))
        }
        XCTAssertEqual(Array(TmuxPaneProof.arguments.prefix(2)), ["-f", "/dev/null"])
    }
}

/// A Codex row in a tmux session of this Mac: its terminal runs `exec tmux attach`, so the
/// plain foreground check cannot pass, and the rename is typed only on tmux's proof.
@MainActor
final class RenameTmuxProofTests: XCTestCase {
    private var typed: [String] = []
    private let box = AnswerBox()
    private var asked: Int { box.asked }
    private var answer: [TmuxPaneProof.Reading]? {
        get { box.readings }
        set { box.readings = newValue }
    }

    private func store(agent: String = "codex", host: String? = nil) -> (AgentLaneStore, AgentLaneSession) {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "tmuxproof.\(UUID().uuidString)."
        let codex = CommandLaneBackend.tmuxLane(
            id: "codex", displayName: "Codex", command: "codex-remote", statusAgent: "codex",
            tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-")))
        let store = AgentLaneStore(configuration: config, backends: [codex], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-tmuxproof-\(UUID().uuidString)")!)
        store.bringSession.startsTerminals = false
        var lane = AgentLane(id: "a", title: "a", directory: URL(fileURLWithPath: "/w/one"), backendID: "codex", isClosable: true)
        lane.sessionName = "cx-one"
        lane.host = host
        store.add(lane, focus: false, open: false, origin: .system)
        let session = store.sessions["a"]!
        session.markStartedForTests()
        session.view.identityProvider = { _ in .init(pid: 4242, generation: 1) }
        session.pasteModeReader = { true }
        session.inputReader = { .empty }
        session.commandSink = { [unowned self] in self.typed.append($0) }
        session.update(record: LaneStatus(agent: agent, state: .waitingForInput, lane: "cx-one", event: "agent-turn-complete"))
        let box = self.box
        store.tmuxPaneReader = { _ in box.ask() }
        return (store, session)
    }

    private func settle(_ store: AgentLaneStore) async {
        for _ in 0..<50 {
            try? await Task.sleep(nanoseconds: 20_000_000)
            if store.paneChecks.isEmpty { break }
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }

    func testCodexInFrontOfTheExactClientGetsTheRenameOnce() async throws {
        let (store, session) = store()
        store.rename("a", to: "Mine")
        await settle(store)
        XCTAssertEqual(typed, ["/rename Mine"])
        XCTAssertFalse(session.titleSync.hasPending)
        store.flushPendingRenames()
        await settle(store)
        XCTAssertEqual(typed.count, 1, "typed once, and the waiting name is gone")
    }

    func testEachThingThatIsNotCodexInFrontSendsNothingAndSaysWhy() async throws {
        let cases: [(String, [TmuxPaneProof.Reading]?, String)] = [
            ("shell", [reading(program: "zsh")], "Agent rename waits: it isn’t running here"),
            ("wrapper", [reading(program: "codex-remote")], "Agent rename waits: it isn’t running here"),
            ("editor", [reading(program: "vim")], "Agent rename waits: it isn’t running here"),
            ("other agent", [reading(program: "claude")], "Agent rename waits: it isn’t running here"),
            ("copy mode", [reading(inMode: true)], "Agent rename waits: input line unclear"),
            ("another client", [reading(pid: 7)], "Agent rename waits: its tmux pane isn’t confirmed idle"),
            ("another session", [reading(session: "cx-two")], "Agent rename waits: its tmux pane isn’t confirmed idle"),
            ("failed or no server", nil, "Agent rename waits: its tmux pane isn’t confirmed idle"),
        ]
        for (name, reply, notice) in cases {
            typed = []
            answer = reply
            let (store, session) = store()
            store.rename("a", to: "Mine")
            await settle(store)
            XCTAssertEqual(typed, [], name)
            XCTAssertEqual(session.titleSync.pending, "Mine", name)
            XCTAssertEqual(session.renameNotice, notice, name)
        }
    }

    func testInputWithTextOrAnAgentThatIsBusyOrAskingSendsNothing() async throws {
        for (name, state, input) in [("text", LaneState.waitingForInput, AgentPromptLine.Reading.typed),
                                     ("unclear", .waitingForInput, .unknown),
                                     ("busy", .running, .empty),
                                     ("permission", .permissionRequested, .empty)] {
            typed = []
            answer = [reading()]
            let (store, session) = store()
            session.inputReader = { input }
            session.update(record: LaneStatus(agent: "codex", state: state, lane: "cx-one", event: "e"))
            store.rename("a", to: "Mine")
            await settle(store)
            XCTAssertEqual(typed, [], name)
            XCTAssertEqual(session.titleSync.pending, "Mine", name)
        }
    }

    func testAnUnknownStateOrAnotherAgentsRecordSendsNothing() async throws {
        let (store, session) = store()
        session.update(record: nil)
        store.rename("a", to: "Mine")
        await settle(store)
        XCTAssertEqual(asked, 0, "a row with no record of its agent is not asked about")
        XCTAssertEqual(typed, [])
        let (other, otherSession) = self.store(agent: "claude")
        other.rename("a", to: "Mine")
        await settle(other)
        XCTAssertEqual(typed, [])
        XCTAssertEqual(otherSession.titleSync.pending, "Mine")
    }

    func testTerminalWithoutPasteModeSendsNothing() async throws {
        let (store, session) = store()
        session.pasteModeReader = { false }
        store.rename("a", to: "Mine")
        await settle(store)
        XCTAssertEqual(typed, [])
        XCTAssertEqual(session.titleSync.pending, "Mine")
    }

    func testNoServerOrNoTerminalAsksNothingOrSendsNothing() async throws {
        let (store, session) = store()
        session.view.identityProvider = { _ in nil }
        store.rename("a", to: "Mine")
        await settle(store)
        XCTAssertEqual(asked, 0)
        XCTAssertEqual(typed, [])
        XCTAssertEqual(session.titleSync.pending, "Mine")
    }

    func testAnAnswerForAnotherTerminalRowOrNameIsIgnored() async throws {
        let changes: [(String, (AgentLaneStore, AgentLaneSession) -> Void)] = [
            ("terminal restarted", { _, s in s.view.identityProvider = { _ in .init(pid: 4242, generation: 2) } }),
            ("another process", { _, s in s.view.identityProvider = { _ in .init(pid: 5000, generation: 1) } }),
            ("row switched session", { s, _ in s.rowSessionChanged("a") }),
            ("waiting name changed", { s, _ in s.rename("a", to: "Newer") }),
            ("detached", { _, s in s.update(lane: { var l = s.lane; l.sessionName = "cx-two"; return l }()) }),
        ]
        for (name, change) in changes {
            typed = []
            answer = [reading()]
            let (store, session) = store()
            let box = self.box
            store.tmuxPaneReader = { _ in
                await withCheckedContinuation { box.release = $0 }
                return box.readings
            }
            store.rename("a", to: "Mine")
            for _ in 0..<50 where box.release == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertNotNil(box.release, name)
            change(store, session)
            typed = []
            box.release?.resume()
            box.release = nil
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertFalse(typed.contains("/rename Mine"), name)
        }
    }

    func testARowOnAnotherMacIsNeverAskedAbout() async throws {
        let (store, session) = store(host: "far-mac")
        store.rename("a", to: "Mine")
        await settle(store)
        XCTAssertEqual(asked, 0)
        XCTAssertEqual(typed, [])
        XCTAssertEqual(session.titleSync.pending, "Mine")
    }

    func testQuestionsAreSpacedOutAndNeverOverlap() async throws {
        let (store, _) = store()
        answer = [reading(program: "zsh")]
        store.rename("a", to: "Mine")
        for _ in 0..<5 { store.flushPendingRenames() }
        await settle(store)
        XCTAssertEqual(asked, 1)
    }
}
