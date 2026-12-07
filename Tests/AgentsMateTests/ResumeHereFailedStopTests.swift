import XCTest
@testable import AgentsMate

/// Resume Here (Stop Background) resumes the conversation only after `claude stop` succeeds.
///
/// These run the command the backend really builds, with the executable and arguments the terminal is given, under
/// each shell the app may use, with a stand-in for `claude` in a private folder and a private home. The stand-in
/// records every call; nothing here reaches the real `claude`, a real session, tmux or another Mac.
final class ResumeHereFailedStopTests: XCTestCase {
    private let id = "7c4cc4bb"
    private let full = "97a86545-1111-4222-8333-444455556666"
    private var shells: [String] { ["/bin/zsh", "/bin/bash", "/bin/sh"].filter { FileManager.default.isExecutableFile(atPath: $0) } }

    private struct Rig {
        let root: URL
        let folder: URL
        let calls: URL
        let stub: URL
    }

    /// A private folder holding the stand-in `claude`, a working folder and the file the calls are recorded in.
    private func rig(folder name: String = "work") throws -> Rig {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("am-resume-here-\(UUID().uuidString)")
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stub = root.appendingPathComponent("claude")
        let script = """
        #!/bin/sh
        { printf 'call'; for a in "$@"; do printf ' [%s]' "$a"; done; printf '\\n'; } >> "$AM_CALLS"
        if [ "$1" = "--bg" ]; then printf 'backgrounded · 7c4cc4bb · row\\n'; exit 0; fi
        if [ "$1" = stop ]; then
          case "$AM_STOP" in
            ok) exit 0 ;;
            signal) kill -TERM $$ ;;
            *) exit 3 ;;
          esac
        fi
        exit 0
        """
        try script.write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        return Rig(root: root, folder: folder, calls: root.appendingPathComponent("calls"), stub: stub)
    }

    private func launch(_ rig: Rig, claude: String? = nil, sessionName: String? = nil, shell: String,
                        stopping: Bool = true) -> TerminalLaunch {
        var backend = ClaudeBackgroundLaneBackend(id: "bg", claude: claude ?? rig.stub.path)
        backend.agentsListCache = rig.root.appendingPathComponent("claude-agents.json")
        backend.startedIDDirectory = rig.root.appendingPathComponent("started")
        var lane = AgentLane(id: "row", title: "Row", directory: rig.folder, backendID: "bg")
        lane.agentSessionID = id
        lane.agentConversationID = full
        lane.sessionName = sessionName
        return backend.resumeLaunch(for: lane, shell: shell, stoppingBackground: stopping)
    }

    private struct Result {
        var status: Int32
        var output: String
        var signalled: Bool
        var timedOut: Bool
    }

    /// Runs `launch` exactly as the terminal does (`shell -l -i -c line`, in the lane's folder), with a private home and
    /// a PATH that holds only the system tools. Stops only the process it started, after 20 seconds.
    private func run(_ launch: TerminalLaunch, _ rig: Rig, stop: String) throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launch.executable)
        process.arguments = launch.arguments
        process.currentDirectoryURL = URL(fileURLWithPath: launch.directory)
        process.environment = ["HOME": rig.root.path, "ZDOTDIR": rig.root.path, "PATH": "/usr/bin:/bin", "TERM": "dumb",
                               "AM_CALLS": rig.calls.path, "AM_STOP": stop]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = out
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let pid = process.processIdentifier
        let timeout = DispatchWorkItem { if process.isRunning { kill(pid, SIGKILL) } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: timeout)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let timedOut = process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGKILL
        timeout.cancel()
        return Result(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self),
                      signalled: process.terminationReason == .uncaughtSignal, timedOut: timedOut)
    }

    private func calls(_ rig: Rig) -> [String] {
        ((try? String(contentsOf: rig.calls, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func testASuccessfulStopIsFollowedByTheResume() throws {
        for shell in shells {
            let rig = try rig()
            defer { try? FileManager.default.removeItem(at: rig.root) }
            let result = try run(launch(rig, shell: shell), rig, stop: "ok")
            XCTAssertEqual(calls(rig), ["call [stop] [\(id)]", "call [--bg] [--resume] [\(full)]", "call [attach] [\(id)]"], shell)
            XCTAssertEqual(result.status, 0, shell)
            XCTAssertFalse(result.timedOut, shell)
        }
    }

    func testAFailedStopNeverRunsTheResume() throws {
        for shell in shells {
            let rig = try rig()
            defer { try? FileManager.default.removeItem(at: rig.root) }
            let result = try run(launch(rig, shell: shell), rig, stop: "fail")
            XCTAssertEqual(calls(rig), ["call [stop] [\(id)]"], "only the stop ran, under \(shell)")
            XCTAssertEqual(result.status, 1, shell)
            XCTAssertTrue(result.output.contains("was not resumed"), result.output)
            XCTAssertTrue(result.output.contains("not known that the background session has stopped"), result.output)
            XCTAssertFalse(result.output.contains("still running"), "it does not claim the job still runs: \(result.output)")
        }
    }

    func testAStopEndedByASignalNeverRunsTheResume() throws {
        for shell in shells {
            let rig = try rig()
            defer { try? FileManager.default.removeItem(at: rig.root) }
            let result = try run(launch(rig, shell: shell), rig, stop: "signal")
            XCTAssertEqual(calls(rig), ["call [stop] [\(id)]"], shell)
            XCTAssertEqual(result.status, 1, shell)
            XCTAssertTrue(result.output.contains("was not resumed"), result.output)
        }
    }

    func testAMissingClaudeNeverResumesAndSaysSo() throws {
        for shell in shells {
            let rig = try rig()
            defer { try? FileManager.default.removeItem(at: rig.root) }
            let result = try run(launch(rig, claude: rig.root.appendingPathComponent("no-such-claude").path, shell: shell), rig, stop: "ok")
            XCTAssertEqual(calls(rig), [], "nothing ran: \(shell)")
            XCTAssertEqual(result.status, 1, shell)
            XCTAssertTrue(result.output.contains("was not resumed"), result.output)
        }
    }

    func testNamesAndFoldersThatNeedQuotingAreHandedOverWhole() throws {
        let hostile = "it's \"a\" $(touch pwned) `touch pwned2`"
        for shell in shells {
            let rig = try rig(folder: "it's a folder")
            defer { try? FileManager.default.removeItem(at: rig.root) }
            let result = try run(launch(rig, sessionName: hostile, shell: shell), rig, stop: "fail")
            XCTAssertEqual(calls(rig), ["call [stop] [\(id)]"], shell)
            XCTAssertTrue(result.output.contains(hostile), "the name is printed as it is: \(result.output)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: rig.folder.appendingPathComponent("pwned").path), shell)
            XCTAssertFalse(FileManager.default.fileExists(atPath: rig.folder.appendingPathComponent("pwned2").path), shell)
            let ok = try run(launch(rig, sessionName: hostile, shell: shell), rig, stop: "ok")
            XCTAssertEqual(ok.status, 0, shell)
            XCTAssertEqual(calls(rig).suffix(3), ["call [stop] [\(id)]", "call [--bg] [--resume] [\(full)]", "call [attach] [\(id)]"], shell)
        }
    }

    func testPlainResumeStillRunsNoStop() throws {
        for shell in shells {
            let rig = try rig()
            defer { try? FileManager.default.removeItem(at: rig.root) }
            let result = try run(launch(rig, shell: shell, stopping: false), rig, stop: "fail")
            XCTAssertEqual(calls(rig), ["call [--bg] [--resume] [\(full)]", "call [attach] [\(id)]"], shell)
            XCTAssertEqual(result.status, 0, shell)
        }
    }

    /// What the app does when that command exits 1: the terminal ends, the row says so and offers Reattach, and
    /// nothing is restarted or resumed by itself; the row keeps its saved ids.
    @MainActor
    func testAFailedResumeLeavesTheRowEndedAndStartsNothing() async throws {
        var backend = ClaudeBackgroundLaneBackend(id: "bg", claude: "claude-stub")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("am-resume-here-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        backend.agentsListCache = dir.appendingPathComponent("claude-agents.json")
        backend.startedIDDirectory = dir.appendingPathComponent("started")
        var lane = AgentLane(id: "row", title: "Row", directory: dir, backendID: "bg")
        lane.agentSessionID = id
        lane.agentConversationID = full
        let session = AgentLaneSession(lane: lane, backend: backend)
        session.processTerminated(source: session.view, exitCode: 1)
        for _ in 0..<50 where !session.hasExited { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(session.hasExited, "the row shows the ended banner with Reattach")
        XCTAssertNil(session.attachOnlyLaunch, "no launch is queued")
        XCTAssertFalse(session.resumeOnStart, "and no resume is asked for")
        XCTAssertFalse(session.isAttached)
        XCTAssertEqual(session.lane.agentSessionID, id)
        XCTAssertEqual(session.lane.agentConversationID, full)
    }
}
