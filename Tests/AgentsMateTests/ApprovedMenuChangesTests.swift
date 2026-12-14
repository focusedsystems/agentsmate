import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// The three menu changes, checked against the shared menu rules the row
/// menus, the Agent menu and every New Session menu are built from.
@MainActor
final class ApprovedMenuChangesTests: XCTestCase {
    private struct Spy: LaneBackend {
        var id = "spy"
        var displayName = "Spy"
        var keepsRunningWhenDetached = true
        func launch(for lane: AgentLane, shell: String) -> TerminalLaunch {
            TerminalLaunch(executable: "/usr/bin/true", arguments: [], directory: lane.path)
        }
        func statusMatch(for lane: AgentLane) -> LaneStatusMatch { .none }
    }

    private func makeStore() -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, notifies: false,
                                                  findsDetachedSessions: false, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "approved.\(UUID().uuidString)."
        return AgentLaneStore(configuration: config, backends: [Spy()], statusFeed: nil,
                              defaults: UserDefaults(suiteName: "agentsmate-approved-\(UUID().uuidString)")!)
    }

    /// Lane states of both agents, found and saved rows, attached and not.
    private func states() -> [(String, LaneMenuState)] {
        var result: [(String, LaneMenuState)] = []
        for found in [false, true] {
            for attached in [false, true] {
                var claude = LaneMenuState()
                claude.isDetached = found
                claude.isAttached = attached
                claude.canResume = true
                claude.canResumeSession = true
                claude.canStop = true
                claude.canMerge = found
                result.append(("claude found=\(found) attached=\(attached)", claude))
                var codex = LaneMenuState()
                codex.isDetached = found
                codex.isAttached = attached
                codex.canBringSession = true
                codex.canStop = true
                result.append(("codex found=\(found) attached=\(attached)", codex))
            }
        }
        return result
    }

    // MARK: Detach

    func testNoRowMenuOrAgentMenuListsDetachOrPastSessions() {
        for (name, state) in states() {
            let commands = LaneMenuPlan.commands(state)
            XCTAssertFalse(commands.contains(.detach), name)
            XCTAssertFalse(commands.contains(.resumeSession), name)
            XCTAssertTrue(commands.contains(.close), name)
            XCTAssertTrue(commands.contains(.stop), name)
        }
    }

    func testCloseKeepsItsNameAndKeyAndStopNoLongerAsks() {
        let state = LaneMenuState()
        XCTAssertEqual(LaneMenuCommand.close.title(for: state), "Close (Keep Running)")
        XCTAssertEqual(LaneMenuCommand.close.shortcutAction, .closeKeepRunning)
        XCTAssertEqual(LaneMenuCommand.stop.title(for: state), "Stop Agent", "no ellipsis: nothing more is asked")
        XCTAssertEqual(LaneShortcutBindings().binding(for: .closeKeepRunning), LaneKeyBinding("w", command: true, control: true))
        XCTAssertNil(LaneMenuCommand.detach.shortcutAction, "Detach never took a key, and Close does not inherit one")
        XCTAssertFalse(LaneShortcutAction.allCases.contains { $0.rawValue == "detach" })
    }

    func testAnOldDetachBindingDoesNothing() throws {
        let store = makeStore()
        store.sync(lanes: [AgentLane(id: "a", title: "A", backendID: "spy", isClosable: true)])
        let session = try XCTUnwrap(store.sessions["a"])
        session.markStartedForTests()
        XCTAssertTrue(session.isAttached)
        XCTAssertFalse(store.isEnabled(.detach, for: session))
        store.perform(.detach, on: session, openWindow: nil)
        XCTAssertTrue(session.isAttached, "the terminal is not closed")
        XCTAssertNotNil(store.sessions["a"])
        XCTAssertTrue(store.lanes.contains { $0.id == "a" }, "the row is not closed")
        XCTAssertNil(store.sidebarNote, "and nothing is stopped in its place")
        XCTAssertEqual(LaneMenuCommand(rawValue: "detach"), .detach, "a saved name still decodes")
        store.detachAll()
    }

    func testCloseStillClosesTheRowWithoutEndingTheSession() throws {
        let store = makeStore()
        store.sync(lanes: [AgentLane(id: "a", title: "A", backendID: "spy", isClosable: true),
                           AgentLane(id: "b", title: "B", backendID: "spy", isClosable: true)])
        let session = try XCTUnwrap(store.sessions["a"])
        XCTAssertTrue(store.isEnabled(.close, for: session))
        store.perform(.close, on: session, openWindow: nil)
        XCTAssertFalse(store.lanes.contains { $0.id == "a" })
        XCTAssertNil(store.sidebarNote, "Close stops nothing, so it leaves no Stop note")
        store.detachAll()
    }

    // MARK: Everything else is as it was

    func testEveryOtherItemKeepsItsPlaceWithNoStrayDividers() {
        var claude = LaneMenuState()
        claude.canResume = true
        claude.canResumeSession = true
        claude.canBringSession = true
        claude.canStop = true
        XCTAssertEqual(LaneMenuPlan.items(claude), [
            .command(.open), .command(.reattach), .command(.resumeHere), .command(.bringSessionHere),
            .divider, .command(.message), .submenu(.switchAgent), .submenu(.duplicate),
            .divider, .command(.rename), .command(.changeIcon), .command(.pin), .submenu(.moveToSection),
            .divider, .command(.copyPath), .command(.copyLastPrompt), .command(.showInFinder),
            .divider, .command(.close), .command(.stop),
        ])
        var foundOpen = LaneMenuState()
        foundOpen.isDetached = true
        foundOpen.isAttached = true
        foundOpen.canResumeSession = true
        foundOpen.canStop = true
        XCTAssertEqual(LaneMenuPlan.items(foundOpen), [
            .command(.open), .divider, .command(.message), .submenu(.switchAgent), .submenu(.duplicate),
            .divider, .command(.rename), .command(.changeIcon), .command(.pin), .submenu(.adopt),
            .divider, .command(.copyPath), .command(.copyLastPrompt), .command(.showInFinder),
            .divider, .command(.close), .command(.stop),
        ])
        var foundAway = LaneMenuState()
        foundAway.isDetached = true
        foundAway.isAttached = false
        foundAway.canResume = true
        foundAway.canResumeSession = true
        foundAway.canStop = true
        XCTAssertEqual(LaneMenuPlan.items(foundAway), [
            .command(.reattach), .command(.resumeHere), .submenu(.adopt),
            .divider, .command(.close), .command(.stop),
            .divider, .command(.copyPath), .command(.showInFinder), .command(.copySessionName),
        ])
        for (name, state) in states() {
            let items = LaneMenuPlan.items(state)
            XCTAssertNotEqual(items.first, .divider, name)
            XCTAssertNotEqual(items.last, .divider, name)
            for pair in zip(items, items.dropFirst()) { XCTAssertFalse(pair.0 == .divider && pair.1 == .divider, name) }
        }
    }

    // MARK: Keep in Section

    func testKeepInSectionHasItsName() {
        let store = makeStore()
        XCTAssertEqual(DetachedAdoptMenu(store: store, id: nil).title, "Keep in Section")
        store.detachAll()
    }
}
