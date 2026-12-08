import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// Open Past Session… lives in the New Session menus, takes the selected
/// lane's folder, and Keep in Section's text. These use the shared menu rules
/// (`newSessionMenuEntries`, `newSessionMenuNodes`,
/// `pastSessionTarget`) that every real menu is drawn from.
@MainActor
final class OpenPastSessionMenuTests: XCTestCase {
    private func store(lanes: [AgentLane], claude: Bool = true) -> AgentLaneStore {
        var backend = ClaudeBackgroundLaneBackend(id: "claude-bg", displayName: "Claude (Background)")
        backend.discoversSessions = false
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, notifies: false,
                                                  findsDetachedSessions: false, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "pastmenu.\(UUID().uuidString)."
        let backends: [any LaneBackend] = claude ? [backend, CommandLaneBackend.shell] : [CommandLaneBackend.shell]
        let store = AgentLaneStore(configuration: config, backends: backends, statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-pastmenu-\(UUID().uuidString)")!)
        for lane in lanes { store.add(lane, focus: false, open: false) }
        return store
    }

    private func lane(_ id: String, _ path: String, section: String? = nil, host: String? = nil) -> AgentLane {
        var lane = AgentLane(id: id, title: id, directory: URL(fileURLWithPath: path), backendID: "claude-bg",
                             isClosable: true, section: section)
        lane.host = host
        return lane
    }

    private func group(_ store: AgentLaneStore, _ id: String) throws -> LaneGroup {
        try XCTUnwrap(store.group(containing: id))
    }

    // MARK: The entry

    func testEveryNewSessionMenuListsItBeforeOpenSessionByID() {
        let store = store(lanes: [])
        let entries = store.newSessionMenuEntries()
        XCTAssertTrue(entries.contains(.openPastSession))
        XCTAssertEqual(entries.last, .openSessionByID)
        XCTAssertEqual(entries.dropLast().last, .openPastSession)
        XCTAssertTrue(store.newSessionMenuEntries(includingMainFolder: false).contains(.openPastSession), "the Agent menu's list too")
        XCTAssertEqual(PastSessionMenu.title, "Open Past Session…")
        XCTAssertEqual(Array(store.newSessionMenuNodes().suffix(3)),
                       [.separator, .command(.openPastSession), .command(.openSessionByID)],
                       "the two share a group, after the folder starts")
        store.detachAll()
    }

    func testNoClaudeToAskLeavesItOut() {
        let store = store(lanes: [], claude: false)
        XCTAssertFalse(store.newSessionMenuEntries().contains(.openPastSession))
        store.detachAll()
    }

    func testRowMenusNoLongerHaveItNorAPlainResume() {
        var state = LaneMenuState()
        state.canResumeSession = true
        state.canResume = true
        let commands = LaneMenuPlan.commands(state)
        XCTAssertFalse(commands.contains(.resumeSession))
        XCTAssertFalse(commands.contains(.resume), "Reattach is the one open action, so no row menu lists Resume")
        XCTAssertTrue(commands.contains(.resumeHere))
        XCTAssertEqual(LaneMenuCommand.resume.title(for: state), "Resume")
        XCTAssertEqual(LaneMenuCommand.resumeHere.title(for: state), "Resume Here (Stop Background)")
        XCTAssertNil(LaneMenuCommand.resumeSession.shortcutAction, "it had no key to carry over")
    }

    // MARK: The folder

    func testItListsTheSelectedLanesFolder() throws {
        let store = store(lanes: [lane("a", "/work/thimble"), lane("b", "/work/anvil")])
        store.selectedID = "a"
        XCTAssertEqual(store.pastSessionTarget(in: .wholeList), PastSessionTarget(laneID: "a", folder: "/work/thimble", host: nil))
        store.selectedID = "b"
        XCTAssertEqual(store.pastSessionTarget(in: .wholeList)?.folder, "/work/anvil", "a changed selection changes the folder")
        store.detachAll()
    }

    func testAWorktreeRowUsesItsOwnFolder() {
        let store = store(lanes: [lane("main", "/work/thimble"), lane("tree", "/work/thimble/.worktrees/fix")])
        store.selectedID = "tree"
        XCTAssertEqual(store.pastSessionTarget(in: .wholeList)?.folder, "/work/thimble/.worktrees/fix")
        store.detachAll()
    }

    func testARemoteRowKeepsItsHostAndALocalRowHasNone() {
        let store = store(lanes: [lane("far", "/work/thimble", host: "far-mac"), lane("near", "/work/anvil")])
        store.selectedID = "far"
        XCTAssertEqual(store.pastSessionTarget(in: .wholeList)?.host, "far-mac")
        store.selectedID = "near"
        XCTAssertNil(store.pastSessionTarget(in: .wholeList)?.host)
        store.detachAll()
    }

    func testASectionMenuCountsOnlyALaneInThatSection() throws {
        let store = store(lanes: [lane("a", "/work/thimble", section: "Work"), lane("b", "/work/anvil", section: "Play")])
        store.selectedID = "a"
        XCTAssertEqual(store.pastSessionTarget(in: .group(try group(store, "a")))?.laneID, "a")
        XCTAssertNil(store.pastSessionTarget(in: .group(try group(store, "b"))),
                     "another section's + has no clear folder, so it is off rather than guessing")
        XCTAssertEqual(store.pastSessionTarget(in: .wholeList)?.laneID, "a")
        store.detachAll()
    }

    func testNoClearFolderMeansOff() {
        let empty = store(lanes: [])
        XCTAssertNil(empty.pastSessionTarget(in: .wholeList), "an empty sidebar")
        XCTAssertNil(empty.pastSessionTarget(in: .group(LaneGroup(section: nil, lanes: []))))
        empty.detachAll()
        let store = store(lanes: [lane("a", "/work/thimble")])
        XCTAssertNil(store.pastSessionTarget(in: .wholeList), "nothing selected")
        store.selectedID = "gone"
        XCTAssertNil(store.pastSessionTarget(in: .wholeList), "a selection with no row")
        store.detachAll()
    }

    func testAllAgentsShowingHidesTheSelectionSoItIsOff() {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, notifies: false,
                                                  findsDetachedSessions: false, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "pasthome.\(UUID().uuidString)."
        config.showsHome = true
        let backend = ClaudeBackgroundLaneBackend(id: "claude-bg")
        let store = AgentLaneStore(configuration: config, backends: [backend], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-pasthome-\(UUID().uuidString)")!)
        store.add(lane("a", "/work/thimble"), focus: false, open: false)
        store.selectedID = "a"
        store.showingHome = false
        XCTAssertNotNil(store.pastSessionTarget(in: .wholeList))
        store.showingHome = true
        XCTAssertTrue(store.isHomeShown)
        XCTAssertNil(store.pastSessionTarget(in: .wholeList), "an old selection behind Home is not used")
        store.detachAll()
    }

    func testOpeningTheListAttachesAndStartsNothing() throws {
        let store = store(lanes: [lane("a", "/work/thimble")])
        store.selectedID = "a"
        let before = store.lanes
        let session = try XCTUnwrap(store.sessions["a"])
        store.openPastSessionList(in: .wholeList)
        XCTAssertEqual(store.resumePickerLane, "a", "only the picker is asked for")
        XCTAssertEqual(store.lanes, before, "no row is added, changed or closed")
        XCTAssertFalse(session.isStarted)
        XCTAssertFalse(session.isAttached)
        store.resumePickerLane = nil
        store.selectedID = nil
        store.openPastSessionList(in: .wholeList)
        XCTAssertNil(store.resumePickerLane, "with no clear folder nothing opens")
        store.detachAll()
    }

    func testHelpSaysWhichFolderOrWhyItIsOff() {
        let target = PastSessionTarget(laneID: "a", folder: "/work/thimble", host: nil)
        XCTAssertTrue(PastSessionMenu.help(for: target, scope: .wholeList).contains("thimble"))
        XCTAssertTrue(PastSessionMenu.help(for: nil, scope: .wholeList).contains("Select a lane"))
        XCTAssertTrue(PastSessionMenu.help(for: nil, scope: .group(LaneGroup(section: "Work", lanes: []))).contains("in this section"))
    }

    // MARK: Keep in Section

    func testKeepInSectionTextSaysItSavesAFoundRunningSession() {
        XCTAssertEqual(DetachedAdoptMenu.title, "Keep in Section")
        for text in [DetachedAdoptMenu.help, DetachedAdoptMenu.accessibilityHint] {
            XCTAssertTrue(text.contains("running session"), text)
            XCTAssertTrue(text.contains("found"), text)
            XCTAssertTrue(text.contains("your own"), text)
            XCTAssertFalse(text.lowercased().contains("adopt"), text)
        }
        XCTAssertFalse(DetachedAdoptMenu.title.lowercased().contains("adopt"))
    }

    func testKeepInSectionIsOnlyForAFoundRow() {
        let store = store(lanes: [lane("saved", "/work/thimble")])
        XCTAssertFalse(DetachedAdoptMenu.isAvailable("saved", in: store), "a saved lane is already the person's own")
        XCTAssertFalse(DetachedAdoptMenu.isAvailable(nil, in: store))
        XCTAssertEqual(DetachedAdoptMenu.isAvailable("saved", in: store), store.isDetached("saved"))
        var found = LaneMenuState()
        found.isDetached = true
        XCTAssertTrue(LaneMenuPlan.items(found).contains(.submenu(.adopt)), "a found row has it")
        XCTAssertFalse(LaneMenuPlan.items(LaneMenuState()).contains(.submenu(.adopt)), "a saved lane's menu has Move to Section instead")
        store.detachAll()
    }
}
