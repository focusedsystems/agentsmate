import XCTest
@testable import AgentsMate

/// Values placed in commands are restricted to an ASCII allow-list, checked by Unicode scalar: a value outside it, from a
/// local lane or from the hub file, means no command is made and the lane is not shared or not attached automatically.
final class OpenLaneShellSafetyTests: XCTestCase {
    private let tricks = ["x'\u{0301}; touch /tmp/pwn", "x'\u{0338}; touch /tmp/pwn", "x'\u{FE0F}; touch /tmp/pwn", "x'\u{0301}",
                          "caf\u{00E9}", "caf\u{0065}\u{0301}", "lane \u{1F680}", "two words", "tab\there", "new\nline", "x\u{FF47}", "x\u{200B}y", "x\u{1FEF}y", "x\u{037E}y", "x\u{1FEF}", "x\u{037E}", "x'\u{0301}\u{1FEF}"]
    private let ident = AttachOnly.TmuxIdentity(name: "a", id: "$1", created: 1_800_000_000, serverPID: 4242, serverStart: 1_799_999_000)!

    func testQuotingIsByScalar() {
        XCTAssertEqual(OpenLaneShell.quote("a'b"), "'a'\\''b'")
        for mark in ["\u{0301}", "\u{0338}", "\u{FE0F}"] {
            XCTAssertEqual(OpenLaneShell.quote("a'\(mark)b"), "'a'\\''\(mark)b'", "each apostrophe is escaped")
        }
    }

    func testASessionNameOrFolderOrHostOutsideTheListsProducesNoShellLine() {
        for bad in tricks {
            // The identity a probe would parse from the other Mac's tmux, with the trick as the session name or the socket's folder.
            XCTAssertNil(AttachOnly.TmuxIdentity(name: bad, id: "$1", created: 1), "name \(bad.debugDescription)")
            XCTAssertNil(AttachOnly.TmuxIdentity(name: "a", id: "$1", created: 1, socket: "/tmp/\(bad)/default"), "folder \(bad.debugDescription)")
            XCTAssertNil(AttachOnly.TmuxIdentity(name: "a", id: "$1\(bad)", created: 1), "id \(bad.debugDescription)")
            XCTAssertNil(AttachOnly.identity(named: "a", in: "\(bad)\t$1\t1700\t55\t1600\t/tmp/t/default\t0\t3.8\t120\t30\n"))
            // The queries and the plan, with the trick as the session, the host or the socket.
            XCTAssertNil(AttachOnly.identityQuery(name: bad, host: "hub-mac", thisMac: ["hub-mac"]), "query name")
            XCTAssertNil(AttachOnly.identityQuery(name: "a", host: bad, thisMac: ["hub-mac"]), "query host")
            XCTAssertNil(AttachOnly.identityQuery(name: "a", host: "far", thisMac: ["hub-mac"], socket: bad), "query socket")
            XCTAssertNil(AttachOnly.combinedQuery(name: bad, host: "hub-mac", appID: "app", nonce: "0123456789abcdef", thisMac: ["hub-mac"]), "combined name")
            XCTAssertNil(AttachOnly.combinedQuery(name: "a", host: bad, appID: "app", nonce: "0123456789abcdef", thisMac: ["hub-mac"]), "combined host")
            XCTAssertNil(AttachOnly.combinedQuery(name: "a", host: "hub-mac", appID: bad, nonce: "0123456789abcdef", thisMac: ["hub-mac"]), "combined app")
            for host in [bad] {
                switch AttachOnly.plan(kind: "tmux", host: host, identity: ident, thisMac: ["hub-mac"], recorded: ident.record) {
                case .attach: XCTFail("a line was made for host \(host.debugDescription)")
                case .refused, .clickToConnect: break
                }
            }
            XCTAssertNil(ClaudeLiveAttach.listQuery(host: bad, thisMac: ["hub-mac"]))
            XCTAssertNil(ClaudeLiveAttach.processQuery(pid: 4242, host: bad, thisMac: ["hub-mac"]))
            XCTAssertFalse(ClaudeLiveAttach.isValidSessionID(bad))
            XCTAssertFalse(OpenLanePaths.isValidAppID(bad))
            XCTAssertFalse(AttachOnly.isSafeWord(bad)); XCTAssertFalse(AttachOnly.isSafePath("/tmp/\(bad)")); XCTAssertFalse(AttachOnly.isSafeProgram("/usr/bin/\(bad)"))
        }
    }

    func testTheLinesThatAreMadeHoldOnlyPrintableASCII() {
        guard case .attach(let local) = AttachOnly.plan(kind: "tmux", host: "hub-mac", identity: ident, thisMac: ["hub-mac"], recorded: ident.record),
              case .attach(let remote) = AttachOnly.plan(kind: "tmux", host: "far", identity: ident, thisMac: ["hub-mac"], recorded: ident.record) else { return XCTFail() }
        XCTAssertTrue(OpenLaneShell.isPrintableASCII(local)); XCTAssertTrue(OpenLaneShell.isPrintableASCII(remote))
        XCTAssertFalse(OpenLaneShell.isPrintableASCII("a'\u{0301}"))
    }

    /// From the hub file: a lane whose host or session carries the trick never becomes a key, so no line is made for it.
    func testTheHubFileCannotCarryATrickIntoAKey() throws {
        for bad in tricks {
            XCTAssertNil(OpenLaneKey(kind: "tmux", host: "hub-mac", session: bad), "session \(bad.debugDescription)")
            XCTAssertNil(OpenLaneKey(kind: "tmux", host: bad, session: "a"), "host \(bad.debugDescription)")
            let escaped = bad.unicodeScalars.map { $0.value < 0x20 ? String(format: "\\u%04x", $0.value) : ($0 == "\\" || $0 == "\"" ? "\\\($0)" : String($0)) }.joined()
            let json = "{\"version\":1,\"revision\":1,\"lanes\":[{\"key\":{\"kind\":\"tmux\",\"host\":\"hub-mac\",\"session\":\"\(escaped)\"},\"n\":1}]}"
            if let board = try? OpenLaneBoard.decode(Data(json.utf8)) { XCTAssertTrue(board.openKeys.isEmpty, "a lane with \(bad.debugDescription) is not kept") }
            let record = "{\"version\":1,\"revision\":1,\"lanes\":[{\"key\":{\"kind\":\"tmux\",\"host\":\"hub-mac\",\"session\":\"a\"},\"n\":1,\"session\":{\"id\":\"$1\(escaped)\",\"created\":1,\"serverPID\":4242,\"serverStart\":1}}]}"
            if let board = try? OpenLaneBoard.decode(Data(record.utf8)) { XCTAssertNil(board.lane(laneKey("a"))?.session, "a record with \(bad.debugDescription) is dropped") }
        }
    }

    /// A lane's title is never in a command, and the hub's own file is reached only by an app id and a hub name from the lists.
    func testATitleAndAnAppIDOutsideTheListsNeverReachACommand() {
        for bad in tricks {
            XCTAssertFalse(SSHOpenLaneTransport(hub: "hub-mac", appID: bad).isUsable, "app id \(bad.debugDescription)")
            XCTAssertFalse(SSHOpenLaneTransport(hub: bad, appID: "app").isUsable, "hub \(bad.debugDescription)")
            XCTAssertThrowsError(try SSHOpenLaneTransport(hub: "hub-mac", appID: bad).read())
            XCTAssertThrowsError(try SSHOpenLaneTransport(hub: bad, appID: "app").write(Data("{}".utf8), replacing: nil))
        }
        let t = SSHOpenLaneTransport(hub: "hub-mac", appID: "app")
        XCTAssertTrue(OpenLaneShell.isPrintableASCII(t.readCommand))
        XCTAssertTrue(OpenLaneShell.isPrintableASCII(t.writeCommand(expected: nil, replacement: Data("{}".utf8))))
        guard case .attach(let line) = AttachOnly.plan(kind: "tmux", host: "hub-mac", identity: ident, thisMac: ["hub-mac"], recorded: ident.record) else { return XCTFail() }
        for title in tricks { XCTAssertFalse(line.contains(title), "a title is not part of the line") }
    }

    /// From a local lane: a session name with an accent, an emoji or the trick is not shared at all.
    @MainActor
    func testALocalLanesNameOutsideTheListMeansNoKey() {
        let backend = CommandLaneBackend.tmuxLane(id: "t", displayName: "T", command: "claude-remote", statusAgent: nil,
                                                  tmuxSessions: TmuxLaneSessions(prefixes: ["t-"], sessionName: { $0.sessionName }))
        let s = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil), backends: [backend],
                               statusFeed: nil, defaults: UserDefaults(suiteName: "agentsmate-shell-\(UUID().uuidString)")!)
        s.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"), .init(name: "laptop", role: .client, platform: "mac")], selfName: "laptop"))
        for (n, bad) in tricks.enumerated() {
            var lane = AgentLane(id: "l\(n)", title: bad, directory: URL(fileURLWithPath: "/w/\(n)"), backendID: "t", isClosable: true)
            lane.sessionName = bad
            s.add(lane, open: false, origin: .system)
            XCTAssertNil(s.openLaneKey(forLane: "l\(n)"), bad.debugDescription)
        }
        s.detachAll()
    }
}
