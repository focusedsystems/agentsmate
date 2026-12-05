import XCTest
@testable import AgentsMate

/// A lane whose launch line ends in `exec <agent>` runs the agent as the
/// terminal's own process. Only a known agent counts as a program in front
/// there; a shell, relay or any other program never does.
final class ExecForegroundTests: XCTestCase {
    func testOnlyKnownAgentsCount() {
        for path in ["/Users/x/.local/bin/claude", "/opt/homebrew/bin/codex"] {
            XCTAssertTrue(AgentLaneSession.isAgent(executable: path), path)
        }
        for path in ["/bin/zsh", "-zsh", "/bin/sh", "/usr/bin/login", "/opt/homebrew/bin/tmux", "/usr/bin/ssh",
                     "/usr/bin/vim", "/usr/bin/less", "/bin/sleep", "claude-wrapper", ""] {
            XCTAssertFalse(AgentLaneSession.isAgent(executable: path), path)
        }
    }

    func testAnotherExecedProgramAndAnUnreadablePidAreNotAgents() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "exec /bin/sleep 5"]
        try process.run()
        defer { process.terminate() }
        usleep(200_000)
        XCTAssertFalse(AgentLaneSession.isAgent(pid: process.processIdentifier))
        XCTAssertFalse(AgentLaneSession.isAgent(pid: 999_999))
    }
}
