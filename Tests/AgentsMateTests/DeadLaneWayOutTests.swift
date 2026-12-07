import XCTest
import AgentsMateStatus
@testable import AgentsMate
@testable import AgentsMate

/// A lane whose terminal is still running but whose Claude has reported that its session ended, or Codex's lock screen in a
/// wording this app has not seen, must still offer a way out that only a click starts. Claude is judged only by what it
/// reports (a `SessionEnd` record from inside the row's own tmux session, or the background list no longer showing the
/// row's own session id), never by the terminal's text. Nothing here runs a shell, tmux or an agent: a started terminal is a
/// closure that records the launch it was given, and each store has a private preferences suite and status folder. All names
/// are made up.
private let tmuxName = "cl-alpha"
private let shortID = "7c4cc4bb"
private let fullID = "58a5ca90-0e55-4f6e-b49c-b599f3fb82b1"

@MainActor
final class DeadLaneWayOutTests: XCTestCase {
    private var cleanup: [() -> Void] = []
    private var starts: [TerminalLaunch?] = []

    override func tearDown() {
        cleanup.forEach { $0() }
        cleanup = []
        starts = []
        super.tearDown()
    }

    private let lock = [
        "  🔒 This conversation is open in another app",
        "  Close it there and press R to continue here.",
    ]

    // MARK: Codex: a lock screen in newer wording

    func testALockScreenWithANewFooterIsStillRecognised() {
        XCTAssertTrue(CodexLockScreen.isShowing(inRows: lock + ["  r retry   f fork   o open   ←/esc command center"]))
        XCTAssertTrue(CodexLockScreen.isShowing(inRows: lock + ["  press r to retry   ^c/q exit"]))
        XCTAssertTrue(CodexLockScreen.isShowing(inRows: lock + ["  r retry   f fork   d details   ^c/q exit   ^t transcript"]))
    }

    func testANewFooterDoesNotMakeAQuoteTheLockScreen() {
        let composer = ["› Ask Codex to do something", "  ? for shortcuts                       72% context left"]
        let footer = "  r retry   f fork   o open"
        XCTAssertFalse(CodexLockScreen.isShowing(inRows: lock + [footer] + composer))
        XCTAssertFalse(CodexLockScreen.isShowing(inRows: lock + composer))
        XCTAssertFalse(CodexLockScreen.isShowing(inRows: lock + ["  something unrelated and long enough to be more than a footer " + String(repeating: "x", count: 200)]))
        XCTAssertFalse(CodexLockScreen.isShowing(inRows: lock), "no key hint at all")
    }

    // MARK: Claude in a tmux wrapper

    private struct Rig {
        var store: AgentLaneStore
        var session: AgentLaneSession
        var directory: LaneStatusDirectory
        var feed: LaneStatusFeed
    }

    private func claudeTmuxBackend() -> CommandLaneBackend {
        .tmuxLane(id: "cl", displayName: "Cl", command: "claude-lane-wrapper", statusAgent: "claude",
                  tmuxSessions: TmuxLaneSessions(prefixes: ["cl-"], sessionName: { _ in tmuxName }, host: nil, tmux: "/opt/test/bin/tmux"))
    }

    private func rig(backend: any LaneBackend, lane: AgentLane) -> Rig {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("deadlane-\(UUID().uuidString)")
        let directory = LaneStatusDirectory(url: dir)
        let feed = LaneStatusFeed(directory: directory)
        let suite = "agentsmate-deadlane-\(UUID().uuidString)"
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, notifies: false,
                                                  findsDetachedSessions: false, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "deadlane.\(UUID().uuidString)."
        let store = AgentLaneStore(configuration: config, backends: [backend], statusFeed: feed,
                                   defaults: UserDefaults(suiteName: suite)!)
        store.sync(lanes: [lane])
        let session = store.sessions[lane.id]!
        session.startProbeForTests = { [unowned self] launch in self.starts.append(launch) }
        session.markStartedForTests()
        cleanup.append {
            store.detachAll()
            UserDefaults().removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        return Rig(store: store, session: session, directory: directory, feed: feed)
    }

    private func tmuxRig() -> Rig {
        rig(backend: claudeTmuxBackend(),
            lane: AgentLane(id: "a", title: "Alpha", directory: URL(fileURLWithPath: "/w/alpha"), backendID: "cl", isClosable: true))
    }

    private func report(_ rig: Rig, lane: String? = tmuxName, event: String = "SessionEnd", state: LaneState = .ended,
                        agent: String = "claude", directory: String = "/w/alpha") async throws {
        try rig.directory.write(LaneStatus(agent: agent, state: state, lane: lane, directory: directory, sessionID: fullID,
                                           event: event, updatedAt: Date()))
        rig.feed.reload()
        for _ in 0..<200 where rig.feed.records.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    }

    func testATmuxRowIsEndedOnlyByItsOwnSessionsEndRecord() async throws {
        let r = tmuxRig()
        XCTAssertNil(r.store.endedAgentWayOut(for: r.session), "no report, nothing offered")
        try await report(r)
        XCTAssertEqual(r.store.endedAgentWayOut(for: r.session), .stop)
        XCTAssertTrue(starts.isEmpty, "the report starts nothing")
    }

    func testAnotherSessionsOrAFolderOnlyOrALiveRecordDoesNotEndTheRow() async throws {
        let cases: [(String?, String, LaneState, String)] = [("cl-other", "SessionEnd", .ended, "claude"),
                                            (nil, "SessionEnd", .ended, "claude"),
                                            (tmuxName, "Stop", .done, "claude"),
                                            (tmuxName, "SessionEnd", .ended, "codex"),
                                            (tmuxName, ClaudeAgentsList.event, .ended, "claude")]
        for (lane, event, state, agent) in cases {
            let r = tmuxRig()
            try await report(r, lane: lane, event: event, state: state, agent: agent)
            XCTAssertNil(r.store.endedAgentWayOut(for: r.session), "\(String(describing: lane)) \(event) \(state) \(agent)")
        }
        let r = tmuxRig()
        try await report(r)
        r.session.processEnded(ofView: ObjectIdentifier(r.session.view))
        XCTAssertNil(r.store.endedAgentWayOut(for: r.session), "an ended terminal has the bar it always had")
    }

    func testAPlainCommandRowWithNoTmuxSessionIsNeverJudged() async throws {
        let plain = CommandLaneBackend(id: "cl", displayName: "Cl", command: "claude", statusAgent: "claude")
        let r = rig(backend: plain, lane: AgentLane(id: "a", title: "Alpha", directory: URL(fileURLWithPath: "/w/alpha"), backendID: "cl"))
        try await report(r)
        XCTAssertNil(r.store.endedAgentWayOut(for: r.session), "no session of its own to tie a record to")
    }

    func testTheTmuxWayOutIsStopAgentWhichOnlyAsksAndNothingStartsMeanwhile() async throws {
        let r = tmuxRig()
        try await report(r)
        XCTAssertTrue(r.store.isEnabled(.stop, for: r.session), "the row's menu and the Agent menu list the same command")
        XCTAssertTrue(LaneMenuPlan.commands(r.store.menuState(for: r.session)).contains(.stop))
        r.store.perform(.open, on: r.session, openWindow: nil)
        XCTAssertTrue(starts.isEmpty, "Open on a running terminal only shows it")
        r.store.perform(.stop, on: r.session, openWindow: nil)
        XCTAssertEqual(r.store.menus.pendingStop, .init(id: "a", title: "Alpha"), "it only asks; the person confirms")
        XCTAssertTrue(starts.isEmpty)
        XCTAssertTrue(AgentLaneStore.endedAgentText(.stop, title: "Alpha").contains("Stop Agent…"))
        XCTAssertTrue(AgentLaneStore.endedAgentText(.stop, title: "Alpha").contains("Reattach"))
    }

    // MARK: Claude background rows

    private func backgroundRig(listing: String?, id: String? = shortID, conversation: String? = fullID) throws -> Rig {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("deadlane-bg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var backend = ClaudeBackgroundLaneBackend(id: "bg")
        backend.agentsListCache = dir.appendingPathComponent("claude-agents.json")
        backend.startedIDDirectory = dir.appendingPathComponent("started")
        if let listing { try Data(listing.utf8).write(to: backend.agentsListCache) }
        var lane = AgentLane(id: "a", title: "Alpha", directory: URL(fileURLWithPath: "/w/alpha"), backendID: "bg", isClosable: true)
        lane.agentSessionID = id
        lane.agentConversationID = conversation
        let r = rig(backend: backend, lane: lane)
        cleanup.append { try? FileManager.default.removeItem(at: dir) }
        return r
    }

    private func entry(_ id: String) -> String {
        "[{\"id\":\"\(id)\",\"name\":\"alpha\",\"cwd\":\"/w/alpha\",\"kind\":\"background\",\"state\":\"done\"}]"
    }

    func testABackgroundRowIsEndedOnlyWhenTheListNoLongerShowsItsOwnId() throws {
        let gone = try backgroundRig(listing: entry("ffff0000"))
        XCTAssertEqual(gone.store.endedAgentWayOut(for: gone.session), .resume)
        let live = try backgroundRig(listing: entry(shortID))
        XCTAssertNil(live.store.endedAgentWayOut(for: live.session), "still listed")
        let unread = try backgroundRig(listing: nil)
        XCTAssertNil(unread.store.endedAgentWayOut(for: unread.session), "an unreadable list proves nothing")
        let unbound = try backgroundRig(listing: entry("ffff0000"), id: nil)
        XCTAssertNil(unbound.store.endedAgentWayOut(for: unbound.session), "no id of its own, so never found by name or folder")
        XCTAssertTrue(starts.isEmpty)
    }

    func testResumeIsTheRowsOwnCommandAndStartsOnlyOnTheClick() throws {
        let r = try backgroundRig(listing: entry("ffff0000"))
        XCTAssertTrue(r.store.canResumeBackground("a"))
        XCTAssertTrue(r.store.isEnabled(.resume, for: r.session))
        XCTAssertFalse(LaneMenuPlan.commands(r.store.menuState(for: r.session)).contains(.resume), "no menu lists it; the bar's button runs it")
        XCTAssertTrue(starts.isEmpty, "nothing starts until Resume is chosen")
        r.store.perform(.open, on: r.session, openWindow: nil)
        XCTAssertTrue(starts.isEmpty)
        r.store.perform(.resume, on: r.session, openWindow: nil)
        XCTAssertEqual(starts.count, 1)
        let line = (starts.first ?? nil)?.arguments.last ?? ""
        XCTAssertTrue(line.contains("--resume"))
        XCTAssertTrue(line.contains(fullID), "the row's own conversation")
        XCTAssertTrue(line.contains("--bg '--resume'"), "continued as a background session, never a new one")
        XCTAssertFalse(line.contains("claude stop"), "Resume does not stop anything")
    }

    // MARK: The guard

    func testTheEndedSessionGuardStillRefusesAnUnknownSessionAndStartsNothing() {
        let r = tmuxRig()
        r.session.processEnded(ofView: ObjectIdentifier(r.session.view))
        r.store.setEndedSession(.unconfirmed, on: r.session)
        r.store.reattach("a", origin: .system)
        XCTAssertTrue(starts.isEmpty)
        XCTAssertEqual(r.session.endedSession, .unconfirmed)
        r.store.reattach("a", origin: .person)
        XCTAssertTrue(starts.isEmpty, "the guard needs the exact session, not a new one")
        XCTAssertEqual(r.session.endedSession, .reattachRefused("Which session this terminal had is not known."))
        XCTAssertEqual(LaneTerminalPane.endedBarText(for: r.session),
                       "Which session this terminal had is not known. Nothing was started. Open a new session for this folder from the + menu.")
        r.store.perform(.open, on: r.session, openWindow: nil)
        XCTAssertTrue(starts.isEmpty, "Open never starts a guarded row")
    }
}
