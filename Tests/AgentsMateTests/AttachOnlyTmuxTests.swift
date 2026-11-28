import XCTest
@testable import AgentsMate

/// The attach line run against a real tmux, on a socket of its own that the
/// test creates and removes. Skipped where tmux is not installed.
final class AttachOnlyTmuxTests: XCTestCase {
    private var socket = ""
    private var tmux = ""
    private var children: [Process] = []

    override func setUpWithError() throws {
        guard let found = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"].first(where: FileManager.default.isExecutableFile) else {
            throw XCTSkip("tmux is not installed")
        }
        tmux = found
        socket = "agentsmate-test-\(getpid())-\(UInt32.random(in: 0..<1_000_000))"
    }

    override func tearDown() {
        for child in children where child.isRunning { child.terminate() }
        _ = run(["kill-server"])
    }

    @discardableResult
    private func run(_ args: [String]) -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tmux)
        p.arguments = ["-u", "-f", "/dev/null", "-L", socket] + args
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        try? p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private func identity(_ name: String) -> AttachOnly.TmuxIdentity? {
        AttachOnly.identity(named: name, in: run(["list-sessions", "-F", "#{session_name}\t#{session_id}\t#{session_created}"]).out)
    }

    private func line(_ identity: AttachOnly.TmuxIdentity?, sizing: AttachOnly.Sizing = .ignoreSize) -> String? {
        guard case .attach(let line) = AttachOnly.plan(kind: "tmux", host: "h", identity: identity, thisMac: ["h"], tmux: tmux, sizing: sizing, socket: socket) else { return nil }
        return line
    }

    /// Run `line` in a pseudo-terminal, as a terminal pane would.
    private func start(_ line: String) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        p.arguments = ["-q", "/dev/null", "/bin/sh", "-c", line]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        try? p.run()
        children.append(p)
        return p
    }

    private func waitFor(_ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(5)
        while Date() < end { if condition() { return true }; usleep(50_000) }
        return condition()
    }

    func testAttachesTheLiveSessionByIdAsAnIgnoreSizeClient() throws {
        run(["new-session", "-d", "-s", "work", "-x", "120", "-y", "30", "sleep 300"])
        let id = try XCTUnwrap(identity("work"))
        _ = start(try XCTUnwrap(line(id)))
        XCTAssertTrue(waitFor { self.run(["list-clients", "-F", "#{client_flags}"]).out.contains("ignore-size") })
        // With no other client, an ignore-size client still sizes the window (measured), so size is not asserted here.
        XCTAssertEqual(run(["list-sessions", "-F", "#{session_name}"]).out.split(separator: "\n").map(String.init), ["work"])
    }

    func testAnEndedSessionCreatesNothingAndLeavesNoServer() throws {
        run(["new-session", "-d", "-s", "work", "sleep 300"])
        let id = try XCTUnwrap(identity("work"))
        let attach = try XCTUnwrap(line(id))
        run(["kill-server"])
        let p = start(attach)
        p.waitUntilExit()
        XCTAssertNotEqual(p.terminationStatus, 0)
        XCTAssertNotEqual(run(["list-sessions"]).status, 0, "no server and no session came from the attach")
        XCTAssertFalse(run(["list-sessions"]).out.contains("work"))
    }

    func testASessionRecreatedUnderTheSameNameIsNotAttached() throws {
        run(["new-session", "-d", "-s", "work", "sleep 300"])
        let old = try XCTUnwrap(identity("work"))
        let attach = try XCTUnwrap(line(old))
        run(["kill-session", "-t", "=work"])
        run(["new-session", "-d", "-s", "work", "sleep 300"])
        run(["new-session", "-d", "-s", "other", "sleep 300"])
        let p = start(attach)
        p.waitUntilExit()
        XCTAssertNotEqual(p.terminationStatus, 0)
        XCTAssertEqual(run(["list-clients"]).out.trimmingCharacters(in: .whitespacesAndNewlines), "", "no client attached to the new session")
    }

    func testTheLineSurvivesAnSSHShapedHopThroughAnotherShell() throws {
        run(["new-session", "-d", "-s", "work", "sleep 300"])
        let id = try XCTUnwrap(identity("work"))
        guard case .attach(let outer) = AttachOnly.plan(kind: "tmux", host: "far", identity: id, thisMac: ["h"], tmux: tmux, ssh: fakeSSH(), socket: socket) else { return XCTFail() }
        _ = start(outer)
        XCTAssertTrue(waitFor { self.run(["list-clients", "-F", "#{client_flags}"]).out.contains("attached") })
    }

    /// An ssh stand-in that, like ssh, hands its last argument to a shell.
    private func fakeSSH() -> String {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("fake-ssh-\(getpid())-\(UInt32.random(in: 0..<1_000_000))").path
        try? "#!/bin/sh\nfor last; do :; done\nexec /bin/sh -c \"$last\"\n".write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o700)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        return path
    }
}
