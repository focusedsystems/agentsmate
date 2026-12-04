import XCTest
@testable import AgentsMate

final class ClaudeAttachGuardTests: XCTestCase {
    private func lane() -> AgentLane {
        var lane = AgentLane(id: "x", title: "X", directory: URL(fileURLWithPath: "/w/thimble"), backendID: "bg")
        lane.agentSessionID = "7c4cc4bb"
        return lane
    }

    func testAnAttachRunsUnderTheGuardByDefaultForEveryApp() {
        let backend = ClaudeBackgroundLaneBackend(id: "bg")
        XCTAssertTrue(backend.keepsToOwnSession)
        let line = backend.launch(for: lane(), shell: "/bin/zsh").arguments.last ?? ""
        XCTAssertTrue(line.hasPrefix(ClaudeAttachGuard.prefix), line)
        XCTAssertTrue(line.hasSuffix("exec claude attach '7c4cc4bb'"), line)
    }

    func testAnAppCanTurnTheGuardOff() {
        var backend = ClaudeBackgroundLaneBackend(id: "bg")
        backend.keepsToOwnSession = false
        XCTAssertEqual(backend.launch(for: lane(), shell: "/bin/zsh").arguments.last, "exec claude attach '7c4cc4bb'")
    }

    func testANewSessionIsGuardedJustBeforeItsAttach() {
        let line = ClaudeBackgroundLaneBackend.startLine(claude: "claude", name: "thimble", arguments: [], guarded: true)
        XCTAssertTrue(line.hasSuffix(ClaudeAttachGuard.prefix + "exec claude attach \"$id\""), line)
        XCTAssertFalse(ClaudeBackgroundLaneBackend.startLine(claude: "claude", name: "thimble", arguments: []).contains("ps -ax"))
    }

    func testTheGuardIsValidShellAndNeverNamesTheScreenOrASession() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("guard-\(UUID().uuidString).sh")
        try (ClaudeAttachGuard.prefix + "exit 0\n").write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-n", file.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertFalse(ClaudeAttachGuard.prefix.contains(" agents"), "the watcher's own command line must not match")
        XCTAssertFalse(ClaudeAttachGuard.prefix.contains("claude "), "it runs no Claude command")
    }

    private func list(_ entries: [[String: Any]]) -> Data { (try? JSONSerialization.data(withJSONObject: entries)) ?? Data() }

    func testOnlyAnExactOverEntryIsProofTheSessionEnded() {
        XCTAssertEqual(ClaudeSessionEnd.judge(list([["id": "7c4cc4bb", "state": "done"]]), id: "7c4cc4bb"), .ended)
        XCTAssertEqual(ClaudeSessionEnd.judge(list([["id": "7c4cc4bb", "state": "stopped"]]), id: "7c4cc4bb"), .ended)
        XCTAssertEqual(ClaudeSessionEnd.judge(list([["id": "7c4cc4bb", "state": "done", "pid": 42]]), id: "7c4cc4bb"), .running)
        XCTAssertEqual(ClaudeSessionEnd.judge(list([["id": "7c4cc4bb", "state": "working", "pid": 42]]), id: "7c4cc4bb"), .running)
        XCTAssertEqual(ClaudeSessionEnd.judge(list([["id": "7c4cc4bb", "state": "blocked"]]), id: "7c4cc4bb"), .running)
    }

    func testAnythingElseKeepsTheRow() {
        XCTAssertEqual(ClaudeSessionEnd.judge(nil, id: "7c4cc4bb"), .unconfirmed, "a failed read")
        XCTAssertEqual(ClaudeSessionEnd.judge(Data("not json".utf8), id: "7c4cc4bb"), .unconfirmed)
        XCTAssertEqual(ClaudeSessionEnd.judge(list([]), id: "7c4cc4bb"), .unconfirmed, "a missing entry is not proof")
        XCTAssertEqual(ClaudeSessionEnd.judge(list([["id": "7c4cc4b", "state": "done"]]), id: "7c4cc4bb"), .unconfirmed, "never part of an id")
        XCTAssertEqual(ClaudeSessionEnd.judge(list([["id": "7c4cc4bb", "state": "done"], ["id": "7c4cc4bb", "state": "done"]]), id: "7c4cc4bb"), .unconfirmed)
        XCTAssertEqual(ClaudeSessionEnd.judge(list([["id": "7c4cc4bb", "state": "mystery"]]), id: "7c4cc4bb"), .unconfirmed)
    }

    func testClosingAClaudeLaneIsOnByDefault() {
        XCTAssertTrue(AgentLaneStore.Configuration(termProgram: "t").closesClaudeLaneWhenSessionEnds)
    }
}
