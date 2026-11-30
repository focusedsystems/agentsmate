import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A row that is opened, duplicated or named by the app queues and sends no rename; one the person then renames syncs.
/// Every row here runs a stub program; no real session is touched.
@MainActor
final class RenameOnNewRowsTests: XCTestCase {
    private var store: AgentLaneStore!
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("am-newrows-\(UUID().uuidString)/depot")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let backend = CommandLaneBackend.tmuxLane(id: "t", displayName: "T", command: StubWrapper.path, statusAgent: "claude", variantFlag: "-n",
                                                  tmuxSessions: TmuxLaneSessions(prefixes: ["t-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "t-")))
        let suite = "agentsmate-newrows-\(UUID().uuidString)"
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, chooseFolder: { [dir] _ in dir }, liveSnapshotFile: nil,
                                                  opensActiveOnly: false, displayedExportFile: nil, mainFolder: dir)
        config.variantOccupied = nil
        store = AgentLaneStore(configuration: config, backends: [backend], statusFeed: nil, defaults: UserDefaults(suiteName: suite)!)
        UserDefaults(suiteName: suite)!.set("t", forKey: store.keys.newLaneBackend)
        var next = 1_000_001
        store.variantNumberSource = { next += 1; return next }
        store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac")], selfName: "hub-mac"))
        store.liveSelfNameOverride = "hub-mac"
    }

    override func tearDown() { store.detachAll() }

    private func assertNothingQueued(_ session: AgentLaneSession, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(session.titleSync, LaneTitleSync(), "\(what): nothing queued, settled or waiting", file: file, line: line)
        XCTAssertNil(session.renameNotice, what, file: file, line: line)
    }

    private func assertTypedRenameSyncs(_ session: AgentLaneSession, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        store.rename(session.id, to: "Typed by a person")
        XCTAssertEqual(session.titleSync.pending, "Typed by a person", "\(what): a name someone types still goes to its session", file: file, line: line)
    }

    func testAnAutomaticOpenANewSessionAndTheMainFolderItemQueueNothingAndStillTakeATypedName() throws {
        let automatic = try XCTUnwrap(store.openNewLane(in: dir, backendID: "t", focus: false, origin: .system))
        assertNothingQueued(automatic, "automatic open")
        assertTypedRenameSyncs(automatic, "automatic open")
        let person = try XCTUnwrap(store.openNewLane(in: dir, backendID: "t", focus: false, origin: .person))
        assertNothingQueued(person, "new session")
        assertTypedRenameSyncs(person, "new session")
        let main = try XCTUnwrap(store.newSessionInMainFolder(focus: false, origin: .person))
        assertNothingQueued(main, "main folder item")
        assertTypedRenameSyncs(main, "main folder item")
    }

    func testADuplicateTakesNoRenameFromItsSourceAndTheSourceKeepsItsOwn() throws {
        let source = try XCTUnwrap(store.openNewLane(in: dir, backendID: "t", focus: false, origin: .system))
        store.rename(source.id, to: "Source name")
        XCTAssertEqual(source.titleSync.pending, "Source name")
        let copy = try XCTUnwrap(store.duplicate(source.id, focus: false, origin: .person))
        XCTAssertNotNil(copy.customTitle, "the app names the copy")
        XCTAssertNil(copy.titleSync.pending, "and the name it picks is not queued for any session")
        XCTAssertEqual(copy.titleSync, LaneTitleSync())
        XCTAssertEqual(source.titleSync.pending, "Source name", "the source's queue is its own")
        assertTypedRenameSyncs(copy, "duplicate")
    }

    func testOpeningARowAndLearningItsFirstIdQueueNothing() throws {
        let backend = ClaudeBackgroundLaneBackend()
        let bg = AgentLaneStore(configuration: .init(termProgram: "test", sessionFileDirectory: nil, summaryCacheFile: nil,
                                                     pullRequestLedgerFile: nil, pullRequestSeedFile: nil),
                                backends: [backend], statusFeed: nil, defaults: UserDefaults(suiteName: "firstid-\(UUID().uuidString)")!)
        var lane = AgentLane(id: "row", title: "Row", directory: dir, backendID: backend.id)
        lane.sessionName = "a-name"
        bg.sync(lanes: [lane])
        let session = try XCTUnwrap(bg.sessions["row"])
        let listed = LaneStatus(agent: "claude", state: .running, lane: "a-name", directory: dir.path, sessionID: "aaaa1111-0000-4000-8000-000000000001",
                                message: ClaudeAgentsList.backgroundMessage, event: ClaudeAgentsList.event, agentID: "aaaa1111")
        bg.recordBackgroundSessionIDs([listed])
        XCTAssertEqual(session.titleSync, LaneTitleSync(), "a row learning its first id queues nothing")
        bg.rename("row", to: "Typed")
        XCTAssertEqual(session.titleSync.pending, "Typed")
    }
}
