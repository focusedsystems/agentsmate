import XCTest
import AgentsMateStatus
@testable import AgentsMate

@MainActor
final class OpenSessionByIDTests: XCTestCase {
    private let full = "3f2a9c1e-7b4d-4e8a-9c2f-1a2b3c4d5e6f"

    private func list(_ dir: URL) throws -> URL {
        let url = dir.appendingPathComponent("claude-agents.json")
        let json = """
        [{"id":"ab12cd34","sessionId":"\(full)","name":"docs","cwd":"/tmp","kind":"background","state":"idle"}]
        """
        try Data(json.utf8).write(to: url)
        return url
    }

    private func transcript(for id: String, in folder: String?) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("projects-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("-p")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cwd = folder.map { "{\"cwd\":\"\($0)\"}\n" } ?? "{}\n"
        try cwd.write(to: dir.appendingPathComponent(id + ".jsonl"), atomically: true, encoding: .utf8)
        return root
    }

    private func store(cache: URL) -> AgentLaneStore {
        var backend = ClaudeBackgroundLaneBackend(id: "claude-bg", displayName: "Claude (Background)")
        backend.agentsListCache = cache
        backend.discoversSessions = false
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, notifies: false,
                                                  findsDetachedSessions: false, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "byid.\(UUID().uuidString)."
        return AgentLaneStore(configuration: config, backends: [backend], statusFeed: nil,
                              defaults: UserDefaults(suiteName: "agentsmate-byid-\(UUID().uuidString)")!)
    }

    func testTheIdIsTakenFromWhatWasPasted() {
        XCTAssertEqual(AgentLaneStore.sessionID(in: "ab12cd34"), "ab12cd34")
        XCTAssertEqual(AgentLaneStore.sessionID(in: "  claude attach ab12cd34\n"), "ab12cd34")
        XCTAssertEqual(AgentLaneStore.sessionID(in: "`\(full)`"), full)
        XCTAssertNil(AgentLaneStore.sessionID(in: ""))
        XCTAssertNil(AgentLaneStore.sessionID(in: "not/an id!"))
    }

    func testAPastedIdOpensALaneAttachedToThatSession() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = store(cache: try list(dir))
        guard case .opened(let id) = store.openSession(id: "claude attach ab12cd34", in: "Work") else {
            return XCTFail("the session should open")
        }
        let lane = try XCTUnwrap(store.lanes.first { $0.id == id })
        XCTAssertEqual(lane.agentSessionID, "ab12cd34")
        XCTAssertEqual(lane.agentConversationID, full)
        XCTAssertEqual(lane.title, "docs")
        XCTAssertEqual(lane.section, "Work")
        XCTAssertTrue(lane.isClosable)
        // The same session again, by its full id: the row it is already in.
        XCTAssertEqual(store.openSession(id: full, in: nil), .opened(id))
        XCTAssertEqual(store.lanes.count, 1)
        store.detachAll()
    }

    func testAnIdOnlyTheHubRunsOpensALaneAttachedThere() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = store(cache: try list(dir))
        let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"),
                                       .init(name: "laptop", role: .client, platform: "mac")], selfName: "laptop")
        let record = LaneStatus(agent: "claude", state: .waitingForInput, lane: "Ledger Prep", directory: "/w/ledger",
                                sessionID: "d5d257ef-0000-4000-8000-000000000000", event: ClaudeAgentsList.event,
                                agentID: "d5d257ef")
        store.received(HostSessionListing(claude: [record]), from: "hub-mac", hosts: hosts)
        guard case .opened(let id) = store.openSession(id: "d5d257ef", in: nil) else {
            return XCTFail("a session the hub runs should open, though this Mac's own list does not have it")
        }
        let lane = try XCTUnwrap(store.lanes.first { $0.id == id })
        XCTAssertEqual(lane.agentSessionID, "d5d257ef")
        XCTAssertEqual(lane.host, "hub-mac", "it is attached on the hub, over ssh")
        store.detachAll()
    }

    func testAnIdNoSessionHasOpensNothing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = store(cache: try list(dir))
        XCTAssertEqual(store.openSession(id: "zz99", in: nil), .notFound("zz99"))
        XCTAssertEqual(store.openSession(id: "???", in: nil), .invalid)
        XCTAssertTrue(store.lanes.isEmpty)
    }

    func testAnEndedSessionIsResumedInItsFolder() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let work = dir.appendingPathComponent("Amazon")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let ended = "f0de2c3d-f9b1-4c17-a003-d050ab484282"
        let store = store(cache: try list(dir))
        store.claudeProjectsFolder = try transcript(for: ended, in: work.path)
        var launches: [TerminalLaunch?] = []
        store.sessionStartProbeForTests = { _, launch in launches.append(launch) }
        guard case .opened(let id) = store.openSession(id: ended, in: "Work") else { return XCTFail("the ended session should resume") }
        let lane = try XCTUnwrap(store.lanes.first { $0.id == id })
        XCTAssertEqual(lane.title, "Amazon")
        XCTAssertEqual(lane.section, "Work")
        XCTAssertEqual(lane.path, work.path)
        XCTAssertTrue(lane.startsNewSession)
        let launch = try XCTUnwrap(launches.compactMap { $0 }.first)
        XCTAssertTrue(launch.arguments.joined(separator: " ").contains("--resume"))
        XCTAssertTrue(launch.arguments.joined(separator: " ").contains(ended))
        store.detachAll()
    }

    func testAConversationWithNoTranscriptIsStillNotFound() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = store(cache: try list(dir))
        store.claudeProjectsFolder = try transcript(for: "11111111-2222-3333-4444-555555555555", in: "/tmp")
        let unknown = "f0de2c3d-f9b1-4c17-a003-d050ab484282"
        XCTAssertEqual(store.openSession(id: unknown, in: nil), .notFound(unknown))
        XCTAssertTrue(store.lanes.isEmpty)
    }

    func testARowWithNoSessionIDResumesItsConversationOrSaysWhy() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let work = dir.appendingPathComponent("Amazon")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let store = store(cache: try list(dir))
        var alerts: [String] = []
        store.presentStartFailure = { alerts.append($0) }
        var launches: [TerminalLaunch?] = []
        store.sessionStartProbeForTests = { _, launch in launches.append(launch) }
        var lane = AgentLane(id: "row", title: "Amazon", directory: work, backendID: "claude-bg", isClosable: true, section: nil)
        lane.agentConversationID = "f0de2c3d-f9b1-4c17-a003-d050ab484282"
        _ = store.add(lane, focus: false, open: false, origin: .person)
        store.resumeConversationOrReport("row")
        XCTAssertTrue(alerts.isEmpty, "\(alerts)")
        XCTAssertTrue(launches.compactMap { $0 }.contains { $0.arguments.joined(separator: " ").contains("--resume") })
        // A row with no conversation id says so rather than doing nothing.
        let bare = AgentLane(id: "bare", title: "Bare", directory: work, backendID: "claude-bg", isClosable: true, section: nil)
        _ = store.add(bare, focus: false, open: false, origin: .person)
        store.resumeConversationOrReport("bare")
        XCTAssertEqual(alerts.count, 1)
        store.resumeConversationOrReport("missing")
        XCTAssertEqual(alerts.count, 2)
        store.detachAll()
    }
}
