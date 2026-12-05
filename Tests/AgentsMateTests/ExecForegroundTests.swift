import XCTest
@testable import AgentsMate

/// A lane whose launch line ends in `exec <program>` runs the program as the
/// terminal's own process. It counts as a program in front, so a rename can be
/// typed into it; a bare shell never does.
final class ExecForegroundTests: XCTestCase {
    func testShellsAreKnownByName() {
        for path in ["/bin/zsh", "-zsh", "/bin/bash", "/bin/sh", "/opt/homebrew/bin/fish", "/usr/bin/login", "/opt/homebrew/bin/tmux", "/usr/bin/ssh"] {
            XCTAssertTrue(AgentLaneSession.isShellOrRelay(executable: path), path)
        }
        for path in ["/Users/x/.local/bin/claude", "/opt/homebrew/bin/codex"] {
            XCTAssertFalse(AgentLaneSession.isShellOrRelay(executable: path), path)
        }
    }

    func testAnExecedProgramIsNotAShellAndAnUnreadablePidIs() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "exec /bin/sleep 5"]
        try process.run()
        defer { process.terminate() }
        let deadline = Date().addingTimeInterval(3)
        while AgentLaneSession.isShellOrRelay(pid: process.processIdentifier), Date() < deadline { usleep(20_000) }
        XCTAssertFalse(AgentLaneSession.isShellOrRelay(pid: process.processIdentifier))
        XCTAssertTrue(AgentLaneSession.isShellOrRelay(pid: 999_999))
    }
}
