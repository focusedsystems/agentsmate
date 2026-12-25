import XCTest
import AppKit
@testable import AgentsMate

@MainActor
private final class GuardRig {
    let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    var identity: AgentTerminalView.TerminalIdentity? = .init(pid: 100, generation: 1)
    var foreground: AgentTerminalView.Foreground? = .init(group: 200, leader: 200, leaderStart: 5)
    var sent: [String] = []
    let board = NSPasteboard(name: NSPasteboard.Name("agentsmate.test." + UUID().uuidString))

    init(mode: PasteMode = .hub, target: PasteTarget = .thisMac) {
        view.pasteboard = board
        view.sink = { [weak self] in self?.sent.append(String(decoding: $0, as: UTF8.self)) }
        view.identityProvider = { [weak self] _ in self?.identity }
        view.foregroundProvider = { [weak self] _ in self?.foreground }
        view.pasteConfiguration = PasteConfiguration(mode: mode, target: target, generation: 1)
    }

    func text(_ value: String) { board.clearContents(); board.setString(value, forType: .string) }
    func bracketed(_ on: Bool) { view.feed(text: on ? "\u{1b}[?2004h" : "\u{1b}[?2004l") }

    /// Pastes while something is ahead (a busy paste), then lets it finish.
    func pasteWhileBusy(_ value: String, change: () -> Void) {
        view.pasteBusy = true
        text(value)
        view.paste(self)
        XCTAssertEqual(view.pasteQueue.count, 1, "it waits")
        change()
        view.finishPaste()
    }
}

@MainActor
final class PasteGuardTests: XCTestCase {
    override func setUpWithError() throws { try requirePasteboardServer() }

    func testTextWithNothingAheadPastesAtOnceExactlyAsBefore() {
        let rig = GuardRig()
        rig.text("hello\nworld")
        rig.view.paste(self)
        XCTAssertEqual(rig.sent, ["hello\nworld"], "no bracketed mode: as typed, as today")
        rig.bracketed(true)
        rig.sent = []
        rig.view.paste(self)
        XCTAssertEqual(rig.sent, ["\u{1b}[200~hello\nworld\u{1b}[201~"])
        rig.foreground = nil
        rig.identity = nil
        rig.sent = []
        rig.view.paste(self)
        XCTAssertEqual(rig.sent.count, 1, "an immediate paste makes no checks")
    }

    func testAWaitedPasteIsEncodedWhenSentWithTheModeThenAndIsDroppedIfTheModeChanged() {
        let same = GuardRig()
        same.bracketed(true)
        same.pasteWhileBusy("a\nb") {}
        XCTAssertEqual(same.sent, ["\u{1b}[200~a\nb\u{1b}[201~"])

        let turnedOff = GuardRig()
        turnedOff.bracketed(true)
        turnedOff.pasteWhileBusy("a\nb") { turnedOff.bracketed(false) }
        XCTAssertEqual(turnedOff.sent, [], "a newline would be Return: nothing is sent")
        XCTAssertNotNil(turnedOff.view.noticeText)

        let turnedOn = GuardRig()
        turnedOn.pasteWhileBusy("one line") { turnedOn.bracketed(true) }
        XCTAssertEqual(turnedOn.sent, [], "the other way round too")
    }

    func testUnbracketedMultilineTextThatWouldHaveToWaitIsRefusedAtOnce() {
        let rig = GuardRig()
        rig.view.pasteBusy = true
        rig.text("a\nb")
        rig.view.paste(self)
        XCTAssertEqual(rig.view.pasteQueue.count, 0)
        XCTAssertEqual(rig.view.noticeText, "Paste again once the image has been sent.")
        rig.view.finishPaste()
        XCTAssertEqual(rig.sent, [])
        let single = GuardRig()
        single.pasteWhileBusy("one line") {}
        XCTAssertEqual(single.sent, ["one line"], "a single line may wait")
    }

    func testAnotherProgramTakingOverCancelsAtEveryStage() {
        let cases: [(String, (GuardRig) -> Void)] = [
            ("another process group", { $0.foreground = .init(group: 300, leader: 300, leaderStart: 5) }),
            ("another leader", { $0.foreground = .init(group: 200, leader: 201, leaderStart: 5) }),
            ("the same pid, started later", { $0.foreground = .init(group: 200, leader: 200, leaderStart: 6) }),
            ("unreadable foreground", { $0.foreground = nil }),
            ("unreadable terminal", { $0.identity = nil }),
            ("another process", { $0.identity = .init(pid: 101, generation: 1) }),
            ("a restart", { $0.identity = .init(pid: 100, generation: 2) }),
            ("a new target", { $0.view.pasteConfiguration = PasteConfiguration(mode: .hub, target: .registryMac("far-mac"), generation: 1) }),
            ("a new generation of the setting", { $0.view.pasteConfiguration = PasteConfiguration(mode: .hub, target: .thisMac, generation: 2) }),
        ]
        for (name, change) in cases {
            let rig = GuardRig()
            rig.pasteWhileBusy("text") { change(rig) }
            XCTAssertEqual(rig.sent, [], name)
            XCTAssertNotNil(rig.view.noticeText, name)
        }
    }

    func testAJobWhoseLeaderHasExitedStillCountsAsTheSameJob() {
        let rig = GuardRig()
        rig.foreground = .init(group: 200, leader: 200, leaderStart: 0)
        rig.pasteWhileBusy("kept") {}
        XCTAssertEqual(rig.sent, ["kept"])
    }

    func testEscapeIsNotSwallowedUnlessItCancelsAnUpload() {
        let rig = GuardRig()
        let esc = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                   characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        XCTAssertFalse(rig.view.handleKeyDown(esc), "idle: the agent gets its own Esc")
        rig.view.pasteBusy = true
        XCTAssertFalse(rig.view.handleKeyDown(esc), "a waiting paste is not an upload")
    }

    func testAPasteQueuedWithUnreadableStateIsNeverSent() {
        let rig = GuardRig()
        rig.foreground = nil
        rig.pasteWhileBusy("x") {}
        XCTAssertEqual(rig.sent, [])
    }

    func testWaitingPastesKeepTheirOrderAndCancellingDropsThemAll() {
        let rig = GuardRig()
        rig.view.pasteBusy = true
        for word in ["one", "two", "three"] { rig.text(word); rig.view.paste(self) }
        rig.view.finishPaste()
        XCTAssertEqual(rig.sent, ["one", "two", "three"])
        XCTAssertFalse(rig.sent.contains { $0.contains("\r") || $0.contains("\n") })

        let cancelled = GuardRig()
        cancelled.view.pasteBusy = true
        for word in ["one", "two"] { cancelled.text(word); cancelled.view.paste(self) }
        cancelled.view.cancelPaste(announce: true)
        cancelled.view.finishPaste()
        XCTAssertEqual(cancelled.sent, [])
        XCTAssertEqual(cancelled.view.noticeText, "Paste cancelled.")
    }

    func testWaitedFilePathsAreCheckedToo() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("am-\(UUID().uuidString).txt")
        try "x".write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let rig = GuardRig()
        rig.view.pasteBusy = true
        rig.board.clearContents()
        rig.board.writeObjects([url as NSURL])
        rig.view.paste(self)
        rig.foreground = .init(group: 999, leader: 999, leaderStart: 1)
        rig.view.finishPaste()
        XCTAssertEqual(rig.sent, [])
    }
}
