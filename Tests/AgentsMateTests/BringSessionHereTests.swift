import XCTest
@testable import AgentsMate
import AgentsMateStatus

@MainActor
final class BringSessionHereTests: XCTestCase {
    // Made-up ids, names and paths throughout.
    private let alpha = "01aaaaaa-1111-7222-8333-444444444444"
    private let beta = "01bbbbbb-1111-7222-8333-444444444444"
    private let gamma = "01cccccc-1111-7222-8333-444444444444"
    private let marks = CodexHolders.Marks(nonce: "t0")

    // MARK: The lock screen

    private let lock = [
        "  🔒 This conversation is open in another app",
        "  Close it there and press R to continue here.",
        "  r retry   f fork   ←/esc command center   ^c/q exit   ^t transcript",
    ]

    func testTheLockScreenIsRecognised() {
        XCTAssertTrue(CodexLockScreen.isShowing(inRows: lock))
        XCTAssertTrue(CodexLockScreen.isShowing(inRows: ["", "", ""] + lock + ["", "", ""]))
        XCTAssertTrue(CodexLockScreen.isShowing(inRows: ["• earlier answer", "more of the conversation"] + lock + [""]))
    }

    func testAWrappedLockScreenIsRecognisedWhereverItBreaks() {
        let narrow = ["This conversation is op", "en in another app", "Close it there and pre", "ss R to continue here.",
                      "r retry   f fork   ←/es", "c command center   ^c/q ex", "it   ^t transcript"]
        XCTAssertTrue(CodexLockScreen.isShowing(inRows: narrow))
        let boxed = lock.map { "│ " + $0 + " │" }
        XCTAssertTrue(CodexLockScreen.isShowing(inRows: boxed))
    }

    func testATranscriptThatOnlyQuotesTheTextIsNotTheLockScreen() {
        let composer = ["› Ask Codex to do something", "  ? for shortcuts                       72% context left"]
        XCTAssertFalse(CodexLockScreen.isShowing(inRows: lock + composer), "the composer follows a quote")
        XCTAssertFalse(CodexLockScreen.isShowing(inRows: lock.map { "• " + $0 } ))
        XCTAssertFalse(CodexLockScreen.isShowing(inRows: lock.map { "> " + $0 }))
        XCTAssertFalse(CodexLockScreen.isShowing(inRows: ["He said: This conversation is open in another app"] + lock.dropFirst()))
        XCTAssertFalse(CodexLockScreen.isShowing(inRows: Array(lock.prefix(2))))
        XCTAssertFalse(CodexLockScreen.isShowing(inRows: []))
        XCTAssertFalse(CodexLockScreen.isShowing(inRows: lock + [String(repeating: "r retry f fork and then something else entirely ", count: 6)]))
    }

    // MARK: Thread ids

    func testOnlyAWholeUUIDIsAThreadID() {
        XCTAssertTrue(CodexThreadID.isValid(alpha))
        XCTAssertEqual(CodexThreadID.normalized(alpha.uppercased()), alpha)
        for bad in ["", "01aaaaaa", alpha + "x", alpha + "; rm -rf /", "'" + alpha, alpha.replacingOccurrences(of: "-", with: ""),
                    "../" + alpha, "01aaaaaa-1111-7222-8333-44444444444g", " " + alpha] {
            XCTAssertFalse(CodexThreadID.isValid(bad), bad)
        }
    }

    // MARK: Reading a Mac

    private func output(locks: [(pid: Int, ids: [String])], ps: [String], panes: [String] = [], threads: [String] = [],
                        logs: [String] = [], now: Int = 2_000_000, logStatus: Int = 0) -> String {
        var lines = [marks.mark("locks")]
        for entry in locks {
            lines.append("p\(entry.pid)")
            for id in entry.ids { lines += ["f9", "n/h/.codex/thread-writer-locks/\(id).lock"] }
        }
        lines += ["", marks.mark("ps")] + ps
        lines += ["", marks.mark("tmux")] + panes
        lines += ["", marks.mark("threads")] + threads
        lines += ["", marks.mark("logs")] + logs
        lines += ["", marks.mark("now") + " \(now) \(logStatus)", marks.mark("end")]
        return lines.joined(separator: "\n")
    }

    private func proc(_ pid: Int, _ parent: Int, _ tty: String, _ command: String, started: String = "Thu Nov 26 10:00:00 2026") -> String {
        "\(pid) \(parent) \(tty)  \(started)  \(command)"
    }

    private func pane(_ name: String, _ pid: Int, _ command: String = "codex") -> String {
        [name, String(pid), command].joined(separator: CodexHolders.separator)
    }

    private func thread(_ id: String, _ folder: String, _ title: String) -> String {
        [id, folder, title].joined(separator: CodexHolders.separator)
    }

    private func snapshot(_ text: String) throws -> CodexHostSnapshot {
        try XCTUnwrap(CodexHolders.parse(text, marks: marks))
    }

    func testASnapshotIsParsedFromAnswerThatReachedItsEnd() throws {
        let text = output(locks: [(10, [alpha])],
                          ps: [proc(10, 1, "ttys001", "/bin/codex --flag resume \(alpha)")],
                          panes: [pane("cx-one", 10)],
                          threads: [thread(alpha, "/w/one", "First")],
                          logs: ["pid:10:abc|1999990"])
        let s = try snapshot(text)
        XCTAssertEqual(s.holders[alpha], [10])
        XCTAssertEqual(s.processes[10]?.tty, "ttys001")
        XCTAssertEqual(s.processes[10]?.started, "Thu Nov 26 10:00:00 2026")
        XCTAssertEqual(s.panes, [CodexTmuxPane(session: "cx-one", pid: 10, command: "codex")])
        XCTAssertEqual(s.threads[alpha]?.title, "First")
        XCTAssertEqual(s.lastLogAt[10], Date(timeIntervalSince1970: 1_999_990))
        XCTAssertTrue(s.logsKnown)
        XCTAssertNil(CodexHolders.parse(String(text.dropLast(30)), marks: marks), "no end mark: the Mac did not finish")
        XCTAssertNil(CodexHolders.parse(text, marks: .init(nonce: "other")))
    }

    func testALockFileNobodyHasOpenIsNotAHolder() throws {
        // lsof lists a file only for a process that has it open, so a stale
        // file left behind never appears.
        let s = try snapshot(output(locks: [], ps: [proc(10, 1, "ttys001", "/bin/codex")]))
        XCTAssertNil(CodexHolders.holder(of: alpha, in: s))
        XCTAssertEqual(CodexHolders.plan(thread: alpha, snapshot: s, locallyEndable: true, idleEvidence: false), .resumeHere)
    }

    // MARK: Who holds a thread

    func testAPaneHoldsItWhenTheHolderIsThePaneOrBelowIt() throws {
        let s = try snapshot(output(
            locks: [(10, [alpha]), (21, [beta])],
            ps: [proc(10, 1, "ttys001", "/bin/codex"), proc(20, 1, "ttys002", "/bin/sh -c wrapper"),
                 proc(21, 20, "ttys002", "/bin/codex resume \(beta)")],
            panes: [pane("cx-one", 10), pane("cx-two", 20, "sh")]))
        XCTAssertEqual(CodexHolders.holder(of: alpha, in: s)?.holder, .tmux(session: "cx-one"))
        XCTAssertEqual(CodexHolders.holder(of: beta, in: s)?.holder, .tmux(session: "cx-two"), "found by walking the parent chain")
    }

    func testAnAppIsNeverATerminalOrATmuxLane() throws {
        let s = try snapshot(output(
            locks: [(30, [alpha]), (31, [beta])],
            ps: [proc(30, 1, "??", "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex app-server --listen stdio://"),
                 proc(31, 1, "??", "/x/codex app-server --listen unix://")],
            panes: [pane("cx-one", 1)]))
        XCTAssertEqual(CodexHolders.holder(of: alpha, in: s)?.holder, .app(name: "ChatGPT"))
        XCTAssertEqual(CodexHolders.holder(of: beta, in: s)?.holder, .app(name: "the Codex app server"))
    }

    func testAPlainTerminalProcessCountsTheThreadsItHolds() throws {
        let s = try snapshot(output(
            locks: [(40, [alpha]), (41, [beta, gamma])],
            ps: [proc(40, 5, "ttys004", "/bin/codex"), proc(41, 5, "ttys005", "/bin/codex")]))
        guard case .terminal(let identity, let tty, let held) = CodexHolders.holder(of: alpha, in: s)?.holder else { return XCTFail() }
        XCTAssertEqual(identity.pid, 40)
        XCTAssertEqual(tty, "ttys004")
        XCTAssertEqual(held, 1)
        guard case .terminal(_, _, let many) = CodexHolders.holder(of: beta, in: s)?.holder else { return XCTFail() }
        XCTAssertEqual(many, 2)
    }

    func testSeveralProcessesOrAnUnreadableOneIsUnidentified() throws {
        let s = try snapshot(output(locks: [(50, [alpha]), (51, [alpha]), (52, [beta])],
                                    ps: [proc(50, 1, "ttys1", "/bin/codex"), proc(51, 1, "ttys2", "/bin/codex")]))
        guard case .unknown = CodexHolders.holder(of: alpha, in: s)?.holder else { return XCTFail() }
        guard case .unknown = CodexHolders.holder(of: beta, in: s)?.holder else { return XCTFail("a process missing from ps") }
        let other = try snapshot(output(locks: [(60, [gamma])], ps: [proc(60, 1, "ttys3", "/usr/bin/python3 script.py")]))
        guard case .unknown = CodexHolders.holder(of: gamma, in: other)?.holder else { return XCTFail() }
    }

    // MARK: Busy and quiet

    func testRecentLogsOrARunningToolMeanBusyAndMissingLogsMeanUnknown() throws {
        let ps = [proc(70, 5, "ttys7", "/bin/codex"), proc(71, 70, "ttys7", "/x/notesctl mcp serve --client codex"),
                  proc(72, 70, "ttys7", "/x/codex-code-mode-host --listen grpc+stdio://")]
        let quiet = try snapshot(output(locks: [(70, [alpha])], ps: ps, logs: ["pid:70:u|1999000"]))
        XCTAssertEqual(CodexHolders.holder(of: alpha, in: quiet)?.activity, .quiet, "helpers are not activity")
        let recent = try snapshot(output(locks: [(70, [alpha])], ps: ps, logs: ["pid:70:u|1999950"]))
        guard case .busy = CodexHolders.holder(of: alpha, in: recent)?.activity else { return XCTFail() }
        let tool = try snapshot(output(locks: [(70, [alpha])], ps: ps + [proc(73, 70, "ttys7", "/bin/sleep 100")]))
        guard case .busy = CodexHolders.holder(of: alpha, in: tool)?.activity else { return XCTFail() }
        let unread = try snapshot(output(locks: [(70, [alpha])], ps: ps, logStatus: 1))
        guard case .unknown = CodexHolders.holder(of: alpha, in: unread)?.activity else { return XCTFail() }
    }

    // MARK: Candidates

    func testCandidatesListEveryHeldThreadHintsFirstAndNeverTheLanesOwn() throws {
        let s = try snapshot(output(
            locks: [(10, [alpha]), (20, [beta]), (30, [gamma])],
            ps: [proc(10, 1, "ttys1", "/bin/codex"), proc(20, 1, "ttys2", "/bin/codex resume \(gamma)"),
                 proc(30, 1, "ttys3", "/bin/codex")],
            panes: [pane("cx-one", 10), pane("cx-view", 20), pane("cx-three", 30)],
            threads: [thread(alpha, "/w/one", "Alpha work"), thread(beta, "/w/view", "Own"), thread(gamma, "/w/three", "Gamma work")]))
        // cx-view is on the lock screen; its own pane holds beta and so is never offered.
        let found = CodexHolders.candidates(inFolder: "/w/view", snapshot: s, ownSession: "cx-view", reported: alpha)
        XCTAssertEqual(found.map(\.threadID), [alpha, gamma].sorted { a, _ in a == alpha } .map { $0 } )
        XCTAssertEqual(found.first?.hints, ["Last reported by this lane"])
        XCTAssertFalse(found.contains { $0.threadID == beta })
        let started = found.first { $0.threadID == gamma }
        XCTAssertEqual(started?.hints, ["This lane's Codex started with it"], "a start argument is only a hint")
        let sameFolder = CodexHolders.candidates(inFolder: "/w/three", snapshot: s, ownSession: nil, reported: nil)
        XCTAssertEqual(sameFolder.first?.threadID, gamma)
        XCTAssertEqual(sameFolder.first?.inLaneFolder, true)
    }

    func testAStartArgumentThatIsNotAUUIDIsIgnored() throws {
        let s = try snapshot(output(locks: [(10, [alpha])],
                                    ps: [proc(20, 1, "ttys2", "/bin/codex resume ../../etc/passwd")],
                                    panes: [pane("cx-view", 20)]))
        XCTAssertNil(CodexHolders.startedThread(under: 20, in: s))
    }

    // MARK: What is done

    private func terminalSnapshot(logs: [String], extra: [(Int, [String])] = [], helperCommand: String? = nil) throws -> CodexHostSnapshot {
        var locks: [(pid: Int, ids: [String])] = [(80, [alpha])]
        locks += extra.map { (pid: $0.0, ids: $0.1) }
        var ps = [proc(80, 5, "ttys8", "/bin/codex")]
        if let helperCommand { ps.append(proc(81, 80, "ttys8", helperCommand)) }
        return try snapshot(output(locks: locks, ps: ps, logs: logs))
    }

    func testAnIdleSingleThreadTerminalProcessMayBeEndedAfterConfirmation() throws {
        let s = try terminalSnapshot(logs: ["pid:80:u|1999000"])
        guard case .endProcess(let identity, let tty) = CodexHolders.plan(thread: alpha, snapshot: s, locallyEndable: true, idleEvidence: true) else {
            return XCTFail()
        }
        XCTAssertEqual(identity, CodexProcessIdentity(pid: 80, started: "Thu Nov 26 10:00:00 2026", command: "/bin/codex"))
        XCTAssertEqual(tty, "ttys8")
    }

    func testEveryRefusalChangesNothing() throws {
        let idle = try terminalSnapshot(logs: ["pid:80:u|1999000"])
        // No report that its turn finished.
        guard case .wait = CodexHolders.plan(thread: alpha, snapshot: idle, locallyEndable: true, idleEvidence: false) else { return XCTFail() }
        // Another Mac.
        guard case .refuse = CodexHolders.plan(thread: alpha, snapshot: idle, locallyEndable: false, idleEvidence: true) else { return XCTFail() }
        // Busy.
        let busy = try terminalSnapshot(logs: ["pid:80:u|1999990"])
        guard case .wait = CodexHolders.plan(thread: alpha, snapshot: busy, locallyEndable: true, idleEvidence: true) else { return XCTFail() }
        // Holding two threads.
        let two = try terminalSnapshot(logs: ["pid:80:u|1999000"], extra: [(80, [beta])])
        guard case .refuse = CodexHolders.plan(thread: alpha, snapshot: two, locallyEndable: true, idleEvidence: true) else { return XCTFail() }
        // Log unreadable: idleness cannot be shown.
        let blind = try snapshot(output(locks: [(80, [alpha])], ps: [proc(80, 5, "ttys8", "/bin/codex")], logStatus: 1))
        guard case .wait = CodexHolders.plan(thread: alpha, snapshot: blind, locallyEndable: true, idleEvidence: true) else { return XCTFail() }
        // No terminal: a process with no tty is not a Codex a person is using.
        let headless = try snapshot(output(locks: [(80, [alpha])], ps: [proc(80, 5, "??", "/bin/codex")], logs: ["pid:80:u|1999000"]))
        guard case .refuse = CodexHolders.plan(thread: alpha, snapshot: headless, locallyEndable: true, idleEvidence: true) else { return XCTFail() }
    }

    func testAnAppIsNamedAndNeverEndedAndATmuxHolderIsAttachedNotStopped() throws {
        let app = try snapshot(output(locks: [(30, [alpha])],
                                      ps: [proc(30, 1, "??", "/Applications/ChatGPT.app/x/codex app-server --listen stdio://")],
                                      logs: ["pid:30:u|1999000"]))
        XCTAssertEqual(CodexHolders.plan(thread: alpha, snapshot: app, locallyEndable: true, idleEvidence: true),
                       .closeApp(name: "ChatGPT", canOpenThere: true))
        XCTAssertEqual(CodexHolders.plan(thread: alpha, snapshot: app, locallyEndable: false, idleEvidence: true),
                       .closeApp(name: "ChatGPT", canOpenThere: false))
        let busyPane = try snapshot(output(locks: [(10, [alpha])], ps: [proc(10, 1, "ttys1", "/bin/codex")],
                                           panes: [pane("cx-one", 10)], logs: ["pid:10:u|1999999"]))
        XCTAssertEqual(CodexHolders.plan(thread: alpha, snapshot: busyPane, locallyEndable: true, idleEvidence: false),
                       .attach(session: "cx-one"), "attaching stops nothing, so busy does not matter")
        let unknown = try snapshot(output(locks: [(60, [alpha])], ps: [proc(60, 1, "ttys3", "/usr/bin/python3 s.py")]))
        guard case .refuse = CodexHolders.plan(thread: alpha, snapshot: unknown, locallyEndable: true, idleEvidence: true) else { return XCTFail() }
    }

    // MARK: A reused process id

    /// A stand-in process of the test's own, never one of the person's.
    private func standIn() throws -> (Process, CodexProcessIdentity) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        try p.run()
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-ww", "-o", "pid=,ppid=,tty=,lstart=,command=", "-p", String(p.processIdentifier)]
        let out = Pipe()
        ps.standardOutput = out
        try ps.run()
        ps.waitUntilExit()
        let line = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let parsed = try XCTUnwrap(CodexHolders.parseProcess(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        return (p, parsed.identity)
    }

    private func runScript(_ script: String) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    func testTheSignalGoesOnlyToTheProcessThatWasChecked() throws {
        let (process, identity) = try standIn()
        defer { if process.isRunning { process.terminate() } }
        var reused = identity
        reused.started = "Thu Nov 26 09:00:00 2026"
        XCTAssertEqual(try runScript(CodexHolders.terminateScript(reused)), 3, "another start time: a reused id")
        var other = identity
        other.command = "/bin/sleep 31"
        XCTAssertEqual(try runScript(CodexHolders.terminateScript(other)), 3, "another command line")
        XCTAssertTrue(process.isRunning, "neither was signalled")
        XCTAssertEqual(try runScript(CodexHolders.terminateScript(identity)), 0)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(process.terminationStatus, SIGTERM, "a normal terminate, never a kill")
        XCTAssertFalse(CodexHolders.terminateScript(identity).contains("-9"))
        XCTAssertFalse(CodexHolders.terminateScript(identity).contains("KILL"))
    }

    // MARK: Launching

    func testResumeGoesThroughTheLanesOwnLauncher() throws {
        var backend = CommandLaneBackend.tmuxLane(id: "c", displayName: "Codex", command: "codex-remote", statusAgent: "codex",
                                                  tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"]))
        let lane = AgentLane(id: "l", title: "L", directory: URL(fileURLWithPath: "/w/one"), backendID: "c")
        let launch = try XCTUnwrap(backend.threadResumeLaunch(threadID: alpha.uppercased(), lane: lane, shell: "/bin/zsh"))
        XCTAssertEqual(launch.executable, "/bin/zsh")
        XCTAssertEqual(launch.arguments.last, "codex-remote resume '\(alpha)'")
        XCTAssertEqual(launch.directory, "/w/one")
        XCTAssertNil(backend.threadResumeLaunch(threadID: alpha + "; id", lane: lane, shell: "/bin/zsh"))
        // The hook-trust setting is the backend's own, applied as for any launch.
        var direct = CommandLaneBackend(id: "d", displayName: "Codex", command: "codex")
        let plain = try XCTUnwrap(direct.threadResumeLaunch(threadID: alpha, lane: lane, shell: "/bin/zsh"))
        XCTAssertEqual(plain.arguments.last, "codex resume '\(alpha)'")
        direct.codexBypassesHookTrust = true
        let trusted = try XCTUnwrap(direct.threadResumeLaunch(threadID: alpha, lane: lane, shell: "/bin/zsh"))
        XCTAssertEqual(trusted.arguments.last, "codex --dangerously-bypass-hook-trust resume '\(alpha)'")
        backend.command = ""
        XCTAssertNil(backend.threadResumeLaunch(threadID: alpha, lane: lane, shell: "/bin/zsh"))
    }

    // MARK: One Mac for the whole operation

    private func remoteBackend(host: String?) -> CommandLaneBackend {
        CommandLaneBackend.tmuxLane(id: "c", displayName: "Codex", command: "codex-remote", statusAgent: "codex",
                                    tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], host: host))
    }

    func testABackendOnAnotherMacNeverResumesOnThisOne() throws {
        let lane = AgentLane(id: "l", title: "L", directory: URL(fileURLWithPath: "/w/one"), backendID: "c")
        let backend = remoteBackend(host: "mac-b")
        XCTAssertNil(backend.threadResumeLaunch(threadID: alpha, lane: lane, shell: "/bin/zsh"), "no host given: not local")
        XCTAssertNil(backend.threadResumeLaunch(threadID: alpha, lane: lane, shell: "/bin/zsh", host: "mac-c"), "another host")
        XCTAssertNil(backend.threadResumeLaunch(threadID: alpha, lane: lane, shell: "/bin/zsh", host: "-oProxyCommand=x"))
        let remote = try XCTUnwrap(backend.threadResumeLaunch(threadID: alpha, lane: lane, shell: "/bin/zsh", host: "mac-b"))
        let line = try XCTUnwrap(remote.arguments.last)
        XCTAssertTrue(line.hasPrefix("exec '/usr/bin/ssh' -t -o 'ConnectTimeout=5' -- 'mac-b' "), line)
        XCTAssertTrue(line.contains("codex-remote resume"), line)
        XCTAssertTrue(line.contains(alpha))
    }

    func testALocalBackendResumesLocallyAndARemoteHostGoesOverSsh() throws {
        let lane = AgentLane(id: "l", title: "L", directory: URL(fileURLWithPath: "/w/one"), backendID: "c")
        let backend = remoteBackend(host: nil)
        let local = try XCTUnwrap(backend.threadResumeLaunch(threadID: alpha, lane: lane, shell: "/bin/zsh"))
        XCTAssertEqual(local.arguments.last, "codex-remote resume '\(alpha)'")
        XCTAssertEqual(local.directory, "/w/one")
        let over = try XCTUnwrap(backend.threadResumeLaunch(threadID: alpha, lane: lane, shell: "/bin/zsh", host: "mac-b"))
        XCTAssertTrue(over.arguments.last?.hasPrefix("exec '/usr/bin/ssh'") == true)
        XCTAssertNil(backend.threadResumeLaunch(threadID: alpha, lane: lane, shell: "/bin/zsh", host: "bad host"))
    }

    func testAHostThatIsNamedButUnusableOrInconsistentIsNotBound() throws {
        let store = store()
        store.add(lane("local", "one", session: "cx-one"), focus: false, open: false)
        XCTAssertEqual(store.bindHost(for: try XCTUnwrap(store.sessions["local"])), BringHostBinding(host: nil))
        var elsewhere = lane("elsewhere", "two", session: "cx-two")
        elsewhere.host = "some-other-mac"
        store.add(elsewhere, focus: false, open: false)
        XCTAssertNil(store.bindHost(for: try XCTUnwrap(store.sessions["elsewhere"])),
                     "a host the lane names but nothing confirms is unknown, so nothing is done")
        var bad = lane("bad", "three", session: "cx-three")
        bad.host = "-oProxyCommand=x"
        store.add(bad, focus: false, open: false)
        XCTAssertNil(store.bindHost(for: try XCTUnwrap(store.sessions["bad"])))
    }

    func testARemoteBackendBindsItsHostAndALaneThatDisagreesIsRefused() throws {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "bring.\(UUID().uuidString)."
        let store = AgentLaneStore(configuration: config, backends: [remoteBackend(host: "mac-b").withID("codex")], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-bring-\(UUID().uuidString)")!)
        store.add(lane("one", "one", session: "cx-one"), focus: false, open: false)
        XCTAssertEqual(store.bindHost(for: try XCTUnwrap(store.sessions["one"])), BringHostBinding(host: "mac-b"))
        var other = lane("two", "two", session: "cx-two")
        other.host = "mac-c"
        store.add(other, focus: false, open: false)
        XCTAssertNil(store.bindHost(for: try XCTUnwrap(store.sessions["two"])), "the lane names another Mac than its backend")
    }

    func testNoLaunchMeansNothingIsOfferedOrEnded() throws {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "bring.\(UUID().uuidString)."
        var empty = CommandLaneBackend.tmuxLane(id: "codex", displayName: "Codex", command: "", statusAgent: "codex",
                                                tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"]))
        empty.command = ""
        let store = AgentLaneStore(configuration: config, backends: [empty], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-bring-\(UUID().uuidString)")!)
        store.add(lane("one", "one", session: "cx-one"), focus: false, open: false)
        XCTAssertNil(store.resumeLaunch(thread: alpha, in: "one", host: nil), "built first, so a nil one stops before any signal")
        XCTAssertNil(store.resumeLaunch(thread: "not-a-uuid", in: "one", host: nil))
    }

    // MARK: The rows

    private func store() -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "bring.\(UUID().uuidString)."
        let codex = CommandLaneBackend.tmuxLane(
            id: "codex", displayName: "Codex", command: "codex-remote", statusAgent: "codex",
            tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-")))
        let store = AgentLaneStore(configuration: config, backends: [codex], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-bring-\(UUID().uuidString)")!)
        store.bringSession.startsTerminals = false
        return store
    }

    private func lane(_ id: String, _ folder: String, section: String? = nil, session: String? = nil) -> AgentLane {
        var lane = AgentLane(id: id, title: id, directory: URL(fileURLWithPath: "/w/" + folder), backendID: "codex",
                             isClosable: true, section: section)
        lane.sessionName = session
        return lane
    }

    func testAttachingARowKeepsItsPlaceFoldsTheOtherRowAndUndoRestoresBoth() throws {
        let store = store()
        store.add(lane("top", "top", section: "A"), focus: false, open: false)
        store.add(lane("viewer", "view", section: "B", session: "cx-view"), focus: false, open: false)
        store.add(lane("owner", "ownerdir", section: "C", session: "cx-owner"), focus: false, open: false)
        store.add(lane("bottom", "bottom", section: "C"), focus: false, open: false)
        let before = store.displayOrder.map(\.id)
        store.setName("owner", to: "Owner lane")

        let undo = try XCTUnwrap(store.attachRow("viewer", toTmuxSession: "cx-owner", host: nil))
        store.bringSession.undo = undo
        XCTAssertEqual(store.lanes.filter { $0.sessionName == "cx-owner" }.map(\.id), ["viewer"], "one row remains")
        let kept = try XCTUnwrap(store.lanes.first { $0.id == "viewer" })
        XCTAssertEqual(store.layout.section(of: kept), "B", "the row keeps its section")
        XCTAssertEqual(kept.title, "owner")
        XCTAssertEqual(store.layout.names["viewer"], "Owner lane")
        XCTAssertFalse(store.lanes.contains { $0.id == "owner" })

        store.undoBringHere()
        XCTAssertEqual(store.displayOrder.map(\.id), before, "rows are back in their places")
        XCTAssertEqual(store.lanes.first { $0.id == "viewer" }?.sessionName, "cx-view")
        XCTAssertEqual(store.lanes.first { $0.id == "owner" }?.sessionName, "cx-owner")
        XCTAssertEqual(store.layout.section(of: try XCTUnwrap(store.lanes.first { $0.id == "owner" })), "C")
        XCTAssertEqual(store.layout.names["owner"], "Owner lane")
        XCTAssertNil(store.layout.names["viewer"])
        XCTAssertNil(store.bringSession.undo)
    }

    func testAFoundRowIsFoldedAndComesBackOnUndo() throws {
        let store = store()
        store.add(lane("viewer", "view", session: "cx-view"), focus: false, open: false)
        store.received(found: [.init(backendID: "codex", session: DiscoveredSession(kind: "tmux", name: "cx-owner", directory: "/w/ownerdir"))])
        XCTAssertEqual(store.lanes.filter { store.isDetached($0.id) }.count, 1)
        let undo = try XCTUnwrap(store.attachRow("viewer", toTmuxSession: "cx-owner", host: nil))
        store.bringSession.undo = undo
        XCTAssertEqual(undo.folded.count, 1)
        XCTAssertTrue(store.lanes.allSatisfy { !store.isDetached($0.id) }, "the found row is folded into the row")
        XCTAssertEqual(store.lanes.count, 1)
        XCTAssertTrue(store.hiddenSessions.isEmpty, "the session is the row's now, so it is not left hidden")
        store.undoBringHere()
        XCTAssertEqual(store.lanes.first?.sessionName, "cx-view")
        XCTAssertTrue(store.hiddenSessions.isEmpty, "the found row may be listed again")
    }

    func testARowTheAppListsIsNotFoldedAwayAndABadNameChangesNothing() throws {
        let store = store()
        store.add(lane("viewer", "view", session: "cx-view"), focus: false, open: false)
        var fixed = lane("fixed", "ownerdir", session: "cx-owner")
        fixed.isClosable = false
        store.add(fixed, focus: false, open: false)
        let undo = try XCTUnwrap(store.attachRow("viewer", toTmuxSession: "cx-owner", host: nil))
        XCTAssertTrue(undo.folded.isEmpty)
        XCTAssertTrue(store.lanes.contains { $0.id == "fixed" })
        XCTAssertNil(store.attachRow("viewer", toTmuxSession: "-bad:name", host: nil))
        XCTAssertNil(store.attachRow("viewer", toTmuxSession: "cx-ok", host: "-oProxyCommand=x"))
        XCTAssertEqual(store.lanes.first { $0.id == "viewer" }?.sessionName, "cx-owner")
    }

    // MARK: The menu

    func testTheCommandIsOnTheMenuOnlyOnTheLockScreen() {
        var state = LaneMenuState()
        XCTAssertFalse(LaneMenuPlan.commands(state).contains(.bringSessionHere))
        state.canBringSession = true
        XCTAssertTrue(LaneMenuPlan.commands(state).contains(.bringSessionHere))
        state.isDetached = true
        state.isAttached = false
        XCTAssertTrue(LaneMenuPlan.commands(state).contains(.bringSessionHere))
        XCTAssertEqual(LaneMenuCommand.bringSessionHere.title(for: state), "Bring Session Here…")
    }

    func testTheStoreOffersItOnlyToACodexLaneOnTheLockScreen() throws {
        let store = store()
        store.add(lane("viewer", "view", session: "cx-view"), focus: false, open: false)
        XCTAssertTrue(store.isCodexLane("viewer"))
        XCTAssertFalse(store.canBringSession("viewer"))
        store.sessions["viewer"]?.showsCodexLock = true
        XCTAssertTrue(store.canBringSession("viewer"))
        XCTAssertTrue(store.isEnabled(.bringSessionHere, for: try XCTUnwrap(store.sessions["viewer"])))
    }
}

private extension CommandLaneBackend {
    func withID(_ id: String) -> CommandLaneBackend {
        var copy = self
        copy.id = id
        return copy
    }
}
