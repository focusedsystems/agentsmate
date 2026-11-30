import XCTest
@testable import AgentsMate

/// Names, ids and lines from tmux, from ssh output and from the hub file are compared and cut by their bytes. Swift's own String
/// equality treats canonically equivalent text as equal, which would let a different session answer for a lane.
final class OpenLaneByteComparisonTests: XCTestCase {
    private let kelvin = "\u{212A}", precomposed = "caf\u{00E9}", decomposed = "cafe\u{0301}"

    func testTheTestValuesAreEqualAsStringsAndDifferentAsBytes() {
        XCTAssertTrue(kelvin == "K" && precomposed == decomposed, "the premise: Swift calls these equal")
        XCTAssertFalse(OpenLaneBytes.equal(kelvin, "K"))
        XCTAssertFalse(OpenLaneBytes.equal(precomposed, decomposed))
        XCTAssertTrue(OpenLaneBytes.equal("work", "work"))
    }

    func testASessionWhoseNameOnlyLooksLikeTheLanesIsNotFound() {
        let line = "\(kelvin)\t$1\t1700\t55\t1600\t/tmp/t/default\t0\t3.8\t120\t30\n"
        XCTAssertNil(AttachOnly.identity(named: "K", in: line), "a Kelvin sign is not K")
        XCTAssertTrue(AttachOnly.lines(named: "K", in: line).isEmpty)
        let real = "K\t$2\t1700\t55\t1600\t/tmp/t/default\t0\t3.8\t120\t30\n"
        XCTAssertNotNil(AttachOnly.identity(named: "K", in: real))
        XCTAssertNil(AttachOnly.identity(named: "K", in: line + real.replacingOccurrences(of: "$2", with: "$3") + real), "two real matches are no answer")
        XCTAssertNotNil(AttachOnly.identity(named: "K", in: line + real), "the lookalike is not a second match")
    }

    func testTheCombinedReplyDoesNotTakeALookalikeForTheSession() throws {
        let board = try OpenLaneBoard().encoded()
        func reply(_ session: String) -> Data {
            Data("AMX-0123456789abcdef-1\n\(session)AMX-0123456789abcdef-2\nF\n".utf8) + board + Data("\nAMX-0123456789abcdef-3\n".utf8)
        }
        let lookalike = "\(kelvin)\t$1\t1700\t55\t1600\t/tmp/t/default\t0\t3.8\t120\t30\n"
        let answer = try XCTUnwrap(AttachOnly.parseCombined(reply(lookalike), nonce: "0123456789abcdef", name: "K"))
        XCTAssertEqual(answer.liveness, .absent, "no session of that name: nothing to attach")
        let real = try XCTUnwrap(AttachOnly.parseCombined(reply("K\t$1\t1700\t55\t1600\t/tmp/t/default\t0\t3.8\t120\t30\n"), nonce: "0123456789abcdef", name: "K"))
        if case .live = real.liveness {} else { XCTFail("the real session is found") }
    }

    /// Lines and fields are cut at the byte, whatever follows it.
    func testLinesAreCutAtTheByteNotTheCharacter() {
        let text = "a\n\u{0301}b\tc"
        XCTAssertEqual(OpenLaneBytes.split(Array(text.utf8), on: 0x0A, keepingEmpty: false).count, 2)
        XCTAssertEqual(OpenLaneBytes.split(Array("a\t\tb".utf8), on: 0x09, keepingEmpty: true).count, 3)
    }

    func testAnIdentityComparesItsTextByBytes() throws {
        let a = try XCTUnwrap(AttachOnly.TmuxIdentity(name: "a", id: "$1", created: 1, serverPID: 4242, serverStart: 1))
        var b = a
        XCTAssertEqual(a, b)
        b.version = "3.8\u{0301}"          // not a version a real tmux prints, and not equal to a's by bytes
        XCTAssertNotEqual(a, b)
        b = a; b.socket = a.socket + "\u{0301}"
        XCTAssertNotEqual(a, b)
    }

    func testNoLaneKeyAndNoSharedLaneChanges() {
        // Keys are made from ASCII-only text (checked by scalar when built), so byte equality and String equality agree on them,
        // and a lookalike never becomes a key at all.
        XCTAssertNil(OpenLaneKey(kind: "tmux", host: "hub-mac", session: kelvin))
        XCTAssertNil(OpenLaneKey(kind: "tmux", host: "hub-mac", session: decomposed))
        let k = OpenLaneKey(kind: "tmux", host: "hub-mac", session: "cx-sample")!
        XCTAssertEqual(k, OpenLaneKey(kind: "tmux", host: "hub-mac", session: "cx-sample"))
        XCTAssertEqual(k.canonical, "tmux|hub-mac|s:cx-sample")
    }

    func testAProgramPathIsMeasuredInBytes() {
        XCTAssertFalse(AttachOnly.isSafeProgram("/"))
        XCTAssertTrue(AttachOnly.isSafeProgram("/opt/homebrew/bin/tmux"))
        XCTAssertFalse(AttachOnly.isSafeProgram("/bin/" + String(repeating: "a", count: 200)))
        XCTAssertFalse(AttachOnly.isSafeProgram("/bin/caf\u{00E9}"))
    }

    @MainActor
    func testOpeningAWorkspaceAddsItsRowsWhoeverAsksAndTheOldFormCountsAsSystem() {
        let backend = CommandLaneBackend(id: "shell", displayName: "Shell", command: "")
        for origin in [LaneChangeOrigin.person, .system] {
            let s = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil), backends: [backend],
                                   statusFeed: nil, defaults: UserDefaults(suiteName: "agentsmate-ws-\(UUID().uuidString)")!)
            let workspace = LaneWorkspace(name: "W", lanes: [LaneWorkspace.Lane(title: "A", directory: "/tmp", backendID: "shell", id: "a")])
            s.open(workspace: workspace, origin: origin)
            XCTAssertEqual(s.lanes.map(\.id), ["a"])
            XCTAssertFalse(s.sessions["a"]?.isAttached ?? true, "its lanes wait until shown, so nothing is recorded by the open itself")
            s.detachAll()
        }
    }
}
