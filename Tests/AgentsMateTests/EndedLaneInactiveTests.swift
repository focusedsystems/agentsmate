import SwiftUI
import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A row whose terminal ended and that waits for a Reattach is not active, whatever an agent reported before that. It is
/// active again only when the agent reports, for that row's exact session, after the terminal ended (or its own list
/// still shows the session). Nothing here runs tmux, a shell or an agent: a started terminal is a closure that records the
/// launch it was given, each store has a private preferences suite and status folder, and every name is made up. No test
/// builds a ClaudeBackgroundLaneBackend.
@MainActor
final class EndedLaneInactiveTests: XCTestCase {
    private var cleanup: [() -> Void] = []
    private var starts: [TerminalLaunch?] = []
    private var statusFolder: LaneStatusDirectory?
    private var statusFeed: LaneStatusFeed?

    override func tearDown() {
        cleanup.forEach { $0() }
        cleanup = []
        starts = []
        super.tearDown()
    }

    private let before = Date(timeIntervalSinceNow: -600)
    private let after = Date(timeIntervalSinceNow: 600)

    private func store(lanes: [AgentLane]) -> AgentLaneStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("endedlane-\(UUID().uuidString)")
        let folder = LaneStatusDirectory(url: dir)
        let feed = LaneStatusFeed(directory: folder)
        statusFolder = folder
        statusFeed = feed
        let suite = "agentsmate-endedlane-\(UUID().uuidString)"
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, notifies: false,
                                                  findsDetachedSessions: false, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "endedlane.\(UUID().uuidString)."
        let codex = CommandLaneBackend.tmuxLane(id: "cx", displayName: "Cx", command: "codex-wrapper", statusAgent: "codex")
        let claude = CommandLaneBackend.tmuxLane(id: "cl", displayName: "Cl", command: "claude-wrapper", statusAgent: "claude")
        let plain = CommandLaneBackend(id: "plain", displayName: "Plain", command: "claude", statusAgent: "claude")
        let store = AgentLaneStore(configuration: config, backends: [codex, claude, plain], statusFeed: feed,
                                   defaults: UserDefaults(suiteName: suite)!)
        store.sync(lanes: lanes)
        for session in store.sessions.values {
            session.startProbeForTests = { [unowned self] launch in self.starts.append(launch) }
            session.markStartedForTests()
        }
        cleanup.append {
            store.detachAll()
            UserDefaults().removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        return store
    }

    private func lane(_ id: String, backend: String, match: LaneStatusMatch?) -> AgentLane {
        AgentLane(id: id, title: "Lane \(id)", directory: URL(fileURLWithPath: "/w/\(id)"), backendID: backend,
                  isClosable: true, statusMatch: match)
    }

    private func record(_ agent: String, _ state: LaneState, lane: String, at date: Date, event: String = "agent-turn-complete") -> LaneStatus {
        LaneStatus(agent: agent, state: state, lane: lane, directory: "/w/a", sessionID: "sess-\(lane)", event: event, updatedAt: date)
    }

    private func endTerminal(_ session: AgentLaneSession) {
        session.processEnded(ofView: ObjectIdentifier(session.view))
    }

    private func admitsActive(_ session: AgentLaneSession) -> Bool {
        LaneStatusFilter.active.admits(AgentLaneSidebar<EmptyView>.filterState(session))
    }

    // MARK: A Codex tmux row

    func testACodexRowWhoseTerminalEndedIsInactiveWhateverItLastReported() {
        for state in [LaneState.running, .done, .waitingForInput] {
            let s = store(lanes: [lane("a", backend: "cx", match: .lane("cx-alpha"))])
            let session = s.sessions["a"]!
            session.update(record: record("codex", state, lane: "cx-alpha", at: before))
            XCTAssertTrue(session.isActive, "attached and reporting \(state)")
            endTerminal(session)
            XCTAssertTrue(session.terminalEnded)
            XCTAssertFalse(session.isActive, "an older \(state) record does not keep the row active")
            XCTAssertFalse(admitsActive(session), "out of the Active filter")
            XCTAssertEqual(session.status, .detached, "its dot goes dark")
            XCTAssertTrue(starts.isEmpty, "nothing starts by itself")
        }
    }

    func testAPresenceListingDoesNotKeepAnEndedRowActive() {
        let s = store(lanes: [lane("a", backend: "cx", match: .lane("cx-alpha"))])
        let session = s.sessions["a"]!
        endTerminal(session)
        s.apply(presence: [LanePresence(name: "cx-alpha", directory: "/w/a", attachedClients: 0, hasAgent: true)])
        XCTAssertTrue(session.isPresent)
        XCTAssertFalse(session.isActive)
        XCTAssertFalse(admitsActive(session))
    }

    func testANewRecordForTheSameExactSessionMakesItActiveAgain() {
        let s = store(lanes: [lane("a", backend: "cx", match: .lane("cx-alpha"))])
        let session = s.sessions["a"]!
        session.update(record: record("codex", .done, lane: "cx-alpha", at: before))
        endTerminal(session)
        XCTAssertFalse(session.isActive)
        session.update(record: record("codex", .running, lane: "cx-alpha", at: after), polled: nil, remote: nil, exact: true)
        session.update(attachPending: true)  // launch is attaching its running session
        XCTAssertTrue(session.isActive)
        XCTAssertTrue(admitsActive(session))
        XCTAssertEqual(session.status, .running)
        XCTAssertTrue(starts.isEmpty)
    }

    func testASessionThatWaitsForThePersonShowsUnderOpenWithNothingAttached() {
        for state in [LaneState.waitingForInput, .permissionRequested] {
            let s = store(lanes: [lane("a", backend: "cx", match: .lane("cx-alpha"))])
            let session = s.sessions["a"]!
            endTerminal(session)
            session.update(record: record("codex", state, lane: "cx-alpha", at: after), polled: nil, remote: nil, exact: true)
            XCTAssertFalse(session.isActive, "nothing is attached or being attached")
            XCTAssertTrue(admitsActive(session), "a session asking \(state) is listed under Open")
            XCTAssertTrue(starts.isEmpty, "and nothing starts by itself")
        }
    }

    func testASessionThatOnlyRunsWithNothingAttachedStaysOutOfOpen() {
        let s = store(lanes: [lane("a", backend: "cx", match: .lane("cx-alpha"))])
        let session = s.sessions["a"]!
        endTerminal(session)
        session.update(record: record("codex", .running, lane: "cx-alpha", at: after), polled: nil, remote: nil, exact: true)
        XCTAssertFalse(session.isActive)
        XCTAssertFalse(admitsActive(session))
    }

    func testAnEndRecordAfterwardsKeepsItInactive() {
        let s = store(lanes: [lane("a", backend: "cx", match: .lane("cx-alpha"))])
        let session = s.sessions["a"]!
        endTerminal(session)
        session.update(record: record("codex", .ended, lane: "cx-alpha", at: after, event: "SessionEnd"))
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(session.status, .detached)
    }

    func testARecordForAnotherSessionInTheSameFolderLeavesItInactive() async throws {
        let s = store(lanes: [lane("a", backend: "cx", match: .lane("cx-alpha"))])
        let session = s.sessions["a"]!
        endTerminal(session)
        try await publish(record("codex", .running, lane: "cx-other", at: after))
        XCTAssertNil(session.record, "another session's record is not this row's")
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(session.status, .detached)
        try await publish(record("codex", .running, lane: "cx-alpha", at: after))
        XCTAssertEqual(session.record?.lane, "cx-alpha")
        session.update(attachPending: true)  // launch is attaching its running session
        XCTAssertTrue(session.isActive, "the same exact session reporting afterwards")
        XCTAssertTrue(starts.isEmpty)
    }

    private func publish(_ status: LaneStatus) async throws {
        try statusFolder!.write(status)
        statusFeed!.reload()
        for _ in 0..<200 where !statusFeed!.records.contains(where: { $0.lane == status.lane }) { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
    }

    func testAFolderOnlyMatchNeverRevivesAnEndedRow() {
        let s = store(lanes: [lane("b", backend: "cx", match: .directory("/w/b", agent: "codex"))])
        let session = s.sessions["b"]!
        endTerminal(session)
        session.update(record: record("codex", .running, lane: "cx-someone-else", at: after), polled: nil, remote: nil, exact: false)
        XCTAssertFalse(session.isActive, "a record found by folder may be another session's")
        XCTAssertFalse(admitsActive(session))
        XCTAssertFalse(LaneStatusMatch.directory("/w/b", agent: "codex").isExact)
        XCTAssertTrue(LaneStatusMatch.lane("x").isExact)
        XCTAssertTrue(LaneStatusMatch.session("x").isExact)
        XCTAssertFalse(LaneStatusMatch.firstOf([.session("x"), .directory("/w", agent: nil)]).isExact)
    }

    func testARowWhoseTerminalRunsIsUnchanged() {
        let s = store(lanes: [lane("a", backend: "cx", match: .lane("cx-alpha"))])
        let session = s.sessions["a"]!
        session.update(record: record("codex", .done, lane: "cx-alpha", at: before))
        session.update(attachPending: true)  // launch is attaching its running session
        XCTAssertTrue(session.isActive)
        XCTAssertEqual(session.status, .done)
        XCTAssertTrue(admitsActive(session))
    }

    // MARK: Claude and a local row follow the same rules

    func testAClaudeTmuxRowFollowsTheSameRules() {
        let s = store(lanes: [lane("c", backend: "cl", match: .lane("cl-alpha"))])
        let session = s.sessions["c"]!
        session.update(record: record("claude", .running, lane: "cl-alpha", at: before, event: "UserPromptSubmit"))
        endTerminal(session)
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(session.status, .detached)
        session.update(record: record("claude", .done, lane: "cl-alpha", at: after, event: "Stop"))
        session.update(attachPending: true)  // launch is attaching its running session
        XCTAssertTrue(session.isActive)
        XCTAssertEqual(session.status, .done)
    }

    func testAClaudeListedByItsOwnListStaysActive() {
        let s = store(lanes: [lane("c", backend: "cl", match: .session("sess-cl-alpha"))])
        let session = s.sessions["c"]!
        endTerminal(session)
        let listed = record("claude", .done, lane: "cl-alpha", at: before, event: ClaudeAgentsList.event)
        session.update(record: listed, polled: listed, remote: nil, exact: true)
        session.update(attachPending: true)  // launch is attaching its running session
        XCTAssertTrue(session.isActive, "the agent's own list still shows the session")
        XCTAssertEqual(session.status, .idle)
    }

    func testALocalRowFollowsTheSameRules() {
        let s = store(lanes: [lane("p", backend: "plain", match: .lane("pl-alpha"))])
        let session = s.sessions["p"]!
        session.update(record: record("claude", .running, lane: "pl-alpha", at: before, event: "UserPromptSubmit"))
        endTerminal(session)
        XCTAssertFalse(session.isActive)
        XCTAssertFalse(admitsActive(session))
        XCTAssertEqual(session.status, .detached)
        session.update(record: record("claude", .waitingForInput, lane: "pl-alpha", at: after, event: "Notification"))
        session.update(attachPending: true)  // launch is attaching its running session
        XCTAssertTrue(session.isActive)
        XCTAssertEqual(session.status, .waitingForInput)
    }

    // MARK: The bar says only what is known

    private func bar(_ session: AgentLaneSession) -> String { LaneTerminalPane.endedBarText(for: session) }

    func testTheBarSaysTheTerminalEndedWhenNothingConfirmsTheSession() {
        let s = store(lanes: [lane("a", backend: "cx", match: .lane("cx-alpha"))])
        let session = s.sessions["a"]!
        session.update(record: record("codex", .done, lane: "cx-alpha", at: before))
        endTerminal(session)
        XCTAssertEqual(bar(session), "The terminal for Lane a ended. Reattach opens its session if it's still running.")
        XCTAssertFalse(bar(session).contains("keeps running"))
    }

    func testTheBarKeepsTodaysTextWhenTmuxOrTheAgentConfirmsTheSession() {
        let s = store(lanes: [lane("a", backend: "cx", match: .lane("cx-alpha")), lane("c", backend: "cl", match: .lane("cl-alpha"))])
        let present = s.sessions["a"]!
        endTerminal(present)
        s.apply(presence: [LanePresence(name: "cx-alpha", directory: "/w/a", attachedClients: 0, hasAgent: true)])
        XCTAssertTrue(present.isPresentByName)
        XCTAssertEqual(bar(present), "Detached from Lane a. The agent keeps running in its lane.")

        let reported = s.sessions["c"]!
        endTerminal(reported)
        reported.update(record: record("claude", .running, lane: "cl-alpha", at: after, event: "UserPromptSubmit"))
        XCTAssertEqual(bar(reported), "Detached from Lane c. The agent keeps running in its lane.")
    }

    func testTheBarSaysSoWhenTheExactSessionIsKnownToHaveEnded() {
        let s = store(lanes: [lane("c", backend: "cl", match: .lane("cl-alpha"))])
        let session = s.sessions["c"]!
        endTerminal(session)
        session.update(record: record("claude", .ended, lane: "cl-alpha", at: Date(), event: "SessionEnd"))
        XCTAssertEqual(bar(session), "The session for Lane c has ended. Reattach opens it again if it can.")
    }

    func testAFolderOnlyEndRecordIsNotTakenAsThisSessionsEnd() {
        let s = store(lanes: [lane("b", backend: "cx", match: .directory("/w/b", agent: "codex"))])
        let session = s.sessions["b"]!
        endTerminal(session)
        session.update(record: record("codex", .ended, lane: "cx-other", at: Date(), event: "SessionEnd"), polled: nil, remote: nil, exact: false)
        XCTAssertEqual(bar(session), "The terminal for Lane b ended. Reattach opens its session if it's still running.")
    }

    func testARowThatCannotKeepRunningKeepsItsOwnText() {
        let s = store(lanes: [lane("p", backend: "plain", match: nil)])
        let session = s.sessions["p"]!
        endTerminal(session)
        XCTAssertEqual(bar(session), "Lane p has ended.")
    }

    func testNothingStartsWhateverIsReported() {
        let s = store(lanes: [lane("a", backend: "cx", match: .lane("cx-alpha"))])
        let session = s.sessions["a"]!
        endTerminal(session)
        session.update(record: record("codex", .running, lane: "cx-alpha", at: after))
        s.apply(presence: [LanePresence(name: "cx-alpha", directory: "/w/a", attachedClients: 0, hasAgent: true)])
        XCTAssertTrue(starts.isEmpty)
        XCTAssertTrue(session.hasExited)
    }
}
