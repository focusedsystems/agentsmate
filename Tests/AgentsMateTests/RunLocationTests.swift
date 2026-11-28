import XCTest
import Darwin
@testable import AgentsMate

final class RunLocationTests: XCTestCase {
    private let hosts = HostIdentity(thisMac: ["alpha-laptop", "Alpha-Local"], registry: ["desk-hub", "alpha-laptop", "side-pc"])
    private let app: pid_t = 1
    private let ssh = "/usr/bin/ssh"
    private let appSSHArgs = ["-t", "-o", "ConnectTimeout=5", "--", "desk-hub", "/bin/zsh -lc 'exec agent attach abc'"]

    private func proc(_ pid: pid_t, parent: pid_t = 10, group: pid_t? = nil, path: String, argv: [String]? = nil,
                      tty: Bool = true, start: Int64 = 100) -> ProcessFact {
        ProcessFact(pid: pid, parent: parent, group: group ?? pid, start: start, hasTerminal: tty, path: path, arguments: argv ?? [path])
    }

    private func facts(_ processes: [ProcessFact], foreground: pid_t = 10, start: Int64? = 100, pane: PaneFacts? = nil) -> TerminalFacts {
        TerminalFacts(app: app, shell: 10, shellStart: start, foreground: foreground, processes: processes, pane: pane)
    }

    private func shellProc(group: pid_t = 10) -> ProcessFact { proc(10, parent: app, group: group, path: "/bin/zsh", argv: ["-zsh"]) }

    private func ownSSHFacts(args: [String]? = nil, extra: [ProcessFact] = []) -> TerminalFacts {
        facts([proc(10, parent: app, group: 10, path: "/usr/bin/ssh", argv: [ssh] + (args ?? appSSHArgs))] + extra)
    }

    private func decide(_ f: TerminalFacts, _ hint: LaunchLocation) -> RunLocation {
        RunLocationResolver.decide(f, hint: hint, hosts: hosts)
    }

    private var ownHint: LaunchLocation { .ownSSH(executable: ssh, arguments: appSSHArgs, destination: "desk-hub") }

    // MARK: The app's own ssh

    func testTheAppsOwnSshAttachIsThatMac() {
        XCTAssertEqual(decide(ownSSHFacts(), ownHint), .otherMac("desk-hub"))
    }

    func testAnySshThatIsNotExactlyTheLaunchIsUnknown() {
        XCTAssertEqual(decide(ownSSHFacts(args: appSSHArgs + ["extra"]), ownHint), .unknown)
        XCTAssertEqual(decide(ownSSHFacts(args: ["-J", "x"] + appSSHArgs), ownHint), .unknown)
        var other = appSSHArgs; other[4] = "side-pc"
        XCTAssertEqual(decide(ownSSHFacts(args: other), ownHint), .unknown, "a destination that differs from the launch")
        XCTAssertEqual(decide(ownSSHFacts(extra: [proc(11, parent: 10, path: "/usr/bin/nc")]), ownHint), .unknown, "a proxy helper under the ssh")
        XCTAssertEqual(decide(ownSSHFacts(extra: [proc(11, parent: 10, path: "/usr/bin/ssh", argv: ["ssh", "side-pc"])]), ownHint), .unknown, "a nested ssh")
    }

    func testTheSshMustBeTiedToTheLaunch() {
        XCTAssertEqual(decide(facts([proc(10, parent: 77, path: "/usr/bin/ssh", argv: [ssh] + appSSHArgs)]), ownHint), .unknown, "not a child of the app")
        let f = ownSSHFacts()
        var wrongStart = f; wrongStart.shellStart = 999
        XCTAssertEqual(decide(wrongStart, ownHint), .unknown, "a different start time")
        var noStart = f; noStart.shellStart = nil
        XCTAssertEqual(decide(noStart, ownHint), .unknown)
        var background = f; background.foreground = 5
        XCTAssertEqual(decide(background, ownHint), .unknown, "not the foreground job")
        XCTAssertEqual(decide(facts([shellProc()]), ownHint), .unknown, "the ssh has ended and the shell is back")
    }

    func testTheHintIsNeverEnoughByItself() {
        let leader = proc(20, parent: 10, group: 20, path: "/usr/bin/ssh", argv: ["ssh", "desk-hub"])
        XCTAssertEqual(decide(facts([shellProc(), leader], foreground: 20), ownHint), .unknown, "some other foreground ssh")
    }

    func testDestinationsMustBeABareUnambiguousAlias() {
        func hint(_ d: String) -> LaunchLocation { .ownSSH(executable: ssh, arguments: appSSHArgs, destination: d) }
        XCTAssertEqual(decide(ownSSHFacts(), hint("me@desk-hub")), .unknown)
        XCTAssertEqual(decide(ownSSHFacts(), hint("Desk-Hub")), .unknown)
        XCTAssertEqual(decide(ownSSHFacts(), hint("not-listed")), .unknown)
        XCTAssertEqual(decide(ownSSHFacts(), hint("alpha-laptop")), .unknown, "this Mac's own name is not another Mac")
        XCTAssertEqual(decide(ownSSHFacts(), hint("alpha-local")), .unknown)
        let twice = HostIdentity(thisMac: ["me"], registry: ["desk-hub", "Desk-Hub"])
        XCTAssertEqual(RunLocationResolver.decide(ownSSHFacts(), hint: ownHint, hosts: twice), .unknown, "two entries share the name")
        XCTAssertEqual(RunLocationResolver.decide(ownSSHFacts(), hint: ownHint, hosts: HostIdentity(thisMac: [], registry: [])), .unknown)
        let shared = HostIdentity(thisMac: ["desk-hub"], registry: ["desk-hub"])
        XCTAssertEqual(RunLocationResolver.decide(ownSSHFacts(), hint: ownHint, hosts: shared), .unknown, "a name this Mac also answers to")
    }

    // MARK: Programs on this Mac

    func testAProgramThisAppLaunchedHereIsThisMac() {
        let agent = proc(20, parent: 10, group: 20, path: "/home/me/.local/bin/agent", argv: ["agent"])
        XCTAssertEqual(decide(facts([shellProc(), agent], foreground: 20), .local(programs: ["agent"], shell: "zsh")), .thisMac)
        let exec = proc(10, parent: app, group: 10, path: "/home/me/.local/bin/agent", argv: ["agent", "attach", "x"])
        XCTAssertEqual(decide(facts([exec]), .local(programs: ["agent"], shell: "zsh")), .thisMac)
    }

    func testAShellAtItsPromptIsThisMacAndOnlyForAShellLane() {
        XCTAssertEqual(decide(facts([shellProc()]), .local(programs: [], shell: "zsh")), .thisMac)
        XCTAssertEqual(decide(facts([shellProc()]), .local(programs: ["agent"], shell: "zsh")), .unknown)
        XCTAssertEqual(decide(facts([shellProc()]), .local(programs: [], shell: "bash")), .unknown)
    }

    func testAScriptThatMerelyHasTheProgramsNameIsNotTheProgram() {
        let script = proc(20, parent: 10, group: 20, path: "/bin/bash", argv: ["bash", "/tmp/agent"])
        XCTAssertEqual(decide(facts([shellProc(), script], foreground: 20), .local(programs: ["agent"], shell: "zsh")), .unknown)
    }

    func testAnyTransportWithATerminalMakesAProgramUnknown() {
        let agent = proc(20, parent: 10, group: 20, path: "/home/me/.local/bin/agent", argv: ["agent"])
        for transport in ["ssh", "mosh-client", "telnet", "et", "autossh"] {
            let other = proc(30, parent: 20, group: 30, path: "/usr/bin/\(transport)", argv: [transport, "side-pc"], tty: true)
            XCTAssertEqual(decide(facts([shellProc(), agent, other], foreground: 20), .local(programs: ["agent"], shell: "zsh")), .unknown, transport)
        }
        let renamed = proc(30, parent: 20, group: 30, path: "/tmp/innocent", argv: ["ssh", "side-pc"])
        XCTAssertEqual(decide(facts([shellProc(), agent, renamed], foreground: 20), .local(programs: ["agent"], shell: "zsh")), .unknown, "by argv[0] too")
        let batch = proc(31, parent: 20, group: 31, path: "/usr/bin/ssh", argv: ["ssh", "-n", "side-pc", "true"], tty: false)
        XCTAssertEqual(decide(facts([shellProc(), agent, batch], foreground: 20), .local(programs: ["agent"], shell: "zsh")), .thisMac, "an ssh with no terminal carries none")
    }

    func testMissingOrInconsistentFactsAreUnknown() {
        let agent = proc(20, parent: 10, group: 20, path: "/home/me/.local/bin/agent", argv: ["agent"])
        XCTAssertEqual(decide(facts([shellProc()], foreground: 20), .local(programs: ["agent"], shell: "zsh")), .unknown, "no leader")
        XCTAssertEqual(decide(facts([shellProc(), agent], foreground: 0), .local(programs: ["agent"], shell: "zsh")), .unknown)
        let empty = proc(20, parent: 10, group: 20, path: "/home/me/.local/bin/agent", argv: [""])
        XCTAssertEqual(decide(facts([shellProc(), empty], foreground: 20), .local(programs: ["agent"], shell: "zsh")), .unknown, "empty argv[0]")
        let nopath = proc(20, parent: 10, group: 20, path: "", argv: ["agent"])
        XCTAssertEqual(decide(facts([shellProc(), nopath], foreground: 20), .local(programs: ["agent"], shell: "zsh")), .unknown)
    }

    func testAWrapperScriptIsAlwaysUnknown() {
        let wrapper = proc(20, parent: 10, group: 20, path: "/bin/bash", argv: ["bash", "/tmp/wrapper"])
        let sshProc = proc(21, parent: 20, group: 20, path: "/usr/bin/ssh", argv: ["ssh", "desk-hub", "-t", "run 'x'"])
        XCTAssertEqual(decide(facts([shellProc(), wrapper, sshProc], foreground: 20), .inspect), .unknown)
        XCTAssertEqual(decide(facts([shellProc()], foreground: 10), .inspect), .unknown)
    }

    // MARK: tmux

    private let tmuxArgs = ["/opt/bin/tmux", "attach-session", "-t", "=name-1"]

    private func tmuxFacts(client: [String]? = nil, pane: PaneFacts?) -> TerminalFacts {
        facts([proc(10, parent: app, group: 10, path: "/opt/bin/tmux", argv: client ?? tmuxArgs)], pane: pane)
    }

    func testALocalTmuxSessionWhoseActivePaneIsAProgramIsThisMac() {
        let pane = PaneFacts(session: "name-1", root: 50, processes: [proc(50, parent: 1, path: "/home/me/.local/bin/agent", argv: ["agent"])])
        XCTAssertEqual(decide(tmuxFacts(pane: pane), .localTmux(session: "name-1", tmux: "/opt/bin/tmux", programs: ["agent"])), .thisMac)
    }

    func testTmuxIsUnknownUnlessEveryPartIsResolved() {
        let hint = LaunchLocation.localTmux(session: "name-1", tmux: "/opt/bin/tmux", programs: ["agent"])
        XCTAssertEqual(decide(tmuxFacts(pane: nil), hint), .unknown, "no pane resolved")
        let other = PaneFacts(session: "name-2", root: 50, processes: [proc(50, parent: 1, path: "/home/me/.local/bin/agent", argv: ["agent"])])
        XCTAssertEqual(decide(tmuxFacts(pane: other), hint), .unknown, "another session's pane")
        let remote = PaneFacts(session: "name-1", root: 50, processes: [proc(50, parent: 1, path: "/bin/zsh", argv: ["zsh"]),
                                                                        proc(51, parent: 50, path: "/usr/bin/ssh", argv: ["ssh", "side-pc"])])
        XCTAssertEqual(decide(tmuxFacts(pane: remote), hint), .unknown, "an ssh in the pane")
        let stranger = PaneFacts(session: "name-1", root: 50, processes: [proc(50, parent: 1, path: "/tmp/other", argv: ["other"])])
        XCTAssertEqual(decide(tmuxFacts(pane: stranger), hint), .unknown, "an unexpected program in the pane")
        let good = PaneFacts(session: "name-1", root: 50, processes: [proc(50, parent: 1, path: "/home/me/.local/bin/agent", argv: ["agent"])])
        XCTAssertEqual(decide(tmuxFacts(client: ["/opt/bin/tmux", "-L", "x", "attach-session", "-t", "=name-1"], pane: good), hint), .unknown, "another tmux server")
        XCTAssertEqual(decide(tmuxFacts(client: ["tmux", "attach-session", "-t", "=name-1"], pane: good), hint), .unknown)
    }

    // MARK: argv layout

    private func buffer(argc: Int32, exec: String, padding: Int = 3, args: [String], env: [String] = ["HOME=/x"]) -> [UInt8] {
        var bytes = withUnsafeBytes(of: argc) { Array($0) }
        bytes += Array(exec.utf8) + [0] + [UInt8](repeating: 0, count: padding)
        for a in args { bytes += Array(a.utf8) + [0] }
        for e in env { bytes += Array(e.utf8) + [0] }
        return bytes
    }

    func testArgvParsesTheKernelLayout() {
        let ok = buffer(argc: 3, exec: "/usr/bin/ssh", args: ["ssh", "-t", "host"])
        XCTAssertEqual(ProcessProbe.parseArguments(ok, executableName: "ssh"), ["ssh", "-t", "host"])
        XCTAssertEqual(ProcessProbe.parseArguments(buffer(argc: 1, exec: "/bin/zsh", args: ["-zsh"]), executableName: "zsh"), ["-zsh"])
        XCTAssertEqual(ProcessProbe.parseArguments(buffer(argc: 1, exec: "/bin/zsh", padding: 0, args: ["zsh"], env: []), executableName: "zsh"), ["zsh"])
    }

    func testHostileArgvBuffersAreRefused() {
        XCTAssertNil(ProcessProbe.parseArguments(buffer(argc: 2, exec: "/usr/bin/ssh", args: ["", "host"]), executableName: "ssh"), "empty argv[0] looks like padding")
        XCTAssertNil(ProcessProbe.parseArguments(buffer(argc: 3, exec: "/usr/bin/ssh", args: ["ssh", "host"], env: []), executableName: "ssh"), "count larger than the strings")
        XCTAssertNil(ProcessProbe.parseArguments(buffer(argc: 0, exec: "/usr/bin/ssh", args: ["ssh"]), executableName: "ssh"))
        XCTAssertNil(ProcessProbe.parseArguments(buffer(argc: 99999, exec: "/usr/bin/ssh", args: ["ssh"]), executableName: "ssh"))
        XCTAssertNil(ProcessProbe.parseArguments(buffer(argc: 1, exec: "/usr/bin/ssh", args: ["innocent"]), executableName: "ssh"), "argv[0] does not name the executable")
        XCTAssertNil(ProcessProbe.parseArguments(buffer(argc: 1, exec: "/usr/bin/ssh", args: ["ssh"], env: ["not an assignment"]), executableName: "ssh"))
        XCTAssertNil(ProcessProbe.parseArguments(buffer(argc: 1, exec: "", args: ["ssh"]), executableName: "ssh"))
        var cut = buffer(argc: 1, exec: "/usr/bin/ssh", args: ["ssh"], env: []); cut.removeLast()
        XCTAssertNil(ProcessProbe.parseArguments(cut, executableName: "ssh"), "the last string is not terminated")
        XCTAssertNil(ProcessProbe.parseArguments([1, 0, 0], executableName: "ssh"))
        XCTAssertNil(ProcessProbe.parseArguments(Array(buffer(argc: 2, exec: "/usr/bin/ssh", args: ["ssh", "a"]).prefix(18)), executableName: "ssh"))
    }

    // MARK: The live table

    func testTheLiveTableListsThisProcessAndReadsItsOwnArguments() throws {
        let rows = try XCTUnwrap(ProcessProbe.listAll())
        XCTAssertTrue(rows.contains { $0.pid == getpid() })
        let me = try XCTUnwrap(ProcessProbe.realPath(getpid()))
        let argv = try XCTUnwrap(ProcessProbe.arguments(of: getpid(), executableName: (me as NSString).lastPathComponent))
        XCTAssertEqual(argv.first.map { ($0 as NSString).lastPathComponent }, (CommandLine.arguments[0] as NSString).lastPathComponent)
        XCTAssertEqual(argv.count, CommandLine.arguments.count)
    }

    private func spawn(_ script: String) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", script]
        try process.run()
        return process
    }

    func testAnEmptyArgv0ProcessIsRefusedNatively() throws {
        let child = try spawn(#"exec -a "" /bin/sleep 30"#)
        addTeardownBlock { if child.isRunning { child.terminate() } }
        var row: ProcessProbe.Row?
        for _ in 0..<200 where row == nil {
            row = ProcessProbe.listAll()?.first { $0.pid == child.processIdentifier }
            if let r = row, ProcessProbe.realPath(r.pid)?.hasSuffix("/sleep") != true { row = nil; usleep(10_000) }
        }
        let found = try XCTUnwrap(row)
        XCTAssertNil(ProcessProbe.fact(found), "an empty argv[0] is not read")
    }

    func testCaptureOfARealChildTreeIsConsistentAndRefusesAChangeBetweenReads() throws {
        let child = try spawn("exec /bin/sleep 30")
        addTeardownBlock { if child.isRunning { child.terminate() } }
        let pid = child.processIdentifier
        var start: Int64?
        for _ in 0..<200 where start == nil || ProcessProbe.realPath(pid)?.hasSuffix("/sleep") != true {
            start = ProcessProbe.startTime(of: pid); usleep(10_000)
        }
        let group = getpgid(pid)
        let captured = try XCTUnwrap(ProcessProbe.capture(shell: pid, shellStart: start, foreground: { group }, hint: .inspect))
        XCTAssertEqual(captured.processes.map(\.pid), [pid])
        XCTAssertEqual(captured.processes.first?.name, "sleep")
        XCTAssertEqual(captured.app, getpid())
        var calls = 0
        XCTAssertNil(ProcessProbe.capture(shell: pid, shellStart: start, foreground: { calls += 1; return calls == 1 ? group : group + 1 }, hint: .inspect),
                     "the foreground group changed while the processes were read")
        XCTAssertNil(ProcessProbe.capture(shell: pid, shellStart: start, foreground: { nil }, hint: .inspect))
        XCTAssertNil(ProcessProbe.capture(shell: 0, shellStart: start, foreground: { group }, hint: .inspect))
    }

    func testAProcessThatEndsOrIsReplacedIsNotCaptured() throws {
        let child = try spawn("exec /bin/sleep 30")
        let pid = child.processIdentifier
        var start: Int64?
        for _ in 0..<200 where start == nil || ProcessProbe.realPath(pid)?.hasSuffix("/sleep") != true {
            start = ProcessProbe.startTime(of: pid); usleep(10_000)
        }
        child.terminate(); child.waitUntilExit()
        XCTAssertNil(ProcessProbe.capture(shell: pid, shellStart: start, foreground: { pid }, hint: .inspect))
    }
}
