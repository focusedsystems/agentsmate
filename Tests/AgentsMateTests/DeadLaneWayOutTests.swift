import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A lane whose terminal is still running but whose agent has printed that its session exited, or Codex's lock screen in a
/// wording this app has not seen, must still offer a way out that only a click starts. Nothing here runs a shell, tmux or an
/// agent: a started terminal is a closure that records the launch it was given, and each store has a private preferences
/// suite. All names are made up.
private struct StandInBackend: LaneBackend {
    var id = "stand-in"
    var displayName = "Stand-in"
    var keepsRunningWhenDetached = true
    func launch(for lane: AgentLane, shell: String) -> TerminalLaunch {
        TerminalLaunch(executable: "/usr/bin/true", arguments: [], directory: lane.path)
    }
    func statusMatch(for lane: AgentLane) -> LaneStatusMatch { .none }
}

@MainActor
final class DeadLaneWayOutTests: XCTestCase {
    private var suites: [String] = []
    private var starts: [TerminalLaunch?] = []

    override func tearDown() {
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        suites = []
        starts = []
        super.tearDown()
    }

    private func makeStore() -> (AgentLaneStore, AgentLaneSession) {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, notifies: false,
                                                  findsDetachedSessions: false, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "deadlane.\(UUID().uuidString)."
        let suite = "agentsmate-deadlane-\(UUID().uuidString)"
        suites.append(suite)
        let store = AgentLaneStore(configuration: config, backends: [StandInBackend()], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: suite)!)
        store.sync(lanes: [AgentLane(id: "a", title: "Alpha", directory: URL(fileURLWithPath: "/w/alpha"),
                                     backendID: "stand-in", isClosable: true)])
        let session = store.sessions["a"]!
        session.startProbeForTests = { [unowned self] launch in self.starts.append(launch) }
        return (store, session)
    }

    // MARK: Reading the screen

    func testTheExitLineIsRecognisedOnlyAsTheLastLineOnScreen() {
        let resume = "Resume this session with: agent --resume 0123abcd-0123-4abc-8abc-0123456789ab"
        XCTAssertTrue(AgentExitScreen.isShowing(inRows: [resume, "Session 7bd28ac9 has exited.", "", ""]))
        XCTAssertTrue(AgentExitScreen.isShowing(inRows: ["│ Session 7bd28ac9 has exited. │"]))
        XCTAssertTrue(AgentExitScreen.isShowing(inRows: ["  session ab-12 has exited"]))
        XCTAssertFalse(AgentExitScreen.isShowing(inRows: []))
        XCTAssertFalse(AgentExitScreen.isShowing(inRows: ["", ""]))
        XCTAssertFalse(AgentExitScreen.isShowing(inRows: [resume]))
        XCTAssertFalse(AgentExitScreen.isShowing(inRows: ["> Session 7bd28ac9 has exited.", "› Ask the agent to do something"]),
                       "a quote followed by the composer is a transcript")
        XCTAssertFalse(AgentExitScreen.isShowing(inRows: ["I read that Session 7bd28ac9 has exited."]))
    }

    private let lock = [
        "  🔒 This conversation is open in another app",
        "  Close it there and press R to continue here.",
    ]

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

    // MARK: Claude: the terminal runs, the agent has gone

    func testARowWhoseAgentExitedKeepsReattachInItsContextualMenu() {
        let (store, session) = makeStore()
        session.markStartedForTests()
        XCTAssertTrue(session.isAttached)
        XCTAssertTrue(LaneContextMenu.hiddenCommands([], hidesUnavailable: true, session: session).contains(.reattach),
                      "an ordinary open row has nothing to reattach")
        session.showsAgentExit = true
        XCTAssertFalse(LaneContextMenu.hiddenCommands([], hidesUnavailable: true, session: session).contains(.reattach))
        let items = LaneContextMenu.visible(LaneMenuPlan.items(store.menuState(for: session)),
                                            hiding: LaneContextMenu.hiddenCommands([], hidesUnavailable: true, session: session))
        XCTAssertTrue(items.contains(.command(.reattach)))
        XCTAssertTrue(store.isEnabled(.reattach, for: session))
        store.detachAll()
    }

    func testNothingStartsUntilTheClickAndThenOnlyThisLanesOwnLaunch() {
        let (store, session) = makeStore()
        session.markStartedForTests()
        session.showsAgentExit = true
        XCTAssertTrue(starts.isEmpty, "seeing the exit line starts nothing")
        XCTAssertEqual(LaneTerminalPane.endedBarText(for: session),
                       "Alpha's session has exited. Choose Reattach or Resume to continue.")
        store.perform(.open, on: session, openWindow: nil)
        XCTAssertTrue(starts.isEmpty, "Open on a running terminal only shows it")
        store.perform(.reattach, on: session, openWindow: nil)
        XCTAssertEqual(starts.count, 1)
        XCTAssertNil(starts.first ?? nil, "the lane's own backend launch, nothing else")
        XCTAssertFalse(session.showsAgentExit, "a new terminal starts with the notice cleared")
        store.detachAll()
    }

    func testTheBarOffersResumeOnlyWhereTheRowMenuDoes() {
        let (store, session) = makeStore()
        session.markStartedForTests()
        session.showsAgentExit = true
        XCTAssertFalse(LaneTerminalPane.offersResume(session, in: store), "a lane that cannot resume a background session")
        XCTAssertFalse(store.canResumeBackground("a"))
        store.detachAll()
    }

    func testTheEndedSessionGuardStillRefusesAnUnknownSessionAndStartsNothing() {
        let (store, session) = makeStore()
        session.markStartedForTests()
        session.showsAgentExit = true
        session.processEnded(ofView: ObjectIdentifier(session.view))
        store.setEndedSession(.unconfirmed, on: session)
        store.reattach("a", origin: .system)
        XCTAssertTrue(starts.isEmpty)
        XCTAssertEqual(session.endedSession, .unconfirmed)
        store.reattach("a", origin: .person)
        XCTAssertTrue(starts.isEmpty, "the guard needs the exact session, not a new one")
        XCTAssertEqual(session.endedSession, .reattachRefused("Which session this terminal had is not known."))
        store.perform(.open, on: session, openWindow: nil)
        XCTAssertTrue(starts.isEmpty, "Open never starts a guarded row")
        store.detachAll()
    }

    func testTheExitNoticeClearsWhenTheTerminalEnds() {
        let (store, session) = makeStore()
        session.markStartedForTests()
        session.showsAgentExit = true
        session.processEnded(ofView: ObjectIdentifier(session.view))
        XCTAssertFalse(session.showsAgentExit)
        XCTAssertTrue(session.hasExited)
        store.detachAll()
    }
}
