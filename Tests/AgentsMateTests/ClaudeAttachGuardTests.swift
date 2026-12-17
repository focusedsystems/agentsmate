import XCTest
import AgentsMateStatus
@testable import AgentsMate

final class ClaudeAttachGuardTests: XCTestCase {
    private func lane() -> AgentLane {
        var lane = AgentLane(id: "x", title: "X", directory: URL(fileURLWithPath: "/w/thimble"), backendID: "bg")
        lane.agentSessionID = "7c4cc4bb"
        return lane
    }

    /// A backend whose list of Claude's sessions is an empty file of its own, so what this Mac's real list says about
    /// a session (stopped, say) never changes the line under test.
    private func backend() -> ClaudeBackgroundLaneBackend {
        var backend = ClaudeBackgroundLaneBackend(id: "bg")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("guard-list-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        backend.agentsListCache = folder.appendingPathComponent("agents.json")
        backend.startedIDDirectory = folder.appendingPathComponent("started", isDirectory: true)
        backend.jobsFolder = nil
        return backend
    }

    func testAnAttachRunsUnderTheGuardByDefaultForEveryApp() {
        let backend = backend()
        XCTAssertTrue(backend.keepsToOwnSession)
        let line = backend.launch(for: lane(), shell: "/bin/zsh").arguments.last ?? ""
        XCTAssertTrue(line.hasPrefix(ClaudeAttachGuard.watchMarker), line)
        XCTAssertFalse(line.contains("pgrep"), "a local lane carries no shell watcher")
        XCTAssertTrue(line.hasSuffix("exec claude attach '7c4cc4bb'"), line)
        XCTAssertTrue(backend.launch(for: lane(), shell: "/bin/zsh").watchesClaudeAttach, "the terminal is told to watch it")
    }

    func testAnAppCanTurnTheGuardOff() {
        var backend = backend()
        backend.keepsToOwnSession = false
        let launch = backend.launch(for: lane(), shell: "/bin/zsh")
        XCTAssertEqual(launch.arguments.last, "exec claude attach '7c4cc4bb'")
        XCTAssertFalse(launch.watchesClaudeAttach)
    }

    func testANewSessionIsGuardedJustBeforeItsAttach() {
        let line = ClaudeBackgroundLaneBackend.startLine(claude: "claude", name: "thimble", arguments: [], guarded: true)
        XCTAssertTrue(line.hasSuffix(ClaudeAttachGuard.watchMarker + "exec claude attach \"$id\""), line)
        XCTAssertFalse(ClaudeBackgroundLaneBackend.startLine(claude: "claude", name: "thimble", arguments: []).contains(ClaudeAttachGuard.watchMarker))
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
        XCTAssertFalse(ClaudeAttachGuard.prefix.contains("pgrep -f"), "pgrep -f reads every process's arguments")
        XCTAssertFalse(ClaudeAttachGuard.prefix.contains(" -f "), "no scan of every process's arguments")
        XCTAssertEqual(ClaudeAttachGuard.prefix.components(separatedBy: "pgrep").count - 1, 1, "pgrep only for a match's children, never in every look")
        XCTAssertTrue(ClaudeAttachGuard.prefix.contains("__at=-t$__at"), "ps reads only the attach's own terminal")
        XCTAssertTrue(ClaudeAttachGuard.prefix.contains("sleep 3"), "every three seconds")
        XCTAssertFalse(ClaudeAttachGuard.prefix.contains("claude "), "it runs no Claude command")
    }

    func testTheGuardEndsAnAgentsScreenChildAndLeavesOtherChildrenAlone() throws {
        try checkGuard(URL(fileURLWithPath: "/bin/bash"), [])
    }

    /// The same on a terminal, as a lane's attach runs, in the shell a Mac logs in with.
    func testTheGuardWorksOnATerminalInZsh() throws {
        try checkGuard(URL(fileURLWithPath: "/usr/bin/script"), ["-q", "/dev/null", "/bin/zsh"])
    }

    private func checkGuard(_ executable: URL, _ before: [String]) throws {
        let script = ClaudeAttachGuard.prefix
            + "bash -c 'exec -a \"claude agents --x\" sleep 20' & __a=$!; "
            + "bash -c 'exec -a \"claude attach agents-notes\" sleep 20' & __b=$!; "
            + "sleep 5; kill -0 $__a 2>/dev/null && echo agents-alive; kill -0 $__b 2>/dev/null && echo other-alive; kill $__b 2>/dev/null; kill $__a 2>/dev/null; exit 0\n"
        let process = Process()
        process.executableURL = executable
        process.arguments = before + ["-c", script]
        process.standardInput = FileHandle.nullDevice
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        process.waitUntilExit()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertFalse(text.contains("agents-alive"), "the agents screen is ended: \(text)")
        XCTAssertTrue(text.contains("other-alive"), "a session whose name says agents is left alone: \(text)")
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

final class EveryClaudeAttachIsGuardedTests: XCTestCase {
    /// Every `claude attach` line in the package comes from `ClaudeAttachGuard.line`, so none can show Claude Code's sessions screen.
    func testNoSourceBuildsAClaudeAttachLineItself() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let walker = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var checked = 0
        var bare: [String] = []
        for case let file as URL in walker where file.pathExtension == "swift" {
            checked += 1
            let text = try String(contentsOf: file, encoding: .utf8)
            for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") || line.contains("-e 's/") { continue }
                // `claude`, a quoted claude, or `config.claude`, then the word attach as shell text.
                let builds = line.range(of: #"claude[^\n]{0,30}[ "]attach[ "]"#, options: .regularExpression) != nil
                    || line.contains("exec claude attach") || line.contains("exec \\(claude) attach")
                if builds, !line.contains("ClaudeAttachGuard.line") { bare.append("\(file.lastPathComponent):\(number + 1): \(trimmed)") }
            }
        }
        XCTAssertGreaterThan(checked, 50, "the scan found the sources")
        let own = bare.filter { !$0.hasPrefix("ClaudeSessionEnd.swift:") }
        XCTAssertEqual(own, [], "build the attach with ClaudeAttachGuard.line")
    }

    func testTheHelperGuardsByDefaultAndAnAppCanOptOut() {
        XCTAssertEqual(ClaudeAttachGuard.line(claude: "claude", id: "'ab12cd34'"), ClaudeAttachGuard.prefix + "exec claude attach 'ab12cd34'")
        XCTAssertEqual(ClaudeAttachGuard.line(claude: "claude", id: "'ab12cd34'", mode: .app), ClaudeAttachGuard.watchMarker + "exec claude attach 'ab12cd34'")
        XCTAssertEqual(ClaudeAttachGuard.line(claude: "claude", id: "'ab12cd34'", guarded: false), "exec claude attach 'ab12cd34'")
    }

    func testAHostsAttachIsGuardedToo() throws {
        let launch = try XCTUnwrap(HostSessions.launch(.claude(id: "f4eced18", host: nil), lane: AgentLane(id: "x", title: "X", directory: URL(fileURLWithPath: "/w"), backendID: "bg"),
                                                       shell: "/bin/zsh", config: HostSessionsConfiguration()))
        let line = try XCTUnwrap(launch.arguments.last)
        XCTAssertTrue(line.hasSuffix(ClaudeAttachGuard.watchMarker + "exec 'claude' attach 'f4eced18'"), line)
        XCTAssertTrue(line.hasPrefix("'claude' agents --json"), "it looks whether the session runs first")
        XCTAssertTrue(launch.watchesClaudeAttach)
    }

    func testAnotherHostsAttachCarriesTheCheapShellGuardAndIsNotWatched() throws {
        let launch = try XCTUnwrap(HostSessions.launch(.claude(id: "f4eced18", host: "desk"), lane: AgentLane(id: "x", title: "X", directory: URL(fileURLWithPath: "/w"), backendID: "bg"),
                                                       shell: "/bin/zsh", config: HostSessionsConfiguration()))
        let line = try XCTUnwrap(launch.arguments.last)
        XCTAssertTrue(line.contains("pgrep"), line)
        XCTAssertFalse(launch.watchesClaudeAttach)
    }
}

final class HeldPipeReadTests: XCTestCase {
    /// A terminal started while a helper ran can hold the helper's pipe open for hours. Reading stops once the helper has
    /// exited, with what it printed, instead of waiting for an end of file that never comes.
    func testReadingStopsWhenTheProcessHasExitedThoughAnotherHoldsThePipe() throws {
        // The shell exits at once; the sleep it leaves behind keeps the pipe's write end open, as a terminal would.
        let pipe = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "echo listed; sleep 29.731 &"]
        process.standardOutput = pipe
        try process.run()
        defer { _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/pkill"), arguments: ["-f", "^sleep 29.731$"]) }
        let started = Date()
        let data = BoundedProcessOutput.read(process, from: pipe, limit: 1 << 20, timeout: 20)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(data.map { String(decoding: $0, as: UTF8.self) }, "listed\n")
    }

    func testDescriptorsAreMarkedSoATerminalDoesNotInheritThem() {
        let pipe = Pipe()
        let fd = pipe.fileHandleForWriting.fileDescriptor
        InheritedDescriptors.closeOnExec()
        XCTAssertNotEqual(fcntl(fd, F_GETFD) & FD_CLOEXEC, 0)
    }
}
