import SwiftUI
import XCTest
@testable import AgentsMate

@MainActor
final class AgentsSegmentTests: XCTestCase {
    private func tabs(_ titles: [String]) -> [CollapsingTab<String>] {
        titles.map { CollapsingTab(id: $0, title: $0, systemImage: "circle") }
    }

    func testAgentsIsTheFirstSegmentWithTheAgentsIcon() throws {
        let agent = AgentsToolbarAgent(isOn: false) {}
        let segments = AgentsSegments.tabs(agent: agent, tabs(["One", "Two"]))
        XCTAssertEqual(segments.map(\.title), ["Agents", "One", "Two"])
        XCTAssertEqual(segments.first?.id, .agents)
        XCTAssertEqual(segments.first?.icon, AgentsToolbar.agentsIcon)
    }

    func testANilAgentLeavesNoAgentsSegment() {
        let segments = AgentsSegments.tabs(agent: nil, tabs(["One", "Two"]))
        XCTAssertEqual(segments.map(\.title), ["One", "Two"])
        XCTAssertFalse(segments.contains { $0.id == .agents })
        XCTAssertEqual(AgentsSegments.tabs(agent: nil, tabs(["One"])).count, 1, "one segment draws no bar")
        XCTAssertEqual(AgentsSegments.tabs(agent: AgentsToolbarAgent(isOn: false) {}, tabs(["One"])).count, 2,
                       "Agents counts toward the bar")
    }

    func testAgentsIsTheOnlySelectedSegmentWhileItIsOn() {
        XCTAssertEqual(AgentsSegments.selected(agent: AgentsToolbarAgent(isOn: true) {}, "Two"), .agents)
        XCTAssertEqual(AgentsSegments.selected(agent: AgentsToolbarAgent(isOn: false) {}, "Two"), .tab("Two"))
        XCTAssertEqual(AgentsSegments.selected(agent: nil, "Two"), .tab("Two"))
    }

    func testChoosingAgentsEntersOnceOnAllAgentsAndDoesNothingWhileOn() {
        let store = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil,
                                                         findsDetachedSessions: false, sharedLanes: nil,
                                                         liveSnapshotFile: nil, opensActiveOnly: false,
                                                         displayedExportFile: nil),
                                   backends: [CommandLaneBackend.shell], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-seg-\(UUID().uuidString)")!)
        store.sync(lanes: [AgentLane(id: "a", title: "A", backendID: "shell")])
        store.open("a")
        var toggles = 0
        var selection = "One"
        let binding = Binding(get: { selection }, set: { selection = $0 })
        let off = AgentsToolbarAgent(isOn: false, store: store) { toggles += 1 }
        AgentsSegments.choose(.agents, agent: off, selection: binding, onSelect: { XCTFail("not a tab") })
        XCTAssertEqual(toggles, 1)
        XCTAssertTrue(store.isHomeShown, "entering opens All Agents")
        let on = AgentsToolbarAgent(isOn: true, store: store) { toggles += 1 }
        AgentsSegments.choose(.agents, agent: on, selection: binding, onSelect: { XCTFail("not a tab") })
        XCTAssertEqual(toggles, 1, "Agents while on does nothing")
        XCTAssertEqual(selection, "One")
        store.detachAll()
    }

    func testChoosingATabWhileAgentsIsOnLeavesThroughOnSelectEvenForTheOpenTab() {
        var toggles = 0
        var left = 0
        var selection = "One"
        let binding = Binding(get: { selection }, set: { selection = $0 })
        let on = AgentsToolbarAgent(isOn: true) { toggles += 1 }
        AgentsSegments.choose(.tab("One"), agent: on, selection: binding, onSelect: { left += 1 })
        XCTAssertEqual(left, 1, "the previously open tab leaves Agents too, though the binding does not change")
        AgentsSegments.choose(.tab("Two"), agent: on, selection: binding, onSelect: { left += 1 })
        XCTAssertEqual(left, 2)
        XCTAssertEqual(selection, "Two")
        XCTAssertEqual(toggles, 0, "no second toggle that would turn Agents back on")
    }

    func testTheReservedWidthFitsEverySelectedTabAndDoesNotDependOnIt() {
        let titles = ["Agents", "Development", "Projects", "Inventory", "Identity", "Tenant", "Servers", "Network"]
        for available in [CGFloat(45), 400, 2000] {
            let reserved = CollapsingTabLayout.reservedWidth(titles: titles, availableWidth: available)
            let collapses = CollapsingTabLayout.collapsesForAnySelection(titles: titles, availableWidth: available)
            for selected in titles {
                let bar = collapses
                    ? CollapsingTabLayout.collapsedWidth(titles: titles, selected: selected)
                        + CollapsingTabLayout.hoverAllowance(titles: titles, selected: selected)
                    : CollapsingTabLayout.fullWidth(titles: titles, selected: selected)
                XCTAssertLessThanOrEqual(bar, reserved, "\(selected) at \(available) fits what is reserved")
            }
        }
    }

    func testTheStripRendersEveryState() throws {
        let items = ["Development", "Projects", "Inventory"].map { CollapsingTab(id: $0, title: $0, systemImage: "circle") }
        for on in [false, true] {
            let strip = AgentsToolbarStrip(agent: AgentsToolbarAgent(isOn: on) {}, tabs: items, selection: "Development",
                                           width: 1400, hovered: nil, search: ("Search everything", "⌘K"),
                                           sidebarToggle: true) { EmptyView() }
            let renderer = ImageRenderer(content: strip)
            renderer.scale = 1
            XCTAssertEqual(try XCTUnwrap(renderer.nsImage).size.width, 1400)
        }
    }

    func testTheAgentsModeCommandTogglesAndTitlesItself() {
        var on = false
        var toggles = 0
        let command = AgentsModeSwitch(isOn: { on }) { toggles += 1; on.toggle() }
        XCTAssertEqual(command.title, "Work with Agents")
        command.perform()
        XCTAssertTrue(on)
        XCTAssertEqual(command.title, "Leave Agents")
        command.perform()
        XCTAssertFalse(on)
        XCTAssertEqual(toggles, 2)
    }
}

@MainActor
final class NewSessionMenuTests: XCTestCase {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("am-main-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func store(mainFolder: URL?, name: String? = nil, wrapper: String = "claude-wrapper",
                       extra: [any LaneBackend] = []) -> AgentLaneStore {
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false,
                                                  displayedExportFile: nil, mainFolder: mainFolder, mainFolderName: name)
        let claude = CommandLaneBackend.tmuxLane(id: "app.claude", displayName: "Claude", command: wrapper,
                                                 statusAgent: "claude", variantFlag: "-n",
                                                 tmuxSessions: TmuxLaneSessions(prefixes: [], sessionName: TmuxLaneSessions.folderSessionName()))
        return AgentLaneStore(configuration: config, backends: [claude, CommandLaneBackend.shell] + extra, statusFeed: nil,
                              defaults: UserDefaults(suiteName: "agentsmate-menu-\(UUID().uuidString)")!)
    }

    private func hasMainFolder(_ entries: [NewSessionMenuEntry]) -> Bool {
        entries.contains { if case .mainFolder = $0 { true } else { false } }
    }

    func testTheMenuIsOneListWithTheMainFolderItemFirst() throws {
        let store = store(mainFolder: try folder(), name: "Home")
        let entries = store.newSessionMenuEntries()
        XCTAssertEqual(entries.first, .mainFolder(title: "Default Agent in Home"))
        XCTAssertTrue(entries.contains(.agent(.claude, backendID: "app.claude")))
        XCTAssertTrue(entries.contains(.terminal))
        XCTAssertFalse(hasMainFolder(store.newSessionMenuEntries(includingMainFolder: false)))
        store.detachAll()
    }

    func testNoMainFolderOrAMissingOneHidesTheItem() {
        XCTAssertFalse(hasMainFolder(store(mainFolder: nil).newSessionMenuEntries()))
        let missing = store(mainFolder: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)"))
        XCTAssertNil(missing.mainFolderItemTitle)
        XCTAssertFalse(hasMainFolder(missing.newSessionMenuEntries()))
    }

    func testTheItemTakesTheFolderNameWithoutAGivenName() throws {
        let dir = try folder()
        XCTAssertEqual(store(mainFolder: dir).mainFolderItemTitle, "Default Agent in \(dir.lastPathComponent)")
    }

    private func dividers(_ entries: [NewSessionMenuEntry]) -> [Int] {
        entries.indices.dropFirst().filter { NewSessionMenuItems.divides(entries[$0 - 1], entries[$0]) }
    }

    func testTheMenuNamesAgentsAndNeverHowTheyAreHosted() throws {
        let tmux = CommandLaneBackend.tmuxLane(id: "app.codex", displayName: "Codex (tmux)", command: "codex-wrapper",
                                               statusAgent: "codex", variantFlag: "-n",
                                               tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-")))
        let store = store(mainFolder: try folder(), name: "Home",
                          extra: [tmux, ClaudeBackgroundLaneBackend(id: "bg", displayName: "Claude (background)")])
        let entries = store.newSessionMenuEntries(includingSections: true)
        XCTAssertEqual(entries.map(\.title), ["Default Agent in Home", "Claude…", "Codex…", "Terminal (zsh)…",
                                              "Open Past Session…", "Open Session by ID…"])
        for entry in entries { for word in ["tmux", "background", "remote", "direct"] { XCTAssertFalse(entry.title.lowercased().contains(word)) } }
        XCTAssertEqual(dividers(entries), [1, 4])
        XCTAssertEqual(store.newSessionMenuEntries(includingMainFolder: false, startsOnly: true).map(\.title), ["Claude…", "Codex…", "Terminal (zsh)…"])
        store.detachAll()
    }

    func testHostingDecidesWhichBackendClaudeStartsOn() throws {
        // An installed wrapper, so the persistent backend is not set aside as missing on a Mac without it.
        let store = store(mainFolder: nil, wrapper: "true", extra: [ClaudeBackgroundLaneBackend(id: "bg")])
        XCTAssertEqual(store.newSessionBackendID(forAgent: .claude), "bg", "automatic runs Claude in the background")
        store.newSessionHosting = .persistent
        XCTAssertEqual(store.newSessionBackendID(forAgent: .claude), "app.claude")
        store.newSessionHosting = .background
        XCTAssertEqual(store.newSessionBackendID(forAgent: .claude), "bg")
        XCTAssertTrue(store.newSessionMenuEntries().contains(.agent(.claude, backendID: "bg")))
        store.newSessionHosting = .direct
        XCTAssertEqual(store.newSessionBackendID(forAgent: .claude), "bg", "no direct backend: falls back to Automatic, a background session")
        XCTAssertNil(store.newSessionBackendID(forAgent: .codex), "the app has no Codex backend of its own")
        XCTAssertEqual(store.menuBackendID(forAgent: .codex), "agentsmate.codex", "the menu still offers it, on a standard backend")
        store.detachAll()
    }

    private func storeWithoutShell(offering: Bool, registering shell: Bool) -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false,
                                                  displayedExportFile: nil)
        config.offersAllAgentsEverywhere = offering
        let claude = CommandLaneBackend.tmuxLane(id: "app.claude", displayName: "Claude", command: "claude-wrapper",
                                                 statusAgent: "claude", variantFlag: "-n",
                                                 tmuxSessions: TmuxLaneSessions(prefixes: [], sessionName: TmuxLaneSessions.folderSessionName()))
        return AgentLaneStore(configuration: config, backends: shell ? [claude, CommandLaneBackend.shell] : [claude], statusFeed: nil,
                              defaults: UserDefaults(suiteName: "agentsmate-menu-\(UUID().uuidString)")!)
    }

    func testShellEverywhereIsOneSwitch() {
        XCTAssertTrue(AgentLaneStore.Configuration(termProgram: "T").offersAllAgentsEverywhere, "on by default")
        XCTAssertTrue(storeWithoutShell(offering: true, registering: false).newSessionMenuEntries().contains(.terminal))
        XCTAssertFalse(storeWithoutShell(offering: false, registering: false).newSessionMenuEntries().contains(.terminal),
                       "off: only where the app registers a shell")
        XCTAssertTrue(storeWithoutShell(offering: false, registering: true).newSessionMenuEntries().contains(.terminal))
    }

    func testAListPlusStartsInTheSelectedLanesSection() throws {
        let dir = try folder()
        let store = store(mainFolder: nil)
        store.sync(lanes: [AgentLane(id: "a", title: "A", directory: dir, backendID: "app.claude", section: "Ops"),
                           AgentLane(id: "b", title: "B", directory: dir, backendID: "app.claude")])
        store.selectedID = "a"
        XCTAssertEqual(store.newSessionGroupForSelection.section, "Ops")
        XCTAssertEqual(store.newSessionGroupForSelection.lanes.map(\.id), ["a"])
        store.selectedID = "b"
        XCTAssertNil(store.newSessionGroupForSelection.section)
        store.selectedID = nil
        XCTAssertNil(store.newSessionGroupForSelection.section, "no lane selected: no section")
        store.detachAll()
    }

    func testASavedDirectChoiceStaysAndOnlyAutomaticFollowsTheDefaultRule() {
        let codexRemote = CommandLaneBackend.tmuxLane(id: "app.codex", displayName: "Codex", command: "true",
                                                      statusAgent: "codex", variantFlag: "-n",
                                                      tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-")))
        var direct = CommandLaneBackend(id: "app.codex-direct", displayName: "Codex", command: "true", returnsToShell: true,
                                        statusAgent: "codex")
        direct.codexBypassesHookTrust = true
        let store = store(mainFolder: nil, extra: [codexRemote, direct])
        XCTAssertEqual(store.newSessionBackendID(forAgent: .codex), "app.codex", "automatic: tmux")
        store.newSessionAgent = .codexDirect
        XCTAssertEqual(store.newSessionBackendID(forAgent: .codex), "app.codex-direct", "a saved direct choice stays")
        store.newSessionAgent = nil
        store.newSessionHosting = .direct
        XCTAssertEqual(store.newSessionBackendID(forAgent: .codex), "app.codex-direct", "so does a Sessions Run As choice")
        store.detachAll()
    }

    func testAnAgentTheAppDoesNotAllowIsStillOffered() throws {
        let store = store(mainFolder: nil)
        store.configuration.allowedAgents = [.claude]
        XCTAssertEqual(store.newSessionMenuEntries().map(\.title), ["Claude…", "Codex…", "Terminal (zsh)…"],
                       "allowedAgents no longer hides a menu item")
        XCTAssertNil(store.backend(id: "agentsmate.codex"), "drawing the menu registers nothing")
        store.configuration.offersAllAgentsEverywhere = false
        XCTAssertEqual(store.newSessionMenuEntries().map(\.title), ["Claude…", "Terminal (zsh)…"], "off: only what the app registered")
    }

    func testAStandardClaudeBackendNeverDiscoversSessions() async throws {
        let store = store(mainFolder: nil)
        let claude = try XCTUnwrap(store.standardBackend(forAgent: .claude) as? ClaudeBackgroundLaneBackend)
        XCTAssertFalse(claude.discoversSessions)
        let found = await claude.discoverSessions()
        XCTAssertTrue(found.isEmpty, "no Detached sweep and no found rows from a fallback backend")
        let codex = try XCTUnwrap(store.standardBackend(forAgent: .codex) as? CommandLaneBackend)
        XCTAssertNil(codex.tmuxSessions, "direct Codex lists nothing")
        store.detachAll()
    }

    func testCodexRunsInTmuxOnlyWhenTheAppSuppliesAWrapper() async throws {
        let store = store(mainFolder: nil)
        let direct = try XCTUnwrap(store.standardBackend(forAgent: .codex) as? CommandLaneBackend)
        XCTAssertEqual(direct.command, "codex")
        XCTAssertFalse(direct.keepsRunningWhenDetached)
        store.configuration.codexTmuxCommand = "wrapper-for-codex"
        store.configuration.codexTmuxSessionPrefix = "cdx-"
        let tmux = try XCTUnwrap(store.standardBackend(forAgent: .codex) as? CommandLaneBackend)
        XCTAssertEqual(tmux.command, "wrapper-for-codex")
        XCTAssertTrue(tmux.keepsRunningWhenDetached)
        XCTAssertEqual(tmux.statusAgent, "codex")
        let sessions = try XCTUnwrap(tmux.tmuxSessions)
        XCTAssertEqual(sessions.sessionName?(AgentLane(id: "x", title: "x", directory: URL(fileURLWithPath: "/w/Thimble"), backendID: "i")), "cdx-thimble")
        store.register(tmux)
        XCTAssertEqual(store.agentHosting(ofBackend: tmux.id)?.hosting, .persistent)
        store.detachAll()
    }

    func testAMissingProgramDisablesTheItemInsteadOfHidingIt() {
        let store = store(mainFolder: nil)
        let reason = store.newSessionUnavailableReason(forAgent: .codex, backendID: "agentsmate.codex")
        XCTAssertTrue(LaunchLine.isInstalled("codex") ? reason == nil : reason == "Codex can't start here: codex isn't installed on this Mac.")
        XCTAssertNotNil(store.newSessionUnavailableReason(forAgent: .claude, backendID: "app.claude"), "claude-wrapper is not a real command")
    }

    func testOpenSessionByIDIsLastWhenABackgroundBackendIsThere() throws {
        let store = store(mainFolder: try folder(), extra: [ClaudeBackgroundLaneBackend(id: "bg")])
        XCTAssertEqual(store.newSessionMenuEntries().last, .openSessionByID)
    }
}

/// The main folder item only ever starts a session of its own.
@MainActor
final class MainFolderSessionTests: XCTestCase {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("am-main-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func tmux(_ id: String, flag: String? = "-n") -> CommandLaneBackend {
        .tmuxLane(id: id, displayName: id, command: "\(id)-wrapper", statusAgent: "claude", variantFlag: flag,
                  tmuxSessions: TmuxLaneSessions(prefixes: [], sessionName: TmuxLaneSessions.folderSessionName()))
    }

    private func store(_ dir: URL, backends: [any LaneBackend], rows: [AgentLane] = []) -> AgentLaneStore {
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false,
                                                  displayedExportFile: nil, mainFolder: dir)
        let defaults = UserDefaults(suiteName: "agentsmate-main-\(UUID().uuidString)")!
        let store = AgentLaneStore(configuration: config, backends: backends, statusFeed: nil, defaults: defaults)
        // The wrappers here are not installed, so name the default backend.
        defaults.set(backends[0].id, forKey: store.keys.newLaneBackend)
        store.sync(lanes: rows)
        return store
    }

    private func assertOwnStart(_ lane: AgentLane, existing: [String], backend: CommandLaneBackend,
                                file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertFalse(existing.contains(lane.id), "a lane id of its own", file: file, line: line)
        XCTAssertNotNil(UUID(uuidString: lane.id), file: file, line: line)
        let variant = try XCTUnwrap(lane.variant, "always an explicit variant", file: file, line: line)
        XCTAssertNotEqual(variant, "1", "never the plain name", file: file, line: line)
        XCTAssertTrue(lane.startsNewSession, file: file, line: line)
        let launch = backend.launch(for: lane, shell: "/bin/zsh").arguments.joined(separator: " ")
        XCTAssertTrue(launch.contains("-n '\(variant)'"), launch, file: file, line: line)
        let env = AgentLaneSession.laneEnvironment(for: lane)
        XCTAssertEqual(env["AGENTSMATE_LANE"], lane.id, file: file, line: line)
        XCTAssertEqual(env["AGENTSMATE_LANE_FRESH"], "1", file: file, line: line)
        XCTAssertNil(lane.sessionName, "never attaches a session by name", file: file, line: line)
        XCTAssertNil(lane.agentSessionID, file: file, line: line)
    }

    func testAFolderWithNoRowStillGetsAnExplicitVariant() throws {
        let dir = try folder()
        let backend = tmux("app.claude")
        let store = store(dir, backends: [backend])
        let lane = try XCTUnwrap(store.independentLane(in: dir, group: nil))
        try assertOwnStart(lane, existing: [], backend: backend)
        store.detachAll()
    }

    func testAClosedRowsVariantIsNotReused() throws {
        let dir = try folder()
        let backend = tmux("app.claude")
        var closed = AgentLane(id: "closed", title: "C", directory: dir, backendID: "app.claude", isClosable: true)
        closed.variant = "2"
        let store = store(dir, backends: [backend], rows: [closed])
        store.close("closed")
        let lane = try XCTUnwrap(store.independentLane(in: dir, group: nil))
        XCTAssertNotEqual(lane.variant, "2")
        try assertOwnStart(lane, existing: ["closed"], backend: backend)
        store.detachAll()
    }

    func testARowOnAnotherBackendInTheFolderDoesNotChangeTheRules() throws {
        let dir = try folder()
        let claude = tmux("app.claude")
        let other = tmux("app.codex")
        let row = AgentLane(id: "row", title: "R", directory: dir, backendID: "app.codex")
        let store = store(dir, backends: [claude, other], rows: [row])
        let lane = try XCTUnwrap(store.independentLane(in: dir, group: nil))
        XCTAssertEqual(lane.backendID, store.newSessionPlan(in: dir).backendID)
        let backend = try XCTUnwrap(store.backend(id: lane.backendID) as? CommandLaneBackend)
        try assertOwnStart(lane, existing: ["row"], backend: backend)
        store.detachAll()
    }

    func testAFolderWithARunningSessionNamedLikeTheDefaultGetsAnotherName() throws {
        let dir = try folder()
        let cache = dir.appendingPathComponent("claude-agents.json")
        let base = ClaudeBackgroundLaneBackend.folderName(AgentLane(id: "x", title: "x", directory: dir, backendID: "bg"))
        let json = """
        [{"id":"7c4cc4bb","name":"\(base)","cwd":"\(dir.path)","kind":"background","state":"idle","status":"idle"}]
        """
        try Data(json.utf8).write(to: cache)
        var backend = ClaudeBackgroundLaneBackend(id: "bg", claude: "claude-stub")
        backend.agentsListCache = cache
        backend.startedIDDirectory = dir.appendingPathComponent("started")
        let existing = AgentLane(id: "row", title: "Core", directory: dir, backendID: "bg")
        let store = store(dir, backends: [backend], rows: [existing])
        let lane = try XCTUnwrap(store.independentLane(in: dir, group: nil))
        let name = try XCTUnwrap(lane.sessionName)
        XCTAssertNotEqual(name.lowercased(), base.lowercased(), "never the running session's name")
        XCTAssertEqual(name, "\(base) 2")
        XCTAssertNotEqual(lane.id, "row")
        XCTAssertTrue(lane.startsNewSession)
        XCTAssertEqual(backend.resolution(for: lane), .none, "nothing is attached, by name or folder")
        let line = backend.launch(for: lane, shell: "/bin/zsh").arguments.last ?? ""
        XCTAssertTrue(line.contains("claude-stub --bg -n '\(name)'"), line)
        XCTAssertFalse(line.contains("attach '7c4cc4bb'"), line)
        XCTAssertEqual(AgentLaneSession.laneEnvironment(for: lane)["AGENTSMATE_LANE_FRESH"], "1")
        store.detachAll()
    }

    func testAStartThatReportsNoIDKeepsNoIDAndShowsTheFailure() throws {
        let dir = try folder()
        var backend = ClaudeBackgroundLaneBackend(id: "bg", claude: "claude-stub")
        backend.agentsListCache = dir.appendingPathComponent("claude-agents.json")
        backend.startedIDDirectory = dir.appendingPathComponent("started")
        let store = store(dir, backends: [backend])
        let lane = try XCTUnwrap(store.independentLane(in: dir, group: nil))
        XCTAssertNil(backend.startedID(for: lane), "no id was reported")
        XCTAssertNil(lane.agentSessionID)
        XCTAssertEqual(backend.resolution(for: lane), .none, "and none is looked up by name or folder")
        let line = backend.launch(for: lane, shell: "/bin/zsh").arguments.last ?? ""
        XCTAssertTrue(line.contains("did not print its id, so it was not attached"), line)
        XCTAssertTrue(line.contains("exit 1"), line)
        store.detachAll()
    }

    func testAPersistentWrapperThatCannotNameASecondSessionIsNotOffered() throws {
        let dir = try folder()
        let store = store(dir, backends: [tmux("app.claude", flag: nil)])
        XCTAssertNil(store.independentLane(in: dir, group: nil))
        XCTAssertFalse(store.canStartInMainFolder)
        XCTAssertNil(store.newSessionInMainFolder(origin: .person))
        XCTAssertTrue(store.lanes.isEmpty)
    }

    func testStartingAddsOneNewRowAndTouchesNoExistingRow() throws {
        let dir = try folder()
        let backend = tmux("app.claude")
        let core = AgentLane(id: "core", title: "Core", directory: dir, backendID: "app.claude")
        let store = store(dir, backends: [backend], rows: [core])
        let before = store.lanes
        let session = try XCTUnwrap(store.newSessionInMainFolder(focus: false, origin: .person))
        XCTAssertEqual(store.lanes.count, before.count + 1)
        XCTAssertEqual(Array(store.lanes.prefix(before.count)), before, "existing rows are unchanged")
        XCTAssertNotEqual(session.lane.id, "core")
        XCTAssertNotNil(session.lane.variant)
        store.detachAll()
    }
}
