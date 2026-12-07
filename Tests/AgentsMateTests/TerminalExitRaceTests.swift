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

    /// Stopping from every path at once, as end of file, the exit event and a
    /// shut down do when a child closes its terminal as it exits, is safe.
    func testStoppingFromEveryPathAtOnce() {
        let queue = DispatchQueue(label: "test.hammer", attributes: .concurrent)
        for round in 0..<40 {
            let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
            view.startProcess(executable: "/bin/sh", args: ["-c", "exec </dev/null >/dev/null 2>&1; exit 0"],
                              environment: ["TERM=xterm-256color"])
            let process = view.process!
            let group = DispatchGroup()
            for _ in 0..<4 {
                queue.async(group: group) { process.terminate(); _ = process.running; _ = process.childfd }
            }
            settle(Double(round % 4) * 0.003)
            view.shutDown()
            group.wait()
        }
        settle(0.3)
    }

    func testOutputArrivesWhole() {
        final class Sink: AgentProcessDelegate {
            var bytes = 0
            func processTerminated(_ source: AgentProcess, exitCode: Int32?) {}
            func dataReceived(slice: ArraySlice<UInt8>) { bytes += slice.count }
            func getWindowSize() -> winsize { winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0) }
        }
        let sink = Sink()
        let process = AgentProcess(delegate: sink)
        process.startProcess(executable: "/bin/sh", args: ["-c", "head -c 1000000 /dev/zero | tr '\\0' x"], environment: ["TERM=dumb"])
        let deadline = Date().addingTimeInterval(20)
        while process.running, Date() < deadline { settle(0.05) }
        settle(0.3)
        XCTAssertGreaterThanOrEqual(sink.bytes, 1_000_000)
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
