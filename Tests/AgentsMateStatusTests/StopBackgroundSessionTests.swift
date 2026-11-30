import XCTest
@testable import AgentsMateStatus

/// Stopping a Claude background session reports success only when a valid `claude agents --json` list, read after
/// the stop was sent, no longer includes the id, and sends the stop only if a valid list read first includes it.
///
/// These run the script `AgentSessionStop` really builds, as the app does (`zsh -lc`, here and through a stand-in
/// for ssh), with a stand-in for `claude` in a private folder and a private home. The stand-in answers every call from
/// files and records it. Nothing here reaches the real `claude`, a real session, tmux, ssh or another Mac.
final class StopBackgroundSessionTests: XCTestCase {
    private let id = "7c4cc4bb"
    private var rigs: [Rig] = []

    override func tearDown() {
        // Stop the stand-ins this test left waiting (a hang case), and nothing else.
        for rig in rigs {
            for pid in rig.pids() { kill(pid, SIGKILL) }
            try? FileManager.default.removeItem(at: rig.root)
        }
        rigs = []
        super.tearDown()
    }

    private struct Rig {
        let root: URL
        var claude: String { root.appendingPathComponent("claude").path }
        var shell: String { root.appendingPathComponent("zsh").path }
        var ssh: String { root.appendingPathComponent("ssh").path }
        func put(_ name: String, _ text: String) { try? text.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        func calls() -> [String] {
            ((try? String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init)
        }
        func pids() -> [Int32] {
            ((try? String(contentsOf: root.appendingPathComponent("pids"), encoding: .utf8)) ?? "")
                .split(separator: "\n").compactMap { Int32($0) }
        }
        var stops: Int { calls().filter { $0.hasPrefix("stop ") }.count }
        var lists: Int { calls().filter { $0.hasPrefix("agents") }.count }
    }

    /// Lists are `list.<n>.out` (what the nth `claude agents --json` prints) and `list.<n>.rc` (its exit status); a
    /// call with no file of its own uses `list.default.*`. `stop.rc` is the stop's exit status.
    private func rig() throws -> Rig {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("am-stop-bg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let rig = Rig(root: root)
        rigs.append(rig)
        let claude = """
        #!/bin/sh
        d=$(dirname "$0")
        printf '%s\\n' "$*" >> "$d/calls"
        case "$1" in
          agents)
            n=$(( $(cat "$d/listcount" 2>/dev/null || echo 0) + 1 )); echo $n > "$d/listcount"
            f="$d/list.$n"; [ -f "$f.out" ] || [ -f "$f.rc" ] || [ -f "$f.hang" ] || f="$d/list.default"
            if [ -f "$f.hang" ]; then echo $$ >> "$d/pids"; exec sleep 300; fi
            [ -f "$f.out" ] && cat "$f.out"
            [ -f "$f.rc" ] && exit "$(cat "$f.rc")"
            exit 0 ;;
          stop)
            if [ -f "$d/stop.hang" ]; then echo $$ >> "$d/pids"; exec sleep 300; fi
            [ -f "$d/stop.rc" ] && exit "$(cat "$d/stop.rc")"
            exit 0 ;;
        esac
        exit 0
        """
        // The shell the app runs, with a private home and only the system tools on PATH.
        let zsh = """
        #!/bin/sh
        export HOME="\(root.path)" ZDOTDIR="\(root.path)" PATH=/usr/bin:/bin:/usr/sbin:/sbin
        exec /bin/zsh "$@"
        """
        // Stands in for ssh: runs the last argument, the remote command, in a local shell.
        let ssh = """
        #!/bin/sh
        echo call >> "\(root.path)/ssh-calls"
        [ -f "\(root.path)/ssh.fail" ] && exit 255
        eval "last=\\${$#}"
        exec /bin/sh -c "$last"
        """
        for (name, text) in [("claude", claude), ("zsh", zsh), ("ssh", ssh)] {
            rig.put(name, text)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent(name).path)
        }
        return rig
    }

    private func entry(_ id: String, state: String = "working", extra: String = "") -> String {
        #"{"id":"\#(id)","name":"create","cwd":"/w/create","kind":"background","state":"\#(state)"\#(extra)}"#
    }

    private func list(_ entries: String...) -> String { "[" + entries.joined(separator: ",") + "]" }

    private func stop(_ rig: Rig, host: String? = nil, claude: String? = nil, timeout: TimeInterval = 20,
                      wait: Int = 3) async -> AgentSessionStop.Outcome {
        await AgentSessionStop.run(.claudeBackground(id: id), host: host, claude: claude ?? rig.claude, timeout: timeout,
                                   shell: rig.shell, ssh: rig.ssh, wait: wait)
    }

    private func assertNoStop(_ rig: Rig, _ outcome: AgentSessionStop.Outcome, contains text: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(outcome.stopped, outcome.message ?? "", file: file, line: line)
        XCTAssertEqual(rig.stops, 0, "no stop is sent: \(rig.calls())", file: file, line: line)
        XCTAssertTrue(outcome.message?.contains(text) == true, outcome.message ?? "nil", file: file, line: line)
    }

    // MARK: A normal stop, and what the person is told

    func testANormalStopIsSentOnceAndReportsOnlyThatClaudeNoLongerListsIt() async throws {
        let rig = try rig()
        rig.put("list.1.out", list(entry(id)))
        rig.put("list.default.out", list())
        let outcome = await stop(rig)
        XCTAssertTrue(outcome.stopped)
        XCTAssertEqual(outcome.message, "Claude no longer lists that session.")
        XCTAssertEqual(rig.calls(), ["agents --json", "stop \(id)", "agents --json"])
    }

    func testASlowStopWaitsAndSendsNoSecondStop() async throws {
        let rig = try rig()
        rig.put("list.default.out", list(entry(id)))
        rig.put("list.4.out", list())
        let outcome = await stop(rig, wait: 5)
        XCTAssertTrue(outcome.stopped)
        XCTAssertEqual(rig.stops, 1)
        XCTAssertEqual(rig.lists, 4)
    }

    func testAnIdThatStaysListedIsNotConfirmed() async throws {
        let rig = try rig()
        rig.put("list.default.out", list(entry(id)))
        let outcome = await stop(rig)
        XCTAssertFalse(outcome.stopped)
        XCTAssertEqual(rig.stops, 1)
        XCTAssertTrue(outcome.message?.contains("still lists session \(id)") == true, outcome.message ?? "")
        XCTAssertTrue(outcome.message?.contains("could not be confirmed") == true)
        XCTAssertFalse(outcome.message?.contains("running") == true)
    }

    func testABlockedJobWithNoWorkerThatStaysListedIsNotConfirmed() async throws {
        let rig = try rig()
        rig.put("list.default.out", list(entry(id, state: "blocked")))
        let outcome = await stop(rig)
        XCTAssertFalse(outcome.stopped)
        XCTAssertEqual(rig.stops, 1)
    }

    func testStopFailingButTheListNoLongerHavingTheIdCountsAsNoLongerListed() async throws {
        let rig = try rig()
        rig.put("stop.rc", "1")
        rig.put("list.1.out", list(entry(id)))
        rig.put("list.default.out", list())
        let outcome = await stop(rig)
        XCTAssertTrue(outcome.stopped)
        XCTAssertEqual(rig.stops, 1)
    }

    func testAStopThatExitsZeroProvesNothingWhileTheIdIsStillListed() async throws {
        let rig = try rig()
        rig.put("stop.rc", "0")
        rig.put("list.default.out", list(entry(id)))
        let outcome = await stop(rig)
        XCTAssertFalse(outcome.stopped)
    }

    // MARK: The list cannot be read, before the stop

    func testAListThatCannotBeReadBeforeTheStopSendsNoStop() async throws {
        let rig = try rig()
        rig.put("list.default.rc", "3")
        assertNoStop(rig, await stop(rig), contains: "could not be read there")
        XCTAssertEqual(rig.lists, 1)
    }

    func testAMissingClaudeSendsNoStopAndRunsNothing() async throws {
        let rig = try rig()
        let outcome = await stop(rig, claude: rig.root.appendingPathComponent("no-such-claude").path)
        XCTAssertFalse(outcome.stopped)
        XCTAssertEqual(rig.calls(), [])
        XCTAssertTrue(outcome.message?.contains("could not be read there") == true, outcome.message ?? "")
    }

    func testListsThatAreNotWholeValidArraysOfObjectsAreNotReadAndSendNoStop() async throws {
        let bad: [(String, String)] = [
            ("empty", ""),
            ("cut off", #"[{"id":"7c4cc4bb","name":"create""#),
            ("not json", "claude: not signed in"),
            ("trailing text", list(entry(id)) + " done"),
            ("two arrays", list(entry(id)) + list()),
            ("an object, not an array", entry(id)),
            ("an array of strings", #"["7c4cc4bb"]"#),
            ("a number before an object", "[1," + entry(id) + "]"),
            ("an array in an array", "[[" + entry(id) + "]]"),
            ("an old-style empty plist array", "()"),
            ("an old-style plist array", #"({id = "7c4cc4bb"; })"#),
            ("an XML plist array", #"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><array></array></plist>"#),
            ("an XML plist array with the id", #"<?xml version="1.0"?><plist version="1.0"><array><dict><key>id</key><string>7c4cc4bb</string></dict></array></plist>"#),
            ("too large", "[" + String(repeating: entry("x1") + ",", count: 25_000) + entry(id) + "]"),
        ]
        for (name, output) in bad {
            let rig = try rig()
            rig.put("list.default.out", output)
            assertNoStop(rig, await stop(rig), contains: "could not be read there")
            XCTAssertEqual(rig.lists, 1, name)
        }
    }

    func testAValidListWithANonZeroExitIsNotReadAndSendsNoStop() async throws {
        let rig = try rig()
        rig.put("list.default.out", list(entry(id)))
        rig.put("list.default.rc", "2")
        assertNoStop(rig, await stop(rig), contains: "could not be read there")
    }

    func testAHungListIsEndedByTheTimeoutAndSendsNoStop() async throws {
        let rig = try rig()
        rig.put("list.1.hang", "")
        let outcome = await stop(rig, timeout: 3)
        XCTAssertFalse(outcome.stopped)
        XCTAssertEqual(rig.stops, 0)
        XCTAssertTrue(outcome.message?.contains("did not finish in time") == true, outcome.message ?? "")
    }

    // MARK: Which ids count

    func testAnIdThatIsNotInTheFirstListSendsNoStopAndDoesNotSayItEnded() async throws {
        let notListed: [(String, String)] = [
            ("empty list", list()),
            ("another id", list(entry("1a2b3c4d"))),
            ("a longer id", list(entry(id + "0"))),
            ("part of the id", list(entry("7c4cc4b"))),
            ("another case", list(entry("7C4CC4BB"))),
            ("the id in other fields", list(entry("1a2b3c4d", extra: #","sessionId":"7c4cc4bb","cwd2":"/7c4cc4bb""#))),
            ("the id as the name", #"[{"id":"1a2b3c4d","name":"7c4cc4bb","cwd":"/w/7c4cc4bb"}]"#),
            ("an id inside a nested object", list(entry("1a2b3c4d", extra: #","extra":{"id":"7c4cc4bb"}"#))),
            ("an id written inside a string", #"[{"id":"1a2b3c4d","name":"a\",\n    \"id\" : \"7c4cc4bb"}]"#),
            ("a retired job that is not listed", list(entry("1a2b3c4d", state: "blocked"))),
        ]
        for (name, output) in notListed {
            let rig = try rig()
            rig.put("list.default.out", output)
            let outcome = await stop(rig)
            assertNoStop(rig, outcome, contains: "does not list session \(id) there")
            XCTAssertFalse(outcome.message?.contains("ended") == true || outcome.message?.contains("stopped") == true, name)
            XCTAssertEqual(rig.lists, 1, name)
        }
    }

    func testTheIdIsFoundWhateverTheSpacingKeyOrderOrEscaping() async throws {
        let listed: [(String, String)] = [
            ("spaced", #"[ { "state" : "working" , "id" : "7c4cc4bb" } ]"#),
            ("keys reordered", #"[{"cwd":"/w","state":"done","kind":"background","id":"7c4cc4bb","name":"x"}]"#),
            ("an escaped character", #"[{"id":"7c4cc4bb"}]"#),
            ("among others", list(entry("1a2b3c4d"), entry(id), entry("9f9f9f9f"))),
            ("spaces and newlines before the bracket", "\n \t\r\n  " + list(entry(id))),
            ("with a number field and a null", #"[{"id":"7c4cc4bb","pid":4,"status":null}]"#),
            ("a newline between entries", "[\n" + entry("1a2b3c4d") + ",\n" + entry(id) + "\n]\n"),
        ]
        for (name, output) in listed {
            let rig = try rig()
            rig.put("list.1.out", output)
            rig.put("list.default.out", list())
            let outcome = await stop(rig)
            XCTAssertTrue(outcome.stopped, name)
            XCTAssertEqual(rig.stops, 1, name)
        }
    }

    // MARK: The list cannot be read, after the stop

    func testAListThatFailsAfterTheStopIsNotKnownToHaveChangedAnything() async throws {
        let rig = try rig()
        rig.put("list.1.out", list(entry(id)))
        rig.put("list.default.rc", "3")
        let outcome = await stop(rig)
        XCTAssertFalse(outcome.stopped)
        XCTAssertEqual(rig.stops, 1)
        XCTAssertTrue(outcome.message?.contains("not known whether it took effect") == true, outcome.message ?? "")
    }

    func testAFailedReadFollowedByAGoodOneStillSendsOneStop() async throws {
        let rig = try rig()
        rig.put("list.1.out", list(entry(id)))
        rig.put("list.2.out", "{broken")
        rig.put("list.default.out", list())
        let outcome = await stop(rig)
        XCTAssertTrue(outcome.stopped)
        XCTAssertEqual(rig.stops, 1)
        XCTAssertEqual(rig.lists, 3)
    }

    func testTextThatIsNotAJSONArrayAfterTheStopIsNeverASuccess() async throws {
        for (name, output) in [("an old-style empty plist array", "()"),
                               ("an XML plist array", #"<?xml version="1.0"?><plist version="1.0"><array></array></plist>"#)] {
            let rig = try rig()
            rig.put("list.1.out", list(entry(id)))
            rig.put("list.default.out", output)
            let outcome = await stop(rig)
            XCTAssertFalse(outcome.stopped, name)
            XCTAssertEqual(rig.stops, 1, name)
            XCTAssertTrue(outcome.message?.contains("not known whether it took effect") == true, outcome.message ?? name)
        }
    }

    func testAListFailingDuringTheWaitThenListingTheIdLastIsStillListed() async throws {
        let rig = try rig()
        rig.put("list.1.out", list(entry(id)))
        rig.put("list.2.rc", "3")
        rig.put("list.default.out", list(entry(id)))
        let outcome = await stop(rig)
        XCTAssertFalse(outcome.stopped)
        XCTAssertTrue(outcome.message?.contains("still lists") == true, outcome.message ?? "")
        XCTAssertEqual(rig.stops, 1)
    }

    // MARK: Outside processes, and what a list cannot show

    func testAnIdThatReturnsAfterTheResultWasGivenIsStillOnlyNoLongerListed() async throws {
        let rig = try rig()
        rig.put("list.1.out", list(entry(id)))
        rig.put("list.2.out", list())
        rig.put("list.3.out", list(entry(id)))
        let outcome = await stop(rig)
        XCTAssertTrue(outcome.stopped)
        XCTAssertEqual(outcome.message, "Claude no longer lists that session.")
        XCTAssertEqual(rig.lists, 2, "nothing is read after the result")
        XCTAssertEqual(rig.stops, 1)
    }

    func testAnIdThatIsMissingAndBackBetweenReadsIsNeverSeenMissing() async throws {
        let rig = try rig()
        rig.put("list.default.out", list(entry(id)))
        let outcome = await stop(rig)
        XCTAssertFalse(outcome.stopped)
        XCTAssertTrue(outcome.message?.contains("could not be confirmed") == true)
        XCTAssertEqual(rig.stops, 1)
    }

    func testAReplacementWithAnotherIdLooksTheSameAsNoLongerListed() async throws {
        let rig = try rig()
        rig.put("list.1.out", list(entry(id)))
        rig.put("list.default.out", list(entry("5e5e5e5e")))
        let outcome = await stop(rig)
        XCTAssertTrue(outcome.stopped, "a list cannot tell a replacement from the end of the job")
        XCTAssertEqual(rig.stops, 1)
    }

    // MARK: Stop itself, timeouts and ssh

    func testAHungStopIsEndedByTheTimeoutAndNeverCountsAsDone() async throws {
        let rig = try rig()
        rig.put("list.default.out", list(entry(id)))
        rig.put("stop.hang", "")
        let outcome = await stop(rig, timeout: 3)
        XCTAssertFalse(outcome.stopped)
        XCTAssertEqual(rig.stops, 1)
        XCTAssertTrue(outcome.message?.contains("did not finish in time") == true, outcome.message ?? "")
    }

    func testTheSameScriptRunsOverSshAndReportsTheSame() async throws {
        let rig = try rig()
        rig.put("list.1.out", list(entry(id)))
        rig.put("list.default.out", list())
        var outcome = await stop(rig, host: "other-mac")
        XCTAssertTrue(outcome.stopped, outcome.message ?? "")
        XCTAssertEqual(rig.calls(), ["agents --json", "stop \(id)", "agents --json"])
        XCTAssertEqual(try String(contentsOf: rig.root.appendingPathComponent("ssh-calls"), encoding: .utf8), "call\n", "one ssh call carried the whole script")

        let unreadable = try self.rig()
        unreadable.put("list.default.rc", "3")
        outcome = await stop(unreadable, host: "other-mac")
        XCTAssertFalse(outcome.stopped)
        XCTAssertEqual(unreadable.stops, 0)
        XCTAssertTrue(outcome.message?.contains("could not be read there") == true, outcome.message ?? "")

        let notListed = try self.rig()
        notListed.put("list.default.out", list())
        outcome = await stop(notListed, host: "other-mac")
        XCTAssertFalse(outcome.stopped)
        XCTAssertEqual(notListed.stops, 0)
    }

    func testAnSshFailureIsNotASuccessAndRunsNothing() async throws {
        let rig = try rig()
        rig.put("ssh.fail", "")
        let outcome = await stop(rig, host: "other-mac")
        XCTAssertFalse(outcome.stopped)
        XCTAssertEqual(outcome.message, "other-mac did not answer over ssh.")
        XCTAssertEqual(rig.calls(), [])
    }

    func testTheOtherStopPathsAreUntouched() throws {
        XCTAssertNil(AgentSessionStop.script(for: .claudeBackground(id: "-rf")))
        XCTAssertNil(AgentSessionStop.script(for: .claudeBackground(id: "a b")))
        let tmux = AgentSessionStop.script(for: .tmux(name: "lane-a")) ?? ""
        XCTAssertTrue(tmux.contains("kill-session -t '=lane-a'"))
    }
}
