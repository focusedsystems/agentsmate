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

    func testShutDownTwiceAndAfterExit() {
        let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        view.startProcess(executable: "/bin/sh", args: ["-c", "exit 0"], environment: ["TERM=xterm-256color"])
        settle(0.5)
        view.shutDown()
        view.shutDown()
        XCTAssertFalse(view.process.running)
    }
}
