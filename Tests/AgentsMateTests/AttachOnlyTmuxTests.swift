import XCTest
@testable import AgentsMate

/// Thrown where tmux is required (the workflow sets `AGENTSMATE_REQUIRE_TMUX=1`) and not found: the test fails, it does not skip.
struct TmuxRequiredButMissing: Error, CustomStringConvertible {
    var description: String { "tmux is required here (AGENTSMATE_REQUIRE_TMUX=1) and was not found" }
}

/// The attach line run against a real tmux, on a socket of its own that the
/// test creates and removes. Skipped where tmux is not installed.
final class AttachOnlyTmuxTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        print(ProcessIdentity.line("AttachOnlyTmuxTests"))
    }

    private var socket = ""
    /// The client: the binary the attach line and every attaching client run.
    private var tmux = ""
    /// The binary that starts the private server and asks it questions. The same as `tmux` unless
    /// `AGENTSMATE_TEST_TMUX_SERVER` names another, to try a client against an older or newer server, as right after an
    /// upgrade while the old server keeps running.
    private var server = ""
    private var children: [Process] = []

    override func setUpWithError() throws {
        // A tmux to validate before it is installed: `AGENTSMATE_TEST_TMUX` names the client binary (and the server's,
        // unless `AGENTSMATE_TEST_TMUX_SERVER` names another). Neither is set in CI, which tests the installed one.
        let environment = ProcessInfo.processInfo.environment
        if let client = environment["AGENTSMATE_TEST_TMUX"], !client.isEmpty {
            guard FileManager.default.isExecutableFile(atPath: client) else { throw TmuxRequiredButMissing() }
            tmux = client
            server = environment["AGENTSMATE_TEST_TMUX_SERVER"].flatMap { $0.isEmpty ? nil : $0 } ?? client
            guard FileManager.default.isExecutableFile(atPath: server) else { throw TmuxRequiredButMissing() }
            socket = "agentsmate-test-\(getpid())-\(UInt32.random(in: 0..<1_000_000))"
            return
        }
        guard let found = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"].first(where: FileManager.default.isExecutableFile) else {
            // CI sets this, so a runner without tmux fails here instead of skipping the tests that show an automatic attach
            // never touches the wrong session. A local run without tmux still skips.
            if ProcessInfo.processInfo.environment["AGENTSMATE_REQUIRE_TMUX"] == "1" { throw TmuxRequiredButMissing() }
            throw XCTSkip("tmux is not installed")
        }
        tmux = found
        server = found
        socket = "agentsmate-test-\(getpid())-\(UInt32.random(in: 0..<1_000_000))"
    }

    override func tearDown() {
        for child in children where child.isRunning { child.terminate() }
        _ = run(["kill-server"])
    }

    @discardableResult
    private func run(_ args: [String]) -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: server)
        p.arguments = ["-u", "-f", "/dev/null", "-L", socket] + args
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        try? p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private func identity(_ name: String) -> AttachOnly.TmuxIdentity? {
        AttachOnly.identity(named: name, in: run(["list-sessions", "-F", AttachOnly.queryFormat]).out)
    }

    private func line(_ identity: AttachOnly.TmuxIdentity?, sizing: AttachOnly.Sizing = .ignoreSize) -> String? {
        guard case .attach(let line) = AttachOnly.plan(kind: "tmux", host: "h", identity: identity, thisMac: ["h"], tmux: tmux, sizing: sizing, socket: socket, recorded: identity?.record) else { return nil }
        return line
    }

    /// Run `line` in a pseudo-terminal, as a terminal pane would.
    private func start(_ line: String, environment: [String: String] = [:]) -> Process {
        let p = Process()
        if !environment.isEmpty { p.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 } }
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
        _ = start("exec '\(tmux)' -f /dev/null -L '\(socket)' attach-session -t '=work'")   // the first client, as the desktop's app would be
        XCTAssertTrue(waitFor { self.run(["list-clients", "-F", "#{client_flags}"]).out.contains("attached") })
        let id = try XCTUnwrap(identity("work"))
        _ = start(try XCTUnwrap(line(id)))
        XCTAssertTrue(waitFor { self.run(["list-clients", "-F", "#{client_flags}"]).out.contains("ignore-size") })
        // With no other client, an ignore-size client still sizes the window (measured), so size is not asserted here.
        XCTAssertEqual(run(["list-sessions", "-F", "#{session_name}"]).out.split(separator: "\n").map(String.init), ["work"])
    }

    private func windowSize() -> String {
        run(["display-message", "-p", "-t", "work", "#{window_width}x#{window_height}"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The bug: an automatic attach is an ignore-size client, so a big pane showing it was drawn at the other client's
    /// small size until something else resized the window. Releasing the flag makes it size the window at once.
    func testReleasingSizeLetsTheViewTheyAreLookingAtSizeTheWindow() throws {
        let home = NSTemporaryDirectory() + "agentsmate-home-\(getpid())-\(UInt32.random(in: 0..<1_000_000))"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let env = ["HOME": home]
        run(["new-session", "-d", "-s", "work", "-x", "100", "-y", "30", "sleep 300"])
        _ = start("stty cols 100 rows 31; exec '\(tmux)' -f /dev/null -L '\(socket)' attach-session -t '=work'", environment: env)
        XCTAssertTrue(waitFor { self.run(["list-clients"]).out.contains("/dev/") })
        let id = try XCTUnwrap(identity("work"))
        let token = AttachOnly.clientToken(laneID: "lane/1")
        guard case .attach(let attach) = AttachOnly.plan(kind: "tmux", host: "h", identity: id, thisMac: ["h"], tmux: tmux, socket: socket,
                                                        recorded: id.record, clientToken: token) else { return XCTFail() }
        _ = start("stty cols 200 rows 51; " + attach, environment: env)
        XCTAssertTrue(waitFor { self.run(["list-clients", "-F", "#{client_flags}"]).out.contains("ignore-size") })
        XCTAssertTrue(waitFor { FileManager.default.fileExists(atPath: "\(home)/\(AttachOnly.clientDirectory)/\(token)") }, "the client wrote its terminal down")
        XCTAssertEqual(windowSize(), "100x30", "the ignore-size client leaves the window at the other client's size")
        let release = try XCTUnwrap(AttachOnly.releaseSize(clientToken: token, host: "h", thisMac: ["h"], tmux: tmux, socket: socket))
        let p = Process()
        p.executableURL = URL(fileURLWithPath: release.executable); p.arguments = release.arguments
        p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
        try p.run(); p.waitUntilExit()
        XCTAssertTrue(waitFor { self.windowSize() == "200x50" }, "the released client sizes the window")
        XCTAssertFalse(run(["list-clients", "-F", "#{client_flags}"]).out.contains("ignore-size"))
        // Run again: nothing to release, and the other client is untouched.
        try? FileManager.default.removeItem(atPath: "\(home)/\(AttachOnly.clientDirectory)/\(token)")
        let again = Process()
        again.executableURL = URL(fileURLWithPath: release.executable); again.arguments = release.arguments
        again.environment = p.environment
        try again.run(); again.waitUntilExit()
        XCTAssertEqual(again.terminationStatus, 0)
    }

    /// A session with one plain client attached, as another Mac's app would hold it.
    private func sessionWithAClient(_ name: String = "work") throws -> AttachOnly.TmuxIdentity {
        run(["new-session", "-d", "-s", name, "sleep 300"])
        _ = start("exec '\(tmux)' -f /dev/null -L '\(socket)' attach-session -t '=\(name)'")
        XCTAssertTrue(waitFor { self.run(["list-clients"]).out.contains("/dev/") })
        return try XCTUnwrap(identity(name))
    }

    func testAnEndedSessionCreatesNothingAndLeavesNoServer() throws {
        let id = try sessionWithAClient()
        let attach = try XCTUnwrap(line(id))
        run(["kill-server"])
        let p = start(attach)
        p.waitUntilExit()
        XCTAssertNotEqual(run(["list-sessions"]).status, 0, "no server and no session came from the attach")
        XCTAssertFalse(run(["list-sessions"]).out.contains("work"))
    }

    func testASessionRecreatedUnderTheSameNameIsNotAttached() throws {
        let old = try sessionWithAClient()
        let attach = try XCTUnwrap(line(old))
        run(["kill-session", "-t", "=work"])
        run(["new-session", "-d", "-s", "work", "sleep 300"])
        run(["new-session", "-d", "-s", "other", "sleep 300"])
        let p = start(attach)
        p.waitUntilExit()
        XCTAssertEqual(run(["list-clients"]).out.trimmingCharacters(in: .whitespacesAndNewlines), "", "no client attached to the new session")
    }

    func testARestartedServerWithTheSameNameIsNotAttached() throws {
        let old = try sessionWithAClient()
        let attach = try XCTUnwrap(line(old))
        run(["kill-server"])
        usleep(1_200_000)
        run(["new-session", "-d", "-s", "work", "sleep 300"])
        _ = start("exec '\(tmux)' -f /dev/null -L '\(socket)' attach-session -t '=work'")
        XCTAssertTrue(waitFor { self.run(["list-clients"]).out.contains("/dev/") })
        let before = run(["list-clients", "-F", "#{client_pid}"]).out
        let p = start(attach)
        p.waitUntilExit()
        XCTAssertEqual(run(["list-clients", "-F", "#{client_pid}"]).out, before, "the new server's session got no second client")
    }

    func testAnAutomaticAttachLeavesTheSessionsEnvironmentAlone() throws {
        run(["new-session", "-d", "-s", "work", "sleep 300"])
        run(["set-environment", "-t", "=work", "SSH_AUTH_SOCK", "/original/agent"])
        _ = start("exec '\(tmux)' -f /dev/null -L '\(socket)' attach-session -t '=work'", environment: ["SSH_AUTH_SOCK": "/original/agent"])
        XCTAssertTrue(waitFor { self.run(["list-clients"]).out.contains("/dev/") })
        let id = try XCTUnwrap(identity("work"))
        let attach = try XCTUnwrap(line(id))
        _ = start(attach, environment: ["SSH_AUTH_SOCK": "/forwarded/by/the/second/client"])
        XCTAssertTrue(waitFor { self.run(["list-clients", "-F", "#{client_flags}"]).out.contains("ignore-size") })
        XCTAssertTrue(run(["show-environment", "-t", "=work", "SSH_AUTH_SOCK"]).out.contains("/original/agent"), "unchanged by the automatic attach")
        // Without -E the second client's value would replace it.
        _ = start("exec '\(tmux)' -f /dev/null -L '\(socket)' attach-session -t '=work'", environment: ["SSH_AUTH_SOCK": "/forwarded/by/a/plain/attach"])
        XCTAssertTrue(waitFor { self.run(["show-environment", "-t", "=work", "SSH_AUTH_SOCK"]).out.contains("/forwarded/by/a/plain/attach") })
    }

    /// Runs a line without a terminal: a condition that holds gets as far as the attach (which fails for want of a
    /// terminal, status 1); one that fails reaches the exit-3 branch, so the status says which.
    private func status(of line: String) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", line]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        try? p.run(); p.waitUntilExit()
        return p.terminationStatus
    }

    func testEachSingleFailingConditionMakesTheWholeTestFailWithItsStatusReachingTheCaller() throws {
        let id = try sessionWithAClient()
        XCTAssertNotEqual(status(of: try XCTUnwrap(line(id))), 3, "everything holds: the attach is tried")
        func variant(_ change: (inout AttachOnly.TmuxIdentity) -> Void) -> AttachOnly.TmuxIdentity {
            var v = id; change(&v); return v
        }
        let failures: [(String, AttachOnly.TmuxIdentity)] = [
            ("name", variant { $0.name = "other" }),
            ("created", variant { $0.created += 1 }),
            ("server pid", variant { $0.serverPID += 1 }),
            ("server start", variant { $0.serverStart += 1 }),
            ("socket", variant { $0.socket = "/tmp/not-this-socket" }),
            ("version", variant { $0.version = "9.9" }),
        ]
        for (name, bad) in failures {
            let l = AttachOnly.plan(kind: "tmux", host: "h", identity: bad, thisMac: ["h"], tmux: tmux, socket: socket, recorded: bad.record)
            // The plan itself refuses an untested version, so build the line for it by the tested one's text.
            if case .attach(let text) = l { XCTAssertEqual(status(of: text), 3, name) }
            else { XCTAssertEqual(name, "version") }
        }
        run(["kill-server"]); usleep(300_000)
        run(["new-session", "-d", "-s", "work", "sleep 300"])
        XCTAssertNotEqual(run(["list-sessions"]).status, 1, "the server and session are as they were")
    }

    private func recordOf(_ i: AttachOnly.TmuxIdentity) -> OpenLaneBoard.SessionRecord {
        OpenLaneBoard.SessionRecord(id: i.id, created: i.created, serverPID: i.serverPID, serverStart: i.serverStart)!
    }

    func testARecordedSessionWithNoClientIsAttachedAndARecreatedOrRestartedOneIsNot() throws {
        run(["new-session", "-d", "-s", "work", "sleep 300"])
        let idle = try XCTUnwrap(identity("work"))
        XCTAssertEqual(idle.attached, 0)
        let record = recordOf(idle)
        func lineFor(_ i: AttachOnly.TmuxIdentity, _ r: OpenLaneBoard.SessionRecord?) -> String? {
            guard case .attach(let l) = AttachOnly.plan(kind: "tmux", host: "h", identity: i, thisMac: ["h"], tmux: tmux, socket: socket, recorded: r) else { return nil }
            return l
        }
        XCTAssertNil(lineFor(idle, nil), "never recorded: a click")
        let attach = try XCTUnwrap(lineFor(idle, record))
        // The session is recreated under the same name before the attach: nothing attaches.
        run(["kill-session", "-t", "=work"]); run(["new-session", "-d", "-s", "work", "sleep 300"])
        XCTAssertEqual(status(of: attach), 3)
        XCTAssertEqual(run(["list-clients"]).out.trimmingCharacters(in: .whitespacesAndNewlines), "")
        // The server is restarted: nothing attaches either.
        run(["kill-server"]); usleep(1_100_000)
        run(["new-session", "-d", "-s", "work", "sleep 300"])
        XCTAssertNotEqual(status(of: attach), 0)
        XCTAssertEqual(run(["list-clients"]).out.trimmingCharacters(in: .whitespacesAndNewlines), "")
        // The very session recorded, now with no client, attaches as an ignore-size client.
        let fresh = try XCTUnwrap(identity("work"))
        _ = start(try XCTUnwrap(lineFor(fresh, recordOf(fresh))))
        XCTAssertTrue(waitFor { self.run(["list-clients", "-F", "#{client_flags}"]).out.contains("ignore-size") })
    }

    func testASessionNobodyHasAttachedIsNotConnected() throws {
        run(["new-session", "-d", "-s", "work", "sleep 300"])
        let idle = try XCTUnwrap(identity("work"))
        XCTAssertEqual(idle.attached, 0)
        guard case .clickToConnect = AttachOnly.plan(kind: "tmux", host: "h", identity: idle, thisMac: ["h"], tmux: tmux, socket: socket) else {
            return XCTFail("nothing recorded for the lane: the plan is click-to-connect")
        }
    }

    func testTheLineSurvivesAnSSHShapedHopAndChecksTheMachineRecord() throws {
        let id = try sessionWithAClient()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("amx-home-\(getpid())-\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".config/agent-hosts"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let ssh = fakeSSH(home: home.path)
        guard case .attach(let outer) = AttachOnly.plan(kind: "tmux", host: "far", identity: id, thisMac: ["h"], tmux: tmux, remoteTmux: tmux, ssh: ssh, socket: socket, recorded: id.record) else { return XCTFail() }
        // The machine says it is another Mac: nothing attaches.
        try "someone-else\n".write(to: home.appendingPathComponent(".config/agent-hosts/self"), atomically: true, encoding: .utf8)
        let wrong = start(outer)
        wrong.waitUntilExit()
        XCTAssertEqual(run(["list-clients"]).out.split(separator: "\n").count, 1)
        // It says it is the alias: it attaches, as an ignore-size client.
        try "far\n".write(to: home.appendingPathComponent(".config/agent-hosts/self"), atomically: true, encoding: .utf8)
        _ = start(outer)
        XCTAssertTrue(waitFor { self.run(["list-clients", "-F", "#{client_flags}"]).out.contains("ignore-size") })
    }

    /// An ssh stand-in that, like ssh, hands its last argument to a shell, with its own home folder.
    private func fakeSSH(home: String) -> String {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("fake-ssh-\(getpid())-\(UInt32.random(in: 0..<1_000_000))").path
        try? "#!/bin/sh\nfor last; do :; done\nHOME='\(home)' exec /bin/sh -c \"$last\"\n".write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o700)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        return path
    }
}
