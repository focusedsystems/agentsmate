import XCTest
@testable import AgentsMate

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

/// Fails the test on any command that could start, resume, respawn, stop,
/// kill or type into a session. The attach-only line is the one thing it lets through.
final class StrictLauncher: AttachLauncher, @unchecked Sendable {
    static let forbidden = ["new-session", "new ", "kill-", "send-keys", "respawn", "--resume", "--continue", "--bg",
                            "claude ", "codex", "-remote", "claude-bg-lane", "new-window", "attach -d", "attach-session -d", " -d ", "source-file"]
    private let lock = NSLock()
    private var recorded: [(line: String, laneID: String)] = []
    var launched: [(line: String, laneID: String)] { lock.withLock { recorded } }
    var results: [String: AttachResult] = [:]
    func launch(line: String, laneID: String) async -> AttachResult {
        // The one run-shell is the else branch that makes tmux exit with a status.
        for word in Self.forbidden where line.contains(word) { XCTFail("a forbidden command (\(word)): \(line)") }
        if line.contains("run-shell") {
            XCTAssertEqual(line.components(separatedBy: "run-shell").count, 2)
            XCTAssertTrue(line.contains("exit 3"))
        }
        lock.withLock { recorded.append((line, laneID)) }
        return results[laneID] ?? .attached
    }
}

struct FakeProbe: SessionProbe {
    var answers: [String: SessionLiveness]
    func liveness(kind: String, host: String, session: String) async -> SessionLiveness { answers[session] ?? .unknown }
}

private let ident = AttachOnly.TmuxIdentity(name: "cx-sample", id: "$7", created: 1_800_000_000, serverPID: 4242, serverStart: 1_799_999_000, socket: "/private/tmp/tmux-501/default", attached: 1)!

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
        XCTAssertEqual(AttachOnly.identity(named: "x", in: "x\t$3\t1700\t55\t1600\t/tmp/t/default\t2\t3.8\t120\t30\ny\t$4\t1701\t55\t1600\t/tmp/t/default\t0\t3.8\t120\t30\n")?.serverPID, 55)
        XCTAssertNil(AttachOnly.identity(named: "x", in: "x\t$3\t1700\t55\t1600\t/tmp/t/default\t2\t3.8\t120\t30\nx\t$4\t1701\t55\t1600\t/tmp/t/default\t0\t3.8\t120\t30\n"), "two sessions of one name are ambiguous")
        XCTAssertNil(AttachOnly.identity(named: "x", in: "xx\t$3\t1700\t55\t1600\t/tmp/t/default\t2\t3.8\t120\t30\n"), "never part of a name")
    }

    func testReleaseCommandOnlyClearsTheFlagOfTheClientThatWroteItsTerminalDown() throws {
        let token = AttachOnly.clientToken(laneID: "a b/../c")
        XCTAssertEqual(token, "lane-a_b____c")
        XCTAssertTrue(AttachOnly.isSafeWord(token))
        let local = try XCTUnwrap(AttachOnly.releaseSize(clientToken: token, host: "h", thisMac: ["h"], tmux: "/opt/homebrew/bin/tmux"))
        XCTAssertEqual(local.executable, "/bin/sh")
        let script = local.arguments.last ?? ""
        XCTAssertTrue(script.contains("refresh-client -t \"$t\" -f '!ignore-size'"))
        XCTAssertTrue(script.contains("*ignore-size*)"), "only a client that still has the flag")
        XCTAssertFalse(script.contains("kill"))
        let remote = try XCTUnwrap(AttachOnly.releaseSize(clientToken: token, host: "other", thisMac: ["h"]))
        XCTAssertEqual(remote.executable, "/usr/bin/ssh")
        XCTAssertTrue(remote.arguments.contains("other"))
        XCTAssertNil(AttachOnly.releaseSize(clientToken: "x; rm", host: "h", thisMac: ["h"]))
        XCTAssertNil(AttachOnly.releaseSize(clientToken: token, host: "-oProxyCommand=x", thisMac: ["h"]))
    }

    func testAnAttachWithATokenWritesItsTerminalDownAndOneWithoutDoesNot() throws {
        guard case .attach(let with) = AttachOnly.plan(kind: "tmux", host: "hub-mac", identity: ident, thisMac: ["hub-mac"], recorded: ident.record, clientToken: "lane-1"),
              case .attach(let without) = AttachOnly.plan(kind: "tmux", host: "hub-mac", identity: ident, thisMac: ["hub-mac"], recorded: ident.record) else { return XCTFail() }
        XCTAssertTrue(with.contains("tty > \"$HOME/.cache/agentsmate/clients/lane-1\""))
        XCTAssertFalse(without.contains("tty >"))
        XCTAssertTrue(with.contains("attach-session -E -f ignore-size -t "), "still an ignore-size client until the row is looked at")
    }

    func testTheLineChecksTheIdThenAttachesByIdWithBothKindsOfDashFInTheRightPlace() {
        guard case .attach(let line) = AttachOnly.plan(kind: "tmux", host: "hub-mac", identity: ident, thisMac: ["hub-mac"], tmux: "/opt/homebrew/bin/tmux", recorded: ident.record) else {
            return XCTFail()
        }
        XCTAssertTrue(line.contains("'/opt/homebrew/bin/tmux' -f /dev/null if-shell -F -t '$7'"), "one tmux command checks and attaches")
        XCTAssertTrue(line.contains("attach-session -E -f ignore-size -t "), "the config file is before the subcommand; the client flag is after it")
        for needle in ["#{==:#{session_name},cx-sample}", "#{==:#{session_created},1800000000}", "#{==:#{pid},4242}",
                       "#{==:#{start_time},1799999000}", "#{==:#{socket_path},/private/tmp/tmux-501/default}"] {
            XCTAssertTrue(line.contains(needle), needle)
        }
        XCTAssertFalse(line.contains("=cx-sample"), "never by name")
        XCTAssertFalse(line.contains(" -u "), "-u is only for the query")
        XCTAssertTrue(line.contains("attach-session -E "), "the session's environment is left alone")
        for word in StrictLauncher.forbidden { XCTAssertFalse(line.contains(word), word) }
        XCTAssertEqual(line.components(separatedBy: "run-shell").count - 1, 1, "only the exit-status branch")
    }

    func testARemoteLineGoesOverSSHInBatchModeWithTheSameCheck() {
        guard case .attach(let line) = AttachOnly.plan(kind: "tmux", host: "hub-mac", identity: ident, thisMac: ["laptop"], recorded: ident.record) else { return XCTFail() }
        XCTAssertTrue(line.hasPrefix("exec '/usr/bin/ssh' -t "))
        XCTAssertTrue(line.contains("-- 'hub-mac' "))
        for needle in ["'-a'", "'-x'", "'ForwardAgent=no'", "'ForwardX11=no'", "'ClearAllForwardings=yes'", "'ControlMaster=no'",
                       "'ControlPath=none'", "'PermitLocalCommand=no'", "'RemoteCommand=none'", "'BatchMode=yes'"] {
            XCTAssertTrue(line.contains(needle), needle)
        }
        XCTAssertTrue(line.contains("if-shell"))
        XCTAssertTrue(line.contains("-f /dev/null"))
        XCTAssertTrue(line.contains("agent-hosts/self"), "the machine's own record is checked against the alias")
    }

    func testEveryConditionIsATwoOperandAndAndTheVersionMustBeTested() {
        guard case .attach(let line) = AttachOnly.plan(kind: "tmux", host: "h", identity: ident, thisMac: ["h"], recorded: ident.record) else { return XCTFail() }
        // No `#{&&:` has a third operand: counting commas at its own depth would show it; nested pairs only.
        let condition = line.components(separatedBy: "if-shell -F -t ").last ?? ""
        XCTAssertTrue(condition.contains("#{&&:#{&&:"))
        XCTAssertEqual(AttachOnly.all(["a", "b", "c"]), "#{&&:#{&&:a,b},c}")
        XCTAssertEqual(AttachOnly.all(["a"]), "a")
        let old = AttachOnly.TmuxIdentity(name: "a", id: "$1", created: 1, version: "2.9")!
        guard case .clickToConnect = AttachOnly.plan(kind: "tmux", host: "h", identity: old, thisMac: ["h"], recorded: old.record) else { return XCTFail("an untested tmux is a click") }
    }

    func testARemoteLineAndQueryUseAnAbsoluteTmuxPath() {
        guard case .attach(let line) = AttachOnly.plan(kind: "tmux", host: "far", identity: ident, thisMac: ["h"], recorded: ident.record) else { return XCTFail() }
        XCTAssertTrue(line.contains("/opt/homebrew/bin/tmux"))
        let q = AttachOnly.identityQuery(name: "x", host: "far", thisMac: ["h"])
        XCTAssertTrue(q?.arguments.last?.contains("/opt/homebrew/bin/tmux") ?? false)
        XCTAssertTrue(q?.arguments.contains("StrictHostKeyChecking=yes") ?? false)
    }

    private func recordOf(_ i: AttachOnly.TmuxIdentity) -> OpenLaneBoard.SessionRecord {
        OpenLaneBoard.SessionRecord(id: i.id, created: i.created, serverPID: i.serverPID, serverStart: i.serverStart, columns: 120, rows: 30)!
    }

    func testASessionWithNoClientConnectsOnlyWhenEveryRecordedFieldStillMatches() {
        let idle = AttachOnly.TmuxIdentity(name: "a", id: "$7", created: 1_800_000_000, serverPID: 4242, serverStart: 1_799_999_000, attached: 0)!
        let rec = recordOf(idle)
        guard case .attach(let line) = AttachOnly.plan(kind: "tmux", host: "h", identity: idle, thisMac: ["h"], recorded: rec) else { return XCTFail("match") }
        XCTAssertFalse(line.contains("session_attached"), "no client is needed")
        XCTAssertTrue(line.contains("#{==:#{pid},4242}") && line.contains("#{==:#{start_time},1799999000}") && line.contains("#{==:#{session_created},1800000000}"))
        func click(_ r: OpenLaneBoard.SessionRecord?, _ why: String) {
            guard case .clickToConnect = AttachOnly.plan(kind: "tmux", host: "h", identity: idle, thisMac: ["h"], recorded: r) else { return XCTFail(why) }
        }
        click(nil, "a lane never had open in this app, or a board from before the field")
        var other = rec; other.id = "$8"; click(other, "id changed: a recreated session")
        other = rec; other.created += 1; click(other, "created changed: a recreated session with the same name")
        other = rec; other.serverPID += 1; click(other, "a restarted server")
        other = rec; other.serverStart += 1; click(other, "a restarted server, same pid")
        // With a client attached the record is needed just the same, and no client is needed at attach time.
        let viewed = AttachOnly.TmuxIdentity(name: "a", id: "$7", created: 1_800_000_000, serverPID: 4242, serverStart: 1_799_999_000, attached: 1)!
        guard case .attach(let withClient) = AttachOnly.plan(kind: "tmux", host: "h", identity: viewed, thisMac: ["h"], recorded: viewed.record) else { return XCTFail() }
        XCTAssertFalse(withClient.contains("session_attached"))
        guard case .clickToConnect = AttachOnly.plan(kind: "tmux", host: "h", identity: viewed, thisMac: ["h"]) else {
            return XCTFail("a session with a client but nothing recorded for the lane is a click: a name alone can be another session")
        }
        var collided = viewed.record!; collided.created += 5
        guard case .clickToConnect = AttachOnly.plan(kind: "tmux", host: "h", identity: viewed, thisMac: ["h"], recorded: collided) else {
            return XCTFail("a session of the same name that is not the recorded one is a click")
        }
        XCTAssertEqual(AttachOnly.windowSize(identity: idle, recorded: rec)?.columns, 120)
        XCTAssertEqual(AttachOnly.windowSize(identity: idle, recorded: rec)?.rows, 31, "one more than the window, for the status line")
    }

    func testAHostileOrCorruptWindowSizeIsNoSizeAndNeverOverflows() {
        let base = "x\t$3\t1700\t55\t1600\t/tmp/t/default\t2\t3.8\t"
        for (c, r) in [("9223372036854775807", "30"), ("120", "9223372036854775807"), ("1001", "30"), ("120", "1001"), ("0", "30"), ("120", "0"), ("-5", "30"), ("120", "-1"), ("abc", "30")] {
            let id = AttachOnly.identity(named: "x", in: base + "\(c)\t\(r)\n")
            XCTAssertNotNil(id, "the session is still found")
            XCTAssertNil(AttachOnly.windowSize(identity: id!, recorded: nil), "\(c)x\(r) is no size")
        }
        var id = AttachOnly.identity(named: "x", in: base + "120\t30\n")!
        XCTAssertEqual(AttachOnly.windowSize(identity: id, recorded: nil)?.rows, 31)
        id.rows = Int.max
        XCTAssertNil(AttachOnly.windowSize(identity: id, recorded: nil), "a mutated value is checked again")
        id.rows = nil; id.columns = nil
        XCTAssertNil(AttachOnly.windowSize(identity: id, recorded: nil))
    }

    func testASessionNobodyHasAttachedIsNotConnectedAutomatically() {
        let idle = AttachOnly.TmuxIdentity(name: "a", id: "$1", created: 1, attached: 0)!
        guard case .clickToConnect = AttachOnly.plan(kind: "tmux", host: "h", identity: idle, thisMac: ["h"], recorded: idle.record) else { return XCTFail() }
    }

    func testSharedSizingIsOptIn() {
        guard case .attach(let line) = AttachOnly.plan(kind: "tmux", host: "h", identity: ident, thisMac: ["h"], sizing: .shared, recorded: ident.record) else { return XCTFail() }
        XCTAssertFalse(line.contains("ignore-size"))
    }

    func testHostileHostsAndProgramsAreRefused() {
        for bad in ["a b", "a;b", "$(x)", "-t", "", "a'b", "a\nb", ".hidden", String(repeating: "a", count: 101)] {
            guard case .refused = AttachOnly.plan(kind: "tmux", host: bad, identity: ident, thisMac: ["hub-mac"], recorded: ident.record) else { return XCTFail(bad) }
            XCTAssertNil(AttachOnly.identityQuery(name: bad, host: "h", thisMac: ["h"]))
        }
        guard case .refused = AttachOnly.plan(kind: "tmux", host: "h", identity: ident, thisMac: ["h"], tmux: "tmux; rm", recorded: ident.record) else { return XCTFail() }
    }

    func testTheIdentityQuestionIsReadOnlyAndSharesTheAttachQuoting() throws {
        let local = try XCTUnwrap(AttachOnly.identityQuery(name: "x", host: "h", thisMac: ["h"], tmux: "/opt/homebrew/bin/tmux"))
        XCTAssertEqual(local.arguments.prefix(4), ["-u", "-f", "/dev/null", "list-sessions"])
        let remote = try XCTUnwrap(AttachOnly.identityQuery(name: "x", host: "hub-mac", thisMac: ["laptop"]))
        XCTAssertEqual(remote.executable, "/usr/bin/ssh")
        XCTAssertTrue(remote.arguments.suffix(2).first == "hub-mac")
        XCTAssertTrue(remote.arguments.last!.contains("list-sessions"))
        for needle in ["ForwardAgent=no", "ClearAllForwardings=yes", "ControlPath=none", "RemoteCommand=none", "-a", "-x"] {
            XCTAssertTrue(remote.arguments.contains(needle), needle)
        }
    }

    func testALiveSessionIsAttachedThroughOnlyTheAttachLine() async {
        let launcher = StrictLauncher()
        let runner = AttachRunner(probe: FakeProbe(answers: ["live": .live(ident)]), launcher: launcher)
        let result = await runner.connect(.init(laneID: "L", kind: "tmux", host: "hub-mac", session: "live", recorded: ident.record), thisMac: ["hub-mac"])
        XCTAssertEqual(result, .attached)
        XCTAssertEqual(launcher.launched.count, 1)
    }

    func testASessionWhoseIdentityChangedSinceItWasLastAttachedIsNotAttached() async {
        let launcher = StrictLauncher()
        let reused = AttachOnly.TmuxIdentity(name: "cx-sample", id: "$9", created: 1_800_000_500, serverPID: 1, serverStart: 1, socket: "/tmp/x", attached: 1)!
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
        XCTAssertEqual(claude, .cancelled)
        XCTAssertTrue(launcher.launched.isEmpty)
    }

    func testASessionThatEndsBetweenTheCheckAndTheAttachIsNotRunningAndNothingElseRuns() async {
        let launcher = StrictLauncher()
        launcher.results["L"] = .sessionGone
        let runner = AttachRunner(probe: FakeProbe(answers: ["s": .live(ident)]), launcher: launcher)
        var scheduler = AttachScheduler()
        scheduler.want(["L"], selected: "L")
        let attempt = scheduler.next(now: t0)[0]
        let result = await runner.connect(.init(laneID: attempt.id, kind: "tmux", host: "h", session: "s", recorded: ident.record), thisMac: ["h"])
        scheduler.finish(attempt, result, now: t0)
        XCTAssertEqual(scheduler.states["L"], .notRunning)
        XCTAssertTrue(scheduler.next(now: t0.addingTimeInterval(3600)).isEmpty, "an ended session is not retried")
        XCTAssertEqual(launcher.launched.count, 1, "only the attach line was ever run")
    }

    // MARK: Scheduler

    func testTheSelectedLaneComesFirstAndTheLimitHolds() {
        var s = AttachScheduler(limit: 2)
        s.want(["a", "b", "c", "d"], selected: "c")
        let first = s.next(now: t0)
        XCTAssertEqual(first.map(\.id), ["c", "a"])
        XCTAssertTrue(s.next(now: t0).isEmpty, "two at once is the limit")
        s.finish(first[0], .attached, now: t0)
        XCTAssertEqual(s.next(now: t0).map(\.id), ["b"])
    }

    func testARowIsNeverConnectedTwiceNoMatterHowOftenCatchUpRuns() {
        var s = AttachScheduler(limit: 5)
        var started: [String] = []
        for _ in 0..<10 {
            s.want(["a", "b"], selected: "a")
            let batch = s.next(now: t0)
            started += batch.map(\.id)
            for attempt in batch { s.finish(attempt, .attached, now: t0) }
        }
        XCTAssertEqual(started.sorted(), ["a", "b"])
    }

    func testAFailureWaitsLongerEachTimeAndThenGivesUp() {
        var s = AttachScheduler(limit: 1, baseDelay: 5, maximumAttempts: 3)
        s.want(["a"], selected: nil)
        var now = t0
        var attempt = s.next(now: now)[0]; s.finish(attempt, .failed, now: now)
        XCTAssertTrue(s.next(now: now.addingTimeInterval(4)).isEmpty)
        now = now.addingTimeInterval(5)
        attempt = s.next(now: now)[0]; s.finish(attempt, .failed, now: now)
        XCTAssertTrue(s.next(now: now.addingTimeInterval(9)).isEmpty, "the wait doubled")
        now = now.addingTimeInterval(10)
        attempt = s.next(now: now)[0]; s.finish(attempt, .failed, now: now)
        XCTAssertEqual(s.states["a"], .gaveUp)
        XCTAssertTrue(s.next(now: now.addingTimeInterval(100_000)).isEmpty)
    }

    func testAnOldAttemptsLateResultChangesNothingOfTheNewOne() {
        var s = AttachScheduler(limit: 1)
        s.want(["a"], selected: nil)
        let old = s.next(now: t0)[0]
        s.forget("a")
        s.want(["a"], selected: nil)
        let new = s.next(now: t0)[0]
        XCTAssertNotEqual(old.token, new.token)
        s.finish(old, .failed, now: t0)
        s.finish(old, .sessionGone, now: t0)
        XCTAssertEqual(s.states["a"], .connecting, "the late results were ignored")
        XCTAssertEqual(s.connectingCount, 1)
        s.finish(new, .attached, now: t0)
        s.finish(new, .failed, now: t0)
        XCTAssertEqual(s.states["a"], .connected, "a slot is released once")
        XCTAssertEqual(s.connectingCount, 0)
    }

    func testForgettingEverythingVoidsEveryAttempt() {
        var s = AttachScheduler(limit: 3)
        s.want(["a", "b"], selected: nil)
        let attempts = s.next(now: t0)
        s.forgetAll()
        for a in attempts { s.finish(a, .attached, now: t0) }
        XCTAssertTrue(s.states.isEmpty)
        XCTAssertEqual(s.connectingCount, 0)
    }

    func testAnAttemptCancelledBeforeTheAttachLaunchesNothing() async {
        let launcher = StrictLauncher()
        let runner = AttachRunner(probe: FakeProbe(answers: ["s": .live(ident)]), launcher: launcher)
        let target = AttachRunner.Target(laneID: "L", kind: "tmux", host: "h", session: "s")
        let first = await runner.connect(target, thisMac: ["h"], stillAuthorised: { false })
        XCTAssertEqual(first, .cancelled)
        // Authorised at the start but not after the probe: the last check refuses.
        let calls = AuthorisationCalls()
        let second = await runner.connect(target, thisMac: ["h"], stillAuthorised: { await calls.next() < 1 })
        XCTAssertEqual(second, .cancelled)
        XCTAssertEqual(launcher.launched.count, 0)
    }

    func testForgettingAClosedViewLetsItBeConnectedAgainLater() {
        var s = AttachScheduler()
        s.want(["a"], selected: nil)
        let attempt = s.next(now: t0)[0]; s.finish(attempt, .attached, now: t0)
        s.forget("a")
        s.want(["a"], selected: nil)
        XCTAssertEqual(s.next(now: t0).map(\.id), ["a"])
    }
}

actor AuthorisationCalls {
    private var n = 0
    func next() -> Int { defer { n += 1 }; return n }
}

/// One answer to "is this host this Mac": the app's own rule, not a copy of it.
final class AttachThisMacRuleTests: XCTestCase {
    func testTheAttachUsesTheAppsOneRuleForThisMac() {
        let names: Set<String> = ["Desk-Mac"], registry: Set<String> = ["hub-mac"]
        for host in ["Desk-Mac", "desk-mac", "hub-mac", "hub-mac.local", "HUB-MAC.ts.net", "hub-mac.tail1234.ts.net"] {
            XCTAssertEqual(AttachOnly.isThisMac(host, names.union(registry), registryNames: registry), AgentHosts.namesThisMac(host, names: names.union(registry), registryNames: registry), host)
        }
        XCTAssertTrue(AttachOnly.isThisMac("hub-mac.local", names.union(registry), registryNames: registry))
        XCTAssertFalse(AttachOnly.isThisMac("hub-mac.other.example", names.union(registry), registryNames: registry), "another domain is another machine")
        XCTAssertFalse(AttachOnly.isThisMac("client-mac", names.union(registry), registryNames: registry))
        XCTAssertFalse(AttachOnly.isThisMac("desk-mac.example.net", names.union(registry), registryNames: registry), "a generic name's first label matches nothing")
    }
}
