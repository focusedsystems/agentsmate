import XCTest
@testable import AgentsMate

private func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + seconds) }

final class SharedSelectionListTests: XCTestCase {
    func testAFileWithoutASelectionReadsAsNoneAndIsWrittenWithout() throws {
        let old = Data(#"{"version":1,"restore":true,"lanes":[],"closed":[]}"#.utf8)
        let list = try SharedLaneList.decode(old)
        XCTAssertNil(list.selection)
        XCTAssertFalse(String(decoding: try list.encoded(), as: UTF8.self).contains("selection"))
    }

    func testALaneAndHomeRoundTrip() throws {
        for value in [SharedLaneList.Selection(laneID: "orchard-1", updated: at(5)), .init(laneID: nil, updated: at(6))] {
            let list = SharedLaneList(selection: value)
            XCTAssertEqual(try SharedLaneList.decode(list.encoded()).selection, value)
        }
        let text = String(decoding: try SharedLaneList(selection: .init(laneID: nil, updated: at(6))).encoded(), as: UTF8.self)
        XCTAssertTrue(text.contains("\"home\" : true"))
    }

    func testAnEntryThatCannotBeReadIsSkippedNotTheFile() throws {
        for bad in [#"5"#, #"{"updated":"2026-01-02T03:04:05Z"}"#, #"{"lane":"x","updated":"soon"}"#, #"{"lane":"","updated":"2026-01-02T03:04:05Z"}"#] {
            let data = Data(#"{"version":1,"lanes":[],"closed":[],"selection":\#(bad)}"#.utf8)
            XCTAssertNil(try SharedLaneList.decode(data).selection, bad)
        }
    }

    func testTheLaterChangeWinsInEitherOrder() {
        let a = SharedLaneList(selection: .init(laneID: "one", updated: at(10)))
        let b = SharedLaneList(selection: .init(laneID: nil, updated: at(20)))
        for copies in [[a, b], [b, a]] {
            XCTAssertEqual(SharedLaneList.merge(copies, now: at(100)).selection, .init(laneID: nil, updated: at(20)))
        }
        let c = SharedLaneList(selection: .init(laneID: "two", updated: at(10)))
        for copies in [[a, c], [c, a]] {
            XCTAssertEqual(SharedLaneList.merge(copies, now: at(100)).selection?.laneID, "two", "the same second settles on one")
        }
    }

    func testAChoiceMadeHereIsSentAndNoChoiceLeavesTheListsAlone() {
        let remote = SharedLaneList(selection: .init(laneID: "one", updated: at(10)))
        let sent = SharedLaneList.reconcile(local: [], base: remote, remote: remote, closing: [], now: at(50),
                                            selection: .init(laneID: "two", updated: at(30)))
        XCTAssertEqual(sent.selection, .init(laneID: "two", updated: at(30)))
        let none = SharedLaneList.reconcile(local: [], base: remote, remote: remote, closing: [], now: at(50))
        XCTAssertEqual(none.selection, remote.selection, "a Mac that chose nothing never replaces another's")
        let older = SharedLaneList.reconcile(local: [], base: remote, remote: remote, closing: [], now: at(50),
                                             selection: .init(laneID: "two", updated: at(5)))
        XCTAssertEqual(older.selection, remote.selection)
    }

    func testAClockAheadIsHeldToNow() {
        let merged = SharedLaneList.reconcile(local: [], base: SharedLaneList(), remote: SharedLaneList(), closing: [], now: at(50),
                                              selection: .init(laneID: "one", updated: at(5000)))
        XCTAssertEqual(merged.selection?.updated, at(50))
    }
}

@MainActor
final class SharedSelectionFollowTests: XCTestCase {
    private func makeStore(follows: Bool = true) -> AgentLaneStore {
        let defaults = UserDefaults(suiteName: "agentsmate-shared-selection-\(UUID().uuidString)")!
        let store = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                        followsSelectionAcrossMacs: follows),
                                   backends: [CommandLaneBackend.shell], statusFeed: nil, defaults: defaults)
        store.add(AgentLane(id: "r", title: "Repo", backendID: "shell", isClosable: false), open: false)
        store.add(AgentLane(id: "s", title: "Other", backendID: "shell", isClosable: false), open: false)
        store.selectedID = "r"
        return store
    }

    private func selection(_ lane: String?, _ seconds: TimeInterval) -> SharedLaneList.Selection {
        .init(laneID: lane, updated: at(seconds))
    }

    func testTheFlagIsOnByDefault() {
        XCTAssertTrue(AgentLaneStore.Configuration(termProgram: "T").followsSelectionAcrossMacs)
    }

    func testALaneWithNoSessionToAttachIsOnlySelected() {
        let store = makeStore()
        store.followSharedSelection(selection("s", 10))
        XCTAssertEqual(store.selectedID, "s")
        XCTAssertFalse(store.showingHome)
        XCTAssertFalse(store.sessions["s"]?.isStarted ?? true, "a lane that is not tmux or Claude background starts and attaches nothing")
        XCTAssertFalse(store.sessions["s"]?.isAttached ?? true)
        XCTAssertFalse(store.sessions["r"]?.isStarted ?? true)
    }

    func testAnUnknownLaneChangesNothing() {
        let store = makeStore()
        store.followSharedSelection(selection("nowhere", 10))
        XCTAssertEqual(store.selectedID, "r")
    }

    func testHomeIsShownAndNothingIsStarted() {
        let store = makeStore()
        store.followSharedSelection(selection(nil, 10))
        XCTAssertTrue(store.isHomeShown)
        XCTAssertEqual(store.selectedID, "r")
        XCTAssertFalse(store.sessions["r"]?.isStarted ?? true)
    }

    func testAChoiceNoNewerThanTheLastOneHandledIsNotTakenAgain() {
        let store = makeStore()
        store.followSharedSelection(selection("s", 10))
        store.selectedID = "r"
        store.followSharedSelection(selection("s", 10))
        XCTAssertEqual(store.selectedID, "r")
        store.followSharedSelection(selection("s", 11))
        XCTAssertEqual(store.selectedID, "s")
    }

    func testAChoiceNotYetSentIsNeverOverwritten() {
        let store = makeStore()
        store.pendingSharedSelection = selection("r", 5)
        store.followSharedSelection(selection("s", 10))
        XCTAssertEqual(store.selectedID, "r")
    }

    func testTheFlagOffTakesNothing() {
        let store = makeStore(follows: false)
        store.followSharedSelection(selection("s", 10))
        store.followSharedSelection(selection(nil, 20))
        XCTAssertEqual(store.selectedID, "r")
        XCTAssertFalse(store.isHomeShown)
    }

    func testOnlyTmuxAndClaudeBackgroundLanesMayAttach() {
        let tmux = CommandLaneBackend.tmuxLane(id: "t", displayName: "T", command: "t", statusAgent: "codex",
                                               tmuxSessions: TmuxLaneSessions(prefixes: ["t-"]))
        let plain = CommandLaneBackend.tmuxLane(id: "p", displayName: "P", command: "p", statusAgent: "codex")
        XCTAssertTrue(AgentLaneStore.attachesWhenFollowing(tmux))
        XCTAssertTrue(AgentLaneStore.attachesWhenFollowing(ClaudeBackgroundLaneBackend()))
        XCTAssertFalse(AgentLaneStore.attachesWhenFollowing(plain), "a second agent process for one conversation")
        XCTAssertFalse(AgentLaneStore.attachesWhenFollowing(CommandLaneBackend.shell))
    }

    func testThePersonChoosingALaneIsRememberedToSendAndTheAppChoosingIsNot() {
        let store = makeStore()
        XCTAssertNil(store.pendingSharedSelection, "assigning the selection is not the person's choice")
        store.followSharedSelection(selection("s", 10))
        XCTAssertNil(store.pendingSharedSelection, "taking another Mac's choice is never sent back as one's own")
    }
}
