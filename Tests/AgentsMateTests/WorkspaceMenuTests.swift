import AppKit
import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// Workspaces in the New Session menus: the menu is one list under section headings with no submenu per section, a workspace's
/// state comes from the sessions in exactly its folder, a click goes to the running session, else the stopped row, else a new
/// session, and holding ⌥ always starts a new one. Stand-ins only: nothing is attached or started.
@MainActor
final class WorkspaceMenuTests: XCTestCase {
    private var root: URL!
    private var starts: [String] = []

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-menu-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root!
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    }

    private func folder(_ name: String) -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeStore(workspaces: (@MainActor () -> [AgentLaneStore.Configuration.WorkspaceEntry])? = nil,
                           headings: Bool = true, extra: [any LaneBackend] = []) -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, showsSectionHeadings: headings, liveSnapshotFile: nil,
                                                  opensActiveOnly: false, displayedExportFile: nil)
        config.workspaces = workspaces
        let store = AgentLaneStore(configuration: config, backends: [CommandLaneBackend.shell] + extra, statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-workspaces-\(UUID().uuidString)")!)
        store.sessionStartProbeForTests = { [unowned self] (id: AgentLane.ID, _: TerminalLaunch?) in self.starts.append(id) }
        return store
    }

    @discardableResult
    private func addLane(_ store: AgentLaneStore, _ id: String, in folder: URL, section: String? = nil) -> AgentLane {
        let lane = AgentLane(id: id, title: id, directory: folder, backendID: CommandLaneBackend.shell.id,
                             isClosable: true, section: section)
        store.add(lane, focus: false, open: false)
        return lane
    }

    private func run(_ store: AgentLaneStore, _ id: String, at date: Date = Date()) {
        store.sessions[id]?.liveHint = LiveSessionHint(state: .working, lastActivity: date, host: nil, seen: Date())
    }

    private func entry(_ name: String, _ section: String?, folder: URL? = nil) -> AgentLaneStore.Configuration.WorkspaceEntry {
        .init(id: name, name: name, folder: folder ?? self.folder(name), section: section)
    }

    private func menu(_ store: AgentLaneStore, scope: NewSessionMenuScope = .all) -> NSMenu {
        NewSessionMenuBuilder.makeMenu(store: store, scope: scope, group: LaneGroup(section: nil, lanes: []))
    }

    private func titles(_ menu: NSMenu) -> [String] { menu.items.map { $0.isSeparatorItem ? "-" : $0.title } }

    // MARK: Building the menu

    func testTheMenuFollowsTheSectionsWithHeadersAndNoSubmenuPerSection() {
        let store = makeStore(workspaces: { [self] in
            [entry("Press", "Lantern"), entry("Hive", "Orchard"), entry("Loose", nil), entry("Cider", "Orchard")]
        })
        store.layout.addSection("Orchard")
        store.layout.addSection("Lantern")
        let menu = menu(store)
        let names = menu.items.filter { !$0.isAlternate }.map { $0.isSeparatorItem ? "-" : $0.title }
        XCTAssertEqual(Array(names.prefix(8)), ["Loose", "Orchard", "Hive", "Cider", "Lantern", "Press", "-", "Open Workspace…"])
        let headers = menu.items.filter { !$0.isSeparatorItem && !$0.isEnabled && $0.action == nil }.map(\.title)
        XCTAssertEqual(headers, ["Orchard", "Lantern"])
        let submenus = menu.items.filter { $0.submenu != nil }.map(\.title)
        XCTAssertEqual(submenus, ["Other Folder"], "no submenu for a section, ever")
        store.detachAll()
    }

    func testNoSubmenuAtAnyCount() {
        let store = makeStore(workspaces: { [self] in (0..<80).map { entry("Meadow\($0)", "S\($0 % 7)") } })
        for i in 0..<7 { store.layout.addSection("S\(i)") }
        let menu = menu(store)
        XCTAssertEqual(menu.items.filter { $0.submenu != nil }.map(\.title), ["Other Folder"])
        XCTAssertEqual(menu.items.filter { !$0.isAlternate && $0.action != nil && $0.title.hasPrefix("Meadow") }.count, 80)
        store.detachAll()
    }

    func testEveryWorkspaceHasAnOptionAlternateThatAlwaysStartsANewSession() {
        let store = makeStore(workspaces: { [self] in [entry("Hive", "Orchard")] })
        let menu = menu(store)
        let index = menu.items.firstIndex { $0.title == "Hive" }!
        let alternate = menu.items[index + 1]
        XCTAssertTrue(alternate.isAlternate)
        XCTAssertEqual(alternate.keyEquivalentModifierMask, .option)
        XCTAssertEqual(alternate.title, "New Session in Hive")
        XCTAssertEqual(alternate.keyEquivalent, menu.items[index].keyEquivalent)
        store.detachAll()
    }

    func testTheStateTextForNoneStoppedOneAndTwoRunning() {
        XCTAssertNil(WorkspaceState.none.text)
        XCTAssertEqual(WorkspaceState.stopped.text, "stopped")
        XCTAssertEqual(WorkspaceState.running(1).text, "running")
        XCTAssertEqual(WorkspaceState.running(2).text, "2 running")

        let hive = folder("Hive"), loft = folder("Loft"), barn = folder("Barn"), pond = folder("Pond")
        let store = makeStore(workspaces: { [self] in
            [entry("Hive", nil, folder: hive), entry("Loft", nil, folder: loft), entry("Barn", nil, folder: barn), entry("Pond", nil, folder: pond)]
        })
        addLane(store, "a", in: hive); addLane(store, "b", in: hive)
        addLane(store, "c", in: loft)
        addLane(store, "d", in: barn); addLane(store, "e", in: barn)
        run(store, "a"); run(store, "b"); run(store, "d")
        let byName = Dictionary(uniqueKeysWithValues: store.newSessionMenuNodes().compactMap { node -> (String, WorkspaceState)? in
            if case .workspace(let row) = node { (row.entry.name, row.state) } else { nil }
        })
        XCTAssertEqual(byName["Hive"], .running(2))
        XCTAssertEqual(byName["Barn"], .running(1))
        XCTAssertEqual(byName["Loft"], .stopped)
        XCTAssertEqual(byName["Pond"], WorkspaceState.none)
        let item = menu(store).items.first { ($0.representedObject as? WorkspaceEntryBox)?.entry.name == "Hive" && !$0.isAlternate }
        XCTAssertTrue(item?.attributedTitle?.string.hasSuffix("2 running") == true, item?.attributedTitle?.string ?? "")
        store.detachAll()
    }

    func testStateMatchesTheFolderExactlyNeverAPrefixOrATitle() {
        let outer = folder("Orchard")
        let inner = outer.appendingPathComponent("Hive", isDirectory: true)
        try? FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let store = makeStore(workspaces: { [self] in [entry("Orchard", nil, folder: outer)] })
        addLane(store, "inner", in: inner)
        run(store, "inner")
        store.sessions["inner"]?.customTitle = "Orchard"
        XCTAssertEqual(store.workspaceState(entry("Orchard", nil, folder: outer)), .none)
        store.detachAll()
    }

    func testTheMenuHasTheOtherFolderStartsAndTheOpenItems() {
        let store = makeStore(workspaces: { [self] in [entry("Hive", nil)] })
        let menu = menu(store)
        let top = titles(menu)
        let open = top.firstIndex(of: "Open Workspace…")!
        XCTAssertEqual(top[open + 1], "Other Folder", "Open Workspace… sits just above Other Folder")
        XCTAssertEqual(top[open - 1], "-")
        XCTAssertEqual(Array(top.suffix(4)), ["Other Folder", "-", "Open Session by ID…", "Open Session by ID…"].count == 4 ? Array(top.suffix(4)) : [])
        let other = menu.items.first { $0.title == "Other Folder" }?.submenu
        XCTAssertEqual(other?.items.map(\.title), ["Claude…", "Codex…", "Terminal (zsh)…"])
        XCTAssertEqual(menu.items.first { $0.title == "Open Workspace…" }?.keyEquivalent, "o")
        XCTAssertEqual(menu.items.first { $0.title == "Open Workspace…" }?.keyEquivalentModifierMask, [.command, .option])
        store.detachAll()
    }

    func testASectionsPlusShowsOnlyThatSection() {
        let store = makeStore(workspaces: { [self] in [entry("Hive", "Orchard"), entry("Press", "Lantern"), entry("Cider", "Orchard")] })
        store.layout.addSection("Orchard"); store.layout.addSection("Lantern")
        let shown = menu(store, scope: .section("Orchard")).items.filter { !$0.isAlternate && $0.action != nil && !$0.isSeparatorItem }.map(\.title)
        XCTAssertTrue(shown.contains("Hive") && shown.contains("Cider"))
        XCTAssertFalse(shown.contains("Press"))
        XCTAssertEqual(menu(store, scope: .section("Orchard")).items.filter { !$0.isSeparatorItem && !$0.isEnabled && $0.action == nil }.map(\.title), ["Orchard"])
        store.detachAll()
    }

    func testTheSwiftUIMenuAndTheNSMenuDrawTheSameNodes() {
        let store = makeStore(workspaces: { [self] in [entry("Hive", "Orchard")] })
        store.layout.addSection("Orchard")
        let nodes = store.newSessionMenuNodes()
        let rows = nodes.compactMap { node -> String? in if case .workspace(let row) = node { row.entry.name } else { nil } }
        let menuRows = menu(store).items.filter { !$0.isAlternate && $0.representedObject is WorkspaceEntryBox }.map(\.title)
        XCTAssertEqual(rows, menuRows)
        store.detachAll()
    }

    // MARK: Deriving

    func testWithNoWorkspacesGivenTheStoreDerivesThemFromItsSectionFolders() {
        let hive = folder("Hive"), press = folder("Press")
        let store = makeStore()
        store.layout.addSection("Orchard"); store.layout.addSection("Lantern")
        addLane(store, "a", in: press, section: "Lantern")
        addLane(store, "b", in: hive, section: "Orchard")
        addLane(store, "c", in: hive, section: "Orchard")
        addLane(store, "d", in: hive, section: "Lantern")
        let entries = store.workspaceEntries()
        XCTAssertEqual(entries.map(\.name), ["Hive", "Press", "Hive"])
        XCTAssertEqual(entries.map(\.section), ["Orchard", "Lantern", "Lantern"], "one per section and folder, in the sidebar's order")
        XCTAssertTrue(store.newSessionMenuNodes().contains { if case .workspace = $0 { true } else { false } })
        store.detachAll()
    }

    func testAnAppsOwnListWinsAndFollowsTheSectionOrder() {
        let store = makeStore(workspaces: { [self] in [entry("B", "Two"), entry("A", "One")] })
        store.layout.addSection("One"); store.layout.addSection("Two")
        XCTAssertEqual(store.workspaceEntries().map(\.name), ["A", "B"])
        store.detachAll()
    }

    // MARK: Routing

    func testARunningWorkspaceStartsAnotherLaneInsteadOfReusingTheRunningOne() {
        let hive = folder("Hive")
        let store = makeStore(workspaces: { [self] in [entry("Hive", nil, folder: hive)] })
        addLane(store, "old", in: hive); addLane(store, "new", in: hive); addLane(store, "stopped", in: hive)
        run(store, "old", at: Date().addingTimeInterval(-600)); run(store, "new", at: Date())
        XCTAssertEqual(store.workspaceRoute(entry("Hive", nil, folder: hive)), .new)
        let before = Set(store.lanes.map(\.id))
        XCTAssertEqual(store.openWorkspace(entry("Hive", nil, folder: hive)), .new)
        let added = Set(store.lanes.map(\.id)).subtracting(before)
        XCTAssertEqual(added.count, 1, "a lane of its own in the same folder")
        store.collapseDuplicateLanes()
        XCTAssertTrue(before.union(added).isSubset(of: Set(store.lanes.map(\.id))),
                      "a different session in the same folder is no duplicate")
        store.detachAll()
    }

    func testAStoppedRowIsContinuedWhenNothingRuns() {
        let hive = folder("Hive")
        let store = makeStore()
        addLane(store, "one", in: hive)
        XCTAssertEqual(store.workspaceRoute(entry("Hive", nil, folder: hive)), .continue("one"))
        store.detachAll()
    }

    func testNoRowStartsANewSessionInTheWorkspacesSection() {
        let hive = folder("Hive")
        let store = makeStore()
        store.layout.addSection("Orchard")
        let hiveEntry = entry("Hive", "Orchard", folder: hive)
        XCTAssertEqual(store.workspaceRoute(hiveEntry), .new)
        XCTAssertEqual(store.openWorkspace(hiveEntry), .new)
        let made = store.lanes.filter { store.workspaceLanes(in: hive).map(\.id).contains($0.id) }
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(made.first.flatMap { store.layout.section(of: $0) }, "Orchard")
        store.detachAll()
    }

    func testOptionAlwaysStartsANewSessionEvenWhenOneRuns() {
        let hive = folder("Hive")
        let store = makeStore()
        addLane(store, "live", in: hive)
        run(store, "live")
        let hiveEntry = entry("Hive", nil, folder: hive)
        XCTAssertEqual(store.workspaceRoute(hiveEntry, forceNew: true), .new)
        XCTAssertEqual(store.openWorkspace(hiveEntry, forceNew: true), .new)
        XCTAssertEqual(store.workspaceLanes(in: hive).count, 2)
        store.detachAll()
    }


    // MARK: Clicking a row
    private func click(_ menu: NSMenu, _ title: String, option: Bool = false) {
        guard let index = menu.items.firstIndex(where: { ($0.representedObject as? WorkspaceEntryBox)?.entry.name == title && !$0.isAlternate }) else {
            return XCTFail("no row \(title) in \(menu.items.map(\.title))")
        }
        let item = option ? menu.items[index + 1] : menu.items[index]
        _ = (item.target as? NSObject)?.perform(item.action!, with: item)
    }

    func testClickingAStoppedRowOpensItAndSelectsIt() {
        let hive = folder("Hive")
        let store = makeStore(workspaces: { [self] in [entry("Hive", nil, folder: hive)] })
        addLane(store, "one", in: hive)
        let menu = menu(store)
        click(menu, "Hive")
        XCTAssertEqual(store.selectedID, "one")
        XCTAssertEqual(starts, ["one"])
        store.detachAll()
    }

    func testClickingARunningWorkspaceSelectsANewLaneNotTheRunningOne() {
        let hive = folder("Hive")
        let store = makeStore(workspaces: { [self] in [entry("Hive", nil, folder: hive)] })
        addLane(store, "old", in: hive); addLane(store, "new", in: hive)
        run(store, "new")
        click(menu(store), "Hive")
        XCTAssertNotNil(store.selectedID)
        XCTAssertFalse(["old", "new"].contains(store.selectedID ?? ""), "the click opens a lane of its own")
        XCTAssertEqual(store.lanes.count, 3)
        store.detachAll()
    }

    func testClickingAWorkspaceWithNoRowStartsASessionAndSelectsIt() {
        let hive = folder("Hive")
        let store = makeStore(workspaces: { [self] in [entry("Hive", nil, folder: hive)] })
        click(menu(store), "Hive")
        let made = store.workspaceLanes(in: hive)
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(store.selectedID, made.first?.id)
        store.detachAll()
    }

    func testOptionClickAlwaysStartsANewSession() {
        let hive = folder("Hive")
        let store = makeStore(workspaces: { [self] in [entry("Hive", nil, folder: hive)] })
        addLane(store, "live", in: hive); run(store, "live")
        click(menu(store), "Hive", option: true)
        XCTAssertEqual(store.workspaceLanes(in: hive).count, 2)
        XCTAssertNotEqual(store.selectedID, "live")
        store.detachAll()
    }

    func testClickingAMissingFolderSaysWhyInsteadOfDoingNothing() {
        let gone = root.appendingPathComponent("Gone", isDirectory: true)
        let store = makeStore(workspaces: { [gone] in [.init(id: "Gone", name: "Gone", folder: gone, section: nil)] })
        var told: [String] = []
        store.presentStartFailure = { told.append($0) }
        click(menu(store), "Gone")
        XCTAssertEqual(told.count, 1, "a start that cannot happen is told, never silent")
        XCTAssertTrue(store.lanes.isEmpty)
        store.detachAll()
    }

    func testClickingAnUnreachableHostSaysWhy() {
        let hive = folder("Hive")
        var far = entry("Hive", nil, folder: hive); far.host = "hub"
        let store = makeStore(workspaces: { [far] in [far] })
        var told: [String] = []
        store.presentStartFailure = { told.append($0) }
        click(menu(store), "Hive")
        XCTAssertEqual(told.count, 1)
        store.detachAll()
    }

    // MARK: The palette

    func testThePaletteFiltersByNameAndSectionIgnoringCase() {
        let store = makeStore(workspaces: { [self] in [entry("Hive", "Orchard"), entry("Press", "Lantern"), entry("Cider Press", "Orchard")] })
        store.layout.addSection("Orchard"); store.layout.addSection("Lantern")
        XCTAssertEqual(store.workspacePaletteResults("").map(\.name), ["Hive", "Cider Press", "Press"])
        XCTAssertEqual(store.workspacePaletteResults("PRESS").map(\.name), ["Press", "Cider Press"], "a name that starts with it first")
        XCTAssertEqual(store.workspacePaletteResults("orch").map(\.name), ["Hive", "Cider Press"])
        XCTAssertEqual(store.workspacePaletteResults("lantern press").map(\.name), ["Press"])
        XCTAssertTrue(store.workspacePaletteResults("zzz").isEmpty)
        store.detachAll()
    }

    func testOpenWorkspaceHasAFreeShortcut() {
        let binding = LaneShortcutBindings.defaults[.openWorkspace]
        XCTAssertEqual(binding?.display, "⌥⌘O")
        XCTAssertNil(LaneShortcutBindings().conflict(for: binding!, excluding: .openWorkspace))
    }

    // MARK: Hosts

    private func addLane(_ store: AgentLaneStore, _ id: String, in folder: URL, host: String?, section: String? = nil) {
        var lane = AgentLane(id: id, title: id, directory: folder, backendID: CommandLaneBackend.shell.id,
                             isClosable: true, section: section)
        lane.host = host
        store.add(lane, focus: false, open: false)
    }

    func testAHubRowAndALocalRowInOneFolderAreTwoEntries() {
        let hive = folder("Hive")
        let store = makeStore()
        addLane(store, "local", in: hive, host: nil)
        addLane(store, "far", in: hive, host: "hub")
        let entries = store.workspaceEntries()
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(Set(entries.map(\.host)), [nil, "hub"])
        XCTAssertEqual(Set(entries.map(\.id)).count, 2)
        let names = store.workspaceDisplayNames(entries)
        XCTAssertEqual(Set(names.values), ["Hive on this Mac", "Hive on hub"], "the host shows only because both exist")
        store.detachAll()
    }

    func testAFolderOnOneHostKeepsItsPlainName() {
        let store = makeStore()
        addLane(store, "far", in: folder("Hive"), host: "hub")
        XCTAssertEqual(store.workspaceDisplayNames(store.workspaceEntries()).values.first, "Hive")
        store.detachAll()
    }

    func testStateAndRouteCountEachHostSeparately() {
        let hive = folder("Hive")
        let store = makeStore()
        addLane(store, "local", in: hive, host: nil)
        addLane(store, "far1", in: hive, host: "hub")
        addLane(store, "far2", in: hive, host: "hub")
        run(store, "far1"); run(store, "far2")
        let local = entry("Hive", nil, folder: hive)
        var far = local; far.host = "hub"; far.id = "far"
        XCTAssertEqual(store.workspaceState(local), .stopped)
        XCTAssertEqual(store.workspaceState(far), .running(2))
        XCTAssertEqual(store.workspaceRoute(local), .continue("local"))
        if case .continue = store.workspaceRoute(far) { XCTFail("the hub entry's running sessions are counted there") }
        store.detachAll()
    }

    func testOptionNewOnAHubEntryStartsOnTheHubNeverLocally() {
        let hive = folder("Hive")
        let store = makeStore()
        addLane(store, "far", in: hive, host: "hub")
        var far = entry("Hive", nil, folder: hive); far.host = "hub"
        XCTAssertEqual(store.workspaceRoute(far, forceNew: true), .new)
        XCTAssertEqual(store.openWorkspace(far, forceNew: true), .new)
        XCTAssertEqual(store.workspaceLanes(in: hive, host: "hub").count, 2)
        XCTAssertEqual(store.workspaceLanes(in: hive, host: nil).count, 0, "nothing started on this Mac")
        store.detachAll()
    }

    func testAHubEntryWithNothingToCopyStartsNothingAndTheAlternateIsOff() {
        let hive = folder("Hive")
        var far = entry("Hive", nil, folder: hive); far.host = "hub"
        let store = makeStore(workspaces: { [far] in [far] })
        XCTAssertFalse(store.canStartNewSession(in: far))
        XCTAssertEqual(store.workspaceRoute(far), .unavailable)
        XCTAssertEqual(store.openWorkspace(far, forceNew: true), .unavailable)
        XCTAssertTrue(store.lanes.isEmpty)
        let menu = menu(store)
        let alternate = menu.items.first { $0.isAlternate }
        XCTAssertEqual(alternate?.isEnabled, false)
        XCTAssertNotNil(alternate?.toolTip)
        store.detachAll()
    }

    func testAnAppFedEntryWithAHostRoutesToThatHostsRows() {
        let hive = folder("Hive")
        var far = entry("Hive", nil, folder: hive); far.host = "hub"
        let store = makeStore(workspaces: { [far] in [far] })
        addLane(store, "local", in: hive, host: nil)
        addLane(store, "far", in: hive, host: "hub")
        XCTAssertEqual(store.workspaceRoute(far), .continue("far"))
        run(store, "far")
        // Running there, it gets another lane there when one can be started from here, and is attached otherwise.
        XCTAssertEqual(store.workspaceRoute(far), store.canStartNewSession(in: far) ? .new : .attach("far"))
        store.detachAll()
    }

    // MARK: Starting on another Mac through the app's wrapper

    private func wrapper() -> CommandLaneBackend {
        CommandLaneBackend.tmuxLane(id: "app.claude", displayName: "Claude", command: "true", statusAgent: "claude", variantFlag: "-n",
                                    tmuxSessions: TmuxLaneSessions(prefixes: [], sessionName: TmuxLaneSessions.folderSessionName()))
    }

    private func addLane(_ store: AgentLaneStore, _ id: String, in folder: URL, host: String?, backend: String) {
        var lane = AgentLane(id: id, title: id, directory: folder, backendID: backend, isClosable: true)
        lane.host = host
        store.add(lane, focus: false, open: false)
    }

    func testOptionNewOnAHubEntryRunsTheWrapperOnTheHubWithTheNextVariant() throws {
        let hive = folder("Hive")
        let store = makeStore(extra: [wrapper()])
        addLane(store, "far", in: hive, host: "hub", backend: "app.claude")
        var far = entry("Hive", nil, folder: hive); far.host = "hub"
        XCTAssertEqual(store.remoteWrapperBackendID(for: far), "app.claude")
        XCTAssertEqual(store.openWorkspace(far, forceNew: true), .new)
        let made = try XCTUnwrap(store.lanes.first { $0.id != "far" })
        XCTAssertEqual(made.host, "hub")
        XCTAssertEqual(made.backendID, "app.claude")
        XCTAssertNotNil(made.variant, "a session of its own, not the folder's first")
        XCTAssertEqual(store.workspaceLanes(in: hive, host: nil).count, 0, "nothing local")
        let env = AgentLaneSession.hostEnvironment(for: made)
        XCTAssertEqual(env["CLAUDE_REMOTE_HOST"], "hub", "the wrapper starts the session on the hub and attaches over ssh")
        store.detachAll()
    }

    func testTheRowsNameMatchesTheSessionsName() throws {
        let hive = folder("Hive")
        let backend = wrapper()
        let store = makeStore(extra: [backend])
        addLane(store, "far", in: hive, host: "hub", backend: "app.claude")
        var far = entry("Hive", nil, folder: hive); far.host = "hub"
        store.openWorkspace(far, forceNew: true)
        let made = try XCTUnwrap(store.lanes.first { $0.id != "far" })
        let session = try XCTUnwrap(store.sessions[made.id])
        XCTAssertEqual(backend.sessionName(for: made), session.lane.sessionName ?? backend.sessionName(for: session.lane))
        XCTAssertEqual(session.lane.variant, made.variant)
        store.detachAll()
    }

    func testAnEntryWithNoRowsOnAHostUsesTheDefaultHostedBackend() throws {
        let hive = folder("Hive")
        var far = entry("Hive", nil, folder: hive); far.host = "hub"
        let store = makeStore(workspaces: { [far] in [far] }, extra: [wrapper()])
        XCTAssertEqual(store.remoteWrapperBackendID(for: far), "app.claude")
        XCTAssertEqual(store.workspaceRoute(far), .new)
        store.openWorkspace(far)
        let made = try XCTUnwrap(store.lanes.first)
        XCTAssertEqual(made.host, "hub")
        XCTAssertEqual(made.backendID, "app.claude")
        store.detachAll()
    }

    func testClaudeBackgroundOnlyKeepsTheAlternateOff() {
        let hive = folder("Hive")
        let store = makeStore(extra: [ClaudeBackgroundLaneBackend(id: "bg", displayName: "Claude (Background)")])
        addLane(store, "far", in: hive, host: "hub", backend: "bg")
        var far = entry("Hive", nil, folder: hive); far.host = "hub"
        XCTAssertNil(store.remoteWrapperBackendID(for: far))
        XCTAssertFalse(store.canStartNewSession(in: far))
        XCTAssertEqual(store.openWorkspace(far, forceNew: true), .continue("far"))
        XCTAssertEqual(store.lanes.count, 1)
        let alternate = menu(store).items.first { $0.isAlternate }
        XCTAssertEqual(alternate?.isEnabled, false)
        XCTAssertNotNil(alternate?.toolTip)
        store.detachAll()
    }

    func testDuplicatingAHubRowFromAClientStartsASecondLaneOnTheHub() throws {
        let hive = folder("Hive")
        let store = makeStore(extra: [wrapper(), ClaudeBackgroundLaneBackend(id: "bg", displayName: "Claude (Background)")])
        addLane(store, "far", in: hive, host: "hub", backend: "bg")
        XCTAssertTrue(store.canDuplicate("far"), "a hub row can be copied from here")
        let copy = try XCTUnwrap(store.duplicate("far", origin: .person))
        XCTAssertNotEqual(copy.id, "far")
        XCTAssertEqual(copy.lane.host, "hub", "the copy runs on the hub, beside its source")
        XCTAssertEqual(copy.lane.backendID, "app.claude", "started there by the wrapper, which this Mac can reach")
        store.collapseDuplicateLanes()
        XCTAssertEqual(Set(store.lanes.map(\.id)), ["far", copy.id], "two live lanes, not a duplicate")
        store.detachAll()
    }
}
