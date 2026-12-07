import XCTest
@testable import AgentsMate

final class ClaudeAttachWatcherTests: XCTestCase {
    func testTheSessionsScreenIsTheWordAgentsAmongTheFirstFour() {
        XCTAssertTrue(ClaudeAttachWatcher.isSessionsScreen(["claude", "agents"]))
        XCTAssertTrue(ClaudeAttachWatcher.isSessionsScreen(["/usr/bin/node", "/x/claude", "agents", "--all"]))
        XCTAssertFalse(ClaudeAttachWatcher.isSessionsScreen(["claude", "attach", "ab12cd34"]))
        XCTAssertFalse(ClaudeAttachWatcher.isSessionsScreen(["a", "b", "c", "d", "agents"]), "a fifth word is not the screen")
        XCTAssertFalse(ClaudeAttachWatcher.isSessionsScreen(["claude", "myagents"]))
        XCTAssertFalse(ClaudeAttachWatcher.isSessionsScreen([]))
    }

    func testItReadsArgumentsAndChildrenWithoutStartingAProcess() throws {
        XCTAssertFalse(ProcessInspector.arguments(of: getpid()).isEmpty)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        defer { process.terminate(); process.waitUntilExit() }
        XCTAssertTrue(ProcessInspector.children(of: getpid()).contains(process.processIdentifier))
        XCTAssertEqual(ProcessInspector.arguments(of: process.processIdentifier), ["/bin/sleep", "30"])
    }

    // MARK: Forking real processes

    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("watcher-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    /// An executable script named `claude` that records its pid and waits, so its arguments are `/bin/sh <path> <word>`.
    private func fakeClaude() throws -> URL {
        let script = folder.appendingPathComponent("claude")
        try "#!/bin/sh\nsleep 30\nexit 0\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    /// A shell standing for the lane's terminal: after a moment it forks `claude <word>` as a child and waits.
    private func lane(running word: String, after delay: String = "0.4") throws -> Process {
        let script = try fakeClaude()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep \(delay); \"$0\" \(word) & echo $! > \"$0.\(word).pid\"; wait", script.path]
        try process.run()
        addTeardownBlock { if process.isRunning { process.terminate() } }
        return process
    }

    private func pid(of word: String, timeout: TimeInterval = 5) -> pid_t? {
        let file = folder.appendingPathComponent("claude.\(word).pid")
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let text = try? String(contentsOf: file, encoding: .utf8), let value = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) { return value }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return nil
    }

    private func isRunning(_ pid: pid_t) -> Bool { !ProcessInspector.arguments(of: pid).isEmpty }

    private func isGone(_ pid: pid_t, within timeout: TimeInterval = 5) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if !isRunning(pid) { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    func testAForkedChildWithAgentsInItsArgumentsIsEnded() throws {
        let terminal = try lane(running: "agents")
        let watcher = ClaudeAttachWatcher(pid: terminal.processIdentifier)
        defer { watcher.stop() }
        let child = try XCTUnwrap(pid(of: "agents"), "the fake sessions screen started")
        XCTAssertTrue(isGone(child), "the sessions screen was ended")
    }

    func testAChildWithoutAgentsIsLeftAlone() throws {
        let terminal = try lane(running: "attach")
        let watcher = ClaudeAttachWatcher(pid: terminal.processIdentifier)
        defer { watcher.stop() }
        let child = try XCTUnwrap(pid(of: "attach"))
        Thread.sleep(forTimeInterval: 4)
        XCTAssertTrue(isRunning(child), "an attach is not touched")
        terminal.terminate()
        _ = kill(child, SIGKILL)
    }

    func testItStopsWhenTheProcessExits() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 0.3"]
        try process.run()
        let watcher = ClaudeAttachWatcher(pid: process.processIdentifier)
        XCTAssertTrue(watcher.isWatching)
        process.waitUntilExit()
        let end = Date().addingTimeInterval(5)
        while watcher.isWatching, Date() < end { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertFalse(watcher.isWatching)
    }

    func testAStoppedWatcherEndsNothing() throws {
        let terminal = try lane(running: "agents", after: "0.6")
        let watcher = ClaudeAttachWatcher(pid: terminal.processIdentifier, delays: [0, 0.1, 0.3, 1])
        watcher.stop()
        watcher.stop()
        XCTAssertFalse(watcher.isWatching)
        let child = try XCTUnwrap(pid(of: "agents"))
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(isRunning(child), "a stopped watcher ends nothing")
        terminal.terminate()
        _ = kill(child, SIGKILL)
    }
}

import AgentsMateStatus

final class BoardScriptSpawnTests: XCTestCase {
    func testTheBoardsOwnMacSkipsThePerAppLookup() {
        let marks = AgentBoard.Marks()
        XCTAssertTrue(AgentBoard.script(marks: marks).contains("PlistBuddy"))
        XCTAssertFalse(AgentBoard.script(marks: marks, listsApps: false).contains("PlistBuddy"))
        XCTAssertFalse(AgentBoard.script(marks: marks, listsApps: false).contains("ps -ax"))
    }
}
