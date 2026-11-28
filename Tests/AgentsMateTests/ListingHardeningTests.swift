import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// Untrusted answers from other Macs: bounded reads, structured parsing, and
/// no owner chosen from a guess.
@MainActor
final class ListingHardeningTests: XCTestCase {
    // MARK: Bounded reads

    private func start(_ script: String) throws -> (Process, Pipe) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        return (process, pipe)
    }

    func testAnAnswerPastTheCapIsNoAnswerAndItsChildIsEnded() throws {
        let (process, pipe) = try start("while :; do printf 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\n'; done")
        let data = BoundedProcessOutput.read(process, from: pipe, limit: 1 << 20, timeout: 30)
        XCTAssertNil(data, "no partial answer")
        XCTAssertFalse(process.isRunning, "the child this started is ended")
    }

    func testAChildThatIgnoresTermIsKilledAndAnAnswerWithinTheCapIsKept() throws {
        let (stubborn, pipe) = try start("trap '' TERM; while :; do printf 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\n'; done")
        XCTAssertNil(BoundedProcessOutput.read(stubborn, from: pipe, limit: 1 << 18, timeout: 30))
        XCTAssertFalse(stubborn.isRunning, "SIGKILL ends a child that ignores SIGTERM")
        let (fine, out) = try start("printf 'hello'")
        XCTAssertEqual(BoundedProcessOutput.read(fine, from: out, limit: 1 << 20, timeout: 30), Data("hello".utf8))
    }

    func testTheTimeoutStillEndsASlowChild() throws {
        let (slow, pipe) = try start("printf 'part'; sleep 30")
        let data = BoundedProcessOutput.read(slow, from: pipe, limit: 1 << 20, timeout: 1)
        XCTAssertEqual(data, Data("part".utf8))
        XCTAssertFalse(slow.isRunning)
    }

    func testDrainKeepsNoMoreThanTheLimit() throws {
        let pipe = Pipe()
        DispatchQueue.global().async {
            try? pipe.fileHandleForWriting.write(contentsOf: Data(repeating: 65, count: 300_000))
            try? pipe.fileHandleForWriting.close()
        }
        var over = 0
        let data = BoundedProcessOutput.drain(pipe.fileHandleForReading, limit: 100_000) { over += 1 }
        XCTAssertEqual(data.count, 100_000)
        XCTAssertEqual(over, 1)
    }

    // MARK: The host's job parser against the local reader

    private func fixtures(in jobs: URL) throws {
        func write(_ short: String, _ object: [String: Any]) throws {
            try writeRaw(short, String(data: try JSONSerialization.data(withJSONObject: object), encoding: .utf8)!)
        }
        func writeRaw(_ short: String, _ text: String) throws {
            let dir = jobs.appendingPathComponent(short)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try text.write(to: dir.appendingPathComponent("state.json"), atomically: true, encoding: .utf8)
        }
        let spoof = #"look: CLAUDE_LANE":"other" and "env":{"CLAUDE_LANE":"other"}"#
        func settings(_ lane: String) -> String { #"{"env":{"CLAUDE_LANE":"\#(lane)"}}"# }
        try write("aaaa0001", ["daemonShort": "aaaa0001", "state": "working", "respawnFlags": ["--settings", settings("real")]])
        try write("aaaa0002", ["daemonShort": "aaaa0002", "name": spoof, "detail": spoof, "prompt": spoof, "state": "blocked",
                               "respawnFlags": ["--name", spoof, "--settings", settings("real-two")]])
        try write("aaaa0003", ["daemonShort": "aaaa0003", "name": spoof, "detail": spoof, "prompt": spoof, "state": "working"])
        try write("aaaa0004", ["daemonShort": "aaaa0004", "detail": #"say "CLAUDE_LANE\":\"other\"" please"#, "state": "working",
                               "respawnFlags": ["--prompt", #"{\"env\":{\"CLAUDE_LANE\":\"other\"}} not json"#]])
        try write("aaaa0005", ["daemonShort": "aaaa0005", "state": "working", "extra": ["env": ["CLAUDE_LANE": "nested"]]])
        try writeRaw("aaaa0006", #"{"daemonShort":"aaaa0006","state":"working","env":{"CLAUDE_LANE":"first"},"env":{"CLAUDE_LANE":"second"}}"#)
        try writeRaw("aaaa0007", #"{"daemonShort":"aaaa0007","state":"working""#)
        try writeRaw("aaaa0008", #"{"daemonShort":"aaaa0008","state":"working","pad":""# + String(repeating: "x", count: 2_200_000) + #""}"#)
        try write("aaaa0009", ["daemonShort": "aaaa0009", "state": "working", "env": ["CLAUDE_LANE": "top"],
                               "respawnFlags": ["--settings", settings("flag")]])
        try write("aaaa0010", ["daemonShort": "aaaa0010", "state": "working",
                               "respawnFlags": ["--settings", #"{"env":{"CLAUDE_LANE":"a"},"env":{"CLAUDE_LANE":"b"}}"#]])
        try write("aaaa0011", ["daemonShort": "aaaa0011", "state": "working", "detail": "(idle — send a prompt to start)",
                               "firstTerminalAt": "2026-11-27T04:00:00.000Z", "respawnFlags": ["--settings", settings("empty")]])
        try write("aaaa0012", ["daemonShort": "aaaa0012", "state": "working", "sessionId": "not an id!", "resumeSessionId": "bbbb0012-0000-4000-8000-000000000001",
                               "respawnFlags": ["--settings", settings("bad name!")]])
    }

    func testTheHostsParserAgreesWithTheLocalReaderAndNeverTakesALaneFromText() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/osascript") else { throw XCTSkip("no osascript") }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("hard-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let jobs = home.appendingPathComponent(".claude/jobs", isDirectory: true)
        try FileManager.default.createDirectory(at: jobs, withIntermediateDirectories: true)
        try fixtures(in: jobs)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", SessionLedger.listingCommand]
        process.environment = ["HOME": home.path, "XDG_STATE_HOME": home.appendingPathComponent("state").path, "PATH": "/usr/bin:/bin"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let remote = SessionLedger.parse(listing: String(decoding: data, as: UTF8.self).components(separatedBy: "\n"))
        let local = SessionLedger.read(SessionLedgerSource(folderPatterns: [], jobsFolder: jobs))

        for short in (1...12).map({ String(format: "aaaa%04d", $0) }) {
            let a = local.jobs[short], b = remote.jobs[short]
            XCTAssertEqual(a?.lane, b?.lane, "\(short): the lane is the same on both sides")
            XCTAssertEqual(a?.hasHistory, b?.hasHistory, short)
            XCTAssertEqual(a?.isWorking, b?.isWorking, short)
            XCTAssertEqual(a?.isWaiting, b?.isWaiting, short)
            XCTAssertEqual(a?.sessionID, b?.sessionID, short)
            XCTAssertEqual(a?.resumeID, b?.resumeID, short)
            XCTAssertEqual(a == nil, b == nil, "\(short): the same records are used")
        }
        XCTAssertEqual(remote.jobs["aaaa0001"]?.lane, "real")
        XCTAssertEqual(remote.jobs["aaaa0002"]?.lane, "real-two", "text in a name, detail or prompt claims nothing, the real setting does")
        XCTAssertNotNil(remote.jobs["aaaa0003"]); XCTAssertNil(remote.jobs["aaaa0003"]?.lane, "text alone claims no lane")
        XCTAssertNotNil(remote.jobs["aaaa0004"]); XCTAssertNil(remote.jobs["aaaa0004"]?.lane, "escaped quotes and JSON inside a string claim no lane")
        XCTAssertNil(remote.jobs["aaaa0005"]?.lane, "a nested env is not the setting")
        XCTAssertNil(remote.jobs["aaaa0006"], "a record naming a key twice is ambiguous and unused")
        XCTAssertNil(remote.jobs["aaaa0007"], "a malformed record is unused")
        XCTAssertNil(remote.jobs["aaaa0008"], "a record past the size cap is unused")
        XCTAssertEqual(remote.jobs["aaaa0009"]?.lane, "top")
        XCTAssertNil(remote.jobs["aaaa0010"]?.lane, "a settings string with a repeated key gives no lane")
        XCTAssertEqual(remote.jobs["aaaa0011"]?.hasHistory, false, "an unprompted session has no history whatever else it says")
        XCTAssertNil(remote.jobs["aaaa0012"]?.sessionID)
        XCTAssertNil(remote.jobs["aaaa0012"]?.lane, "a lane name with other characters is dropped")
    }

    // MARK: Bindings not yet known

    private let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"),
                                           .init(name: "laptop", role: .client, platform: "mac")], selfName: "laptop")
    private let short = "aaaa1111"

    private func record() -> LaneStatus {
        LaneStatus(agent: "claude", state: .running, lane: "Area", directory: "/w/area", sessionID: short + "-0000-4000-8000-000000000001",
                   message: ClaudeAgentsList.backgroundMessage, event: ClaudeAgentsList.event, updatedAt: Date(), agentID: short)
    }

    private func store(bindingsCommand: String?) -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil)
        config.hostSessions = HostSessionsConfiguration(claude: "/usr/bin/true", tmux: "/usr/bin/true", bindingsCommand: bindingsCommand,
                                                        ssh: "/usr/bin/true", hosts: hosts)
        config.sessionLedger = nil
        let backend = CommandLaneBackend.tmuxLane(id: "cmd.claude", displayName: "Claude", command: "claude-remote", statusAgent: "claude",
                                                  tmuxSessions: TmuxLaneSessions(sessionName: { @Sendable _ in "area" }))
        let store = AgentLaneStore(configuration: config, backends: [backend], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-harden-\(UUID().uuidString)")!)
        store.add(AgentLane(id: "area", title: "Area", directory: URL(fileURLWithPath: "/w/area"), backendID: "cmd.claude", isClosable: true),
                  open: false)
        return store
    }

    private func listing(bindingsKnown: Bool) -> HostSessionListing {
        var listing = HostSessionListing(claude: [record()], bindings: [:], bindingsKnown: bindingsKnown)
        listing.ledger = SessionLedger.parse(listing: ["N\tarea\t\(short)"])
        return listing
    }

    func testALedgerChoosesNoOwnerUntilTheHostsBindingsAreKnown() throws {
        let store = store(bindingsCommand: "/usr/bin/true")
        store.received(listing(bindingsKnown: false), from: "hub-mac", hosts: hosts)
        XCTAssertNil(store.ownedSession(for: store.lanes[0]), "unknown bindings: a live ledger entry is only a guess")
        XCTAssertNil(store.boundSessionLaunch(for: try XCTUnwrap(store.sessions["area"])), "so nothing attaches")

        store.received(listing(bindingsKnown: true), from: "hub-mac", hosts: hosts)
        XCTAssertEqual(store.ownedSession(for: store.lanes[0]), .init(host: "hub-mac", agentID: short), "known and unbound: the ledger may choose")
        XCTAssertNotNil(store.boundSessionLaunch(for: try XCTUnwrap(store.sessions["area"])))

        store.received(nil, from: "hub-mac")
        XCTAssertEqual(store.ownedSession(for: store.lanes[0]), .init(host: "hub-mac", agentID: short), "unreachable: the last good grouping stands")
        XCTAssertEqual(store.staleLedgerHosts, ["hub-mac"], "and is marked stale")

        store.received(listing(bindingsKnown: true), from: "hub-mac", hosts: hosts)
        XCTAssertTrue(store.staleLedgerHosts.isEmpty, "recovery clears it")
        XCTAssertEqual(store.ownedSession(for: store.lanes[0])?.agentID, short)
    }

    func testAHostThatWasKnownThenUnreachableChoosesNoNewOwner() throws {
        let store = store(bindingsCommand: "/usr/bin/true")
        store.received(HostSessionListing(claude: [], bindings: [:], bindingsKnown: true), from: "hub-mac", hosts: hosts)
        store.received(nil, from: "hub-mac")
        XCTAssertNil(store.ownedSession(for: store.lanes[0]))
        store.received(listing(bindingsKnown: false), from: "hub-mac", hosts: hosts)
        XCTAssertNil(store.ownedSession(for: store.lanes[0]), "bindings last known and now failing: still no owner chosen")
    }

    func testAHostWithNoBindingsCommandIsNotHeldBack() throws {
        let store = store(bindingsCommand: nil)
        store.received(listing(bindingsKnown: false), from: "hub-mac", hosts: hosts)
        XCTAssertEqual(store.ownedSession(for: store.lanes[0])?.agentID, short)
    }

    func testAnEmptySessionListNeverMakesAGroupingGo() throws {
        let store = store(bindingsCommand: nil)
        store.received(listing(bindingsKnown: true), from: "hub-mac", hosts: hosts)
        var empty = HostSessionListing(claude: [], bindings: [:], bindingsKnown: true)
        empty.ledger = SessionLedger.parse(listing: ["N\tarea\t\(short)"])
        store.received(empty, from: "hub-mac", hosts: hosts)
        XCTAssertEqual(store.ownedSession(for: store.lanes[0])?.agentID, short, "a list that came back empty may have failed")
    }

    func testALocalReadThatFindsNothingNeverReplacesALedgerThatHadSomething() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hard-ledger-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("area-lanes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "\(short)\n".write(to: folder.appendingPathComponent("area"), atomically: true, encoding: .utf8)
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil)
        config.sessionLedger = SessionLedgerSource(folderPatterns: [folder.path], jobsFolder: nil)
        let store = AgentLaneStore(configuration: config, backends: [], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-harden-\(UUID().uuidString)")!)
        func sweep() async {
            for _ in 0..<300 where store.sweepingSessions { try? await Task.sleep(for: .milliseconds(10)) }
            let before = store.lastDiscoveryFinishedAt
            store.sweepForDetachedSessions()
            for _ in 0..<300 where store.sweepingSessions || store.lastDiscoveryFinishedAt == before { try? await Task.sleep(for: .milliseconds(10)) }
        }
        await sweep()
        XCTAssertEqual(store.ledger.byName, ["area": short])
        try FileManager.default.removeItem(at: folder)
        await sweep()
        XCTAssertEqual(store.ledger.byName, ["area": short], "an unreadable ledger is not an empty one")
    }
}
