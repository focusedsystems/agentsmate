import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A row whose saved bindings name one Claude session while its own terminal runs another: the person started or
/// resumed another one there. The row follows the one in its terminal. It read nothing at all before, so a `/rename`
/// typed in that terminal never reached the row. Stand-ins only: nothing runs.
@MainActor
final class RowFollowsItsTerminalTests: XCTestCase {
    private var folder: URL!
    private var directory: LaneStatusDirectory!
    private let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub)], selfName: "hub-mac")
    private let saved = "aaaa1111", other = "bbbb2222"

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("own-terminal-\(UUID().uuidString)", isDirectory: true)
        directory = LaneStatusDirectory(url: folder.appendingPathComponent("lanes", isDirectory: true))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder!
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    }

    private func full(_ short: String) -> String { short + "-0000-4000-8000-000000000001" }

    /// A conversation file whose last title is `title`, as `/rename` leaves it.
    private func transcript(_ short: String, title: String) throws -> String {
        let url = folder.appendingPathComponent(full(short) + ".jsonl")
        let line = #"{"type":"custom-title","customTitle":"\#(title)","sessionId":"\#(full(short))"}"# + "\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(line.utf8))
            try handle.close()
        } else {
            try Data(line.utf8).write(to: url)
        }
        return url.path
    }

    private func makeStore(rows: [String] = ["row"]) -> AgentLaneStore {
        let config = AgentLaneStore.Configuration(
            termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false, sharedLanes: nil,
            hostSessions: HostSessionsConfiguration(bindingsCommand: "/usr/bin/true", ssh: "/usr/bin/false", hosts: hosts),
            liveSnapshotFile: nil, displayedExportFile: nil, sessionOwnerFile: nil)
        let direct = CommandLaneBackend(id: "direct", displayName: "Claude", command: "true", statusAgent: "claude")
        let store = AgentLaneStore(configuration: config, backends: [direct], statusFeed: LaneStatusFeed(directory: directory),
                                   defaults: UserDefaults(suiteName: "agentsmate-own-terminal-\(UUID().uuidString)")!)
        store.sessionStartProbeForTests = { _, _ in }
        store.sync(lanes: rows.map {
            AgentLane(id: $0, title: "Wiki pages", directory: URL(fileURLWithPath: "/w/area/repo"), backendID: "direct", isClosable: false)
        })
        return store
    }

    private func hook(_ short: String, lane: String = "row", event: String = "SessionStart", state: LaneState = .done,
                      at: Date = Date(), title: String) throws -> LaneStatus {
        LaneStatus(agent: "claude", state: state, lane: lane, directory: "/w/area", sessionID: full(short), event: event,
                   updatedAt: at, transcriptPath: try transcript(short, title: title))
    }

    private func background(_ short: String) -> LaneStatus {
        LaneStatus(agent: "claude", state: .done, lane: "Background", directory: "/w/area", sessionID: full(short),
                   message: ClaudeAgentsList.backgroundMessage, event: ClaudeAgentsList.event, agentID: short, workerRunning: true)
    }

    /// The feed as read now, with the row bound to the saved session.
    private func read(_ store: AgentLaneStore) async {
        store.statusFeed?.reload()
        for _ in 0..<300 where store.statusFeed?.records.isEmpty != false { try? await Task.sleep(for: .milliseconds(10)) }
        store.received(HostSessionListing(bindings: ["row": saved]), from: "hub-mac", hosts: hosts)
    }

    /// Two reads of the conversation files: a title is taken once it was read twice.
    private func readTitles(_ store: AgentLaneStore) async {
        for _ in 0..<2 {
            store.refreshTranscripts()
            await store.finishBackgroundWork()
        }
    }

    func testARenameInTheTerminalReachesARowBoundToAnotherSession() async throws {
        let store = makeStore()
        store.open("row", origin: .person, intent: .resume)
        let session = try XCTUnwrap(store.sessions["row"])
        XCTAssertTrue(session.isAttached)
        // The person resumed another session in this terminal, in another folder than the row's.
        try directory.write(try hook(other, title: "Before"))
        await read(store)
        XCTAssertEqual(store.ownedSession(for: session.lane)?.agentID, saved, "the binding still names the old session")
        XCTAssertEqual(session.record?.sessionID, full(other), "the row reads the session in its terminal")
        await readTitles(store)
        XCTAssertEqual(session.title, "Before")

        _ = try transcript(other, title: "Tool to tool")
        await readTitles(store)
        XCTAssertEqual(session.title, "Tool to tool", "a /rename typed there is the row's name")
        XCTAssertFalse(session.titleSync.hasPending, "and nothing is sent back")
    }

    func testAnEarlierTerminalsRecordSaysNothing() async throws {
        let store = makeStore()
        try directory.write(try hook(other, at: Date().addingTimeInterval(-600), title: "Old"))
        store.open("row", origin: .person, intent: .resume)
        await read(store)
        await readTitles(store)
        let session = try XCTUnwrap(store.sessions["row"])
        XCTAssertNil(store.ownTerminalSession(of: session, in: store.statusFeed?.records ?? []))
        XCTAssertEqual(session.title, "Wiki pages")
    }

    func testOnlyARunningConversationOfThisRowsTerminalCounts() async throws {
        let store = makeStore()
        let session = try XCTUnwrap(store.sessions["row"])
        let live = try hook(other, title: "Live")
        XCTAssertNil(store.ownTerminalSession(of: session, in: [live]), "no terminal is running")
        store.open("row", origin: .person, intent: .resume)
        let now = Date()
        func at(_ record: LaneStatus) -> LaneStatus { var record = record; record.updatedAt = now; return record }
        XCTAssertEqual(store.ownTerminalSession(of: session, in: [at(live)]), full(other))
        XCTAssertNil(store.ownTerminalSession(of: session, in: [at(try hook(other, lane: "another-row", title: "Live"))]))
        XCTAssertNil(store.ownTerminalSession(of: session, in: [at(try hook(other, event: "SessionEnd", state: .ended, title: "Live"))]),
                     "it ended: the row shows its saved session again")
        XCTAssertNil(store.ownTerminalSession(of: session, in: [at(live), background(other)]),
                     "a background session that inherited the row's id has a row and bindings of its own")
        session.attachedClaudeID = other
        XCTAssertNil(store.ownTerminalSession(of: session, in: [at(live)]), "an attached session is known by its exact id")
    }
}
