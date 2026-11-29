import XCTest
@testable import AgentsMate

private let now = Date(timeIntervalSince1970: 1_800_000_000)

final class ClaudeLiveAttachTests: XCTestCase {
    override func setUp() { ClaudeLiveAttach.enabled = true }
    override func tearDown() { ClaudeLiveAttach.enabled = false }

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

    func testItIsOffByDefaultAndOutsideTheTmuxCategory() {
        ClaudeLiveAttach.enabled = false
        XCTAssertTrue(isClick(plan(good())))
        XCTAssertFalse(AttachOnly.provenKinds.contains("claude-bg"))
        XCTAssertFalse(OpenLaneSync.automaticKinds.contains("claude-bg"))
    }

    func testAFreshRunningMatchingSessionAttachesByExactIdOnly() {
        guard case .attach(let line) = plan(good()) else { return XCTFail() }
        XCTAssertEqual(line, "exec 'claude' attach 'abc12345'")
        for word in ["--resume", "--bg", "--continue", "-n ", "stop", "kill"] { XCTAssertFalse(line.contains(word)) }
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

    func testAHostileIdOrHostIsAClick() {
        for id in ["a b", "a;b", "$(x)", "", "-x"] {
            let e = ClaudeLiveAttach.Expected(host: "hub-mac", id: id)
            XCTAssertTrue(isClick(ClaudeLiveAttach.plan(e, evidence: good { $0.id = id }, thisMac: ["hub-mac"], now: now)), id)
        }
        let bad = ClaudeLiveAttach.Expected(host: "a b", id: "abc12345")
        XCTAssertTrue(isClick(ClaudeLiveAttach.plan(bad, evidence: good { $0.host = "a b" }, thisMac: [], now: now)))
    }
}
