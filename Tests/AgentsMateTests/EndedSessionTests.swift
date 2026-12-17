import XCTest
@testable import AgentsMate

// Nothing here runs tmux, a shell, an agent or ssh. Every command goes to a stand-in runner that answers from text the test
// writes, the operating system's answer about a server process is a closure, a started terminal is a closure that records the
// launch it was given, and each store has a preferences suite and no files of its own (its suite is removed afterwards).
// None of these tests builds a ClaudeBackgroundLaneBackend or reads the hosts registry.

private let tmuxPath = "/opt/test/bin/tmux"
private let serverPID = 4242
private let serverStart = 1_799_999_000
private let socket = "/private/tmp/tmux-1/default"
private let testTTY = "/dev/ttys099"

private func clientLine(tty: String = testTTY, name: String = "cx-alpha", id: String = "$7", created: Int = 1_800_000_000,
                        pid: Int = serverPID, start: Int = serverStart, socket: String = socket) -> String {
    [tty, name, id, "\(created)", "\(pid)", "\(start)", socket].joined(separator: "\t") + "\n"
}

private func listLine(name: String = "cx-alpha", id: String = "$7", created: Int = 1_800_000_000,
                      pid: Int = serverPID, start: Int = serverStart, socket: String = socket) -> String {
    [id, name, "\(created)", "\(pid)", "\(start)", socket].joined(separator: "\t") + "\n"
}

private func identityLine(name: String = "cx-alpha", id: String = "$7", created: Int = 1_800_000_000, pid: Int = serverPID,
                          start: Int = serverStart, socket: String = socket, version: String = AttachOnly.testedTmuxVersions[0]) -> String {
    [name, id, "\(created)", "\(pid)", "\(start)", socket, "1", version, "120", "30"].joined(separator: "\t") + "\n"
}

/// Answers every tmux command from text set by the test, and records each one.
private final class StubTmux: BoundedCommandRunner, @unchecked Sendable {
    struct Call: Sendable { var executable: String; var arguments: [String] }
    private let lock = NSLock()
    private var recorded: [Call] = []
    var calls: [Call] { lock.withLock { recorded } }
    let clients = LockedValue<Data?>(nil)
    let listing = LockedValue<Data?>(nil)
    let identity = LockedValue<Data?>(nil)
    let hold = LockedValue(false)

    func set(clients text: String?) { clients.update { $0 = text.map { Data($0.utf8) } } }
    /// A listing as the shell line prints it: the output, then the exit status of tmux. Nil is a command that failed.
    func set(listing text: String?, status: Int = 0) { listing.update { $0 = text.map { Data(($0 + "\nAMRC=\(status)\n").utf8) } } }
    func set(identity text: String?, status: Int = 0) { identity.update { $0 = text.map { Data(($0 + "\nAMRC=\(status)\n").utf8) } } }
    /// What tmux prints when nothing answers on the socket, in its own words.
    func set(listingNoServerOn socket: String) { set(listing: "no server running on \(socket)\n", status: 1) }
    func count(_ word: String) -> Int { calls.filter { $0.arguments.contains(word) || $0.arguments.contains { $0.contains(word) } }.count }
    var scripts: [String] { calls.filter { $0.executable == "/bin/sh" }.compactMap { $0.arguments.last } }

    func run(executable: String, arguments: [String], environment: [String: String]?, limit: Int, timeout: TimeInterval) async -> Data? {
        lock.withLock { recorded.append(Call(executable: executable, arguments: arguments)) }
        while hold.value { try? await Task.sleep(for: .milliseconds(5)) }
        if arguments.contains("list-clients") { return clients.value }
        if executable == "/bin/sh", arguments.count == 2, arguments[0] == "-c" {
            return arguments[1].contains(TmuxSessionEnd.listFormat) ? listing.value : identity.value
        }
        return nil
    }
}

@MainActor
private func eventually(_ ok: () -> Bool) async -> Bool {
    for _ in 0..<400 {
        if ok() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return ok()
}

/// One store with one Codex tmux lane, `a`, and everything a check would run replaced.
@MainActor
private final class Rig {
    let store: AgentLaneStore
    let stub: StubTmux
    let suite: String
    let defaults: UserDefaults
    let wants: LockedValue<Bool>
    let sessionName: LockedValue<String>
    let serverExists: LockedValue<Bool?>
    var closed: [(String, AgentLaneStore.CloseDecision)] = []
    var starts: [TerminalLaunch?] = []
    let lane: AgentLane

    static func backend(agent: String? = "codex", host: String? = nil, name: LockedValue<String>) -> CommandLaneBackend {
        .tmuxLane(id: "cx", displayName: "Cx", command: "codex-lane-wrapper", statusAgent: agent,
                  tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: { _ in name.value }, host: host, tmux: tmuxPath))
    }

    init(feature: Bool = true, agent: String? = "codex", closable: Bool = true, laneHost: String? = nil, defaults existing: UserDefaults? = nil) {
        let wants = LockedValue(true), name = LockedValue("cx-alpha"), exists = LockedValue<Bool?>(true), stub = StubTmux()
        let suite = "agentsmate-ended-\(UUID().uuidString)"
        let defaults = existing ?? UserDefaults(suiteName: suite)!
        self.wants = wants; self.sessionName = name; self.serverExists = exists; self.stub = stub
        self.suite = suite; self.defaults = defaults
        var closes: (@Sendable (AgentLane) -> Bool)?
        if feature { closes = { _ in wants.value } }
        let config = AgentLaneStore.Configuration(
            termProgram: "T", defaultsPrefix: "ended.", sessionFileDirectory: nil, usageSources: [], summaryCacheFile: nil,
            pullRequestLedgerFile: nil, pullRequestSeedFile: nil, findsDetachedSessions: false, sharedLanes: nil, showsHome: false,
            liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil, sessionOwnerFile: nil,
            closesLaneWhenSessionEnds: closes)
        store = AgentLaneStore(configuration: config, backends: [Self.backend(agent: agent, name: name), CommandLaneBackend.shell],
                               statusFeed: nil, defaults: defaults)
        var lane = AgentLane(id: "a", title: "Alpha", directory: URL(fileURLWithPath: "/w/alpha"), backendID: "cx", isClosable: closable)
        lane.host = laneHost
        self.lane = lane
        store.makeTmuxEndChecker = { tmux in
            TmuxEndChecker(tmux: tmux, runner: stub, serverProcessExists: { _ in exists.value }, recheckDelay: .zero)
        }
        store.didCloseLane = { [unowned self] lane, decision in self.closed.append((lane.id, decision)) }
        store.add(lane, open: false)
        wire()
    }

    func wire() {
        session?.startProbeForTests = { [unowned self] launch in self.starts.append(launch) }
    }

    var session: AgentLaneSession? { store.sessions["a"] }

    /// The terminal is running on a pseudo terminal and tmux says which session its client is in.
    func attachAndBind(clients: String? = nil) async {
        guard let session else { return XCTFail("no session") }
        session.markStartedForTests()
        session.ttyForTests = testTTY
        stub.set(clients: clients ?? clientLine())
        store.endedSessionOutput(session)
        let asked = await eventually { self.stub.count("list-clients") > 0 && self.store.endWatches["a"]?.capturing == false }
        XCTAssertTrue(asked)
    }

    func terminalEnds() {
        guard let session else { return XCTFail("no session") }
        session.processEnded(ofView: ObjectIdentifier(session.view))
    }

    func tearDown() {
        store.detachAll()
        UserDefaults().removePersistentDomain(forName: suite)
    }
}

// MARK: The proof

final class EndedSessionProofTests: XCTestCase {
    private let bound = AttachedTmuxSession(name: "cx-alpha", id: "$7", created: 1_800_000_000, serverPID: Int64(serverPID),
                                            serverStart: Int64(serverStart), socket: socket)

    private func judge(_ listing: String?, exists: Bool? = true) -> TmuxSessionVerdict {
        TmuxSessionEnd.judge(bound, answer: listing.map { .sessions(Data($0.utf8)) } ?? .failed, serverProcessExists: exists)
    }

    private func judge(_ answer: TmuxSessionEnd.Answer, exists: Bool?) -> TmuxSessionVerdict {
        TmuxSessionEnd.judge(bound, answer: answer, serverProcessExists: exists)
    }

    func testTheClientOnThisTerminalGivesTheSession() {
        let output = clientLine(tty: "/dev/ttys001", name: "other", id: "$1") + clientLine()
        let found = AttachedTmuxSession.attached(toTTY: testTTY, expectedName: "cx-alpha", in: Data(output.utf8))
        XCTAssertEqual(found, bound)
    }

    func testNoSessionIsFoundUnlessEverythingChecks() {
        func found(_ text: String, name: String = "cx-alpha", ttyName: String = testTTY) -> AttachedTmuxSession? {
            AttachedTmuxSession.attached(toTTY: ttyName, expectedName: name, in: Data(text.utf8))
        }
        XCTAssertNil(found(clientLine(tty: "/dev/ttys001")), "no client on this terminal")
        XCTAssertNil(found(clientLine() + clientLine()), "two clients on one terminal is not one answer")
        XCTAssertNil(found(clientLine(name: "cx-other")), "attached to another session than the lane's")
        XCTAssertNil(found(clientLine(), name: "cx-alph"), "the name is exact")
        XCTAssertNil(found(clientLine() + "partial\tline\n"), "a partial line makes the whole answer unusable")
        XCTAssertNil(found(clientLine(id: "7")))
        XCTAssertNil(found(clientLine(pid: 0)))
        XCTAssertNil(found(clientLine(socket: "relative")))
        XCTAssertNil(found(""))
        XCTAssertNil(AttachedTmuxSession.attached(toTTY: testTTY, expectedName: "cx-alpha", in: Data([0xFF, 0xFE, 0x0A])), "not text")
        XCTAssertNil(found(clientLine(), ttyName: "../tty"))
    }

    func testEndedIsAnsweredOnlyByTheTwoProofs() {
        XCTAssertEqual(judge(.noServer, exists: false), .ended(.serverProcessGone), "the process is gone and tmux says no server runs there")
        XCTAssertEqual(judge(nil, exists: false), .unconfirmed(.noAnswer), "a gone process is not enough without tmux's answer")
        XCTAssertEqual(judge(listLine(name: "other", id: "$3"), exists: true), .ended(.sessionAbsentOnSameServer))
        XCTAssertEqual(judge(listLine(name: "other", id: "$3") + listLine(name: "more", id: "$4")), .ended(.sessionAbsentOnSameServer))
    }

    func testARunningSessionIsNotEnded() {
        XCTAssertEqual(judge(listLine() + listLine(name: "other", id: "$3")), .running)
    }

    func testEveryFailureKeepsTheRow() {
        XCTAssertEqual(judge(nil, exists: true), .unconfirmed(.noAnswer), "a failed, timed-out or missing command")
        XCTAssertEqual(judge(nil, exists: nil), .unconfirmed(.noAnswer), "the server's process could not be looked at either")
        XCTAssertEqual(judge("", exists: true), .unconfirmed(.invalidAnswer), "an empty answer proves nothing")
        XCTAssertEqual(judge(listLine() + "half\tline\n"), .unconfirmed(.invalidAnswer), "partial")
        XCTAssertEqual(judge(listLine(id: "$x")), .unconfirmed(.invalidAnswer))
        XCTAssertEqual(judge(listLine(created: 0)), .unconfirmed(.invalidAnswer))
        XCTAssertEqual(judge(listLine(socket: "")), .unconfirmed(.invalidAnswer))
        XCTAssertNil(String(data: Data([0xFF]), encoding: .utf8))
        XCTAssertEqual(judge(.sessions(Data([0xFF, 0xFE])), exists: true), .unconfirmed(.invalidAnswer))
        XCTAssertEqual(judge(.noServer, exists: true), .unconfirmed(.inconsistent), "no server, yet the recorded process is there")
        XCTAssertEqual(judge(.noServer, exists: nil), .unconfirmed(.noAnswer))
        XCTAssertEqual(judge(listLine() + listLine(name: "x", id: "$8", pid: 9999)), .unconfirmed(.inconsistent), "two servers in one answer")
    }

    func testADifferentServerNeverProvesAnything() {
        // The same id and name on a server that restarted, which counts its ids again from the start.
        XCTAssertEqual(judge(listLine(pid: 5555, start: 1_800_000_500)), .unconfirmed(.differentServer))
        XCTAssertEqual(judge(listLine(name: "other", id: "$3", pid: 5555, start: 1_800_000_500)), .unconfirmed(.differentServer))
        XCTAssertEqual(judge(listLine(start: 1_800_000_500)), .unconfirmed(.differentServer), "same pid, another start time")
        XCTAssertEqual(judge(listLine(socket: "/private/tmp/tmux-1/other")), .unconfirmed(.differentServer))
    }

    func testTheSameNameAsAnotherSessionIsNotTheSameSession() {
        XCTAssertEqual(judge(listLine(id: "$9", created: 1_800_000_900)), .unconfirmed(.sameNameReturned), "kept, never attached or closed")
        XCTAssertEqual(judge(listLine(created: 1_800_000_900)), .unconfirmed(.inconsistent), "the same id with another creation time")
        XCTAssertEqual(judge(listLine(name: "cx-renamed")), .unconfirmed(.inconsistent), "the same id under another name")
    }

    func testTheCommandsAskAndChangeNothing() {
        let script = TmuxSessionEnd.listScript(tmux: tmuxPath, socket: socket, format: TmuxSessionEnd.listFormat)
        for text in [AttachedTmuxSession.clientsArguments.joined(separator: " "), script] {
            XCTAssertTrue(text.contains("-f /dev/null"))
            XCTAssertTrue(text.contains("list-clients") || text.contains("list-sessions"))
            for word in ["new-session", "attach", "kill", "send-keys", "respawn", "run-shell", "source-file", "if-shell"] {
                XCTAssertFalse(text.contains(word), word)
            }
        }
        XCTAssertTrue(script.contains(" -S '\(socket)' list-sessions"), "the recorded socket, so no other server answers")
        XCTAssertTrue(script.hasPrefix("exec 2>&1; '\(tmuxPath)' -u -f /dev/null -S "))
    }

    func testOnlyTmuxsOwnWordsForNoServerCount() {
        func answer(_ text: String) -> TmuxSessionEnd.Answer { TmuxSessionEnd.answer(fromScriptOutput: Data(text.utf8), socket: socket) }
        XCTAssertEqual(answer("no server running on \(socket)\n\nAMRC=1\n"), .noServer)
        XCTAssertEqual(answer("error connecting to \(socket) (No such file or directory)\n\nAMRC=1\n"), .noServer)
        XCTAssertEqual(answer("no server running on /private/tmp/tmux-1/other\n\nAMRC=1\n"), .failed, "another socket's words")
        XCTAssertEqual(answer("no server running on \(socket)\n\nAMRC=0\n"), .sessions(Data("no server running on \(socket)\n".utf8)), "a success is judged as a listing, and is not valid")
        XCTAssertEqual(answer("error connecting to \(socket) (Permission denied)\n\nAMRC=1\n"), .failed)
        XCTAssertEqual(answer("no server running on \(socket) at all\n\nAMRC=1\n"), .failed)
        XCTAssertEqual(answer("no server\n\nAMRC=1\n"), .failed)
        XCTAssertEqual(answer("no server running on \(socket)\n"), .failed, "no exit status")
        XCTAssertEqual(answer("\nAMRC=x\n"), .failed)
        XCTAssertEqual(TmuxSessionEnd.answer(fromScriptOutput: nil, socket: socket), .failed, "a failed or timed-out command")
        XCTAssertEqual(TmuxSessionEnd.answer(fromScriptOutput: Data([0xFF]), socket: socket), .failed)
        XCTAssertEqual(answer(listLine() + "\nAMRC=0\n"), .sessions(Data(listLine().utf8)))
        XCTAssertEqual(judge(answer("no server running on \(socket)\n\nAMRC=0\n"), exists: false), .unconfirmed(.invalidAnswer))
    }

    func testAGoneProcessNeedsTheSocketToBeEmptyOrWithoutThatName() {
        XCTAssertEqual(judge(listLine(name: "cx-alpha", id: "$1", pid: 5555, start: 1_800_000_500), exists: false), .unconfirmed(.sameNameReturned),
                       "a new server has a session of that name: it came back")
        XCTAssertEqual(judge(listLine(name: "cx-alpha", id: "$7"), exists: false), .unconfirmed(.sameNameReturned), "even with every recorded value")
        XCTAssertEqual(judge(listLine(name: "other", id: "$1", pid: 5555, start: 1_800_000_500) + listLine(name: "more", id: "$2", pid: 5555, start: 1_800_000_500), exists: false),
                       .ended(.serverProcessGone), "a new server with other names only")
        XCTAssertEqual(judge(nil, exists: false), .unconfirmed(.noAnswer))
        XCTAssertEqual(judge("", exists: false), .unconfirmed(.invalidAnswer))
        XCTAssertEqual(judge("garbage\n", exists: false), .unconfirmed(.invalidAnswer))
        XCTAssertEqual(judge(listLine(name: "other") + "half\tline\n", exists: false), .unconfirmed(.invalidAnswer))
    }

    func testAReusedProcessIdWithAnotherStartTimeIsAnotherServer() {
        // The process id exists again (another program, or a new tmux): it is not the recorded server, and it proves nothing.
        XCTAssertEqual(judge(listLine(name: "other", id: "$3", start: 1_800_000_500), exists: true), .unconfirmed(.differentServer))
        XCTAssertEqual(judge(listLine(start: 1_800_000_500), exists: true), .unconfirmed(.differentServer))
    }

    func testTheCheckerReadsOnlyOnTheRecordedSocketAndGivesUpWithoutAnAnswer() async {
        let stub = StubTmux()
        let exists = LockedValue<Bool?>(true)
        let checker = TmuxEndChecker(tmux: tmuxPath, runner: stub, serverProcessExists: { _ in exists.value }, recheckDelay: .zero)
        let verdict = await checker.verdict(for: bound)
        XCTAssertEqual(verdict, .unconfirmed(.noAnswer))
        XCTAssertEqual(stub.count("list-sessions"), 2, "one more look when the server's process is still there but did not answer")
        XCTAssertTrue(stub.scripts.allSatisfy { $0.contains(" -S '\(socket)' list-sessions") })
        XCTAssertTrue(stub.calls.allSatisfy { $0.executable == "/bin/sh" })

        exists.update { $0 = false }
        let before = stub.count("list-sessions")
        let failed = await checker.verdict(for: bound)
        XCTAssertEqual(failed, .unconfirmed(.noAnswer), "a gone process and a failed, timed-out or invalid listing")
        XCTAssertEqual(stub.count("list-sessions"), before + 1, "no second look: the process is not coming back")
        stub.set(listingNoServerOn: socket)
        let none = await checker.verdict(for: bound)
        XCTAssertEqual(none, .ended(.serverProcessGone))
        stub.set(listing: listLine(name: "cx-alpha", id: "$1", pid: 5555, start: 1_800_000_500))
        let returned = await checker.verdict(for: bound)
        XCTAssertEqual(returned, .unconfirmed(.sameNameReturned))
        stub.set(listing: listLine(name: "other", id: "$1", pid: 5555, start: 1_800_000_500))
        let others = await checker.verdict(for: bound)
        XCTAssertEqual(others, .ended(.serverProcessGone))
        stub.set(listing: "garbage\n")
        let invalid = await checker.verdict(for: bound)
        XCTAssertEqual(invalid, .unconfirmed(.invalidAnswer))
        stub.set(listing: "unexpected words\n", status: 1)
        let strange = await checker.verdict(for: bound)
        XCTAssertEqual(strange, .unconfirmed(.noAnswer))

        exists.update { $0 = nil }
        stub.set(listing: nil)
        let unknown = await checker.verdict(for: bound)
        XCTAssertEqual(unknown, .unconfirmed(.noAnswer))
        let relative = TmuxEndChecker(tmux: "tmux", runner: stub, serverProcessExists: { _ in false }, recheckDelay: .zero)
        let calls = stub.calls.count
        let unusable = await relative.verdict(for: bound)
        XCTAssertEqual(unusable, .unconfirmed(.noAnswer), "a program that is not an absolute path is never run")
        XCTAssertEqual(stub.calls.count, calls)
    }

    func testOnlyAServerProcessThatIsReallyGoneCountsAsGone() {
        XCTAssertEqual(TmuxEndChecker.processExists(Int64(ProcessInfo.processInfo.processIdentifier)), true)
        XCTAssertNil(TmuxEndChecker.processExists(0))
        XCTAssertNil(TmuxEndChecker.processExists(1))
        XCTAssertNil(TmuxEndChecker.processExists(-5))
        XCTAssertNil(TmuxEndChecker.processExists(Int64(Int32.max) + 1))
    }

    func testAnExactAttachIsByIdAndOnlyWhileTmuxStillShowsTheSessionAsRecorded() async {
        let stub = StubTmux()
        let checker = TmuxEndChecker(tmux: tmuxPath, runner: stub, serverProcessExists: { _ in true }, recheckDelay: .zero)
        stub.set(identity: identityLine())
        guard case .line(let line) = await checker.exactAttach(bound) else { return XCTFail("a session as recorded is attached") }
        XCTAssertTrue(line.contains("if-shell -F -t '$7'"))
        XCTAssertTrue(line.contains("attach-session -E"))
        XCTAssertFalse(line.contains("=cx-alpha"), "never by name")
        for word in StrictLauncher.forbidden { XCTAssertFalse(line.contains(word), word) }
        stub.set(identity: "")
        let gone = await checker.exactAttach(bound)
        XCTAssertEqual(gone, .notRunning)
        stub.set(identity: identityLine(id: "$9", created: 1_800_000_900))
        let other = await checker.exactAttach(bound)
        XCTAssertEqual(other, .refused("A different session has that name now."))
        stub.set(identity: identityLine(pid: 5555, start: 1_800_000_500))
        let restarted = await checker.exactAttach(bound)
        guard case .refused = restarted else { return XCTFail("a restarted server's session is not the recorded one") }
        stub.set(identity: identityLine(version: "9.9"))
        let untested = await checker.exactAttach(bound)
        guard case .refused = untested else { return XCTFail("an untested tmux version is not attached") }
        stub.set(identity: nil)
        let silent = await checker.exactAttach(bound)
        guard case .refused = silent else { return XCTFail("no answer is not 'not running'") }
        stub.set(identity: identityLine() + identityLine(id: "$8"))
        let twice = await checker.exactAttach(bound)
        guard case .refused = twice else { return XCTFail("two sessions of that name is not an answer") }
    }

    func testAGoneServerNeverAttachesAnotherSessionOfTheSameName() async {
        let stub = StubTmux()
        let checker = TmuxEndChecker(tmux: tmuxPath, runner: stub, serverProcessExists: { _ in false }, recheckDelay: .zero)
        stub.set(identity: identityLine(id: "$1", created: 1_800_000_900, pid: 5555, start: 1_800_000_500))
        let answer = await checker.exactAttach(bound)
        XCTAssertEqual(answer, .notRunning, "it says the session is not running")
        XCTAssertTrue(stub.calls.isEmpty, "and asks nothing, so nothing can be attached")
        // With the recorded process still there, the same words from another server are refused, never attached.
        let alive = TmuxEndChecker(tmux: tmuxPath, runner: stub, serverProcessExists: { _ in true }, recheckDelay: .zero)
        let other = await alive.exactAttach(bound)
        XCTAssertEqual(other, .refused("A different session has that name now."))
        XCTAssertTrue(stub.scripts.allSatisfy { $0.contains(" -S '\(socket)' list-sessions") })
        stub.set(identity: "no server running on \(socket)\n", status: 1)
        let none = await alive.exactAttach(bound)
        guard case .refused = none else { return XCTFail("no server while the process exists is not an answer") }
    }

    func testTheMessages() {
        XCTAssertEqual(EndedSessionState.checking.message(title: "Alpha"), "The terminal for Alpha ended. Checking whether its session has ended.")
        XCTAssertEqual(EndedSessionState.ended.message(title: "Alpha"), "Alpha's session has ended. Nothing was started.")
        XCTAssertEqual(EndedSessionState.stillRunning.message(title: "Alpha"), "The terminal for Alpha ended. Its session was still running when checked.")
        XCTAssertEqual(EndedSessionState.unconfirmed.message(title: "Alpha"),
                       "The terminal for Alpha ended. Whether its session is still running was not confirmed.")
        XCTAssertEqual(EndedSessionState.reattachRefused("Its session is not running.").message(title: "Alpha"),
                       "Its session is not running. Nothing was started. Open a new session for this folder from the + menu.")
        for state in [EndedSessionState.checking, .ended, .stillRunning, .unconfirmed] {
            XCTAssertFalse(state.message(title: "Alpha").contains("keeps running in its lane"))
        }
    }
}

// MARK: The row

@MainActor
final class EndedSessionStoreTests: XCTestCase {
    private var rigs: [Rig] = []

    private func rig(_ rig: Rig) -> Rig { rigs.append(rig); return rig }

    override func tearDown() async throws {
        rigs.forEach { $0.tearDown() }
        rigs = []
    }

    private func settled(_ rig: Rig) async {
        let done = await eventually { rig.session?.endedSession != .checking }
        XCTAssertTrue(done)
    }

    private func hidden(_ rig: Rig) -> [String]? { rig.defaults.stringArray(forKey: rig.store.keys.hiddenSessions) }

    func testItIsOffByDefaultAndAnAppThatDoesNotSetItSeesNothingNew() async {
        XCTAssertNil(AgentLaneStore.Configuration(termProgram: "T").closesLaneWhenSessionEnds)
        let r = rig(Rig(feature: false))
        await r.attachAndBindWithoutFeature()
        r.terminalEnds()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(r.stub.calls.count, 0, "no tmux command of any kind")
        XCTAssertNil(r.session?.endedSession)
        XCTAssertEqual(r.store.lanes.map(\.id), ["a"])
        XCTAssertTrue(r.closed.isEmpty)
        // Nothing has confirmed that the session still runs, so the bar no longer says that it does.
        XCTAssertEqual(LaneTerminalPane.endedBarText(for: r.session!), "The terminal for Alpha ended. Reattach opens its session if it's still running.")
        // What Reattach and an automatic open do is what they always did: the wrapper may start.
        r.store.reattach("a", origin: .person)
        XCTAssertEqual(r.starts.count, 1)
        XCTAssertNil(r.starts.first ?? nil, "the backend's own launch, not an attach-only one")
    }

    func testAProvenEndClosesTheRowAsAClosedLaneAndHidesNothing() async {
        let r = rig(Rig())
        await r.attachAndBind()
        XCTAssertEqual(r.store.endWatches["a"]?.bound?.id, "$7")
        r.stub.set(listing: listLine(name: "cx-other", id: "$3"))
        r.terminalEnds()
        let closed = await eventually { r.store.lanes.isEmpty }
        XCTAssertTrue(closed)
        XCTAssertEqual(r.closed.map(\.0), ["a"])
        XCTAssertEqual(r.closed.map(\.1), [.remove])
        XCTAssertNil(hidden(r), "no hidden-session record: nothing is left running, and a later session of that name must show")
        XCTAssertNil(r.defaults.stringArray(forKey: r.store.keys.endedSessions)?.first)
        XCTAssertTrue(r.starts.isEmpty)
        XCTAssertEqual(r.stub.count("list-sessions"), 1)
    }

    func testAServerThatIsGoneCountsOnlyWhenItsProcessIsGone() async {
        let reachable = rig(Rig())
        await reachable.attachAndBind()
        reachable.stub.set(listing: nil)
        reachable.terminalEnds()
        await settled(reachable)
        XCTAssertEqual(reachable.store.lanes.map(\.id), ["a"], "tmux not answering is not proof")
        XCTAssertEqual(reachable.session?.endedSession, .unconfirmed)

        let gone = rig(Rig())
        await gone.attachAndBind()
        gone.serverExists.update { $0 = false }
        gone.stub.set(listingNoServerOn: socket)
        gone.terminalEnds()
        let closed = await eventually { gone.store.lanes.isEmpty }
        XCTAssertTrue(closed)
        XCTAssertTrue(gone.stub.scripts.allSatisfy { $0.contains(" -S '\(socket)' list-sessions") })

        let returned = rig(Rig())
        await returned.attachAndBind()
        returned.serverExists.update { $0 = false }
        returned.stub.set(listing: listLine(name: "cx-alpha", id: "$1", pid: 5555, start: 1_800_000_500))
        returned.terminalEnds()
        await settled(returned)
        XCTAssertEqual(returned.store.lanes.map(\.id), ["a"], "a session of that name is on a new server: the row stays")
        XCTAssertEqual(returned.session?.endedSession, .unconfirmed)
        XCTAssertTrue(returned.closed.isEmpty)
        XCTAssertTrue(returned.starts.isEmpty)
    }

    func testEachFailureKeepsTheRowStartsNothingAndChangesNothing() async {
        let cases: [(String, String?, Bool?)] = [
            ("command failed, timed out, tmux missing or connection lost", nil, true),
            ("invalid output", "garbage\n", true),
            ("partial output", listLine() + "x\ty\n", true),
            ("empty output", "", true),
            ("a different server with the same id", listLine(pid: 5555, start: 1_800_000_500), true),
            ("the same name as a new session", listLine(id: "$9", created: 1_800_000_900), true),
            ("the server's process cannot be looked at", nil, nil),
        ]
        for (label, listing, exists) in cases {
            let r = rig(Rig())
            await r.attachAndBind()
            r.stub.set(listing: listing)
            r.serverExists.update { $0 = exists }
            r.terminalEnds()
            await settled(r)
            XCTAssertEqual(r.store.lanes.map(\.id), ["a"], label)
            XCTAssertEqual(r.session?.endedSession, .unconfirmed, label)
            XCTAssertTrue(r.closed.isEmpty, label)
            XCTAssertTrue(r.starts.isEmpty, label)
            XCTAssertNil(hidden(r), label)
        }
    }

    func testARunningSessionKeepsTheRowAndSaysSo() async {
        let r = rig(Rig())
        await r.attachAndBind()
        r.stub.set(listing: listLine())
        r.terminalEnds()
        await settled(r)
        XCTAssertEqual(r.session?.endedSession, .stillRunning)
        XCTAssertEqual(LaneTerminalPane.endedBarText(for: r.session!), "The terminal for Alpha ended. Its session was still running when checked.")
    }

    func testWithoutAnAnswerFromTmuxAboutTheClientNothingIsBoundAndTheRowStays() async {
        for clients in [clientLine(tty: "/dev/ttys001"), clientLine(name: "cx-other"), "junk\n"] {
            let r = rig(Rig())
            await r.attachAndBind(clients: clients)
            XCTAssertNil(r.store.endWatches["a"]?.bound)
            r.stub.set(listing: listLine(name: "x", id: "$3"))
            r.terminalEnds()
            await settled(r)
            XCTAssertEqual(r.store.lanes.map(\.id), ["a"])
            XCTAssertEqual(r.session?.endedSession, .unconfirmed)
            XCTAssertEqual(r.stub.count("list-sessions"), 0, "with nothing recorded, nothing is asked about the end")
        }
    }

    func testTheTerminalIsLookedAtOnPrintingAtMostAFewTimes() async {
        let r = rig(Rig())
        guard let session = r.session else { return XCTFail() }
        session.markStartedForTests()
        session.ttyForTests = testTTY
        r.stub.set(clients: nil)
        for _ in 0..<8 {
            r.store.endedSessionOutput(session)
            _ = await eventually { r.store.endWatches["a"]?.capturing == false }
        }
        XCTAssertEqual(r.stub.count("list-clients"), AgentLaneStore.maxCaptureAttempts)
    }

    func testTheAppSayingNoKeepsTheRowAndAsksNothing() async {
        let r = rig(Rig())
        r.wants.update { $0 = false }
        await r.attachAndBindWithoutFeature()
        r.terminalEnds()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(r.stub.calls.count, 0)
        XCTAssertNil(r.session?.endedSession)
        XCTAssertEqual(r.store.lanes.map(\.id), ["a"])
    }

    func testTheAppChangingItsAnswerBeforeTheCloseKeepsTheRow() async {
        let r = rig(Rig())
        await r.attachAndBind()
        r.stub.set(listing: listLine(name: "x", id: "$3"))
        r.stub.hold.update { $0 = true }
        r.terminalEnds()
        _ = await eventually { r.stub.count("list-sessions") > 0 }
        r.wants.update { $0 = false }
        r.stub.hold.update { $0 = false }
        await settled(r)
        XCTAssertEqual(r.store.lanes.map(\.id), ["a"])
        XCTAssertTrue(r.closed.isEmpty)
        XCTAssertEqual(r.session?.endedSession, .unconfirmed)
    }

    func testARowThatChangesDuringTheCheckIsKept() async {
        enum Change: CaseIterable { case reattached, moved, renamedToAnotherSession, replaced }
        for change in Change.allCases {
            let r = rig(Rig())
            await r.attachAndBind()
            r.stub.set(listing: listLine(name: "x", id: "$3"))
            r.stub.hold.update { $0 = true }
            let old = r.session
            r.terminalEnds()
            _ = await eventually { r.stub.count("list-sessions") > 0 }
            switch change {
            case .reattached:
                r.store.setEndedSession(nil, on: r.session!)
                r.store.open("a", origin: .person, intent: .resume)
            case .moved:
                r.store.setHost("a", to: "another-mac", reattach: false)
            case .renamedToAnotherSession:
                r.sessionName.update { $0 = "cx-beta" }
            case .replaced:
                r.store.close("a", origin: .system)
                r.store.add(r.lane, open: false)
                r.wire()
            }
            r.stub.hold.update { $0 = false }
            try? await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(r.store.lanes.map(\.id), ["a"], "\(change): the row stays")
            if change == .replaced { XCTAssertFalse(old === r.session) }
            XCTAssertTrue(r.closed.filter { $0.1 == .remove }.count <= (change == .replaced ? 1 : 0), "\(change): nothing closed it")
        }
    }

    func testTwoEndEventsWhileACheckRunsCloseOnce() async {
        let r = rig(Rig())
        await r.attachAndBind()
        r.stub.set(listing: listLine(name: "x", id: "$3"))
        r.stub.hold.update { $0 = true }
        r.terminalEnds()
        r.terminalEnds()
        r.store.endedSessionTerminalEnded(r.session!)
        _ = await eventually { r.stub.count("list-sessions") > 0 }
        r.stub.hold.update { $0 = false }
        let closed = await eventually { r.store.lanes.isEmpty }
        XCTAssertTrue(closed)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(r.closed.count, 1)
        XCTAssertEqual(r.stub.count("list-sessions"), 1)
    }

    func testTheAppsOwnRuleKeepingTheRowLeavesItEndedAndStartsNothing() async {
        let r = rig(Rig())
        r.store.willCloseLane = { _, _ in .keepRow }
        await r.attachAndBind()
        r.stub.set(listing: listLine(name: "x", id: "$3"))
        r.terminalEnds()
        await settled(r)
        XCTAssertEqual(r.store.lanes.map(\.id), ["a"])
        XCTAssertEqual(r.session?.endedSession, .ended)
        XCTAssertEqual(r.closed.map(\.1), [.keepRow])
        XCTAssertEqual(LaneTerminalPane.endedBarText(for: r.session!), "Alpha's session has ended. Nothing was started.")
        r.store.open("a", origin: .system)
        XCTAssertTrue(r.starts.isEmpty)
        XCTAssertNil(hidden(r))
    }

    func testOnlyTheRightRowsAreEverLookedAt() async {
        let claude = rig(Rig(agent: "claude"))
        let fixed = rig(Rig(closable: false))
        let remote = rig(Rig(laneHost: "another-mac"))
        for r in [claude, fixed, remote] {
            await r.attachAndBindWithoutFeature()
            r.terminalEnds()
            try? await Task.sleep(for: .milliseconds(30))
            XCTAssertNil(r.session?.endedSession)
            XCTAssertEqual(r.stub.calls.count, 0)
            XCTAssertEqual(r.store.lanes.map(\.id), ["a"])
        }
        // A terminal the app ended itself (Stop, Close, a reattach) is not an end by itself.
        let r = rig(Rig())
        await r.attachAndBind()
        let before = r.stub.calls.count
        r.session?.detach()
        r.terminalEnds()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(r.session?.endedSession)
        XCTAssertEqual(r.stub.calls.count, before)
    }

    func testAPlainCloseOfAnOptedInRowIsTheCloseItAlwaysWas() async {
        let r = rig(Rig())
        await r.attachAndBind()
        r.store.close("a", origin: .person)
        XCTAssertTrue(r.store.lanes.isEmpty)
        XCTAssertEqual(r.closed.map(\.1), [.remove])
        XCTAssertEqual(r.stub.count("list-sessions"), 0, "closing asks nothing and proves nothing")
        XCTAssertTrue(r.starts.isEmpty)
    }

    // MARK: Reattach and the automatic paths

    private func keptRow() async -> Rig {
        let r = rig(Rig())
        await r.attachAndBind()
        r.stub.set(listing: nil)
        r.terminalEnds()
        await settled(r)
        XCTAssertEqual(r.session?.endedSession, .unconfirmed)
        return r
    }

    func testReattachAttachesExactlyTheRecordedSessionAndNeverTheWrapper() async {
        let r = await keptRow()
        r.stub.set(identity: identityLine())
        r.store.reattach("a", origin: .person)
        let started = await eventually { r.starts.count == 1 }
        XCTAssertTrue(started)
        guard let launch = r.starts.first ?? nil else { return XCTFail("the wrapper must not start") }
        let line = launch.arguments.last ?? ""
        XCTAssertTrue(line.contains("if-shell -F -t '$7'"))
        XCTAssertFalse(line.contains("codex-lane-wrapper"))
        for word in StrictLauncher.forbidden { XCTAssertFalse(line.contains(word), word) }
        XCTAssertNil(r.session?.endedSession)
        XCTAssertTrue(r.session?.isAttached == true)
        XCTAssertEqual(r.store.endWatches["a"]?.bound?.id, "$7", "the same session is still the one recorded")
    }

    func testReattachDoesNothingAndSaysSoWhenTheSessionIsGoneOrAnotherOrUnknown() async {
        let gone = await keptRow()
        gone.stub.set(identity: "")
        gone.store.reattach("a", origin: .person)
        let said = await eventually { gone.session?.endedSession == .reattachRefused("Its session is not running.") }
        XCTAssertTrue(said)
        XCTAssertTrue(gone.starts.isEmpty)
        XCTAssertEqual(LaneTerminalPane.endedBarText(for: gone.session!), "Its session is not running. Nothing was started. Open a new session for this folder from the + menu.")

        let another = await keptRow()
        another.stub.set(identity: identityLine(id: "$9", created: 1_800_000_900))
        another.store.reattach("a", origin: .person)
        let refused = await eventually { another.session?.endedSession == .reattachRefused("A different session has that name now.") }
        XCTAssertTrue(refused)
        XCTAssertTrue(another.starts.isEmpty)

        let silent = await keptRow()
        silent.stub.set(identity: nil)
        silent.store.reattach("a", origin: .person)
        _ = await eventually { if case .reattachRefused = silent.session?.endedSession { return true } else { return false } }
        XCTAssertTrue(silent.starts.isEmpty)

        let unknown = rig(Rig())
        unknown.store.setEndedSession(.unconfirmed, on: unknown.session!)
        unknown.store.reattach("a", origin: .person)
        XCTAssertEqual(unknown.session?.endedSession, .reattachRefused("Which session this terminal had is not known."))
        XCTAssertTrue(unknown.starts.isEmpty)
    }

    func testAReattachThatIsNotThePersonsDoesNothing() async {
        let r = await keptRow()
        r.stub.set(identity: identityLine())
        r.store.reattach("a", origin: .system)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(r.starts.isEmpty)
        XCTAssertEqual(r.session?.endedSession, .unconfirmed)
    }

    func testAReattachWhoseRowChangedMeanwhileStartsNothing() async {
        let r = await keptRow()
        r.stub.set(identity: identityLine())
        r.stub.hold.update { $0 = true }
        r.store.reattach("a", origin: .person)
        _ = await eventually { r.stub.count("list-sessions") > 0 }
        r.store.setHost("a", to: "another-mac", reattach: false)
        r.stub.hold.update { $0 = false }
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(r.starts.isEmpty)
    }

    func testNoAutomaticPathStartsAnythingOnARowWhoseSessionEnded() async {
        let r = await keptRow()
        r.store.selectedID = "a"
        r.store.open("a", origin: .system)
        r.store.openSelected(origin: .system)
        r.store.openSelectedOnShow()
        XCTAssertFalse(r.store.startAttach(laneID: "a", line: "echo attach", size: nil, operation: OpenLaneOperation(id: 1)))
        r.store.reattach("a", origin: .system)
        r.store.cycle(by: 1)
        XCTAssertTrue(r.starts.isEmpty, "nothing, however it was asked, ran the wrapper or any attach")
        XCTAssertEqual(r.session?.endedSession, .unconfirmed)
        XCTAssertNil(r.session?.attachOnlyLaunch, "a refused attach is not left waiting for the next start")
        XCTAssertFalse(r.session?.isAttached ?? true)
    }

    func testTheGuardSurvivesARelaunch() async {
        let first = await keptRow()
        let second = rig(Rig(defaults: first.defaults))
        XCTAssertEqual(second.session?.endedSession, .unconfirmed)
        second.store.open("a", origin: .system)
        second.store.openSelected(origin: .system)
        XCTAssertTrue(second.starts.isEmpty)
        XCTAssertEqual(LaneTerminalPane.endedBarText(for: second.session!),
                       "The terminal for Alpha ended. Whether its session is still running was not confirmed.")
        // Closing the row forgets it.
        second.store.close("a", origin: .person)
        XCTAssertEqual(first.defaults.stringArray(forKey: first.store.keys.endedSessions) ?? [], [])
    }

    /// A lane that runs on the hub is remote on the laptop: no tmux client of the laptop's is on the terminal, so nothing is
    /// recorded there. Its terminal ending still stops everything from starting, until the hub's close arrives.
    func testARowWithNothingRecordedStillStartsNothingAndTakesTheSharedCloseWhenItArrives() async {
        let r = rig(Rig())
        await r.attachAndBind(clients: clientLine(tty: "/dev/ttys001"))
        XCTAssertNil(r.store.endWatches["a"]?.bound)
        r.terminalEnds()
        await settled(r)
        XCTAssertEqual(r.session?.endedSession, .unconfirmed)
        r.store.open("a", origin: .system)
        r.store.openSelected(origin: .system)
        XCTAssertFalse(r.store.startAttach(laneID: "a", line: "echo attach", size: nil, operation: OpenLaneOperation(id: 2)))
        r.store.reattach("a", origin: .system)
        XCTAssertTrue(r.starts.isEmpty)
        XCTAssertEqual(r.stub.count("list-sessions"), 0)
        r.store.close("a", origin: .system)
        XCTAssertTrue(r.store.lanes.isEmpty, "the other Mac's close removes the row")
        XCTAssertEqual(r.defaults.stringArray(forKey: r.store.keys.endedSessions) ?? [], [])
    }

    func testTheMenuAndTheBarOfAnEndedRowAreOneRule() async {
        let r = await keptRow()
        XCTAssertTrue(r.store.isEnabled(.reattach, for: r.session!))
        let fresh = rig(Rig())
        fresh.store.setEndedSession(.unconfirmed, on: fresh.session!)
        XCTAssertTrue(fresh.store.isEnabled(.reattach, for: fresh.session!), "after a relaunch too")
        fresh.store.reattach("a", origin: .person)
        XCTAssertTrue(fresh.starts.isEmpty, "the menu's and the bar's Reattach are the same call: exact session or nothing")
    }

    func testClearingTheGuardMakesTheRowOrdinaryAgain() async {
        let r = await keptRow()
        r.store.clearEndedSession(r.session!)
        XCTAssertNil(r.session?.endedSession)
        XCTAssertEqual(r.defaults.stringArray(forKey: r.store.keys.endedSessions) ?? [], [])
        r.store.open("a", origin: .person, intent: .resume)
        XCTAssertEqual(r.starts.count, 1, "an ordinary row starts as it always did")
    }

    private func registry(me: String) -> AgentHosts {
        AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"), .init(name: "laptop", role: .client, platform: "mac")],
                   selfName: me)
    }

    /// The hub's listing is what says whether a row that runs there is running: an ended mark the laptop set from its own
    /// terminal goes once the hub lists the row's tmux session, and the row is ordinary again.
    func testTheHubListingTheSessionAsRunningClearsTheEndedMarkOnTheLaptop() async {
        let r = rig(Rig())
        r.store.setEndedSession(.unconfirmed, on: r.session!)
        r.store.received(HostSessionListing(claude: [], tmux: ["cx-other"]), from: "hub-mac", hosts: registry(me: "laptop"))
        XCTAssertEqual(r.session?.endedSession, .unconfirmed, "a listing without the row's session changes nothing")
        r.store.received(HostSessionListing(claude: [], tmux: ["cx-alpha"]), from: "hub-mac", hosts: registry(me: "laptop"))
        XCTAssertNil(r.session?.endedSession)
        XCTAssertEqual(r.defaults.stringArray(forKey: r.store.keys.endedSessions) ?? [], [], "and it is not kept for the next launch")
    }

    func testTheHubsOwnListingLeavesItsOwnEndedMarkAlone() async {
        let r = rig(Rig())
        r.store.setEndedSession(.unconfirmed, on: r.session!)
        r.store.received(HostSessionListing(claude: [], tmux: ["cx-alpha"]), from: "hub-mac", hosts: registry(me: "hub-mac"))
        XCTAssertEqual(r.session?.endedSession, .unconfirmed, "the hub judges its own sessions as it always did")
    }

    func testARowOnAnotherHostIsClearedOnlyByThatHostsListing() async {
        let r = rig(Rig(laneHost: "mini-1"))
        r.store.setEndedSession(.unconfirmed, on: r.session!)
        r.store.received(HostSessionListing(claude: [], tmux: ["cx-alpha"]), from: "hub-mac", hosts: registry(me: "laptop"))
        XCTAssertEqual(r.session?.endedSession, .unconfirmed, "the hub's session of that name is not this row's")
    }
}

@MainActor
private extension Rig {
    /// Running on a pseudo terminal, with no feature on: nothing is looked up.
    func attachAndBindWithoutFeature() async {
        guard let session else { return XCTFail("no session") }
        session.markStartedForTests()
        session.ttyForTests = testTTY
        stub.set(clients: clientLine())
        store.endedSessionOutput(session)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(store.endWatches["a"]?.bound)
        XCTAssertEqual(stub.calls.count, 0)
    }
}
