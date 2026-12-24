import XCTest
import AgentsMateStatus
@testable import AgentsMate

private let own = "11111111-1111-4111-8111-111111111111"

/// A tmux pane with a Codex in it, as far as typing a rename needs: the input box, a turn, a dialog that can take
/// the screen, and a person who can type, each able to happen between any two steps the app takes. tmux's
/// `if-shell -F` is decided here as tmux decides it: on the pane's state at that instant.
final class FakeCodexPane: @unchecked Sendable {
    private let lock = NSLock()
    private var state = State()
    struct State {
        var composer = ""
        var name = "Old"
        var renames = 0
        var log: [[String]] = []
        var buffers: [String: String] = [:]
        var keysToDialog = 0
        var guards = 0
    }
    var panePID: Int32 = 100
    var command = "codex"
    var inMode = false
    var dialog = false
    var turnRunning = false
    var synchronized = false
    /// Draws the input box as current Codex does, shaded, with no rules.
    var shaded = shadedByDefault
    nonisolated(unsafe) static var shadedByDefault = false
    var width = 80
    /// How many Tabs the box needs before it takes the command; 0 never takes it.
    var tabsNeeded = 1
    var paneExists = true
    /// Runs just before tmux decides the n-th guarded command (0: the paste, 1: the Tab, 2: taking it back).
    var beforeGuard: [Int: (FakeCodexPane) -> Void] = [:]
    /// How many looks at the screen pass before a paste is drawn.
    var slowDraws = 0
    private var undrawn = ""
    /// Runs just after the paste lands.
    var afterPaste: ((FakeCodexPane) -> Void)?

    var composer: String { get { lock.withLock { state.composer } } set { lock.withLock { state.composer = newValue } } }
    var name: String { lock.withLock { state.name } }
    var renames: Int { lock.withLock { state.renames } }
    var log: [[String]] { lock.withLock { state.log } }
    var keysToDialog: Int { lock.withLock { state.keysToDialog } }
    var pastes: Int { log.filter { $0.contains { $0.hasPrefix("paste-buffer") } }.count }
    var submits: Int { log.filter { $0.contains { $0.hasSuffix("Tab ; display-message -p sent") } }.count }
    /// Keys that could accept something in a dialog: none is ever sent.
    var returns: Int { log.filter { $0.first != "set-buffer" && $0.contains { $0.contains("Enter") || $0.contains("C-m") } }.count }

    var cursorX: Int { dialog ? 79 : 2 + composer.count }
    var cursorY: Int { dialog ? 6 : 2 }

    func screen() -> String {
        let head = "%3\t\(panePID)\t\(inMode ? 1 : 0)\t\(command)\t1\t\(cursorX)\t\(cursorY)\t\(synchronized ? 1 : 0)\t\(width)\n"
        let rule = String(repeating: "─", count: 80)
        if dialog {
            return head + "  Would you like to run the following command?\n\n  $ touch file\n\n\u{1B}[1m›\u{1B}[0m 1. Yes, proceed (y)\n  2. No (esc)\n  Press enter to confirm\n"
        }
        let box = composer.isEmpty ? "\u{1B}[2mAsk Codex to do anything\u{1B}[0m" : composer
        let status = turnRunning ? "• Working (3s • esc to interrupt)" : "• Done"
        let footer = turnRunning ? "  esc to interrupt" : "  ? for shortcuts"
        if shaded {
            return head + status + "\n\n\u{1B}[1m›\u{1B}[0m " + box + "\n\n  model · ~/work · \(name)\n" + footer + "\n"
        }
        return head + status + "\n" + rule + "\n\u{1B}[1m›\u{1B}[0m " + box + "\n" + rule + "\n  model · ~/work · \(name)\n" + footer + "\n"
    }

    /// Whether a tmux format condition built by ``CodexPaneRename/cursorCondition(panePID:x:y:)`` holds now.
    func holds(_ condition: String) -> Bool {
        func value(_ key: String) -> Int? {
            guard let range = condition.range(of: "#{==:#{\(key)},") else { return nil }
            return Int(condition[range.upperBound...].prefix { $0.isNumber })
        }
        return value("pane_pid") == Int(panePID) && condition.contains("#{==:#{pane_current_command},codex}") && command == "codex"
            && condition.contains("#{==:#{pane_synchronized},0}") && !synchronized && !inMode && !dialog && value("cursor_x") == cursorX && value("cursor_y") == cursorY
    }

    private func keys(_ action: () -> Void) {
        if dialog { lock.withLock { state.keysToDialog += 1 }; return }
        action()
    }

    private func perform(_ command: String) {
        let words = command.split(separator: " ").map(String.init)
        if words.first == "paste-buffer", let b = words.firstIndex(of: "-b"), b + 1 < words.count {
            let text = lock.withLock { state.buffers.removeValue(forKey: words[b + 1]) } ?? ""
            // A dialog drops a bracketed paste whole.
            guard !dialog else { return }
            if slowDraws > 0 { undrawn += text } else { composer += text }
            afterPaste?(self)
        } else if words.contains("Tab") {
            keys {
                guard composer.hasPrefix("/rename "), tabsNeeded > 0 else { return }
                tabsNeeded -= 1
                guard tabsNeeded == 0 else { return }
                lock.withLock {
                    state.name = String(state.composer.dropFirst(8))
                    state.renames += 1
                    state.composer = ""
                }
            }
        } else if words.contains("C-u") {
            keys { composer = "" }
        }
    }

    func run(_ arguments: [String]) -> String? {
        lock.withLock { state.log.append(arguments) }
        if arguments.contains("list-panes") { return paneExists ? "%3\t\(panePID)\n" : "" }
        if arguments.contains("display-message"), !arguments.contains("if-shell") {
            if !undrawn.isEmpty {
                slowDraws -= 1
                if slowDraws <= 0 { composer += undrawn; undrawn = "" }
            }
            return paneExists ? screen() : nil
        }
        if arguments.first == "set-buffer", let i = arguments.firstIndex(of: "--") {
            // tmux takes a `;` ending an argument as its separator, and `\\;` as a plain one.
            var text = arguments[i + 1]
            if text.hasSuffix("\\;") { text = text.dropLast(2) + ";" } else if text.hasSuffix(";") { text.removeLast() }
            lock.withLock { state.buffers[arguments[2]] = text }
            return ""
        }
        if arguments.first == "if-shell", arguments.count == 7 {
            let n = lock.withLock { () -> Int in defer { state.guards += 1 }; return state.guards }
            beforeGuard[n]?(self)
            guard holds(arguments[4]) else { return "held\n" }
            perform(arguments[5].components(separatedBy: " ; ")[0])
            return "sent\n"
        }
        if arguments.first == "send-keys" { keys {}; return "" }
        return ""
    }

    var runner: CodexPaneRename.Run { { [self] _, arguments in self.run(arguments) } }
}

private let noPause: @Sendable (TimeInterval) async -> Void = { _ in }

/// Reading Codex's screen, on screens a real Codex drew, and typing `/rename` only into an idle Codex whose input
/// box is empty, with nothing ever reaching a dialog.
class CodexPaneRenameTests: XCTestCase {
    private func screen(_ text: String) throws -> CodexPaneRename.Screen {
        try XCTUnwrap(CodexPaneRename.parseScreen(text))
    }

    private func deliver(_ pane: FakeCodexPane, _ name: String = "New Name", busy: Bool = false) async -> CodexPaneRename.Outcome {
        await CodexPaneRename.deliver(name: name, session: "cx-one", panePID: 100, busy: { busy }, tmux: "tmux", run: pane.runner, pause: noPause)
    }

    func testCodexsPlaceholderReadsAsAnEmptyBoxAndARunningTurnWaits() throws {
        let idle = try screen(CodexPaneScreens.idle)
        XCTAssertTrue(idle.lines.contains { $0.string.contains("Ask Codex to do anything") }, "the placeholder is drawn")
        XCTAssertEqual(CodexPaneRename.composer(in: idle)?.content, .empty)
        XCTAssertNil(CodexPaneRename.readiness(idle, panePID: idle.panePID))
        let working = try screen(CodexPaneScreens.working)
        XCTAssertEqual(CodexPaneRename.composer(in: working)?.content, .empty)
        XCTAssertEqual(CodexPaneRename.readiness(working, panePID: working.panePID), .busy, "a running turn waits for its end")
    }

    func testEverythingElseOnARealScreenWaitsAndSaysWhy() throws {
        let typed = try screen(CodexPaneScreens.typed)
        XCTAssertEqual(CodexPaneRename.composer(in: typed)?.content, .text("half typed"))
        XCTAssertEqual(CodexPaneRename.readiness(typed, panePID: typed.panePID), .typed)
        let popup = try screen(CodexPaneScreens.popup)
        XCTAssertEqual(CodexPaneRename.readiness(popup, panePID: popup.panePID), .typed, "a menu open over the box")
        let approval = try screen(CodexPaneScreens.approval)
        XCTAssertNil(CodexPaneRename.composer(in: approval))
        XCTAssertNotNil(CodexPaneRename.readiness(approval, panePID: approval.panePID))
        let vim = try screen(CodexPaneScreens.vimnormal)
        XCTAssertEqual(CodexPaneRename.readiness(vim, panePID: vim.panePID), .vimNormal)
        let copy = try screen(CodexPaneScreens.copymode)
        XCTAssertEqual(CodexPaneRename.readiness(copy, panePID: copy.panePID), .copyMode)
        var shell = try screen(CodexPaneScreens.idle)
        shell.command = "zsh"
        XCTAssertEqual(CodexPaneRename.readiness(shell, panePID: shell.panePID), .otherProgram)
        let idle = try screen(CodexPaneScreens.idle)
        XCTAssertEqual(CodexPaneRename.readiness(idle, panePID: idle.panePID + 1), .paneChanged)
        XCTAssertEqual(CodexPaneRename.readiness(nil, panePID: 1), .unreadable)
        for wait in [CodexPaneRename.Wait.busy, .copyMode, .otherProgram, .dialog, .typed, .vimNormal, .paneChanged, .unreadable] {
            XCTAssertFalse(wait.notice.localizedCaseInsensitiveContains("not running"))
        }
        XCTAssertEqual(CodexPaneRename.Wait.busy.notice, "Codex chat renamed; the open chat shows the name when this turn ends")
    }

    func testAnIdleEmptyBoxTakesTheCommandAsOnePasteAndOneTab() async {
        let pane = FakeCodexPane()
        let outcome = await deliver(pane)
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(pane.name, "New Name")
        XCTAssertEqual(pane.renames, 1)
        XCTAssertEqual(pane.pastes, 1)
        XCTAssertEqual(pane.submits, 1)
        XCTAssertTrue(pane.log.contains { $0.contains("if-shell") && $0.contains { $0.hasPrefix("paste-buffer -p") } }, "a bracketed paste, guarded")
        XCTAssertTrue(pane.log.contains { $0.contains("if-shell") && $0.contains { $0.contains(" Tab ") } }, "the Tab, guarded")
        XCTAssertEqual(pane.returns, 0, "never a Return: that is the key that accepts an approval")
    }

    func testARunningTurnByThePaneOrByTheRowsStatusWaitsWithNothingTyped() async {
        let working = FakeCodexPane()
        working.turnRunning = true
        let a = await deliver(working)
        XCTAssertEqual(a, .waiting(.busy))
        XCTAssertEqual(working.pastes + working.submits, 0)
        let status = FakeCodexPane()
        let b = await deliver(status, busy: true)
        XCTAssertEqual(b, .waiting(.busy))
        XCTAssertTrue(status.log.isEmpty, "not even looked at")
    }

    func testNothingIsTypedOverTextADialogCopyModeOrAnotherProgram() async {
        for setUp in [{ (p: FakeCodexPane) in p.composer = "draft" }, { $0.dialog = true }, { $0.inMode = true }, { $0.command = "vim" }] {
            let pane = FakeCodexPane()
            setUp(pane)
            let outcome = await deliver(pane)
            XCTAssertNotEqual(outcome, .sent)
            XCTAssertEqual(pane.pastes + pane.submits, 0)
            XCTAssertEqual(pane.keysToDialog, 0)
        }
    }

    func testAnApprovalAppearingBeforeThePasteGetsNoKey() async {
        let pane = FakeCodexPane()
        pane.beforeGuard[0] = { $0.dialog = true }
        let outcome = await deliver(pane)
        XCTAssertNotEqual(outcome, .sent)
        XCTAssertEqual(pane.keysToDialog, 0)
        XCTAssertEqual(pane.submits, 0)
        XCTAssertEqual(pane.renames, 0)
        pane.dialog = false
        XCTAssertEqual(pane.composer, "", "nothing left behind")
    }

    func testAnApprovalAppearingBetweenThePasteAndTheTabGetsNoKey() async {
        // After the paste is read back as fine, the approval takes the screen just before the Tab.
        let pane = FakeCodexPane()
        pane.beforeGuard[1] = { $0.dialog = true }
        let outcome = await deliver(pane)
        XCTAssertNotEqual(outcome, .sent)
        XCTAssertEqual(pane.keysToDialog, 0, "the Tab is held by tmux itself")
        XCTAssertEqual(pane.renames, 0)
        // And one that appears right after the paste, before it is read back.
        let early = FakeCodexPane()
        early.afterPaste = { $0.dialog = true }
        let second = await deliver(early)
        XCTAssertNotEqual(second, .sent)
        XCTAssertEqual(early.keysToDialog, 0)
        XCTAssertEqual(early.submits, 0)
    }

    func testATurnStartingInBetweenIsNotSubmitted() async {
        let pane = FakeCodexPane()
        pane.afterPaste = { $0.turnRunning = true }
        let outcome = await deliver(pane)
        XCTAssertEqual(outcome, .held(.busy))
        XCTAssertEqual(pane.submits, 0)
        XCTAssertEqual(pane.composer, "", "it held exactly the command, so it was taken back out")
    }

    func testTextThePersonTypesInBetweenIsNeverTouchedAndNothingIsSubmitted() async {
        let pane = FakeCodexPane()
        pane.afterPaste = { $0.composer += "hello" }
        let outcome = await deliver(pane)
        XCTAssertEqual(outcome, .held(.typed))
        XCTAssertEqual(pane.submits, 0)
        XCTAssertEqual(pane.composer, "/rename New Namehello", "the box no longer holds only the command: left as it is")
        let later = FakeCodexPane()
        later.beforeGuard[1] = { $0.composer += "x" }
        let second = await deliver(later)
        XCTAssertNotEqual(second, .sent)
        XCTAssertEqual(later.renames, 0, "the cursor moved, so tmux held the Tab")
        XCTAssertEqual(later.composer, "/rename New Namex")
    }

    func testASwallowedTabIsNeverRepeatedAndTheCommandComesBackOut() async {
        let pane = FakeCodexPane()
        pane.tabsNeeded = 2
        let outcome = await deliver(pane)
        XCTAssertEqual(outcome, .held(.notTaken))
        XCTAssertEqual(pane.submits, 1, "at most one Tab")
        XCTAssertEqual(pane.renames, 0)
        XCTAssertEqual(pane.composer, "", "the box held exactly the command, so it was taken back out")
    }

    func testTheRowsStatusTurningBusyAfterThePasteHoldsTheSubmit() async {
        let pane = FakeCodexPane()
        let outcome = await CodexPaneRename.deliver(name: "New Name", session: "cx-one", panePID: 100, busy: { pane.pastes > 0 },
                                                    tmux: "tmux", run: pane.runner, pause: noPause)
        XCTAssertEqual(outcome, .held(.busy))
        XCTAssertEqual(pane.submits, 0)
        XCTAssertEqual(pane.composer, "")
    }

    func testACodexSlowToDrawThePasteIsWaitedForAndOneDrawnTooLateIsTakenBackNextTime() async {
        let slow = FakeCodexPane()
        slow.slowDraws = 6
        let outcome = await deliver(slow)
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(slow.name, "New Name")
        XCTAssertEqual(slow.pastes, 1)
        let late = FakeCodexPane()
        late.slowDraws = CodexPaneRename.drawLooks + 2
        let first = await deliver(late)
        guard case .held = first else { return XCTFail("\(first)") }
        let second = await CodexPaneRename.deliver(name: "New Name", session: "cx-one", panePID: 100, pastedBefore: true,
                                                   tmux: "tmux", run: late.runner, pause: noPause)
        XCTAssertEqual(second, .waiting(.typed))
        XCTAssertEqual(late.composer, "", "the late command is taken back out")
        XCTAssertEqual(late.submits, 0)
        let third = await deliver(late)
        XCTAssertEqual(third, .sent)
    }

    func testCodexsTipGoingAwayWhileTheBoxHoldsTextIsNotAChangeButANewMessageIs() {
        func lines(_ text: [String]) -> ArraySlice<CodexPaneRename.Line> { text.map(CodexPaneRename.styled)[...] }
        // As a real Codex drew them before and after the paste.
        let before = ["› say hi", "", "• done", "  └ Tip: Use /fork to branch the current chat into a new one.", "", "  Worked for 25s", ""]
        let after = ["› say hi", "", "• done", "", "  Worked for 25s", "", ""]
        XCTAssertTrue(CodexPaneRename.sameAbove(lines(before), lines(after)))
        XCTAssertTrue(CodexPaneRename.sameAbove(lines(Array(before.dropFirst(2))), lines(after)), "a line came back at the top")
        XCTAssertFalse(CodexPaneRename.sameAbove(lines(before), lines(after.dropLast() + ["• Working"])))
        XCTAssertFalse(CodexPaneRename.sameAbove(lines(before), lines(["› say hi", "", "• done", "  src/main.swift", "  Worked for 25s"])))
        let wrapped = ["• done", "  └ Tip: Use /fork to branch the", "    current chat", "", "  Worked for 25s"]
        XCTAssertTrue(CodexPaneRename.sameAbove(lines(wrapped), lines(["• done", "", "  Worked for 25s"])))
    }

    func testPanesTypedIntoTogetherGetNothing() async {
        let pane = FakeCodexPane()
        pane.synchronized = true
        let outcome = await deliver(pane)
        XCTAssertEqual(outcome, .waiting(.synchronized))
        XCTAssertEqual(pane.pastes + pane.submits, 0)
        let later = FakeCodexPane()
        later.beforeGuard[1] = { $0.synchronized = true }
        let second = await deliver(later)
        XCTAssertNotEqual(second, .sent)
        XCTAssertEqual(later.renames, 0, "tmux itself held the key")
    }

    func testANameThatCannotBeReadBackExactlyIsNeverPasted() async {
        for name in ["日本語 Work", "Ship it \u{1F680}", "e\u{301}tude", "Fix @src", "Use $skill", String(repeating: "long ", count: 20)] {
            let pane = FakeCodexPane()
            let outcome = await deliver(pane, name)
            XCTAssertEqual(outcome, .waiting(.cannotType), name)
            XCTAssertEqual(pane.pastes, 0, name)
        }
        let accented = FakeCodexPane()
        let outcome = await deliver(accented, "Café – Über; done;")
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(accented.name, "Café – Über; done;", "a closing semicolon is text, not tmux's separator")
    }

    func testEveryWordingOfCodexsInterruptHintIsATurnAndAColourIsNotDimText() throws {
        for hint in ["esc twice to interrupt", "f12 to interrupt"] {
            let text = CodexPaneScreens.working.replacingOccurrences(of: "esc to interrupt", with: hint)
            let shown = try screen(text)
            XCTAssertEqual(CodexPaneRename.readiness(shown, panePID: shown.panePID), .busy, hint)
        }
        XCTAssertEqual(CodexPaneRename.styled("\u{1B}[38;2;2;2;2mx\u{1B}[48;5;2my\u{1B}[2mz\u{1B}[22mw").dim, [false, false, true, false])
    }

    func testAPaneThatIsGoneOrHoldsAnotherProcessIsNotTypedInto() async {
        let gone = FakeCodexPane()
        gone.paneExists = false
        let outcome = await deliver(gone)
        XCTAssertEqual(outcome, .waiting(.paneChanged))
        let other = FakeCodexPane()
        other.panePID = 555
        let moved = await deliver(other)
        XCTAssertEqual(moved, .waiting(.paneChanged))
        XCTAssertEqual(other.pastes, 0)
    }

    func testTheNameGoesInAsOneLiteralLineThatStaysARename() async {
        let pane = FakeCodexPane()
        _ = await deliver(pane, "Two\nLines\u{1B}[2J\tEnter C-c")
        XCTAssertEqual(pane.name, "Two Lines [2J Enter C-c", "no control characters, and key names are only text")
        XCTAssertEqual(CodexPaneRename.renameCommand("  /model  x"), "/rename /model x", "always Codex's rename")
        let typed = pane.log.first { $0.first == "set-buffer" }
        XCTAssertEqual(typed?.last, "/rename Two Lines [2J Enter C-c", "a buffer's literal text, never send-keys")
        XCTAssertFalse(pane.log.contains { $0.first == "send-keys" && $0.contains { $0.contains("Lines") } })
    }
}

/// A row renamed in the sidebar: the name is written to its Codex chat, then typed into the Codex open in its pane.
/// Every rule again on the box current Codex draws, shaded with no rules.
final class CodexPaneRenameShadedTests: CodexPaneRenameTests {
    override func setUp() { super.setUp(); FakeCodexPane.shadedByDefault = true }
    override func tearDown() { FakeCodexPane.shadedByDefault = false; super.tearDown() }
}

@MainActor
final class CodexPaneRenameStoreTests: XCTestCase {
    private let box = RulesBox()
    private var home: URL!
    private let sent = SentNames()
    private let pane = FakeCodexPane()

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("codex-pane-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: home) }

    private var index: URL { home.appendingPathComponent("session_index.jsonl") }
    private var statusDir: LaneStatusDirectory { LaneStatusDirectory(url: home.appendingPathComponent("lanes", isDirectory: true)) }

    /// The row's own status, as the lane's Codex reports it.
    private func report(_ state: LaneState) throws {
        try statusDir.write(LaneStatus(agent: "codex", state: state, lane: "cx-one", sessionID: own, event: "agent-turn-complete"))
    }

    private func writeIndex(_ names: [(String, String)]) throws {
        let text = names.map { #"{"id":"\#($0.0)","thread_name":"\#($0.1)","updated_at":"x"}"# }.joined(separator: "\n") + "\n"
        try text.write(to: index, atomically: true, encoding: .utf8)
    }

    /// A pane of `cx-one` with a shell and, below it, a Codex: holding `thread`, or nothing (a daemon client).
    private func snapshot(holding thread: String?) -> CodexHostSnapshot {
        var snap = CodexHostSnapshot()
        snap.panes = [CodexTmuxPane(session: "cx-one", pid: 100, command: "codex")]
        snap.processes[100] = CodexHostProcess(pid: 100, parent: 1, tty: "ttys001", started: "s", command: "-zsh")
        snap.processes[101] = CodexHostProcess(pid: 101, parent: 100, tty: "ttys001", started: "s", command: "/bin/codex")
        if let thread { snap.holders[thread] = [101] } else {
            snap.processes[300] = CodexHostProcess(pid: 300, parent: 1, tty: nil, started: "s", command: "/bin/codex app-server --listen unix://")
            snap.holders[own] = [300]
        }
        return snap
    }

    private func store(attached: Bool = true, host: String? = nil) -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "codexpane.\(UUID().uuidString)."
        let backend = CommandLaneBackend.tmuxLane(
            id: "codex", displayName: "Codex", command: "codex-remote", statusAgent: "codex",
            tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-"), tmux: "tmux"))
        let store = AgentLaneStore(configuration: config, backends: [backend], statusFeed: LaneStatusFeed(directory: statusDir),
                                   defaults: UserDefaults(suiteName: "agentsmate-codexpane-\(UUID().uuidString)")!)
        store.bringSession.startsTerminals = false
        store.transcripts.environment = ["CODEX_HOME": home.path]
        let box = self.box
        store.codexHolderReader = { box.ask($0) }
        let sent = self.sent
        let home = self.home!
        store.codexThreadRenamer = { thread, name in
            sent.add(thread, name)
            return CodexThreadRename.rename(thread: thread, to: name, environment: ["CODEX_HOME": home.path])
        }
        store.codexPaneTmux = pane.runner
        store.codexPanePause = noPause
        var lane = AgentLane(id: "a", title: "one", directory: URL(fileURLWithPath: "/w/one"), backendID: "codex", isClosable: true)
        lane.sessionName = "cx-one"
        lane.host = host
        store.add(lane, focus: false, open: false, origin: .system)
        if attached { store.sessions["a"]?.markStartedForTests() }
        return store
    }

    private func pump(_ store: AgentLaneStore, until done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(15)
        while !done(), Date() < deadline {
            store.statusFeed?.reload()
            store.refreshTranscripts()
            _ = store.startCodexThreadBinding()
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    func testASidebarRenameIsWrittenAtOnceAndShownInTheOpenCodexWhenItsTurnEnds() async throws {
        try writeIndex([(own, "Old")])
        box.snapshot = snapshot(holding: own)
        pane.turnRunning = true
        try report(.running)
        let store = store()
        await pump(store) { store.codexBindings["a"] != nil && store.sessions["a"]?.record?.state == .running }
        let started = Date()
        store.rename("a", to: "Release Work")
        await pump(store) { SessionTitle.codexNames(in: index)[own] == "Release Work" && store.sessions["a"]?.renameNotice != nil }
        XCTAssertEqual(SessionTitle.codexNames(in: index)[own], "Release Work", "written where Codex reads it, at once")
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertEqual(store.sessions["a"]?.renameNotice, CodexPaneRename.Wait.busy.notice)
        XCTAssertEqual(pane.pastes + pane.submits, 0, "nothing is typed while a turn runs")
        // The pane shows the turn over but the row's status still says running: still nothing.
        pane.turnRunning = false
        await pump(store) { false }
        XCTAssertEqual(pane.pastes + pane.submits, 0)
        try report(.waitingForInput)
        await pump(store) { pane.renames == 1 }
        XCTAssertEqual(pane.name, "Release Work", "shown by the Codex already open once its turn ended")
        XCTAssertNil(store.sessions["a"]?.renameNotice)
        XCTAssertNil(store.codexPaneWants["a"])
        await pump(store) { false }
        XCTAssertEqual(pane.renames, 1, "never twice")
        XCTAssertEqual(pane.submits, 1)
    }

    func testAPaneWithTextTypedWaitsSaysWhyAndGoesOnceTheBoxIsEmpty() async throws {
        try writeIndex([(own, "Old")])
        box.snapshot = snapshot(holding: own)
        pane.composer = "draft"
        let store = store()
        await pump(store) { store.codexBindings["a"] != nil }
        store.rename("a", to: "Later")
        await pump(store) { store.sessions["a"]?.renameNotice != nil }
        XCTAssertEqual(store.sessions["a"]?.renameNotice, CodexPaneRename.Wait.typed.notice)
        XCTAssertEqual(pane.pastes, 0)
        pane.composer = ""
        await pump(store) { pane.renames == 1 }
        XCTAssertEqual(pane.name, "Later")
        XCTAssertNil(store.sessions["a"]?.renameNotice)
    }

    func testARowNotOpenHereIsWrittenAtOnceAndTypedWhenItIsOpened() async throws {
        try writeIndex([(own, "Old")])
        box.snapshot = snapshot(holding: own)
        let store = store(attached: false)
        await pump(store) { store.codexBindings["a"] != nil }
        store.rename("a", to: "Opened Later")
        await pump(store) { SessionTitle.codexNames(in: index)[own] == "Opened Later" }
        await pump(store) { store.sessions["a"]?.renameNotice != nil }
        XCTAssertEqual(store.sessions["a"]?.renameNotice, "Codex chat renamed; the open chat shows the name once this row is open here")
        XCTAssertEqual(pane.pastes, 0)
        store.sessions["a"]?.markStartedForTests()
        await pump(store) { pane.renames == 1 }
        XCTAssertEqual(pane.name, "Opened Later")
    }

    func testANameTheDaemonTookIsStillTypedIntoTheOpenCodexThatHoldsTheThreadItself() async throws {
        try writeIndex([(own, "Old")])
        box.snapshot = snapshot(holding: own)
        let store = store()
        let home = self.home!
        store.codexThreadRenamer = { thread, name in
            _ = CodexThreadRename.rename(thread: thread, to: name, environment: ["CODEX_HOME": home.path])
            return .live
        }
        await pump(store) { store.codexBindings["a"] != nil }
        store.rename("a", to: "Both Ways")
        await pump(store) { pane.renames == 1 }
        XCTAssertEqual(pane.name, "Both Ways")
        XCTAssertEqual(pane.submits, 1)
    }

    func testANewerNameReplacesOneStillWaitingToBeTyped() async throws {
        try writeIndex([(own, "Old")])
        box.snapshot = snapshot(holding: own)
        pane.composer = "draft"
        let store = store()
        await pump(store) { store.codexBindings["a"] != nil }
        store.rename("a", to: "First")
        await pump(store) { store.codexPaneWants["a"]?.name == "First" }
        store.rename("a", to: "Second")
        await pump(store) { store.codexPaneWants["a"]?.name == "Second" }
        pane.composer = ""
        await pump(store) { pane.renames >= 1 }
        XCTAssertEqual(pane.name, "Second")
        XCTAssertEqual(pane.renames, 1)
    }

    func testANameThatCannotBeTypedStaysQueuedSaysWhyAndIsLookedAtOnlyNowAndThen() async throws {
        try writeIndex([(own, "Old")])
        box.snapshot = snapshot(holding: own)
        let store = store()
        await pump(store) { store.codexBindings["a"] != nil }
        store.rename("a", to: "日本語")
        await pump(store) { store.sessions["a"]?.renameNotice == CodexPaneRename.Wait.cannotType.notice }
        XCTAssertEqual(store.sessions["a"]?.renameNotice, "Codex chat renamed; the open chat shows the name once it is reopened, as it can’t be typed there")
        XCTAssertEqual(store.codexPaneWants["a"]?.name, "日本語", "still queued")
        XCTAssertGreaterThan(store.codexPaneWants["a"]?.retryAt ?? .distantPast, Date().addingTimeInterval(50))
        XCTAssertEqual(pane.pastes, 0)
    }

    func testACommandCodexDoesNotTakeStaysQueuedAndGoesAtALaterTry() async throws {
        try writeIndex([(own, "Old")])
        box.snapshot = snapshot(holding: own)
        pane.tabsNeeded = 0
        let store = store()
        store.codexPaneRetryScale = 1000
        await pump(store) { store.codexBindings["a"] != nil }
        store.rename("a", to: "Not Taken")
        await pump(store) { store.codexPaneWants["a"]?.tries == 1 }
        XCTAssertEqual(pane.submits, 1)
        XCTAssertEqual(pane.composer, "")
        XCTAssertEqual(SessionTitle.codexNames(in: index)[own], "Not Taken", "the chat itself has the name")
        XCTAssertEqual(store.sessions["a"]?.renameNotice, CodexPaneRename.Wait.notTaken.notice)
        XCTAssertGreaterThan(store.codexPaneWants["a"]?.retryAt ?? .distantPast, Date().addingTimeInterval(1000))
        await pump(store) { pane.pastes > 1 }
        XCTAssertEqual(pane.pastes, 1, "not at every sweep")
        pane.tabsNeeded = 1
        store.codexPaneWants["a"]?.retryAt = Date()
        await pump(store) { pane.renames == 1 }
        XCTAssertEqual(pane.name, "Not Taken")
        XCTAssertEqual(pane.submits, 2, "one Tab for each paste")
        await pump(store) { store.codexPaneWants["a"] == nil }
        XCTAssertNil(store.codexPaneWants["a"])
        XCTAssertNil(store.sessions["a"]?.renameNotice)
    }

    func testANameIsNeverDroppedHoweverOftenItCouldNotBeSubmitted() async throws {
        try writeIndex([(own, "Old")])
        box.snapshot = snapshot(holding: own)
        // A turn starts after every paste, and is over again by the next try.
        pane.afterPaste = { $0.turnRunning = true }
        let store = store()
        await pump(store) { store.codexBindings["a"] != nil }
        store.rename("a", to: "Again")
        for tries in 1...5 {
            await pump(store) { store.codexPaneWants["a"]?.tries == tries }
            XCTAssertEqual(store.codexPaneWants["a"]?.tries, tries)
            XCTAssertEqual(store.sessions["a"]?.renameNotice, CodexPaneRename.Wait.busy.notice, "the row says why")
            XCTAssertEqual(pane.submits, 0)
            XCTAssertEqual(pane.composer, "")
            if tries == 5 { pane.afterPaste = nil }
            pane.turnRunning = false
            store.codexPaneWants["a"]?.retryAt = Date()
        }
        await pump(store) { pane.renames == 1 }
        XCTAssertEqual(pane.name, "Again")
        XCTAssertEqual((1...7).map(AgentLaneStore.codexPaneRetry(after:)), [5, 10, 20, 40, 60, 60, 60])
    }

    func testADaemonClientCodexIsRenamedInItsPaneAndNothingIsWrittenForAGuessedThread() async throws {
        try writeIndex([(own, "Old")])
        box.snapshot = snapshot(holding: nil)
        let store = store()
        await pump(store) { store.codexDaemonPanes["a"] != nil }
        XCTAssertNil(store.codexBindings["a"], "the daemon's thread is never taken for the pane's")
        pane.turnRunning = true
        store.rename("a", to: "Through The Pane")
        await pump(store) { store.codexPaneWants["a"] != nil && store.sessions["a"]?.renameNotice != nil }
        XCTAssertEqual(store.sessions["a"]?.titleSync.pending, "Through The Pane", "kept, also over a restart, until it is typed")
        XCTAssertEqual(store.sessions["a"]?.renameNotice, "Rename queued: the open Codex chat gets the name when this turn ends")
        pane.turnRunning = false
        await pump(store) { pane.renames == 1 }
        await pump(store) { store.sessions["a"]?.titleSync.hasPending == false }
        XCTAssertEqual(store.sessions["a"]?.titleSync.hasPending, false)
        XCTAssertEqual(pane.name, "Through The Pane")
        XCTAssertEqual(sent.all.count, 0, "nothing written for a thread that is not known")
        XCTAssertEqual(SessionTitle.codexNames(in: index)[own], "Old")
    }

    func testOnlyAChatWithNoNameYetHoldsTheSidebarNameAgainstALaterTitle() async throws {
        // A chat with a name already: a later different title is the person's, and the row follows it.
        try writeIndex([(own, "Old")])
        box.snapshot = snapshot(holding: own)
        let store = store()
        await pump(store) { store.codexBindings["a"] != nil }
        store.rename("a", to: "Sidebar")
        await pump(store) { store.sessions["a"]?.sessionTitle == "Sidebar" }
        await pump(store) { store.sessions["a"]?.titleSync.isAwaiting == false }
        XCTAssertNil(store.sessions["a"]?.titleSync.heldName)
        _ = CodexThreadRename.rename(thread: own, to: "Typed In Codex", environment: ["CODEX_HOME": home.path])
        await pump(store) { store.sessions["a"]?.customTitle == "Typed In Codex" }
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Typed In Codex")
        XCTAssertEqual(SessionTitle.codexNames(in: index)[own], "Typed In Codex", "not written over")
    }

    func testAHeldNameGivesWayAtOnceToARenameThePersonTypedInCodex() async throws {
        try "".write(to: index, atomically: true, encoding: .utf8)
        box.snapshot = snapshot(holding: own)
        let store = store()
        await pump(store) { store.codexBindings["a"] != nil }
        store.rename("a", to: "Sidebar")
        await pump(store) { store.sessions["a"]?.titleSync.heldName == "Sidebar" }
        XCTAssertEqual(store.sessions["a"]?.titleSync.heldName, "Sidebar", "a new chat may still get a made-up title")
        // The person types /rename in Codex: Codex records the command, then writes the name.
        try #"["rename"]"#.write(to: home.appendingPathComponent("slash_command_usage.json"), atomically: true, encoding: .utf8)
        store.codexPaneTypedAt = Date(timeIntervalSinceNow: -60)
        _ = CodexThreadRename.rename(thread: own, to: "Person Typed", environment: ["CODEX_HOME": home.path])
        await pump(store) { store.sessions["a"]?.customTitle == "Person Typed" }
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Person Typed")
        XCTAssertEqual(SessionTitle.codexNames(in: index)[own], "Person Typed")
    }

    func testAHeldNameIsSentAgainOverATitleCodexMadeUp() async throws {
        try "".write(to: index, atomically: true, encoding: .utf8)
        box.snapshot = snapshot(holding: own)
        let store = store()
        await pump(store) { store.codexBindings["a"] != nil }
        store.rename("a", to: "Sidebar")
        await pump(store) { store.sessions["a"]?.titleSync.heldName == "Sidebar" }
        _ = CodexThreadRename.rename(thread: own, to: "Made Up Title", environment: ["CODEX_HOME": home.path])
        await pump(store) { SessionTitle.codexNames(in: index)[own] == "Sidebar" && store.codexPaneWants["a"] == nil }
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Sidebar")
        XCTAssertEqual(SessionTitle.codexNames(in: index)[own], "Sidebar")
    }

    func testANameReadBackBeforeItsWriteEndsIsStillHeldAndTypedIntoThePane() async throws {
        try "".write(to: index, atomically: true, encoding: .utf8)
        box.snapshot = snapshot(holding: own)
        let store = store()
        let home = self.home!
        // Codex shows the name, and a sweep reads it, before the write is known to be done.
        store.codexThreadRenamer = { [weak store] thread, name in
            let outcome = CodexThreadRename.rename(thread: thread, to: name, environment: ["CODEX_HOME": home.path])
            for _ in 0..<100 {
                if await MainActor.run(body: { store?.sessions["a"]?.sessionTitle == name }) { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            return outcome
        }
        await pump(store) { store.codexBindings["a"] != nil }
        store.rename("a", to: "Sidebar")
        await pump(store) { store.sessions["a"]?.titleSync.heldName == "Sidebar" && pane.renames == 1 }
        XCTAssertEqual(store.sessions["a"]?.titleSync.heldName, "Sidebar", "a new chat may still get a made-up title")
        XCTAssertEqual(pane.name, "Sidebar", "the open chat is given the name too")
    }

    func testANameAnotherMacGaveTheRowIsGivenToTheChatOpenHere() async throws {
        try writeIndex([(own, "Old")])
        box.snapshot = snapshot(holding: own)
        let store = store()
        await pump(store) { store.codexBindings["a"] != nil && store.sessions["a"]?.sessionTitle == "Old" }
        store.takeName(SharedLaneList.Lane(id: "a", title: "From The Laptop", backendID: "codex", titleUpdated: Date()))
        await pump(store) { pane.renames == 1 }
        XCTAssertEqual(SessionTitle.codexNames(in: index)[own], "From The Laptop")
        XCTAssertEqual(pane.name, "From The Laptop")
    }

    func testANameAnotherMacMadeForACopyIsNotGivenToTheChat() async throws {
        try writeIndex([(own, "Chat Title")])
        box.snapshot = snapshot(holding: own)
        let store = store()
        store.takeName(SharedLaneList.Lane(id: "a", title: "one 2", backendID: "codex", titleUpdated: Date()))
        await pump(store) { store.sessions["a"]?.customTitle == "Chat Title" }
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Chat Title")
        XCTAssertEqual(sent.all.count, 0)
        XCTAssertEqual(pane.pastes, 0)
    }

    func testARowOnAnotherMacSaysTheMacItRunsOnGivesTheName() async throws {
        let store = store(host: "other-mac")
        store.rename("a", to: "Far Away")
        XCTAssertEqual(store.sessions["a"]?.renameNotice, "Rename queued: the Mac this Codex chat runs on gives it the name")
        XCTAssertEqual(pane.pastes, 0)
        XCTAssertEqual(sent.all.count, 0)
    }
}
