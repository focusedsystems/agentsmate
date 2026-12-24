import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// Start With: the agent and the Mac a row's session starts with.
@MainActor
final class StartWithAgentTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("start-with-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func wrapper(_ id: String, agent: String) -> CommandLaneBackend {
        CommandLaneBackend.tmuxLane(id: id, displayName: agent.capitalized, command: "/usr/bin/true", statusAgent: agent,
                                    variantFlag: "-n",
                                    tmuxSessions: TmuxLaneSessions(prefixes: [], sessionName: TmuxLaneSessions.folderSessionName()))
    }

    /// This Mac is the client `lap`; `desk` is the hub and `mini` a lane host. Claude runs here as a background session,
    /// Codex and Claude on another Mac through the app's wrappers. Nothing is asked over ssh: `answers` stands in.
    private func makeStore(selfName: String = "lap", answers: [String: Set<String>] = [:],
                           models: [String: LocalModelsState] = [:]) -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, notifies: false,
                                                  findsDetachedSessions: false, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "start-with.\(UUID().uuidString)."
        let store = AgentLaneStore(configuration: config,
                                   backends: [ClaudeBackgroundLaneBackend(id: "bg", claude: "/usr/bin/true"),
                                              wrapper("w.claude", agent: "claude"), wrapper("w.codex", agent: "codex")],
                                   statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-start-with-\(UUID().uuidString)")!)
        store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "desk", role: .hub, platform: "mac"),
                                                         .init(name: "mini", role: .lane, platform: "mac"),
                                                         .init(name: "lap", role: .client, platform: "mac")],
                                                 selfName: selfName))
        store.liveSelfNameOverride = selfName
        store.presentStartFailure = { _ in }
        store.agentProbe = { host, _, launcher, _ in
            answers[host].map { AgentProbe.Answer(programs: $0, localModels: launcher == nil ? .missing : models[host] ?? .missing) }
        }
        store.localModelList = { _, _ in .missing }
        return store
    }

    private func probe(_ store: AgentLaneStore) async {
        store.refreshAgentAvailability()
        for _ in 0..<200 where !store.agentProbesGoing.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(store.agentProbesGoing.isEmpty)
    }

    private func addRow(_ store: AgentLaneStore, _ id: String, backend: String = "bg", hadSession: Bool) {
        var lane = AgentLane(id: id, title: id, directory: folder, backendID: backend, isClosable: true)
        if hadSession { lane.agentSessionID = "abc123" }
        store.add(lane, focus: false, open: false, origin: .system)
    }

    private func item(_ sections: [StartMenuSection], _ agent: String, _ place: StartPlace) -> StartMenuItem? {
        sections.first { $0.place == place }?.items.first { $0.agent.id == agent }
    }

    // MARK: Menu contents

    func testTheMenuListsEachAgentOnEachMacByWhatIsThere() async {
        let store = makeStore(answers: ["desk": ["claude"], "mini": ["claude", "codex"]])
        let before = store.startMenu(for: nil)
        XCTAssertEqual(before.map(\.title), ["On This Mac", "On desk", "On mini"], "the client itself is this Mac")
        XCTAssertEqual(item(before, "claude", .host("desk"))?.disabledReason, "Checking desk…", "nothing is waited on")
        await probe(store)
        let menu = store.startMenu(for: nil)
        XCTAssertEqual(menu.first?.items.map(\.title), ["Claude…", "Codex…"])
        XCTAssertNil(item(menu, "claude", .thisMac)?.disabledReason)
        XCTAssertNil(item(menu, "codex", .thisMac)?.disabledReason)
        XCTAssertNil(item(menu, "claude", .host("desk"))?.disabledReason)
        XCTAssertEqual(item(menu, "codex", .host("desk"))?.disabledReason, "Codex isn’t installed on desk.")
        XCTAssertNil(item(menu, "codex", .host("mini"))?.disabledReason)
        store.detachAll()
    }

    func testAnUnreachableMacIsDisabledWithItsReason() async {
        let store = makeStore(answers: ["mini": ["claude", "codex"]])
        await probe(store)
        let desk = store.startMenu(for: nil).first { $0.place == .host("desk") }!
        XCTAssertTrue(desk.items.allSatisfy { $0.disabledReason == "desk isn’t reachable right now." })
        XCTAssertEqual(LaneStartWithItems.note(for: desk), "desk isn’t reachable right now.", "said once under its heading")
        XCTAssertNil(store.start(.claude, at: .host("desk"), from: "none"))
        store.detachAll()
    }

    func testAClientIsListedFromTheHubButCannotRunSessions() async {
        let store = makeStore(selfName: "desk", answers: ["mini": ["claude"]])
        await probe(store)
        let menu = store.startMenu(for: nil)
        XCTAssertEqual(menu.map(\.title), ["On This Mac", "On mini", "On lap"])
        XCTAssertEqual(item(menu, "claude", .host("lap"))?.disabledReason, "lap opens sessions but doesn’t run them.")
        store.detachAll()
    }

    func testRowTitlesSayWhetherTheRowStartsOrGetsANewSession() async {
        let store = makeStore(answers: ["mini": ["claude", "codex"]])
        addRow(store, "fresh", hadSession: false)
        addRow(store, "used", hadSession: true)
        XCTAssertEqual(store.startMenu(for: "fresh").first?.items.map(\.title), ["Start with Claude", "Start with Codex"])
        XCTAssertEqual(store.startMenu(for: "used").first?.items.map(\.title), ["New Claude Session", "New Codex Session"])
        XCTAssertEqual(store.startMenu(for: "used").first?.items.filter(\.isCurrent).map(\.agent.id), ["claude"],
                       "the row's own agent and Mac are checked")
        store.detachAll()
    }

    func testAddedAgentsAreListedAfterClaudeAndCodex() async {
        let store = makeStore(answers: ["mini": ["claude", "codex", "local-model"]])
        store.register(CommandLaneBackend(id: "local", displayName: "Local", command: "/usr/bin/true", statusAgent: nil))
        store.localStartAgents = [StartAgent(id: "local", title: "Local", program: "local-model", backendID: "local")]
        await probe(store)
        let menu = store.startMenu(for: nil)
        XCTAssertEqual(menu.first?.items.map(\.agent.id), ["claude", "codex", "local"])
        XCTAssertEqual(item(menu, "local", .host("mini"))?.disabledReason, "This app can’t start Local on mini.",
                       "a backend that is no lane wrapper runs on this Mac only")
        store.detachAll()
    }

    // MARK: Starting

    func testResumeKeepsTheAgentAndAnotherAgentIsANewSessionInTheSameFolder() async throws {
        let store = makeStore()
        addRow(store, "r", hadSession: true)
        let made = try XCTUnwrap(store.start(.codex, at: .thisMac, from: "r"))
        XCTAssertNotEqual(made.id, "r")
        XCTAssertEqual(made.lane.backendID, "w.codex")
        XCTAssertEqual(made.lane.directory?.standardizedFileURL, folder.standardizedFileURL, "the same folder")
        XCTAssertEqual(made.lane.host, "lap", "a wrapper started here on a client carries this Mac's name, not the hub")
        XCTAssertEqual(store.lanes.firstIndex { $0.id == made.id }, (store.lanes.firstIndex { $0.id == "r" } ?? -2) + 1,
                       "just below the row it came from")
        let row = try XCTUnwrap(store.lanes.first { $0.id == "r" })
        XCTAssertEqual(row.backendID, "bg", "the row keeps its own agent")
        XCTAssertNil(row.host)
        XCTAssertEqual(store.startChoice(of: "r")?.agent.id, "claude")
        XCTAssertEqual(store.startChoice(of: made.id)?.agent.id, "codex")
        XCTAssertEqual(store.startChoice(of: made.id)?.place, .thisMac)
        store.openAction("r")
        XCTAssertEqual(store.lanes.first { $0.id == "r" }?.backendID, "bg", "Resume continues the same agent")
        store.detachAll()
    }

    func testARowThatNeverStartedBecomesTheChosenAgent() throws {
        let store = makeStore()
        addRow(store, "n", hadSession: false)
        store.start(.codex, at: .thisMac, from: "n")
        XCTAssertEqual(store.lanes.count, 1, "no second row")
        let row = try XCTUnwrap(store.lanes.first)
        XCTAssertEqual(row.backendID, "w.codex")
        XCTAssertEqual(row.host, "lap")
        store.detachAll()
    }

    func testAnotherMacStartsThroughTheWrapperOnThatHost() async throws {
        let store = makeStore(answers: ["mini": ["claude", "codex"], "desk": ["claude", "codex"]])
        addRow(store, "r", hadSession: true)
        await probe(store)
        let made = try XCTUnwrap(store.start(.claude, at: .host("mini"), from: "r"))
        XCTAssertEqual(made.lane.backendID, "w.claude", "Claude elsewhere runs in the wrapper, not this Mac's background session")
        XCTAssertEqual(made.lane.host, "mini")
        XCTAssertEqual(AgentLaneSession.hostEnvironment(for: made.lane)["CLAUDE_REMOTE_HOST"], "mini")
        XCTAssertEqual(store.startChoice(of: made.id)?.place, .host("mini"))
        let onHub = try XCTUnwrap(store.start(.codex, at: .host("desk"), from: "r", focus: false))
        XCTAssertNil(onHub.lane.host, "the hub is recorded as no host, as Run On does")
        XCTAssertEqual(store.startChoice(of: onHub.id)?.place, .host("desk"))
        store.detachAll()
    }

    func testTheNewSessionMenuOffersOtherMacsAndRemembersTheLastChoice() async throws {
        let store = makeStore(answers: ["mini": ["claude", "codex"], "desk": ["claude", "codex"]])
        await probe(store)
        let picked = folder!
        store.configuration.chooseFolder = { _ in picked }
        let nodes = store.newSessionMenuNodes()
        let elsewhere = nodes.flatMap { node -> [StartMenuSection] in if case .otherFolder(_, let hosts) = node { hosts } else { [] } }
        XCTAssertEqual(elsewhere.map(\.place), [.host("desk"), .host("mini")], "this Mac's Claude and Codex stay in Other Folder")
        let made = await store.startNewSession(.codex, at: .host("mini"), in: LaneGroup(section: nil, lanes: []))
        XCTAssertEqual(made?.lane.host, "mini")
        XCTAssertEqual(made?.lane.backendID, "w.codex")
        XCTAssertEqual(store.lastStartChoice?.agent.id, "codex")
        XCTAssertEqual(store.lastStartChoice?.place, .host("mini"))
        XCTAssertEqual(store.startMenu(for: nil).flatMap(\.items).filter(\.isCurrent).map(\.id), ["codex@mini"],
                       "the last one used is checked")
        store.detachAll()
    }

    // MARK: Local models

    func testLocalModelsShowPerMacOnlyWhereLoadedAndResumeThroughTheLauncher() async throws {
        let store = makeStore(answers: ["mini": ["claude", "codex"], "desk": ["claude"]],
                              models: ["mini": .ready(["org/Other-Model-8bit"]), "desk": .missing])
        store.localModelList = { _, _ in .ready(["org/Qwen3-Coder-Next-4bit"]) }
        XCTAssertTrue(store.localAgentsEnabled, "on by default: nothing shows where nothing is loaded")
        await probe(store)
        for _ in 0..<200 where store.localModelsAsking { try? await Task.sleep(for: .milliseconds(10)) }
        let menu = store.startMenu(for: nil)
        let local = try XCTUnwrap(menu.first?.items.last)
        XCTAssertEqual(local.agent.title, "Local · Qwen3 Coder Next")
        XCTAssertNil(local.disabledReason)
        let mini = try XCTUnwrap(item(menu, "local:org/Other-Model-8bit", .host("mini")), "each Mac lists what its own launcher has")
        XCTAssertEqual(mini.agent.title, "Local · Other Model")
        XCTAssertEqual(mini.disabledReason, "A local model can’t be started on another Mac from here yet.")
        XCTAssertFalse(menu.first { $0.place == .host("desk") }!.items.contains { $0.agent.isLocalModel },
                       "a Mac without the launcher shows no local items")

        addRow(store, "r", hadSession: true)
        let made = try XCTUnwrap(store.start(local.agent, at: .thisMac, from: "r"))
        let backend = try XCTUnwrap(store.backend(id: made.lane.backendID) as? CommandLaneBackend)
        XCTAssertEqual(backend.command, "'claude-local' --model 'org/Qwen3-Coder-Next-4bit'")
        XCTAssertEqual(backend.statusAgent, "claude", "stored like any Claude session")
        XCTAssertEqual(LaneResume.command(for: backend.command), "'claude-local' --continue --model 'org/Qwen3-Coder-Next-4bit'",
                       "Resume goes through the same launcher and model")
        XCTAssertEqual(store.startChoice(of: made.id)?.agent.id, "local:org/Qwen3-Coder-Next-4bit")
        XCTAssertNil(store.lastStartChoice, "a local model is never made the default")
        store.detachAll()
    }

    func testALauncherWithNothingLoadedShowsOneDisabledItemAndTheFlagHidesThem() async {
        let store = makeStore()
        store.localModelList = { _, _ in .ready([]) }
        await probe(store)
        for _ in 0..<200 where store.localModelsAsking { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(store.startMenu(for: nil).first?.items.last?.disabledReason, "No local model loaded.")
        store.localAgentsEnabled = false
        XCTAssertFalse(store.startMenu(for: nil).first!.items.contains { $0.agent.isLocalModel })
        store.detachAll()
    }

    func testTheLauncherListAndShortNames() {
        let json = #"[{"model": "org/Ready-4bit", "ready": true, "context": 32768, "url": "u"}, {"model": "org/Loading", "ready": false}, {"model": "bad model", "ready": true}]"#
        XCTAssertEqual(LocalModels.parse(Data(json.utf8)), ["org/Ready-4bit"])
        XCTAssertNil(LocalModels.parse(Data("not json".utf8)))
        XCTAssertEqual(LocalModels.title(of: "mlx-community/Qwen3-Coder-Next-4bit"), "Local · Qwen3 Coder Next")
        XCTAssertEqual(LocalModels.title(of: "org/Model-Q4_K_M"), "Local · Model")
        XCTAssertEqual(LocalModels.title(of: "Plain"), "Local · Plain")
    }

    // MARK: The probe

    func testTheProbeReadsOnlyWhatWasAskedUpToItsEndMark() {
        let end = "<<agentsmate:x:agents>>"
        XCTAssertEqual(AgentProbe.parse("claude\nrm\n\(end)\ncodex\n", programs: ["claude", "codex"], end: end), ["claude"])
        let models = "<<agentsmate:x:models>>"
        let listed = #"[{"model": "org/M", "ready": true}]"#
        XCTAssertEqual(AgentProbe.parseAnswer("claude\n\(models)\n\(listed)\n\nlisted\n\(end)\n", programs: ["claude"], end: end, models: models),
                       AgentProbe.Answer(programs: ["claude"], localModels: .ready(["org/M"])))
        XCTAssertEqual(AgentProbe.parseAnswer("\(models)\nmissing\n\(end)\n", programs: [], end: end, models: models)?.localModels, .missing)
        XCTAssertEqual(AgentProbe.parseAnswer("\(models)\n\nlisted\n\(end)\n", programs: [], end: end, models: models)?.localModels,
                       .ready([]), "a launcher that fails has nothing loaded")
        XCTAssertTrue(AgentProbe.script(programs: ["claude"], end: end, models: models, localLauncher: "claude-local")
            .contains("'claude-local' --list --json"))
    }
}
