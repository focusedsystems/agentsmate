import XCTest
@testable import AgentsMate

private let now = Date(timeIntervalSince1970: 1_800_000_000)

final class ClaudeLiveAttachTests: XCTestCase {
    override func setUp() { ClaudeLiveAttach.enabled = true }
    override func tearDown() { ClaudeLiveAttach.enabled = false; ClaudeLiveAttach.attachesIdleAtPrompt = false }

    private let expected = ClaudeLiveAttach.Expected(host: "hub-mac", id: "abc12345", sessionID: "11111111-2222-3333-4444-555555555555", startedAt: 1000)
    private func good(_ change: (inout ClaudeLiveAttach.Evidence) -> Void = { _ in }) -> ClaudeLiveAttach.Evidence {
        var e = ClaudeLiveAttach.Evidence(host: "hub-mac", id: "abc12345", kind: "background", state: "working", pid: 4242,
                                          sessionID: "11111111-2222-3333-4444-555555555555", startedAt: 1000, processMatches: true,
                                          listedAt: now, entriesWithID: 1)
        change(&e)
        return e
    }
    private func plan(_ e: ClaudeLiveAttach.Evidence?, on: Set<String> = ["hub-mac"]) -> ClaudeLiveAttach.Plan {
        ClaudeLiveAttach.plan(expected, evidence: e, thisMac: on, now: now)
    }
    private func isClick(_ p: ClaudeLiveAttach.Plan) -> Bool { if case .clickToConnect = p { return true }; return false }

    @MainActor
    func testItIsOffByDefaultAndOutsideTheTmuxCategory() {
        ClaudeLiveAttach.enabled = false
        XCTAssertTrue(isClick(plan(good())))
        XCTAssertFalse(AttachOnly.provenKinds.contains("claude-bg"))
        XCTAssertFalse(OpenLaneSync.automaticKinds.contains("claude-bg"))
    }

    func testAFreshWorkingMatchingSessionAttachesByExactIdOnly() {
        guard case .attach(let line) = plan(good()) else { return XCTFail() }
        XCTAssertEqual(line, ClaudeAttachGuard.watchMarker + "exec 'claude' attach 'abc12345'")
        let command = String(line.dropFirst(ClaudeAttachGuard.watchMarker.count))
        for word in ["--resume", "--bg", "--continue", "-n ", "stop", "kill"] { XCTAssertFalse(command.contains(word)) }
        guard case .attach(let remote) = plan(good(), on: ["laptop"]) else { return XCTFail() }
        XCTAssertTrue(remote.hasPrefix("exec '/usr/bin/ssh' -t "))
        for needle in ["'ForwardAgent=no'", "'ClearAllForwardings=yes'", "'ControlPath=none'", "'RemoteCommand=none'", "'-a'", "'-x'"] {
            XCTAssertTrue(remote.contains(needle), needle)
        }
        XCTAssertTrue(remote.contains("attach"))
    }

    func testEveryWeakEvidenceIsAClick() {
        XCTAssertTrue(isClick(plan(nil)))
        XCTAssertTrue(isClick(plan(good { $0.pid = nil })))
        XCTAssertTrue(isClick(plan(good { $0.pid = 1 })))
        XCTAssertTrue(isClick(plan(good { $0.state = "done" })), "done is not running, whatever its pid says")
        XCTAssertTrue(isClick(plan(good { $0.state = "stopped" })))
        XCTAssertTrue(isClick(plan(good { $0.state = "blocked"; $0.idleAtPrompt = true })), "idle at its prompt does not qualify while the second switch is off")
        XCTAssertTrue(isClick(plan(good { $0.state = "blocked" })), "a session waiting for the person is not attached")
        XCTAssertTrue(isClick(plan(good { $0.state = nil })))
        XCTAssertTrue(isClick(plan(good { $0.processMatches = false })))
        XCTAssertTrue(isClick(plan(good { $0.entriesWithID = 2 })))
        XCTAssertTrue(isClick(plan(good { $0.listedAt = now.addingTimeInterval(-11) })), "an old list")
        XCTAssertTrue(isClick(plan(good { $0.listedAt = now.addingTimeInterval(60) })), "a list from the future")
        XCTAssertTrue(isClick(plan(good { $0.host = "other" })))
        XCTAssertTrue(isClick(plan(good { $0.id = "zzz99999" })))
        XCTAssertTrue(isClick(plan(good { $0.kind = "interactive" })))
        XCTAssertTrue(isClick(plan(good { $0.sessionID = "99999999-2222-3333-4444-555555555555" })))
        XCTAssertTrue(isClick(plan(good { $0.startedAt = 2000 })), "started again since")
    }

    func testTheEvidenceComesFromTheListAndTheProcessOfThatPid() throws {
        let started = Int64(1_800_000_000_000)
        let list = Data("""
        [{"id":"abc12345","kind":"background","state":"working","pid":4242,"sessionId":"s-1","startedAt":\(started)},
         {"id":"zzz","kind":"background","state":"done","pid":7,"startedAt":1}]
        """.utf8)
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        let when = f.string(from: Date(timeIntervalSince1970: 1_800_000_002))
        let e = ClaudeLiveAttach.evidence(host: "hub-mac", id: "abc12345", list: list, processLine: "\(when) /Users/x/.local/bin/claude --worker", listedAt: now)
        XCTAssertEqual(e?.processMatches, true)
        XCTAssertEqual(e?.entriesWithID, 1)
        for bad in [nil, "\(when) /usr/bin/python3 x", "Mon Jan 1 00:00:00 2001 /x/claude"] as [String?] {
            XCTAssertEqual(ClaudeLiveAttach.evidence(host: "hub-mac", id: "abc12345", list: list, processLine: bad, listedAt: now)?.processMatches, false)
        }
        XCTAssertNil(ClaudeLiveAttach.evidence(host: "h", id: "abc12345", list: Data("not json".utf8), processLine: nil, listedAt: now))
        XCTAssertNil(ClaudeLiveAttach.evidence(host: "h", id: "abc12345", list: Data(repeating: 0x20, count: (1 << 20) + 1), processLine: nil, listedAt: now))
        XCTAssertNil(ClaudeLiveAttach.evidence(host: "h", id: "nope", list: list, processLine: nil, listedAt: now))
        let q = ClaudeLiveAttach.listQuery(host: "far", thisMac: ["hub-mac"])
        XCTAssertTrue(q?.arguments.contains("ClearAllForwardings=yes") ?? false)
        XCTAssertNil(ClaudeLiveAttach.processQuery(pid: 1, host: "far", thisMac: []))
    }

    func testAnIdleAtPromptSessionQualifiesOnlyWithTheSecondSwitchAndNeverWhileAsking() {
        ClaudeLiveAttach.attachesIdleAtPrompt = true
        guard case .attach = plan(good { $0.state = "blocked"; $0.idleAtPrompt = true }) else { return XCTFail() }
        XCTAssertTrue(isClick(plan(good { $0.state = "blocked"; $0.idleAtPrompt = false })), "really waiting on a question or permission")
        XCTAssertTrue(isClick(plan(good { $0.state = "done"; $0.idleAtPrompt = true })), "done stays excluded")
        XCTAssertTrue(isClick(plan(good { $0.state = "stopped"; $0.idleAtPrompt = true })))
        XCTAssertTrue(ClaudeLiveAttach.idleAtPrompt(jobRecord: Data("{\"state\":\"working\",\"tempo\":\"blocked\"}".utf8)))
        XCTAssertFalse(ClaudeLiveAttach.idleAtPrompt(jobRecord: Data("{\"state\":\"blocked\"}".utf8)))
        XCTAssertFalse(ClaudeLiveAttach.idleAtPrompt(jobRecord: Data("{\"state\":\"working\",\"needsAsk\":{\"text\":\"ok?\"}}".utf8)))
        XCTAssertFalse(ClaudeLiveAttach.idleAtPrompt(jobRecord: Data("{\"state\":\"working\",\"inFlight\":{\"tasks\":2}}".utf8)))
        XCTAssertFalse(ClaudeLiveAttach.idleAtPrompt(jobRecord: nil))
        XCTAssertFalse(ClaudeLiveAttach.idleAtPrompt(jobRecord: Data("not json".utf8)))
    }

    func testTheAttachChecksTheMachinesOwnRecord() {
        guard case .attach(let remote) = plan(good(), on: ["laptop"]) else { return XCTFail() }
        XCTAssertTrue(remote.contains("agent-hosts/self"))
    }

    func testAHostileIdOrHostIsAClick() {
        for id in ["a b", "a;b", "$(x)", "", "-x"] {
            let e = ClaudeLiveAttach.Expected(host: "hub-mac", id: id)
            XCTAssertTrue(isClick(ClaudeLiveAttach.plan(e, evidence: good { $0.id = id }, thisMac: ["hub-mac"], now: now)), id)
        }
        let bad = ClaudeLiveAttach.Expected(host: "a b", id: "abc12345")
        XCTAssertTrue(isClick(ClaudeLiveAttach.plan(bad, evidence: good { $0.host = "a b" }, thisMac: [], now: now)))
    }
}
