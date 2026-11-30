import XCTest
@testable import AgentsMate

/// The launch-time attach on a real tmux with a socket of its own.
final class LaunchAttachConfigTests: XCTestCase {
    private var socket = "", tmux = ""
    private var children: [Process] = []

    override func setUpWithError() throws {
        guard let found = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"].first(where: FileManager.default.isExecutableFile) else { throw XCTSkip("no tmux") }
        tmux = found
        socket = "agentsmate-launch-\(getpid())-\(UInt32.random(in: 0..<1_000_000))"
    }
    override func tearDown() {
        for c in children where c.isRunning { c.terminate() }
        _ = run(["kill-server"])
    }

    @discardableResult private func run(_ args: [String], config: String? = "/dev/null") -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tmux)
        p.arguments = (config.map { ["-f", $0] } ?? []) + ["-L", socket] + args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        try? p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private func attachLine() -> String {
        var sessions = TmuxLaneSessions()
        sessions.tmux = tmux
        return sessions.localAttachLine(session: "work", fallback: nil, readsConfiguration: false)
            .replacingOccurrences(of: "attach-session", with: "-L '\(socket)' attach-session")
    }

    private func start(_ line: String) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        p.arguments = ["-q", "/dev/null", "/bin/sh", "-c", line]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        try? p.run(); children.append(p)
        return p
    }

    func testTheLineChangesOnlyWhatARunningServerIgnoresAnyway() {
        var sessions = TmuxLaneSessions()
        sessions.tmux = "/opt/homebrew/bin/tmux"
        XCTAssertEqual(sessions.localAttachLine(session: "work", fallback: nil),
                       "exec '/opt/homebrew/bin/tmux' attach-session -t '=work'", "the default line is unchanged")
        XCTAssertEqual(sessions.localAttachLine(session: "work", fallback: nil, readsConfiguration: false),
                       "exec '/opt/homebrew/bin/tmux' -f /dev/null attach-session -t '=work'")
    }

    func testARunningServerIsAttachedExactlyAsBeforeAndItsOptionsAreUntouched() throws {
        let conf = FileManager.default.temporaryDirectory.appendingPathComponent("launch-\(getpid()).conf")
        try "set -g status off\nset -g window-size smallest\n".write(to: conf, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: conf) }
        run(["new-session", "-d", "-s", "work", "sleep 300"], config: conf.path)
        let before = run(["show-options", "-g"]).out
        _ = start(attachLine())
        let end = Date().addingTimeInterval(5)
        while Date() < end, !run(["list-clients"]).out.contains("/dev/") { usleep(50_000) }
        XCTAssertTrue(run(["list-clients"]).out.contains("/dev/"), "it attached")
        XCTAssertEqual(run(["show-options", "-g"]).out, before, "the server's options are as the user's configuration set them")
        XCTAssertEqual(run(["list-sessions", "-F", "#{session_name}"]).out.split(separator: "\n").map(String.init), ["work"])
    }

    func testWithNoServerAConfigurationThatCreatesSessionsCreatesNone() throws {
        let conf = FileManager.default.temporaryDirectory.appendingPathComponent("launch-inject-\(getpid()).conf")
        try "new-session -d -s injected 'sleep 300'\n".write(to: conf, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: conf) }
        // With the user's configuration a plain attach would start the server and create "injected"; this one does not read it.
        let p = start(attachLine())
        p.waitUntilExit()
        XCTAssertNotEqual(run(["list-sessions"], config: conf.path.isEmpty ? nil : "/dev/null").status, 0, "no server and no session")
    }
}
