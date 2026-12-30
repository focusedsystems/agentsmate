import XCTest
import AppKit
import SwiftUI
@testable import AgentsMate

/// The chat beside the tabs: which chat it shows, who hosts a terminal when two windows want it, what is saved, and
/// its shortcut. Nothing here runs a shell or tmux; each store has its own preferences suite. All names are made up.
@MainActor
final class ChatBesideTabsTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        for name in suites { UserDefaults().removePersistentDomain(forName: name) }
        suites = []
        super.tearDown()
    }

    private func defaults() -> UserDefaults {
        let name = "agentsmate-beside-\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    private func makeStore(_ ids: [String] = ["a", "b", "c"], defaults: UserDefaults? = nil) -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, notifies: false,
                                                  findsDetachedSessions: false, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "beside."
        let store = AgentLaneStore(configuration: config, backends: [CommandLaneBackend.shell], statusFeed: nil,
                                   defaults: defaults ?? self.defaults())
        store.sync(lanes: ids.map { AgentLane(id: $0, title: $0.uppercased(), backendID: "shell", isClosable: true) })
        return store
    }

    // MARK: Which chat

    func testKeptChatWinsThenSelectedThenMostRecent() {
        let all: Set<String> = ["a", "b", "c"]
        let exists = { all.contains($0) }
        XCTAssertEqual(ChatBesideTabs.target(locked: "b", selected: "a", recent: ["c"], exists: exists), "b")
        XCTAssertEqual(ChatBesideTabs.target(locked: nil, selected: "a", recent: ["c"], exists: exists), "a",
                       "by default it follows the chat selected in Agents")
        XCTAssertEqual(ChatBesideTabs.target(locked: "gone", selected: "a", recent: [], exists: exists), "a",
                       "a kept chat whose row closed falls back to following")
        XCTAssertEqual(ChatBesideTabs.target(locked: "gone", selected: nil, recent: ["gone", "c", "a"], exists: exists), "c",
                       "with nothing selected, the last chat it showed that still has a row")
        XCTAssertNil(ChatBesideTabs.target(locked: nil, selected: nil, recent: ["x"], exists: exists), "empty state")
    }

    func testTheColumnFollowsSelectionUntilAChatIsKept() {
        let store = makeStore()
        let chat = store.chatBesideTabs
        store.selectedID = "a"
        XCTAssertEqual(chat.target, "a")
        store.selectedID = "b"
        XCTAssertEqual(chat.target, "b")
        XCTAssertFalse(chat.isLocked)

        chat.setLocked("b")
        store.selectedID = "c"
        XCTAssertEqual(chat.target, "b", "kept: another selection in Agents does not move it")
        XCTAssertTrue(chat.isLocked)

        chat.setLocked(nil)
        XCTAssertEqual(chat.target, "c", "following again")
        store.detachAll()
    }

    func testAClosedKeptRowFallsBackToTheLastUsedChat() {
        let store = makeStore()
        let chat = store.chatBesideTabs
        chat.noteVisible("a", in: "main")
        chat.noteVisible("b", in: "main")
        chat.keep("c")
        chat.noteVisible("c", in: "main")
        store.selectedID = nil
        store.close("c", origin: .person)
        XCTAssertNil(store.sessions["c"])
        if let selected = store.selectedID {
            XCTAssertEqual(chat.target, selected, "the row in front once the kept one is gone")
        } else {
            XCTAssertEqual(chat.target, "b", "the chat it showed before the kept one")
        }
        store.close("a", origin: .person); store.close("b", origin: .person)
        XCTAssertNil(chat.target, "no row left: the empty state with Open Agents")
        store.detachAll()
    }

    // MARK: Seen

    func testAChatShownInTheColumnCountsAsSeen() {
        let store = makeStore()
        let chat = store.chatBesideTabs
        store.isShowing = false
        let b = store.sessions["b"]!
        XCTAssertFalse(b.isShown)
        chat.noteVisible("b", in: "main")
        XCTAssertTrue(b.isShown, "on screen beside a tab, so it is not unread")
        XCTAssertFalse(b.needsAttention)
        chat.noteVisible(nil, in: "main")
        XCTAssertFalse(b.isShown, "hidden again with the column")
        store.detachAll()
    }

    func testTwoWindowsEachCountTheirOwnChat() {
        let store = makeStore()
        let chat = store.chatBesideTabs
        chat.noteVisible("a", in: "one")
        chat.noteVisible("b", in: "two")
        XCTAssertEqual(store.besideTabsShown, ["a", "b"])
        chat.noteVisible(nil, in: "one")
        XCTAssertEqual(store.besideTabsShown, ["b"])
        store.detachAll()
    }

    // MARK: Width

    func testWidthStaysUsableForTheTerminalAndTheTab() {
        XCTAssertEqual(ChatBesideTabs.columnWidth(saved: 200, available: 1600), ChatBesideTabs.minimumWidth)
        XCTAssertEqual(ChatBesideTabs.columnWidth(saved: 520, available: 1600), 520)
        XCTAssertEqual(ChatBesideTabs.columnWidth(saved: 2000, available: 3000), 2000, "no fixed cap on a large display")
        XCTAssertEqual(ChatBesideTabs.columnWidth(saved: 700, available: 1000), 1000 - ChatBesideTabs.tabMinimumWidth - 1,
                       "narrowed so the tab keeps its room")
        XCTAssertEqual(ChatBesideTabs.columnWidth(saved: 700, available: 600), ChatBesideTabs.minimumWidth,
                       "never under a usable terminal")
    }

    // MARK: Saved

    func testShownWidthKeptChatAndRecentAreSaved() {
        let saved = defaults()
        let store = makeStore(defaults: saved)
        let chat = store.chatBesideTabs
        XCTAssertFalse(chat.isAdopted, "off until an app puts the column in a window")
        chat.adopt(window: "main", window: nil)
        chat.setShown(true, in: "main", byPerson: false)
        chat.setWidth(520, in: "main")
        chat.setShown(false, in: "second", byPerson: false)
        chat.setWidth(380, in: "second")
        chat.setLocked("b")
        chat.noteVisible("c", in: "main")
        store.detachAll()

        let again = makeStore(defaults: saved)
        let restored = again.chatBesideTabs
        XCTAssertTrue(restored.isAdopted)
        XCTAssertTrue(restored.isShown(in: "main"))
        XCTAssertEqual(restored.width(in: "main"), 520)
        XCTAssertFalse(restored.isShown(in: "second"), "per window")
        XCTAssertEqual(restored.width(in: "second"), 380)
        XCTAssertEqual(restored.lockedID, "b", "per app")
        XCTAssertEqual(restored.recent.first, "c")
        XCTAssertTrue(again.sessions.values.allSatisfy { !$0.isStarted }, "a restore starts nothing by itself")
        again.detachAll()
    }

    func testANewWindowStartsHiddenWithNoWidthOfItsOwn() {
        let store = makeStore()
        XCTAssertFalse(store.chatBesideTabs.isShown(in: "fresh"))
        XCTAssertEqual(store.chatBesideTabs.width(in: "fresh"), nil)
        store.detachAll()
    }

    // MARK: Turning it on

    func testKeepBesideTabsLocksAndShowsInTheWindowInFront() {
        let store = makeStore()
        let chat = store.chatBesideTabs
        chat.adopt(window: "main", window: nil)
        chat.keep("c")
        XCTAssertEqual(chat.lockedID, "c")
        XCTAssertTrue(chat.isShown(in: "main"))
        XCTAssertEqual(store.sessions["c"]?.wantsFocus, false, "turned on from a row's menu: the tab keeps the keyboard")
        chat.stopKeeping("c")
        XCTAssertNil(chat.lockedID)
        store.detachAll()
    }

    func testTurningItOnByHandGivesTheChatTheKeyboard() {
        let store = makeStore()
        store.selectedID = "a"
        store.chatBesideTabs.setShown(true, in: "main", byPerson: true)
        XCTAssertEqual(store.sessions["a"]?.wantsFocus, true)
        store.sessions["a"]?.wantsFocus = false
        store.chatBesideTabs.setShown(true, in: "main", byPerson: true)
        XCTAssertEqual(store.sessions["a"]?.wantsFocus, false, "already on: nothing changes")
        store.detachAll()
    }

    func testTheToggleInAgentsModeLeavesForTheTabWithTheChat() {
        let store = makeStore()
        let chat = store.chatBesideTabs
        var left = 0
        chat.agentsExits["main"] = .init(isOn: true, leave: { left += 1 })
        chat.toggleFromCommand(in: "main")
        XCTAssertTrue(chat.isShown(in: "main"))
        XCTAssertEqual(left, 1)
        chat.agentsExits["main"] = .init(isOn: false, leave: { left += 1 })
        XCTAssertTrue(chat.isOnScreen(in: "main"))
        chat.toggleFromCommand(in: "main")
        XCTAssertFalse(chat.isShown(in: "main"), "on a tab it hides")
        XCTAssertEqual(left, 1)
        store.detachAll()
    }

    /// The toggle an app with its own toolbar uses draws nothing until the app has the column, then the shared one.
    func testThePublicToggleAppearsOnlyInAnAppThatHasTheColumn() {
        let store = makeStore()
        var left = 0
        let view = NSHostingView(rootView: AgentChatBesideTabsToggle(store: store, isInAgents: true) { left += 1 })
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.fittingSize.width, 0, "no column yet: no toggle")
        store.chatBesideTabs.adopt(window: "main", window: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.fittingSize.width, 0, "in Agents mode there is no tab to dock beside, so no button")
        XCTAssertEqual(store.chatBesideTabs.agentsExits["main"]?.isOn, true, "it tells menu commands how to leave Agents")
        store.chatBesideTabs.toggleFromCommand(in: "main")
        XCTAssertEqual(left, 1)
        XCTAssertTrue(store.chatBesideTabs.isShown(in: "main"))
        let onTab = NSHostingView(rootView: AgentChatBesideTabsToggle(store: store, isInAgents: false) {})
        onTab.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(onTab.fittingSize.width, 0, "on a tab it is there")
        store.detachAll()
    }

    // MARK: Docking

    /// A store whose rows attach nothing for real: the probe stands in for every start.
    private func dockStore() -> AgentLaneStore {
        let store = makeStore()
        for session in store.sessions.values { session.startProbeForTests = { _ in } }
        store.sessionStartProbeForTests = { _, _ in }
        store.chatBesideTabs.adopt(window: "main", window: nil)
        return store
    }

    func testItOpensAtAboutAThirdUntilAWidthIsSet() {
        XCTAssertEqual(ChatBesideTabs.columnWidth(saved: nil, available: 2000), 600)
        XCTAssertEqual(ChatBesideTabs.columnWidth(saved: nil, available: 1000), ChatBesideTabs.minimumWidth,
                       "a narrow window still gives a usable terminal")
        XCTAssertEqual(ChatBesideTabs.columnWidth(saved: 720, available: 2000), 720, "the person's own width wins")
        let store = makeStore()
        store.chatBesideTabs.setWidth(720)
        store.chatBesideTabs.resetWidth()
        XCTAssertNil(store.chatBesideTabs.width())
        store.detachAll()
    }

    func testLeavingAgentsDocksTheAgentThatWasActive() {
        let store = dockStore()
        let chat = store.chatBesideTabs
        store.selectedID = "a"
        chat.dockAfterAgents(in: "main")
        XCTAssertFalse(chat.isShown(), "a row with no terminal open was not being worked with")

        store.open("b", origin: .person, intent: .resume)
        chat.dockAfterAgents(in: "main")
        XCTAssertTrue(chat.isShown())
        XCTAssertEqual(chat.target, "b")

        chat.setShown(false)
        store.showingHome = true
        chat.dockAfterAgents(in: "main")
        XCTAssertFalse(chat.isShown(), "the board of all agents brings none along")
        store.detachAll()
    }

    func testTheRootViewDocksOnTheWayOutOfAgentsAndNotAtLaunch() {
        let store = dockStore()
        store.open("b", origin: .person, intent: .resume)
        func root(_ showsTabs: Bool) -> some View {
            Color.gray.agentWindowMinimumWidth(store, base: 400, showsTabs: showsTabs)
        }
        let host = NSHostingView(rootView: root(true))
        let window = window()
        window.contentView = host
        func settle() { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        settle()
        XCTAssertFalse(store.chatBesideTabs.isShown(), "a window opening on a tab docks nothing")
        host.rootView = root(false)
        settle()
        XCTAssertFalse(store.chatBesideTabs.isShown())
        host.rootView = root(true)
        settle()
        XCTAssertTrue(store.chatBesideTabs.isShown())
        store.detachAll()
    }

    func testAnAgentButtonDocksItsAgentBesideTheTab() {
        let bare = makeStore()
        XCTAssertFalse(bare.dockAgent("a"), "an app without the docked agent shows its agents its own way")
        bare.detachAll()

        let store = dockStore()
        let chat = store.chatBesideTabs
        XCTAssertFalse(store.dockAgent("gone"))
        XCTAssertFalse(chat.isShown())
        chat.setLocked("c")
        XCTAssertTrue(store.dockAgent("a"))
        XCTAssertTrue(chat.isShown())
        XCTAssertEqual(chat.target, "a", "the button's agent, though another was kept")
        XCTAssertEqual(store.selectedID, "a")

        chat.setShown(false)
        store.enterAgentsMode()
        XCTAssertTrue(store.dockAgent("b"))
        XCTAssertEqual(store.selectedID, "b")
        XCTAssertTrue(store.dockVisible, "Agents fills the window: the agent opens there")
        XCTAssertFalse(chat.isShown())
        store.detachAll()
    }

    func testThePlusStartsALaneInTheSameFolderAndShowsIt() throws {
        let store = dockStore()
        let chat = store.chatBesideTabs
        let folder = FileManager.default.temporaryDirectory
        store.sync(lanes: [AgentLane(id: "work", title: "Work", directory: folder, backendID: "shell")])
        store.open("work", origin: .person, intent: .resume)
        chat.setShown(true)
        chat.setLocked("work")
        XCTAssertEqual(chat.newLaneSource, "work")
        let added = try XCTUnwrap(chat.newLaneInSameFolder(as: "work"))
        XCTAssertNotEqual(added.id, "work")
        XCTAssertEqual(added.lane.path, store.sessions["work"]?.lane.path)
        XCTAssertEqual(chat.target, added.id, "the new lane takes the kept one's place")
        XCTAssertNotNil(store.sessions["work"], "the first lane is still there")
        store.detachAll()
    }

    func testTheNewLaneShortcutConflictsWithNothing() {
        let binding = LaneShortcutBindings.defaults[.newLaneInFolder]!
        XCTAssertNil(LaneShortcutBindings().conflict(for: binding, excluding: .newLaneInFolder))
    }

    // MARK: Menus

    func testRowMenusOfferKeepBesideTabsOnlyInAnAppThatHasTheColumn() {
        let store = makeStore()
        let session = store.sessions["a"]!
        XCTAssertFalse(LaneMenuPlan.commands(store.menuState(for: session)).contains(.keepBesideTabs),
                       "off: every menu is as it was")
        store.chatBesideTabs.adopt(window: "main", window: nil)
        var state = store.menuState(for: session)
        XCTAssertTrue(LaneMenuPlan.commands(state).contains(.keepBesideTabs))
        XCTAssertEqual(LaneMenuCommand.keepBesideTabs.title(for: state), "Keep Docked")
        store.perform(.keepBesideTabs, on: session, openWindow: nil)
        XCTAssertEqual(store.chatBesideTabs.lockedID, "a")
        state = store.menuState(for: session)
        XCTAssertEqual(LaneMenuCommand.keepBesideTabs.title(for: state), "Stop Keeping Docked")
        XCTAssertNotEqual(LaneMenuCommand.keepBesideTabs.title(for: state), LaneMenuCommand.pin.title(for: state))
        store.perform(.keepBesideTabs, on: session, openWindow: nil)
        XCTAssertNil(store.chatBesideTabs.lockedID)
        store.detachAll()
    }

    // MARK: Shortcut

    func testTheShortcutConflictsWithNothing() {
        let binding = LaneShortcutBindings.defaults[.chatBesideTabs]
        XCTAssertEqual(binding, LaneKeyBinding("j", command: true, control: true))
        XCTAssertNil(LaneShortcutBindings().conflict(for: binding!, excluding: .chatBesideTabs),
                     "no other lane command has ⌃⌘J")
        // Every key the apps' menus bind with ⌃⌘ or on J, and the system's ⌃⌘ keys.
        let taken: [LaneKeyBinding] = [
            .init("j", command: true),                                   // Agents mode in the Focused shell and the apps
            .init("0", command: true, option: true),                     // Focused's inspector
            .init("s", command: true, control: true),                    // Show Sidebar
            .init("r", command: true, control: true),
            .init("f", command: true, control: true),                    // full screen
            .init("q", command: true, control: true),                    // lock screen
            .init("d", command: true, control: true),                    // look up
            .init("space", command: true, control: true),                // characters
            .init("c", command: true, shift: true, control: true),
        ] + (0...9).map { LaneKeyBinding(String($0), command: true, control: true) }
        XCTAssertFalse(taken.contains(binding!))
        XCTAssertEqual(binding?.display, "⌃⌘J")
        XCTAssertNil(LaneShortcutAction.chatBesideTabs.terminalShortcut, "a menu command; the terminal passes it on")
    }

    func testTheShortcutCanBeRebound() {
        var bindings = LaneShortcutBindings()
        bindings.set(.init("k", command: true, control: true), for: .chatBesideTabs)
        XCTAssertEqual(bindings.binding(for: .chatBesideTabs), .init("k", command: true, control: true))
        let data = try! JSONEncoder().encode(bindings)
        XCTAssertEqual(try JSONDecoder().decode(LaneShortcutBindings.self, from: data), bindings)
    }

    // MARK: Hosting with two windows

    private func window() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    private func host(_ session: AgentLaneSession, _ store: AgentLaneStore, _ place: TerminalPlace,
                      in window: NSWindow) -> TerminalContainer {
        let container = TerminalContainer()
        container.store = store
        container.place = place
        container.session = session
        container.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        // As TerminalHost does: Agents claims when it is made, a column once it is in a window.
        if place == .agents { container.claim(explicit: false) }
        window.contentView?.addSubview(container)
        return container
    }

    func testAColumnNeverTakesTheTerminalFromAnotherWindowByItself() {
        let store = makeStore()
        let session = store.sessions["a"]!
        let one = window(), two = window()
        let first = host(session, store, .column, in: one)
        XCTAssertTrue(session.view.superview === first)
        let second = host(session, store, .column, in: two)
        XCTAssertTrue(session.view.superview === first, "the first keeps it")
        XCTAssertTrue(second.showsPlaceholder, "the other says where it is, with Show Here")
        second.claim(explicit: false)
        XCTAssertTrue(session.view.superview === first, "a redraw does not take it")

        second.claim(explicit: true)                        // Show Here
        XCTAssertTrue(session.view.superview === second)
        XCTAssertTrue(first.showsPlaceholder)
        first.claim(explicit: false)
        XCTAssertTrue(session.view.superview === second, "no fight: it stays where the person put it")
        store.detachAll()
    }

    func testAgentsTakesFromAColumnThatOnlyFollowedButNotFromShowHere() {
        let store = makeStore()
        let session = store.sessions["a"]!
        let one = window(), two = window()
        let column = host(session, store, .column, in: one)
        let agents = host(session, store, .agents, in: two)
        XCTAssertTrue(session.view.superview === agents, "Agents is the chat's home")
        XCTAssertTrue(column.showsPlaceholder)
        column.claim(explicit: true)
        XCTAssertTrue(session.view.superview === column)
        agents.claim(explicit: false)
        XCTAssertTrue(session.view.superview === column, "Show Here holds against Agents' redraws")
        XCTAssertTrue(agents.showsPlaceholder)
        store.detachAll()
    }

    func testSwitchingBetweenATabAndAgentsReHostsInTheSameWindow() {
        let store = makeStore()
        let session = store.sessions["a"]!
        let one = window(), two = window()
        let column = host(session, store, .column, in: one)
        column.claim(explicit: true)
        let agents = host(session, store, .agents, in: one)
        XCTAssertTrue(session.view.superview === agents, "same window: Agents mode takes it, even from Show Here")
        agents.removeFromSuperview()                        // back to the tab: Agents goes
        column.retake()
        XCTAssertTrue(session.view.superview === column)
        // A column in the other window was waiting; it takes the view once this window lets it go.
        let other = host(session, store, .column, in: two)
        XCTAssertTrue(other.showsPlaceholder)
        column.removeFromSuperview()
        XCTAssertTrue(session.view.superview === other)
        store.detachAll()
    }

    func testTwoAgentsWindowsBehaveAsTheyAlwaysHave() {
        let store = makeStore()
        let session = store.sessions["a"]!
        let one = window(), two = window()
        let first = host(session, store, .agents, in: one)
        let second = host(session, store, .agents, in: two)
        XCTAssertTrue(session.view.superview === second, "the latest Agents pane takes it, as before")
        first.claim(explicit: false)
        XCTAssertTrue(session.view.superview === first)
        store.detachAll()
    }

    func testReHostingKeepsTheSameTerminal() {
        let store = makeStore()
        let session = store.sessions["a"]!
        let view = session.view
        let one = window()
        let agents = host(session, store, .agents, in: one)
        let column = host(session, store, .column, in: one)
        XCTAssertTrue(view.superview === column)
        agents.claim(explicit: false)
        XCTAssertTrue(view === session.view && view.superview === agents, "one view, moved: nothing is made again")
        store.detachAll()
    }

    func testTheWindowMinimumMakesRoomForTheColumnOnlyWhileItShows() {
        XCTAssertEqual(ChatBesideTabs.windowMinimumWidth(base: 800, shown: false), 800)
        XCTAssertEqual(ChatBesideTabs.windowMinimumWidth(base: 800, shown: true), 800 + ChatBesideTabs.minimumWidth + 1)
    }

    func testAgentsModeKeepsTheTerminalUsableBesideATrailingColumn() {
        XCTAssertEqual(ChatBesideTabs.agentsWindowMinimumWidth(base: 800, sidebar: 380, column: nil, screen: 1800), 800)
        // Room on the screen: about 80 columns.
        XCTAssertEqual(ChatBesideTabs.agentsWindowMinimumWidth(base: 800, sidebar: 380, column: 280, screen: 1800),
                       380 + 280 + 2 + ChatBesideTabs.agentsTerminalComfortableWidth)
        // A small screen: never under the floor.
        XCTAssertEqual(ChatBesideTabs.agentsWindowMinimumWidth(base: 800, sidebar: 380, column: 280, screen: 1200),
                       380 + 280 + 2 + ChatBesideTabs.agentsTerminalMinimumWidth)
    }

    func testAtTheWindowMinimumTheTabKeepsTheAppsOwnMinimum() {
        // An app whose tab needs 884 points, in a window at its minimum with the chat open.
        let available = ChatBesideTabs.windowMinimumWidth(base: 884, shown: true)
        XCTAssertEqual(ChatBesideTabs.columnWidth(saved: 440, available: available, tabMinimum: 884),
                       ChatBesideTabs.minimumWidth)
        XCTAssertEqual(ChatBesideTabs.columnWidth(saved: 500, available: 1600, tabMinimum: 884), 500)
    }
}
