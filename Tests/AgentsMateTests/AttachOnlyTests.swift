import XCTest
@testable import AgentsMate

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

/// Fails the test on any command that could start, resume, respawn, stop,
/// kill or type into a session. The attach-only line is the one thing it lets through.
final class StrictLauncher: AttachLauncher, @unchecked Sendable {
    static let forbidden = ["new-session", "new ", "kill-", "send-keys", "respawn", "--resume", "--continue", "--bg",
                            "claude ", "codex", "-remote", "claude-bg-lane", "new-window", "attach -d", "attach-session -d", " -d ", "run-shell", "source-file"]
    private let lock = NSLock()
    private var recorded: [(line: String, laneID: String)] = []
    var launched: [(line: String, laneID: String)] { lock.withLock { recorded } }
    var results: [String: AttachResult] = [:]
    func launch(line: String, laneID: String) async -> AttachResult {
        for word in Self.forbidden where line.contains(word) { XCTFail("a forbidden command (\(word)): \(line)") }
        lock.withLock { recorded.append((line, laneID)) }
        return results[laneID] ?? .attached
    }
}

struct FakeProbe: SessionProbe {
    var answers: [String: SessionLiveness]
    func liveness(kind: String, host: String, session: String) async -> SessionLiveness { answers[session] ?? .unknown }
}

private let ident = AttachOnly.TmuxIdentity(name: "cx-munki", id: "$7", created: 1_800_000_000)!

final class AttachOnlyTests: XCTestCase {
    func testOnlyTmuxIsProvenAndAClaudeBackgroundSessionIsNeverConnectedAutomatically() {
        XCTAssertEqual(AttachOnly.provenKinds, ["tmux"])
        guard case .clickToConnect = AttachOnly.plan(kind: "claude-bg", host: "hub-mac", identity: ident, thisMac: ["hub-mac"]) else {
            return XCTFail("claude-bg must not be attached automatically")
        }
        guard case .clickToConnect = AttachOnly.plan(kind: "anything-new", host: "hub-mac", identity: ident, thisMac: ["hub-mac"]) else {
            return XCTFail("an unknown kind is not proven")
        }
        guard case .clickToConnect = AttachOnly.plan(kind: "tmux", host: "hub-mac", identity: nil, thisMac: ["hub-mac"]) else {
            return XCTFail("an unconfirmed session is not attached")
        }
    }

    func testIdentitiesNeedAnIdOfTheRightShape() {
        XCTAssertNil(AttachOnly.TmuxIdentity(name: "a", id: "7", created: 1))
        XCTAssertNil(AttachOnly.TmuxIdentity(name: "a", id: "$7; x", created: 1))
        XCTAssertNil(AttachOnly.TmuxIdentity(name: "a b", id: "$7", created: 1))
        XCTAssertNil(AttachOnly.TmuxIdentity(name: "a", id: "$7", created: 0))
        XCTAssertEqual(AttachOnly.identity(named: "x", in: "x\t$3\t1700\ny\t$4\t1701\n"), .init(name: "x", id: "$3", created: 1700))
        XCTAssertNil(AttachOnly.identity(named: "x", in: "x\t$3\t1700\nx\t$4\t1701\n"), "two sessions of one name are ambiguous")
        XCTAssertNil(AttachOnly.identity(named: "x", in: "xx\t$3\t1700\n"), "never part of a name")
    }

    func testTheLineChecksTheIdThenAttachesByIdWithBothKindsOfDashFInTheRightPlace() {
        guard case .attach(let line) = AttachOnly.plan(kind: "tmux", host: "hub-mac", identity: ident, thisMac: ["hub-mac"], tmux: "/opt/homebrew/bin/tmux") else {
            return XCTFail()
        }
        XCTAssertTrue(line.contains("'/opt/homebrew/bin/tmux' -f /dev/null display-message -p -t '$7'"))
        XCTAssertTrue(line.contains("exec '/opt/homebrew/bin/tmux' -f /dev/null attach-session -f ignore-size -t '$7'"),
                      "the config file is before the subcommand; the client flag is after it")
        XCTAssertTrue(line.contains("'cx-munki|1800000000'"))
        XCTAssertFalse(line.contains("=cx-munki"), "never by name")
        for word in StrictLauncher.forbidden { XCTAssertFalse(line.contains(word), word) }
    }

    func testARemoteLineGoesOverSSHInBatchModeWithTheSameCheck() {
        guard case .attach(let line) = AttachOnly.plan(kind: "tmux", host: "hub-mac", identity: ident, thisMac: ["laptop"]) else { return XCTFail() }
        XCTAssertTrue(line.hasPrefix("exec '/usr/bin/ssh' -t -o BatchMode=yes -o ConnectTimeout=5 -- 'hub-mac' "))
        XCTAssertTrue(line.contains("display-message"))
        XCTAssertTrue(line.contains("-f /dev/null"))
    }

    func testSharedSizingIsOptIn() {
        guard case .attach(let line) = AttachOnly.plan(kind: "tmux", host: "h", identity: ident, thisMac: ["h"], sizing: .shared) else { return XCTFail() }
        XCTAssertFalse(line.contains("ignore-size"))
    }

    func testHostileHostsAndProgramsAreRefused() {
        for bad in ["a b", "a;b", "$(x)", "-t", "", "a'b", "a\nb", ".hidden", String(repeating: "a", count: 101)] {
            guard case .refused = AttachOnly.plan(kind: "tmux", host: bad, identity: ident, thisMac: ["hub-mac"]) else { return XCTFail(bad) }
            XCTAssertNil(AttachOnly.identityQuery(name: bad, host: "h", thisMac: ["h"]))
        }
        guard case .refused = AttachOnly.plan(kind: "tmux", host: "h", identity: ident, thisMac: ["h"], tmux: "tmux; rm") else { return XCTFail() }
    }

    func testTheIdentityQuestionIsReadOnlyAndSharesTheAttachQuoting() throws {
        let local = try XCTUnwrap(AttachOnly.identityQuery(name: "x", host: "h", thisMac: ["h"], tmux: "/opt/homebrew/bin/tmux"))
        XCTAssertEqual(local.arguments.prefix(4), ["-u", "-f", "/dev/null", "list-sessions"])
        let remote = try XCTUnwrap(AttachOnly.identityQuery(name: "x", host: "hub-mac", thisMac: ["laptop"]))
        XCTAssertEqual(remote.executable, "/usr/bin/ssh")
        XCTAssertTrue(remote.arguments.suffix(2).first == "hub-mac")
        XCTAssertTrue(remote.arguments.last!.contains("list-sessions"))
    }

    func testALiveSessionIsAttachedThroughOnlyTheAttachLine() async {
        let launcher = StrictLauncher()
        let runner = AttachRunner(probe: FakeProbe(answers: ["live": .live(ident)]), launcher: launcher)
        let result = await runner.connect(.init(laneID: "L", kind: "tmux", host: "hub-mac", session: "live"), thisMac: ["hub-mac"])
        XCTAssertEqual(result, .attached)
        XCTAssertEqual(launcher.launched.count, 1)
    }

    func testASessionWhoseIdentityChangedSinceItWasLastAttachedIsNotAttached() async {
        let launcher = StrictLauncher()
        let reused = AttachOnly.TmuxIdentity(name: "cx-munki", id: "$9", created: 1_800_000_500)!
        let runner = AttachRunner(probe: FakeProbe(answers: ["s": .live(reused)]), launcher: launcher)
        let result = await runner.connect(.init(laneID: "L", kind: "tmux", host: "h", session: "s", known: ident), thisMac: ["h"])
        XCTAssertEqual(result, .failed)
        XCTAssertTrue(launcher.launched.isEmpty)
    }

    func testAnEndedOrUnknownSessionLaunchesNothing() async {
        let launcher = StrictLauncher()
        let runner = AttachRunner(probe: FakeProbe(answers: ["gone": .absent, "up": .live(ident)]), launcher: launcher)
        let gone = await runner.connect(.init(laneID: "L", kind: "tmux", host: "hub-mac", session: "gone"), thisMac: ["hub-mac"])
        let unknown = await runner.connect(.init(laneID: "M", kind: "tmux", host: "hub-mac", session: "mystery"), thisMac: ["hub-mac"])
        let claude = await runner.connect(.init(laneID: "N", kind: "claude-bg", host: "hub-mac", session: "up"), thisMac: ["hub-mac"])
        XCTAssertEqual(gone, .sessionGone)
        XCTAssertEqual(unknown, .failed)
        XCTAssertEqual(claude, .failed)
        XCTAssertTrue(launcher.launched.isEmpty)
    }

    func testASessionThatEndsBetweenTheCheckAndTheAttachIsNotRunningAndNothingElseRuns() async {
        let launcher = StrictLauncher()
        launcher.results["L"] = .sessionGone
        let runner = AttachRunner(probe: FakeProbe(answers: ["s": .live(ident)]), launcher: launcher)
        var scheduler = AttachScheduler()
        scheduler.want(["L"], selected: "L")
        let id = scheduler.next(now: t0)[0]
        let result = await runner.connect(.init(laneID: id, kind: "tmux", host: "h", session: "s"), thisMac: ["h"])
        scheduler.finish(id, result, now: t0)
        XCTAssertEqual(scheduler.states["L"], .notRunning)
        XCTAssertTrue(scheduler.next(now: t0.addingTimeInterval(3600)).isEmpty, "an ended session is not retried")
        XCTAssertEqual(launcher.launched.count, 1, "only the attach line was ever run")
    }

    // MARK: Scheduler

    func testTheSelectedLaneComesFirstAndTheLimitHolds() {
        var s = AttachScheduler(limit: 2)
        s.want(["a", "b", "c", "d"], selected: "c")
        XCTAssertEqual(s.next(now: t0), ["c", "a"])
        XCTAssertTrue(s.next(now: t0).isEmpty, "two at once is the limit")
        s.finish("c", .attached, now: t0)
        XCTAssertEqual(s.next(now: t0), ["b"])
    }

    func testARowIsNeverConnectedTwiceNoMatterHowOftenCatchUpRuns() {
        var s = AttachScheduler(limit: 5)
        var started: [String] = []
        for _ in 0..<10 {
            s.want(["a", "b"], selected: "a")
            let batch = s.next(now: t0)
            started += batch
            for id in batch { s.finish(id, .attached, now: t0) }
        }
        XCTAssertEqual(started.sorted(), ["a", "b"])
    }

    func testAFailureWaitsLongerEachTimeAndThenGivesUp() {
        var s = AttachScheduler(limit: 1, baseDelay: 5, maximumAttempts: 3)
        s.want(["a"], selected: nil)
        var now = t0
        XCTAssertEqual(s.next(now: now), ["a"]); s.finish("a", .failed, now: now)
        XCTAssertTrue(s.next(now: now.addingTimeInterval(4)).isEmpty)
        now = now.addingTimeInterval(5)
        XCTAssertEqual(s.next(now: now), ["a"]); s.finish("a", .failed, now: now)
        XCTAssertTrue(s.next(now: now.addingTimeInterval(9)).isEmpty, "the wait doubled")
        now = now.addingTimeInterval(10)
        XCTAssertEqual(s.next(now: now), ["a"]); s.finish("a", .failed, now: now)
        XCTAssertEqual(s.states["a"], .gaveUp)
        XCTAssertTrue(s.next(now: now.addingTimeInterval(100_000)).isEmpty)
    }

    func testForgettingAClosedViewLetsItBeConnectedAgainLater() {
        var s = AttachScheduler()
        s.want(["a"], selected: nil)
        _ = s.next(now: t0); s.finish("a", .attached, now: t0)
        s.forget("a")
        s.want(["a"], selected: nil)
        XCTAssertEqual(s.next(now: t0), ["a"])
    }
}
