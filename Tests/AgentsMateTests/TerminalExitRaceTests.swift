import XCTest
@testable import AgentsMate

/// A pane closed or replaced while its child exits must not crash.
@MainActor
final class TerminalExitRaceTests: XCTestCase {
    private func settle(_ seconds: TimeInterval) {
        let done = expectation(description: "settled")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { done.fulfill() }
        wait(for: [done], timeout: seconds + 5)
    }

    func testShutDownWhileChildExitsManyTimes() {
        for round in 0..<60 {
            var view: AgentTerminalView? = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
            view?.startProcess(executable: "/bin/sh", args: ["-c", "exit 0"], environment: ["TERM=xterm-256color"])
            // Spread the teardown from before the exit to just after it.
            settle(Double(round % 6) * 0.004)
            view?.shutDown()
            view = nil
        }
        settle(0.5)
    }

    func testReleasingWithoutShutDownWhileChildExits() {
        for round in 0..<60 {
            var view: AgentTerminalView? = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
            view?.startProcess(executable: "/bin/sh", args: ["-c", "exit 0"], environment: ["TERM=xterm-256color"])
            settle(Double(round % 6) * 0.004)
            view = nil
        }
        settle(0.5)
    }

    /// A child's exit is seen twice by SwiftTerm: as end of file on a
    /// background queue and as a process event on the main queue. Both stop
    /// the same process object, so a view kept alive while many children
    /// exit must not trap inside it.
    func testManyChildrenExitingUnderLiveViews() {
        var views: [AgentTerminalView] = []
        for _ in 0..<150 {
            let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
            view.startWatchedProcess(executable: "/bin/sh", args: ["-c", "exit 0"], environment: ["TERM=xterm-256color"])
            views.append(view)
        }
        let deadline = Date().addingTimeInterval(20)
        while views.contains(where: { $0.process.running }), Date() < deadline {
            settle(0.05)
        }
        XCTAssertFalse(views.contains { $0.process.running })
        for view in views { view.shutDown() }
        settle(0.3)
    }

    /// The guard against SwiftTerm's own race needs its exit source to be
    /// found; if a SwiftTerm release renames it, this fails instead of the
    /// guard quietly doing nothing.
    func testTheChildExitSourceOfSwiftTermIsFound() {
        let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        view.startProcess(executable: "/bin/sh", args: ["-c", "sleep 5"], environment: ["TERM=xterm-256color"])
        XCTAssertNotNil(AgentTerminalView.childMonitor(of: view.process))
        view.shutDown()
    }

    func testShutDownTwiceAndAfterExit() {
        let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        view.startProcess(executable: "/bin/sh", args: ["-c", "exit 0"], environment: ["TERM=xterm-256color"])
        settle(0.5)
        view.shutDown()
        view.shutDown()
        XCTAssertFalse(view.process.running)
    }

    /// A child that lets go of its terminal and then exits is reaped, and the
    /// pane is told it ended, though SwiftTerm stopped watching at end of file.
    func testAChildThatClosesItsTerminalBeforeExitingIsReaped() {
        let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let ended = expectation(description: "ended")
        view.onChildExit = { ended.fulfill() }
        view.startWatchedProcess(executable: "/bin/sh",
                                 args: ["-c", "exec </dev/null >/dev/null 2>&1; sleep 0.6; exit 3"],
                                 environment: ["TERM=xterm-256color"])
        let pid = view.process.shellPid
        wait(for: [ended], timeout: 10)
        XCTAssertTrue(view.childReaped)
        XCTAssertEqual(waitpid(pid, nil, WNOHANG), -1, "the child is no longer a zombie")
    }

    /// One killed by a signal after letting go of its terminal is reaped too.
    func testAChildKilledAfterClosingItsTerminalIsReaped() {
        let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let ended = expectation(description: "ended")
        view.onChildExit = { ended.fulfill() }
        view.startWatchedProcess(executable: "/bin/sh", args: ["-c", "exec </dev/null >/dev/null 2>&1; exec sleep 30"],
                                 environment: ["TERM=xterm-256color"])
        let pid = view.process.shellPid
        settle(0.5)
        kill(pid, SIGKILL)
        wait(for: [ended], timeout: 10)
        XCTAssertEqual(waitpid(pid, nil, WNOHANG), -1)
    }

    /// Shutting down ends a child that SwiftTerm no longer counts as running.
    func testShutDownEndsAChildThatClosedItsTerminal() {
        let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        view.startWatchedProcess(executable: "/bin/sh", args: ["-c", "exec </dev/null >/dev/null 2>&1; exec sleep 30"],
                                 environment: ["TERM=xterm-256color"])
        let pid = view.process.shellPid
        settle(0.5)
        view.shutDown()
        settle(1.0)
        XCTAssertTrue(view.childReaped)
        XCTAssertEqual(waitpid(pid, nil, WNOHANG), -1)
    }
}
