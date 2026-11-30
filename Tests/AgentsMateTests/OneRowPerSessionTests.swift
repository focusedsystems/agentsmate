import XCTest
import AgentsMateStatus
@testable import AgentsMate

private final class Found: @unchecked Sendable {
    private let lock = NSLock()
    private var value: [DiscoveredSession] = []
    var list: [DiscoveredSession] {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

private struct FoundBackend: LaneBackend {
    var id = "claude-bg"
    var displayName = "Claude (background)"
    var box: Found
    var keepsRunningWhenDetached: Bool { true }
    var canStop: Bool { true }
    func launch(for lane: AgentLane, shell: String) -> TerminalLaunch {
        TerminalLaunch(executable: "/bin/sh", arguments: ["-c", "sleep 30"], directory: "/tmp")
    }
    func statusMatch(for lane: AgentLane) -> LaneStatusMatch { .none }
    func discoverSessions() async -> [DiscoveredSession] { box.list }
}

private struct StubSource: LaneStatusSource {
    var list: [LaneStatus]
    func records() async -> [LaneStatus] { list }
}

/// One row and one attach per session: who keeps a session two rows name, the
/// lane's primary among several sessions, and no title crossing between agents.
@MainActor
final class OneRowPerSessionTests: XCTestCase {
    private let folder = "/w/pebble"
    private var root: URL!
    private var ledger: URL { root.appendingPathComponent("pebble-lanes", isDirectory: true) }
    private var jobs: URL { root.appendingPathComponent("jobs", isDirectory: true) }
    private let emptyShort = "1111aaaa", olderShort = "2222bbbb", newerShort = "3333cccc"

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("one-row-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: jobs, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func full(_ short: String) -> String { short + "-0000-4000-8000-000000000001" }

    private func job(_ short: String, state: String, detail: String, prompted: Bool, updated: String, lane: String = "pebble") throws {
        let settings = String(data: try JSONSerialization.data(withJSONObject: ["env": ["CLAUDE_LANE": lane]]), encoding: .utf8)!
        var object: [String: Any] = ["daemonShort": short, "sessionId": full(short), "resumeSessionId": full(short),
                                     "state": state, "detail": detail, "updatedAt": updated, "cwd": folder,
                                     "respawnFlags": ["--settings", settings]]
        if prompted { object["firstTerminalAt"] = "2026-11-27T04:00:00.000Z" }
        let dir = jobs.appendingPathComponent(short)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: dir.appendingPathComponent("state.json"))
    }

    private func discovered(_ short: String, name: String) -> DiscoveredSession {
        DiscoveredSession(kind: ClaudeBackgroundLaneBackend.kind, name: name, directory: folder, sessionID: full(short), agentID: short)
    }

    private func makeStore(feed: LaneStatusFeed? = nil) -> (AgentLaneStore, Found) {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil)
        config.sessionLedger = SessionLedgerSource(folderPatterns: [ledger.path], jobsFolder: jobs)
        let wrapper = CommandLaneBackend.tmuxLane(id: "pebble.claude", displayName: "Pebble", command: "wrapper", statusAgent: "claude",
                                                  tmuxSessions: TmuxLaneSessions(sessionName: { @Sendable _ in "pebble" }))
        let box = Found()
        let store = AgentLaneStore(configuration: config, backends: [wrapper, FoundBackend(box: box)], statusFeed: feed,
                                   defaults: UserDefaults(suiteName: "agentsmate-onerow-\(UUID().uuidString)")!)
        return (store, box)
    }

    private func sweep(_ store: AgentLaneStore) async {
        for _ in 0..<300 where store.sweepingSessions { try? await Task.sleep(for: .milliseconds(10)) }
        let before = store.lastDiscoveryFinishedAt
        store.sweepForDetachedSessions()
        for _ in 0..<300 where store.sweepingSessions || store.lastDiscoveryFinishedAt == before {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func foundShorts(_ store: AgentLaneStore) -> [String] {
        store.lanes.filter { store.isDetached($0.id) }.compactMap { DetachedSessions.ownAgentID(ofLaneID: $0.id) }.sorted()
    }

    // MARK: Primary among a lane's sessions

    private func threeSessions() throws {
        try job(emptyShort, state: "working", detail: "(idle — send a prompt to start)", prompted: false, updated: "2026-11-28T19:30:00.000Z")
        try job(olderShort, state: "blocked", detail: "Keep the cap, or raise it?", prompted: true, updated: "2026-11-28T18:00:00.000Z")
        try job(newerShort, state: "blocked", detail: "8 items open", prompted: true, updated: "2026-11-28T19:00:00.000Z")
        // The wrapper's ledger names the empty session, as a restart under a new id leaves it.
        try Data((emptyShort + "\n").utf8).write(to: ledger.appendingPathComponent("pebble"))
    }

    func testAnEmptySessionNeverOutranksOneWithHistoryAndNothingIsLost() async throws {
        try threeSessions()
        let (store, box) = makeStore()
        store.add(AgentLane(id: "pebble", title: "Pebble", directory: URL(fileURLWithPath: folder), backendID: "pebble.claude", isClosable: true),
                  open: false)
        box.list = [discovered(emptyShort, name: "Pebble"), discovered(olderShort, name: "Pebble · Clearing"),
                    discovered(newerShort, name: "Personal - Pebble")]
        let ledgerBefore = try Data(contentsOf: ledger.appendingPathComponent("pebble"))
        await sweep(store)

        XCTAssertEqual(store.ownedSession(for: store.lanes[0])?.agentID, newerShort,
                       "of the sessions with history, the latest one waiting on a question is the lane's")
        XCTAssertEqual(foundShorts(store).sorted(), [emptyShort, olderShort], "the others stay, each its own session")
        XCTAssertEqual(store.laneSiblings["pebble"]?.map(\.agentID), [emptyShort, olderShort])
        XCTAssertEqual(try Data(contentsOf: ledger.appendingPathComponent("pebble")), ledgerBefore, "choosing never rewrites the ledger")
        let shown = Set(store.groups.flatMap(\.lanes).map(\.id))
        XCTAssertEqual(store.siblingRows["pebble"]?.count, 2)
        XCTAssertTrue(store.siblingRows["pebble"]!.allSatisfy { !shown.contains($0) }, "the other sessions are collapsed out of the list")
        XCTAssertTrue(store.siblingRows["pebble"]!.allSatisfy { store.sessions[$0] != nil }, "and still reachable")
        XCTAssertTrue(store.menuState(for: try XCTUnwrap(store.sessions["pebble"])).hasOtherSessions)

        store.setSiblingsExpanded(true, for: "pebble")
        let expanded = Set(store.groups.flatMap(\.lanes).map(\.id))
        XCTAssertTrue(store.siblingRows["pebble"]!.allSatisfy(expanded.contains), "expanding lists them under the lane")
    }

    func testASessionWorkingAThenOutranksOneWaitingEvenIfOlder() throws {
        try job(emptyShort, state: "working", detail: "reading", prompted: true, updated: "2026-11-28T10:00:00.000Z")
        try job(newerShort, state: "blocked", detail: "a question", prompted: true, updated: "2026-11-28T19:00:00.000Z")
        let read = SessionLedger.read(SessionLedgerSource(folderPatterns: [], jobsFolder: jobs))
        XCTAssertEqual(read.primary(of: [newerShort, emptyShort]), emptyShort)
        try job(olderShort, state: "working", detail: "(idle — send a prompt to start)", prompted: false, updated: "2026-11-29T00:00:00.000Z")
        let again = SessionLedger.read(SessionLedgerSource(folderPatterns: [], jobsFolder: jobs))
        XCTAssertEqual(again.primary(of: [olderShort, newerShort, emptyShort]), emptyShort, "an unprompted session ranks last")
        XCTAssertEqual(again.primary(of: ["feedface", olderShort]), olderShort, "a session no job describes ranks last")
    }

    // MARK: One row per session

    func testTwoRowsNamingOneSessionKeepItInOneRow() throws {
        let claims: [SessionIdentity.Claim] = [
            .init(lane: "registry", owned: .init(host: nil, agentID: "aaaa1111"), source: .ledger, agent: "claude", isClosable: false),
            .init(lane: "saved", owned: .init(host: nil, agentID: "aaaa1111"), source: .ledger, agent: "claude", isClosable: true),
        ]
        XCTAssertEqual(Set(SessionIdentity.resolve(claims).keys), ["saved"], "the lane the person opened keeps it")
        XCTAssertEqual(Set(SessionIdentity.resolve(claims.reversed()).keys), ["saved"], "whatever the order")
        var own = claims
        own[0].source = .saved
        XCTAssertEqual(Set(SessionIdentity.resolve(own).keys), ["registry"], "a row whose own saved id is the session's wins")
        own[0].source = .merged
        own[1].source = .saved
        XCTAssertEqual(Set(SessionIdentity.resolve(own).keys), ["registry"], "a merge outranks everything")
        let codex = [SessionIdentity.Claim(lane: "codex", owned: .init(host: nil, agentID: "aaaa1111"), source: .merged, agent: "codex", isClosable: true)]
        XCTAssertTrue(SessionIdentity.resolve(codex).isEmpty, "a Codex row owns no Claude session")
        let apart = [SessionIdentity.Claim(lane: "a", owned: .init(host: nil, agentID: "aaaa1111"), source: .ledger, agent: "claude", isClosable: true),
                     SessionIdentity.Claim(lane: "b", owned: .init(host: "lane-mac", agentID: "aaaa1111"), source: .ledger, agent: "claude", isClosable: true)]
        XCTAssertEqual(Set(SessionIdentity.resolve(apart).keys), ["a", "b"], "the same id on another Mac is another session")
    }

    func testARowThatDoesNotOwnASessionNeverTakesItsStatusByFolder() async throws {
        try Data((newerShort + "\n").utf8).write(to: ledger.appendingPathComponent("pebble"))
        try job(newerShort, state: "working", detail: "busy", prompted: true, updated: "2026-11-28T19:00:00.000Z")
        let polled = LaneStatus(agent: "claude", state: .running, lane: "Pebble · Clearing", directory: folder, sessionID: full(newerShort),
                                message: ClaudeAgentsList.backgroundMessage, event: ClaudeAgentsList.event,
                                updatedAt: Date(), agentID: newerShort)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("status-\(UUID().uuidString)")
        let feed = LaneStatusFeed(directory: LaneStatusDirectory(url: dir), sources: [StubSource(list: [polled])])
        let (store, _) = makeStore(feed: feed)
        store.add(AgentLane(id: "pebble", title: "Pebble", directory: URL(fileURLWithPath: folder), backendID: "pebble.claude", isClosable: true),
                  open: false)
        store.add(AgentLane(id: "registry", title: "Registry", directory: URL(fileURLWithPath: folder), backendID: "pebble.claude",
                            isClosable: false, statusMatch: .directory(folder, agent: nil)), open: false)
        feed.start()
        await sweep(store)
        for _ in 0..<200 where store.sessions["pebble"]?.record == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.ownedSession(for: store.lanes[0])?.agentID, newerShort)
        XCTAssertNotNil(store.sessions["pebble"]?.record)
        XCTAssertNil(store.sessions["registry"]?.record, "the registry row did not claim it, so it shows no one else's session")
        XCTAssertNil(store.ownedSession(for: store.lanes[1]))
        store.detachAll()
    }

    // MARK: No titles across agents

    func testACodexRowNeverTakesAClaudeSessionsTitle() async throws {
        let polled = LaneStatus(agent: "claude", state: .running, lane: "Pebble · Faster", directory: folder, sessionID: full(newerShort),
                                message: ClaudeAgentsList.backgroundMessage, event: ClaudeAgentsList.event,
                                updatedAt: Date(), agentID: newerShort)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("status-\(UUID().uuidString)")
        let feed = LaneStatusFeed(directory: LaneStatusDirectory(url: dir), sources: [StubSource(list: [polled])])
        let (store, _) = makeStore(feed: feed)
        let codex = CommandLaneBackend.tmuxLane(id: "pebble.codex", displayName: "Codex", command: "codex-remote", statusAgent: nil,
                                                tmuxSessions: TmuxLaneSessions(sessionName: { @Sendable _ in "cx-pebble" }))
        store.register(codex)
        store.add(AgentLane(id: "codex-lane", title: "Pebble Codex", directory: URL(fileURLWithPath: folder), backendID: "pebble.codex",
                            isClosable: true, statusMatch: .directory(folder, agent: nil)), open: false)
        feed.start()
        try await Task.sleep(for: .milliseconds(600))
        let row = try XCTUnwrap(store.sessions["codex-lane"])
        XCTAssertNil(row.record, "a Claude record is not a Codex row's")
        XCTAssertNil(row.polledName)
        XCTAssertEqual(row.title, "Pebble Codex", "its own title stays")
        store.detachAll()
    }

    func testTheAgentOfABackendComesFromItsStatusAgentOrItsWrapper() {
        let codex = CommandLaneBackend(id: "a", displayName: "A", command: "codex-remote")
        let claude = CommandLaneBackend(id: "b", displayName: "B", command: "claude-remote")
        let plain = CommandLaneBackend(id: "c", displayName: "C", command: "wrapper")
        XCTAssertEqual(SessionIdentity.agentName(of: codex), "codex")
        XCTAssertEqual(SessionIdentity.agentName(of: claude), "claude")
        XCTAssertNil(SessionIdentity.agentName(of: plain))
        XCTAssertFalse(SessionIdentity.accepts(rowAgent: "codex", recordAgent: "claude"))
        XCTAssertTrue(SessionIdentity.accepts(rowAgent: nil, recordAgent: "claude"))
        XCTAssertTrue(SessionIdentity.accepts(rowAgent: "claude", recordAgent: "claude"))
    }
}
