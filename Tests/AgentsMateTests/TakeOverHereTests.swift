import XCTest
@testable import AgentsMate
import AgentsMateStatus

/// Take Over Here decides from a snapshot of a Mac and never looks at, signals or detaches anything real: every
/// process, session and conversation here is made up.
@MainActor
final class TakeOverHereTests: XCTestCase {
    private let alpha = "01aaaaaa-1111-7222-8333-444444444444"
    private let beta = "01bbbbbb-1111-7222-8333-444444444444"
    private let started = "Mon Dec  1 09:00:00 2026"
    private let now = Date(timeIntervalSince1970: 2_000_000)

    private func process(_ pid: Int32, _ parent: Int32, _ command: String, tty: String? = nil) -> CodexHostProcess {
        .init(pid: pid, parent: parent, tty: tty, started: started, command: command)
    }

    /// The lane's own tmux session "cx-own": a shell pane (100) with a Codex below it (101) started on `alpha`,
    /// sitting on the lock screen and holding nothing.
    private func base(ownCommand: String? = nil, holders: [String: [Int32]] = [:], extra: [CodexHostProcess] = [],
                      panes: [CodexTmuxPane] = [], logs: [Int32: Date] = [:], logsKnown: Bool = true) -> CodexHostSnapshot {
        var snapshot = CodexHostSnapshot()
        let own = ownCommand ?? "/usr/local/bin/codex resume \(alpha)"
        for item in [process(100, 1, "-zsh", tty: "ttys001"), process(101, 100, own, tty: "ttys001")] + extra {
            snapshot.processes[item.pid] = item
        }
        snapshot.panes = [CodexTmuxPane(session: "cx-own", pid: 100, command: "codex")] + panes
        snapshot.holders = holders
        snapshot.lastLogAt = logs
        snapshot.logsKnown = logsKnown
        snapshot.takenAt = now
        return snapshot
    }

    private var terminalHolder: [CodexHostProcess] {
        [process(150, 1, "-zsh", tty: "ttys003"), process(200, 150, "/usr/local/bin/codex", tty: "ttys003")]
    }

    // MARK: Which conversation the lane wants

    func testTheLanesConversationIsTheOneItsCodexWasStartedWith() {
        let own = CodexTakeOver.ownThread(roots: [100], snapshot: base(), reported: nil)
        XCTAssertEqual(own, .thread(alpha))
        XCTAssertEqual(CodexTakeOver.ownThread(roots: [100], snapshot: base(), reported: alpha), .thread(alpha),
                       "a record that agrees changes nothing")
    }

    func testNothingIsGuessedWhenTheStartingIDIsMissingOrDisputed() {
        func unknown(_ own: CodexTakeOver.Own) -> Bool { if case .unknown = own { return true } else { return false } }
        XCTAssertTrue(unknown(CodexTakeOver.ownThread(roots: [100], snapshot: base(ownCommand: "/usr/local/bin/codex"), reported: alpha)),
                      "a record alone is never enough")
        XCTAssertTrue(unknown(CodexTakeOver.ownThread(roots: [100], snapshot: base(), reported: beta)), "a record for another conversation")
        XCTAssertTrue(unknown(CodexTakeOver.ownThread(roots: [], snapshot: base(), reported: nil)))
        XCTAssertTrue(unknown(CodexTakeOver.ownThread(roots: [100], snapshot: base(ownCommand: "/usr/local/bin/codex resume not-an-id"), reported: nil)))
        let two = base(extra: [process(102, 100, "/usr/local/bin/codex resume \(beta)")])
        XCTAssertTrue(unknown(CodexTakeOver.ownThread(roots: [100], snapshot: two, reported: nil)), "two Codex processes disagree")
    }

    func testALaneWhoseOwnCodexAlreadyHoldsAConversationIsNotTreatedAsLocked() {
        let snapshot = base(holders: [beta: [101]])
        guard case .unknown = CodexTakeOver.ownThread(roots: [100], snapshot: snapshot, reported: nil) else {
            return XCTFail("it may have moved on since it started")
        }
    }

    // MARK: Who holds it

    private func plan(_ snapshot: CodexHostSnapshot, busy: Bool = false) -> CodexTakeOver.Plan {
        CodexTakeOver.plan(thread: alpha, snapshot: snapshot, ownSession: "cx-own", reportedBusy: busy)
    }

    private func isMessage(_ plan: CodexTakeOver.Plan) -> Bool { if case .message = plan { return true } else { return false } }

    func testNothingHoldingItMeansContinueHere() {
        XCTAssertEqual(plan(base()), .resumeHere)
    }

    func testOneIdleCodexInATerminalIsTheOnlyProcessEnded() throws {
        let snapshot = base(holders: [alpha: [200]], extra: terminalHolder)
        let identity = CodexProcessIdentity(pid: 200, started: started, command: "/usr/local/bin/codex")
        XCTAssertEqual(plan(snapshot), .end(identity))
        XCTAssertTrue(CodexHolders.terminateScript(identity).contains("kill -TERM 200"))
    }

    func testABusyOrUnreadableOrReportedBusyHolderIsLeftAlone() {
        let held = [alpha: [Int32(200)]]
        XCTAssertTrue(isMessage(plan(base(holders: held, extra: terminalHolder, logs: [200: now.addingTimeInterval(-10)]))), "wrote to its log")
        XCTAssertTrue(isMessage(plan(base(holders: held, extra: terminalHolder + [process(300, 200, "/bin/sleep 100")]))), "running a tool")
        XCTAssertTrue(isMessage(plan(base(holders: held, extra: terminalHolder, logsKnown: false))), "idleness cannot be shown")
        XCTAssertTrue(isMessage(plan(base(holders: held, extra: terminalHolder), busy: true)), "its agent says it is mid-turn")
    }

    func testAProcessThatCannotBeTiedToOnlyThisConversationIsNeverEnded() {
        let two = base(holders: [alpha: [200], beta: [200]], extra: terminalHolder)
        XCTAssertTrue(isMessage(plan(two)), "it holds another conversation too")
        let shared = base(holders: [alpha: [200, 201]], extra: terminalHolder + [process(201, 150, "/usr/local/bin/codex", tty: "ttys003")])
        XCTAssertTrue(isMessage(plan(shared)), "two processes have it open")
        let server = base(holders: [alpha: [200]], extra: [process(200, 1, "/usr/local/bin/codex app-server", tty: "ttys003")])
        XCTAssertTrue(isMessage(plan(server)), "an app server")
        let other = base(holders: [alpha: [200]], extra: [process(200, 1, "/usr/bin/python3 tool.py", tty: "ttys003")])
        XCTAssertTrue(isMessage(plan(other)), "not a Codex")
        let unreadable = base(holders: [alpha: [999]])
        XCTAssertTrue(isMessage(plan(unreadable)), "a holder that is not in the process list")
        let app = base(holders: [alpha: [200]], extra: [process(200, 1, "/Applications/ChatGPT.app/Contents/MacOS/codex", tty: nil)])
        XCTAssertTrue(isMessage(plan(app)), "an app is never quit")
        let noTerminal = base(holders: [alpha: [200]], extra: [process(200, 1, "/usr/local/bin/codex", tty: nil)])
        XCTAssertTrue(isMessage(plan(noTerminal)), "no terminal to tie it to")
    }

    func testAnotherTmuxSessionIsAttachedAndItsClientsDetachedNeverEnded() {
        let other = [process(400, 1, "tmux-server"), process(401, 400, "-zsh"), process(402, 401, "/usr/local/bin/codex")]
        let snapshot = base(holders: [alpha: [402]], extra: other, panes: [CodexTmuxPane(session: "cx-other", pid: 401, command: "codex")])
        XCTAssertEqual(plan(snapshot), .attach(session: "cx-other", detachOthers: true))
        var grouped = snapshot
        grouped.panes.append(CodexTmuxPane(session: "cx-other-group", pid: 401, command: "codex"))
        XCTAssertEqual(plan(grouped), .attach(session: "cx-other", detachOthers: false), "a shared pane is not tied to one session's clients")
        // Even when that Codex is busy, attaching ends nothing.
        var busy = snapshot
        busy.lastLogAt[402] = now
        XCTAssertEqual(plan(busy), .attach(session: "cx-other", detachOthers: true))
    }

    func testTheLanesOwnSessionIsNeverTheHolderItDetachesFrom() {
        let snapshot = base(holders: [alpha: [101]])
        XCTAssertTrue(isMessage(plan(snapshot)))
        let name = base(holders: [alpha: [402]], extra: [process(402, 401, "/usr/local/bin/codex"), process(401, 1, "-zsh")],
                        panes: [CodexTmuxPane(session: "-bad", pid: 401, command: "codex")])
        XCTAssertTrue(isMessage(plan(name)), "a session name tmux could read as an option")
    }

    func testAStatusRecordCountsAsBusyOnlyForThatConversation() {
        func record(_ id: String, _ state: LaneState) -> LaneStatus { LaneStatus(agent: "codex", state: state, sessionID: id, event: "x") }
        XCTAssertTrue(CodexTakeOver.reportsBusy([record(alpha, .running)], thread: alpha))
        XCTAssertTrue(CodexTakeOver.reportsBusy([record(alpha.uppercased(), .permissionRequested)], thread: alpha))
        XCTAssertFalse(CodexTakeOver.reportsBusy([record(beta, .running)], thread: alpha))
        XCTAssertFalse(CodexTakeOver.reportsBusy([record(alpha, .done)], thread: alpha))
    }

    // MARK: The tmux command

    func testDetachingNamesOneSessionExactlyAndCannotEndAnything() throws {
        let absolute = try XCTUnwrap(CodexTakeOver.detachCommand(tmux: "/opt/homebrew/bin/tmux", session: "cx-other"))
        XCTAssertEqual(absolute.executable, "/opt/homebrew/bin/tmux")
        XCTAssertEqual(absolute.arguments, ["-u", "detach-client", "-s", "=cx-other"])
        let bare = try XCTUnwrap(CodexTakeOver.detachCommand(tmux: "tmux", session: "cx-other"))
        XCTAssertEqual(bare.executable, "/usr/bin/env")
        XCTAssertEqual(bare.arguments, ["tmux", "-u", "detach-client", "-s", "=cx-other"])
        for command in [absolute, bare] {
            XCTAssertFalse(command.arguments.contains { $0.contains("kill") }, "no kill-session, kill-server or kill-pane")
        }
        for bad in ["", "-t", "a:b", "a.b", "it's", "two\nlines"] {
            XCTAssertNil(CodexTakeOver.detachCommand(tmux: "tmux", session: bad), bad)
        }
    }

    // MARK: The button

    func testTheCommandHasItsOwnNameKeyAndPlaceOnTheMenu() throws {
        var state = LaneMenuState()
        XCTAssertFalse(LaneMenuPlan.commands(state).contains(.takeOverHere))
        state.canTakeOver = true
        state.canBringSession = true
        let commands = LaneMenuPlan.commands(state)
        XCTAssertTrue(commands.contains(.takeOverHere))
        XCTAssertLessThan(try XCTUnwrap(commands.firstIndex(of: .takeOverHere)), try XCTUnwrap(commands.firstIndex(of: .bringSessionHere)))
        state.isDetached = true
        state.isAttached = false
        XCTAssertTrue(LaneMenuPlan.commands(state).contains(.takeOverHere))
        XCTAssertEqual(LaneMenuCommand.takeOverHere.title(for: state), "Take Over Here")
        XCTAssertNotNil(LaneMenuCommand.takeOverHere.help(for: state))
        XCTAssertEqual(LaneMenuCommand.takeOverHere.shortcutAction, .takeOverHere)
        XCTAssertEqual(LaneShortcutBindings().binding(for: .takeOverHere), LaneKeyBinding("h", command: true, control: true))
    }

    private func store() -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "takeover.\(UUID().uuidString)."
        let codex = CommandLaneBackend.tmuxLane(
            id: "codex", displayName: "Codex", command: "codex-remote", statusAgent: "codex",
            tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-")))
        let store = AgentLaneStore(configuration: config, backends: [codex], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-takeover-\(UUID().uuidString)")!)
        store.bringSession.startsTerminals = false
        return store
    }

    func testItIsOfferedAndEnabledOnlyOnTheLockScreenAndAClickElsewhereDoesNothing() throws {
        let store = store()
        var lane = AgentLane(id: "viewer", title: "viewer", directory: URL(fileURLWithPath: "/w/view"), backendID: "codex", isClosable: true)
        lane.sessionName = "cx-view"
        store.add(lane, focus: false, open: false)
        let session = try XCTUnwrap(store.sessions["viewer"])
        XCTAssertFalse(store.canTakeOver("viewer"))
        XCTAssertFalse(store.isEnabled(.takeOverHere, for: session))
        XCTAssertFalse(store.menuState(for: session).canTakeOver)
        store.takeOverHere("viewer")
        XCTAssertNil(store.bringSession.takeOver, "no lock screen, so nothing is looked at or done")
        store.perform(.takeOverHere, on: session, openWindow: nil)
        XCTAssertNil(store.bringSession.takeOver)

        session.showsCodexLock = true
        XCTAssertTrue(store.canTakeOver("viewer"))
        XCTAssertTrue(store.isEnabled(.takeOverHere, for: session))
        XCTAssertTrue(store.menuState(for: session).canTakeOver)
    }
}
