import XCTest
@testable import AgentsMateStatus

/// What the Claude background stop says apart from "stopped": which of confirmed, still listed, never listed,
/// listed twice and unknown it was. These run the script `AgentSessionStop` really builds, with a stand-in for
/// `claude` in a private folder and a private home, that answers every call from files and records it. Nothing here
/// reaches the real `claude`, a real session, tmux, ssh or another Mac.
final class StopAndCloseScriptTests: XCTestCase {
    private let id = "7c4cc4bb"
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    private struct Rig {
        let root: URL
        var claude: String { root.appendingPathComponent("claude").path }
        var shell: String { root.appendingPathComponent("zsh").path }
        func put(_ name: String, _ text: String) { try? text.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        func calls() -> [String] {
            ((try? String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init)
        }
        var stops: Int { calls().filter { $0.hasPrefix("stop ") }.count }
    }

    private func rig() throws -> Rig {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("am-stop-close-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        let rig = Rig(root: root)
        let claude = """
        #!/bin/sh
        d=$(dirname "$0")
        printf '%s\\n' "$*" >> "$d/calls"
        case "$1" in
          agents)
            n=$(( $(cat "$d/listcount" 2>/dev/null || echo 0) + 1 )); echo $n > "$d/listcount"
            f="$d/list.$n"; [ -f "$f.out" ] || [ -f "$f.rc" ] || f="$d/list.default"
            [ -f "$f.out" ] && cat "$f.out"
            [ -f "$f.rc" ] && exit "$(cat "$f.rc")"
            exit 0 ;;
          stop)
            [ -f "$d/stop.rc" ] && exit "$(cat "$d/stop.rc")"
            exit 0 ;;
        esac
        exit 0
        """
        let zsh = """
        #!/bin/sh
        export HOME="\(root.path)" ZDOTDIR="\(root.path)" PATH=/usr/bin:/bin:/usr/sbin:/sbin
        exec /bin/zsh "$@"
        """
        for (name, text) in [("claude", claude), ("zsh", zsh)] {
            rig.put(name, text)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent(name).path)
        }
        return rig
    }

    private func entry(_ id: String) -> String { #"{"id":"\#(id)","name":"create","cwd":"/w/create","kind":"background","state":"working"}"# }
    private func list(_ entries: String...) -> String { "[" + entries.joined(separator: ",") + "]" }

    private func run(_ rig: Rig, unique: Bool = true) async -> AgentSessionStop.Outcome {
        await AgentSessionStop.run(.claudeBackground(id: id), host: nil, claude: rig.claude, timeout: 20, shell: rig.shell,
                                   wait: 2, requiresUnique: unique)
    }

    func testConfirmedNeedsTheIdBeforeAndAValidListWithoutItAfter() async throws {
        let rig = try rig()
        rig.put("list.1.out", list(entry(id)))
        rig.put("list.default.out", list(entry("other999")))
        let outcome = await run(rig)
        XCTAssertEqual(outcome.result, .confirmed)
        XCTAssertTrue(outcome.stopped)
        XCTAssertEqual(rig.calls(), ["agents --json", "stop \(id)", "agents --json"])
    }

    func testAValidEmptyListAfterIsConfirmedButEmptyOutputIsNot() async throws {
        let rig = try rig()
        rig.put("list.1.out", list(entry(id)))
        rig.put("list.default.out", "[]")
        let empty = await run(rig)
        XCTAssertEqual(empty.result, .confirmed, "a valid list with nothing in it no longer has the id")

        let silent = try self.rig()
        silent.put("list.1.out", list(entry(id)))
        silent.put("list.default.out", "")
        let unreadable = await run(silent)
        XCTAssertEqual(unreadable.result, .unknown, "no output at all is not a list")
        XCTAssertFalse(unreadable.stopped)
        XCTAssertEqual(silent.stops, 1)
    }

    func testAnIdThatStaysListedIsStillListedNotUnknown() async throws {
        let rig = try rig()
        rig.put("list.default.out", list(entry(id)))
        let outcome = await run(rig)
        XCTAssertEqual(outcome.result, .stillListed)
        XCTAssertFalse(outcome.stopped)
        XCTAssertEqual(rig.stops, 1)
    }

    func testAnIdMissingFromTheFirstValidListSendsNoStopAndClosesNothing() async throws {
        for body in ["[]", list(entry("7c4cc4bb2")), list(entry("x7c4cc4bb"))] {
            let rig = try rig()
            rig.put("list.default.out", body)
            let outcome = await run(rig)
            XCTAssertEqual(outcome.result, .notListedBefore, body)
            XCTAssertEqual(rig.stops, 0, body)
        }
    }

    func testAnIdListedTwiceSendsNoStopWhenUniquenessIsRequiredAndIsStoppedOtherwise() async throws {
        let twice = list(entry(id), entry(id))
        let rig = try rig()
        rig.put("list.default.out", twice)
        let outcome = await run(rig)
        XCTAssertEqual(outcome.result, .ambiguous)
        XCTAssertEqual(rig.stops, 0)

        // Plain Stop is unchanged: it never asked for one entry.
        let plain = try self.rig()
        plain.put("list.1.out", twice)
        plain.put("list.default.out", list())
        let stopped = await run(plain, unique: false)
        XCTAssertTrue(stopped.stopped)
        XCTAssertEqual(plain.stops, 1)
    }

    func testListsThatAreNotValidAreUnknownBeforeAndAfter() async throws {
        for bad in ["not json", "{\"id\":\"\(id)\"}", "[{\"id\":", ""] {
            let before = try rig()
            before.put("list.default.out", bad)
            let outcome = await run(before)
            XCTAssertEqual(outcome.result, .unknown, "before: \(bad)")
            XCTAssertEqual(before.stops, 0, "before: \(bad)")

            let after = try rig()
            after.put("list.1.out", list(entry(id)))
            after.put("list.default.out", bad)
            let later = await run(after)
            XCTAssertEqual(later.result, .unknown, "after: \(bad)")
            XCTAssertFalse(later.stopped)
        }
    }

    func testANonZeroListExitIsUnknownBeforeAndAfter() async throws {
        let before = try rig()
        before.put("list.default.out", list(entry(id)))
        before.put("list.default.rc", "3")
        let first = await run(before)
        XCTAssertEqual(first.result, .unknown)
        XCTAssertEqual(before.stops, 0)

        let after = try rig()
        after.put("list.1.out", list(entry(id)))
        after.put("list.default.out", list())
        after.put("list.default.rc", "1")
        let second = await run(after)
        XCTAssertEqual(second.result, .unknown)
        XCTAssertFalse(second.stopped)
    }

    func testAnExitZeroWithoutTheScriptsOwnLastLineIsNotConfirmed() async throws {
        // A shell stand-in that ignores the script, prints something else and exits 0.
        let rig = try rig()
        rig.put("zsh", "#!/bin/sh\necho something else\nexit 0\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rig.root.appendingPathComponent("zsh").path)
        let outcome = await run(rig)
        XCTAssertEqual(outcome.result, .unknown)
        XCTAssertEqual(rig.stops, 0)
    }

    func testAnExitStatusAloneIsNeverTrusted() {
        XCTAssertNil(AgentSessionStop.classify(status: 3, lastLine: "something else"))
        XCTAssertNil(AgentSessionStop.classify(status: 4, lastLine: nil))
        XCTAssertEqual(AgentSessionStop.classify(status: 3, lastLine: "Claude still lists session x, so the stop could not be confirmed."), .stillListed)
    }

    // MARK: A failed `claude stop` never confirms

    func testAFailedStopWhoseIdLeavesTheListAnywayIsUnknownInStrictModeOnly() async throws {
        for code in ["1", "2", "127"] {
            let rig = try rig()
            rig.put("stop.rc", code)
            rig.put("list.1.out", list(entry(id)))
            rig.put("list.default.out", list())
            let strict = await run(rig)
            XCTAssertEqual(strict.result, .unknown, "exit \(code)")
            XCTAssertFalse(strict.stopped, "exit \(code)")
            XCTAssertFalse(strict.message?.contains("no longer lists") == true, strict.message ?? "")
            XCTAssertEqual(rig.stops, 1)

            // Plain Stop keeps today's behaviour and text.
            let plainRig = try self.rig()
            plainRig.put("stop.rc", code)
            plainRig.put("list.1.out", list(entry(id)))
            plainRig.put("list.default.out", list())
            let plain = await run(plainRig, unique: false)
            XCTAssertTrue(plain.stopped, "plain, exit \(code)")
            XCTAssertEqual(plain.message, "Claude no longer lists that session.")
        }
    }

    func testAFailedStopWhoseIdStaysListedIsStillListedWithoutSayingItWorked() async throws {
        let rig = try rig()
        rig.put("stop.rc", "1")
        rig.put("list.default.out", list(entry(id)))
        let outcome = await run(rig)
        XCTAssertEqual(outcome.result, .stillListed)
        XCTAssertFalse(outcome.stopped)
    }

    func testPlainModeKeepsTheStoppedValueAndMessageForEveryFailureBeforeAndAfter() async throws {
        let cases: [(String, String?)] = [("[]", nil), ("", nil), (list(entry(id)), nil)]
        for (body, _) in cases {
            let a = try rig(), b = try rig()
            for r in [a, b] { r.put("list.default.out", body) }
            let strict = await run(a), plain = await run(b, unique: false)
            XCTAssertEqual(strict.stopped, plain.stopped, body)
            XCTAssertEqual(strict.message, plain.message, body)
        }
    }
}
