import XCTest
@testable import AgentsMate

private let nonce = "0123456789abcdef"

final class TmuxHubProbeTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        print(ProcessIdentity.line("TmuxHubProbeTests"))
    }

    private func board(_ keys: [String] = ["work"]) -> Data {
        var b = OpenLaneBoard()
        b.replay(keys.map { .init(.open, OpenLaneKey(kind: "tmux", host: "hub-mac", session: $0)!) })
        return try! b.encoded()
    }

    private func reply(sessions: String, board: Data?, nonce n: String = nonce) -> Data {
        var s = "AMX-\(n)-1\n\(sessions)AMX-\(n)-2\n"
        if let board { s += "F\n" + String(decoding: board, as: UTF8.self) }
        s += "\nAMX-\(n)-3\n"
        return Data(s.utf8)
    }

    private let line = "work\t$3\t1700000000\t4242\t1699999000\t/private/tmp/tmux-501/default\t1\t3.8\t120\t30\n"

    func testTheQueryIsOneCommandWithTheAutomaticOptionsAndTheMachineRecordCheck() throws {
        let q = try XCTUnwrap(AttachOnly.combinedQuery(name: "work", host: "far", appID: "ca.example.app", nonce: nonce, thisMac: ["laptop"]))
        XCTAssertEqual(q.executable, "/usr/bin/ssh")
        for needle in ["ForwardAgent=no", "ClearAllForwardings=yes", "ControlPath=none", "StrictHostKeyChecking=yes", "-a", "-x"] { XCTAssertTrue(q.arguments.contains(needle), needle) }
        let remote = try XCTUnwrap(q.arguments.last)
        XCTAssertTrue(remote.contains("agent-hosts/self") && remote.contains("/opt/homebrew/bin/tmux") && remote.contains("list-sessions"))
        XCTAssertTrue(remote.contains("head -c \(OpenLaneBoard.maximumBytes + 1)"), "the board read is bounded on the host too")
        XCTAssertNil(AttachOnly.combinedQuery(name: "work", host: "far", appID: "ca.example.app", nonce: "short", thisMac: []))
        XCTAssertNil(AttachOnly.combinedQuery(name: "a b", host: "far", appID: "ca.example.app", nonce: nonce, thisMac: []))
        XCTAssertNil(AttachOnly.combinedQuery(name: "work", host: "far", appID: "bad id;", nonce: nonce, thisMac: []))
    }

    func testBothHalvesParseAndAnythingMissingOrMalformedIsNoAnswer() {
        let good = AttachOnly.parseCombined(reply(sessions: line, board: board()), nonce: nonce, name: "work")
        guard case .live(let identity)? = good?.liveness else { return XCTFail() }
        XCTAssertEqual(identity.serverPID, 4242)
        XCTAssertEqual(good?.board.openKeys.count, 1)
        guard case .absent? = AttachOnly.parseCombined(reply(sessions: "", board: board()), nonce: nonce, name: "work")?.liveness else { return XCTFail("no session: not running") }
        XCTAssertNil(AttachOnly.parseCombined(reply(sessions: line, board: nil), nonce: nonce, name: "work"), "no board")
        XCTAssertNil(AttachOnly.parseCombined(reply(sessions: line, board: board(), nonce: "ffffffffffffffff"), nonce: nonce, name: "work"), "wrong nonce")
        XCTAssertNil(AttachOnly.parseCombined(Data("AMX-\(nonce)-1\n".utf8), nonce: nonce, name: "work"), "cut off")
        XCTAssertNil(AttachOnly.parseCombined(reply(sessions: line, board: Data("{{{".utf8)), nonce: nonce, name: "work"), "malformed board")
        XCTAssertNil(AttachOnly.parseCombined(reply(sessions: line + line, board: board()), nonce: nonce, name: "work"), "ambiguous session")
        XCTAssertNil(AttachOnly.parseCombined(reply(sessions: "work\tgarbage\n", board: board()), nonce: nonce, name: "work"), "malformed session line")
        XCTAssertNil(AttachOnly.parseCombined(reply(sessions: line, board: Data("{\"version\":2,\"revision\":0}".utf8)), nonce: nonce, name: "work"), "a newer board is not acted on")
        var withTail = reply(sessions: line, board: board()); withTail.append(Data("extra".utf8))
        XCTAssertNil(AttachOnly.parseCombined(withTail, nonce: nonce, name: "work"), "anything after the last marker")
        XCTAssertNil(AttachOnly.parseCombined(Data(repeating: 0x20, count: OpenLaneBoard.maximumBytes + 70_000), nonce: nonce, name: "work"))
    }

    func testTheProbeAsksOnlyTheHubHostOnceAndFailsClosed() async {
        struct Scripted: BoundedCommandRunner {
            var answer: Data?
            func run(executable: String, arguments: [String], environment: [String: String]?, limit: Int, timeout: TimeInterval) async -> Data? { answer }
        }
        let probe = TmuxHubProbe(appID: "ca.example.app", hub: "hub-mac", thisMac: ["laptop"], runner: Scripted(answer: reply(sessions: line, board: board())), nonce: { nonce })
        let ok = await probe.livenessAndBoard(kind: "tmux", host: "hub-mac", session: "work")
        XCTAssertNotNil(ok)
        let other = await probe.livenessAndBoard(kind: "tmux", host: "lane-host", session: "work")
        XCTAssertNil(other, "a session on another host is asked separately")
        let claude = await probe.livenessAndBoard(kind: "claude-bg", host: "hub-mac", session: "work")
        XCTAssertNil(claude)
        let failed = TmuxHubProbe(appID: "ca.example.app", hub: "hub-mac", thisMac: ["laptop"], runner: Scripted(answer: nil), nonce: { nonce })
        let none = await failed.livenessAndBoard(kind: "tmux", host: "hub-mac", session: "work")
        XCTAssertNil(none)
    }

    func testARealQueryOnAThrowawaySocketReturnsBothHalves() async throws {
        guard let tmux = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"].first(where: FileManager.default.isExecutableFile) else {
            if ProcessInfo.processInfo.environment["AGENTSMATE_REQUIRE_TMUX"] == "1" { throw TmuxRequiredButMissing() }
            throw XCTSkip("no tmux")
        }
        let socket = "agentsmate-probe-\(getpid())-\(UInt32.random(in: 0..<1_000_000))"
        func run(_ a: [String]) { let p = Process(); p.executableURL = URL(fileURLWithPath: tmux); p.arguments = ["-f", "/dev/null", "-L", socket] + a
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; try? p.run(); p.waitUntilExit() }
        run(["new-session", "-d", "-s", "work", "sleep 120"])
        addTeardownBlock { run(["kill-server"]) }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("amx-probe-home-\(getpid())-\(UInt32.random(in: 0..<1_000_000))")
        let file = home.appendingPathComponent(OpenLanePaths.relativePath(appID: "ca.example.app"))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try board().write(to: file)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        struct Home: BoundedCommandRunner {
            var home: String
            func run(executable: String, arguments: [String], environment: [String: String]?, limit: Int, timeout: TimeInterval) async -> Data? {
                await ProcessCommandRunner().run(executable: executable, arguments: arguments, environment: ["HOME": home, "PATH": "/usr/bin:/bin"], limit: limit, timeout: timeout)
            }
        }
        let probe = TmuxHubProbe(appID: "ca.example.app", hub: "hub-mac", thisMac: ["hub-mac"], runner: Home(home: home.path), tmux: tmux, socket: socket)
        let answer = await probe.livenessAndBoard(kind: "tmux", host: "hub-mac", session: "work")
        guard case .live(let identity)? = answer?.liveness else { return XCTFail("no answer") }
        XCTAssertEqual(identity.name, "work")
        XCTAssertEqual(answer?.board.openKeys.count, 1)
        let missing = await probe.livenessAndBoard(kind: "tmux", host: "hub-mac", session: "other")
        guard case .absent? = missing?.liveness else { return XCTFail("a session that is not there is absent") }
        try FileManager.default.removeItem(at: file)
        let noBoard = await probe.livenessAndBoard(kind: "tmux", host: "hub-mac", session: "work")
        XCTAssertNil(noBoard, "no board file is no answer")
    }

    /// A GUI app's PATH has no Homebrew: a bare tmux is not found by it, and the one binary both the probe and the attach use is an absolute path.
    func testTheProbeAndTheAttachUseTheSameAbsoluteTmuxUnderAGUIAppsPath() async throws {
        let guiPath = "/usr/bin:/bin:/usr/sbin:/sbin"
        XCTAssertTrue(TmuxBinary.local.hasPrefix("/"))
        guard FileManager.default.isExecutableFile(atPath: TmuxBinary.local) else {
            if ProcessInfo.processInfo.environment["AGENTSMATE_REQUIRE_TMUX"] == "1" { throw TmuxRequiredButMissing() }
            throw XCTSkip("no tmux")
        }
        // A name looked up in that PATH finds nothing here.
        let lookup = Process(); lookup.executableURL = URL(fileURLWithPath: "/usr/bin/env"); lookup.arguments = ["tmux", "-V"]
        lookup.environment = ["PATH": guiPath]; lookup.standardOutput = FileHandle.nullDevice; lookup.standardError = FileHandle.nullDevice
        try? lookup.run(); lookup.waitUntilExit()
        if !FileManager.default.isExecutableFile(atPath: "/usr/bin/tmux") { XCTAssertNotEqual(lookup.terminationStatus, 0, "a bare tmux is not found under a GUI app's PATH") }
        // The runner refuses a bare name, and runs the absolute path under that PATH.
        let runner = ProcessCommandRunner()
        let bare = await runner.run(executable: "tmux", arguments: ["-V"], environment: ["PATH": guiPath], limit: 4096, timeout: 5)
        XCTAssertNil(bare)
        let absolute = await runner.run(executable: TmuxBinary.local, arguments: ["-V"], environment: ["PATH": guiPath], limit: 4096, timeout: 5)
        XCTAssertTrue(String(decoding: absolute ?? Data(), as: UTF8.self).hasPrefix("tmux "))
        // The attach line and the probe's query name that same binary.
        let probeIdentity = AttachOnly.TmuxIdentity(name: "a", id: "$1", created: 1_800_000_000, serverPID: 4242, serverStart: 1_799_999_000)!
        guard case .attach(let line) = AttachOnly.plan(kind: "tmux", host: "h", identity: probeIdentity, thisMac: ["h"], recorded: probeIdentity.record) else { return XCTFail() }
        XCTAssertTrue(line.contains("'\(TmuxBinary.local)'"))
        XCTAssertEqual(AttachOnly.identityQuery(name: "a", host: "h", thisMac: ["h"])?.executable, TmuxBinary.local)
        XCTAssertNil(TmuxBinary.resolve(candidates: ["/nonexistent/tmux", "relative/tmux", "tmux"]))
        XCTAssertFalse(AttachOnly.isSafeProgram("tmux"), "a bare name is never accepted")
        guard case .refused = AttachOnly.plan(kind: "tmux", host: "h", identity: probeIdentity, thisMac: ["h"], tmux: "tmux", recorded: probeIdentity.record) else { return XCTFail("a bare tmux is refused by the plan") }
        XCTAssertNil(AttachOnly.identityQuery(name: "a", host: "h", thisMac: ["h"], tmux: "tmux"), "and by the query")
    }
}
