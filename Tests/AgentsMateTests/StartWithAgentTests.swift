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
        store.agentProbe = { host, _, _, _ in answers[host].map { AgentProbe.Answer(programs: $0, localModels: models[host] ?? .notSet) } }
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
        let elsewhere = nodes.compactMap { node -> StartMenuSection? in if case .startOn(let s) = node { s } else { nil } }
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

    func testLocalModelsStayOffUntilTurnedOnThenShowPerMacFromEachMacsServer() async throws {
        let store = makeStore(answers: ["mini": ["claude", "codex"], "desk": ["claude"]],
                              models: ["mini": .ready(["org/Other-Model"]), "desk": .unreachable])
        store.localModelFetch = { _ in ["org/Big-Model-4bit"] }
        await probe(store)
        XCTAssertFalse(store.startAgents.contains { $0.isLocalModel }, "off by default")
        store.localAgentsEnabled = true
        store.defaults.set("https://models.invalid", forKey: store.keys.localAgentServer)
        store.defaults.set("/usr/bin/true", forKey: store.keys.localAgentLauncher)
        XCTAssertEqual(store.startMenu(for: nil).first?.items.last?.disabledReason, "Checking the local model server…")
        await probe(store)
        for _ in 0..<200 where store.localModelsAsking { try? await Task.sleep(for: .milliseconds(10)) }
        let menu = store.startMenu(for: nil)
        let local = try XCTUnwrap(menu.first?.items.last)
        XCTAssertEqual(local.agent.title, "Local · Big-Model-4bit")
        XCTAssertNil(local.disabledReason)
        let mini = try XCTUnwrap(item(menu, "local:org/Other-Model", .host("mini")), "each Mac lists what its own server has")
        XCTAssertEqual(mini.agent.title, "Local · Other-Model")
        XCTAssertEqual(mini.disabledReason, "A local model can’t be started on another Mac from here yet.")
        XCTAssertEqual(menu.first { $0.place == .host("desk") }?.items.last?.disabledReason,
                       "The local model server isn’t answering on desk.")

        store.localAgentEnvironment = ["X_MODEL_SERVER": "set-by-app"]
        addRow(store, "r", hadSession: true)
        let made = try XCTUnwrap(store.start(local.agent, at: .thisMac, from: "r"))
        XCTAssertEqual(made.lane.environment["X_MODEL_SERVER"], "set-by-app")
        let backend = try XCTUnwrap(store.backend(id: made.lane.backendID) as? CommandLaneBackend)
        XCTAssertEqual(backend.command, "'/usr/bin/true' --model 'org/Big-Model-4bit'")
        XCTAssertEqual(backend.statusAgent, "claude", "stored like any Claude session")
        XCTAssertEqual(LaneResume.command(for: backend.command), "'/usr/bin/true' --continue --model 'org/Big-Model-4bit'",
                       "Resume goes through the same launcher and model")
        XCTAssertEqual(store.startChoice(of: made.id)?.agent.id, "local:org/Big-Model-4bit")
        store.detachAll()
    }

    func testALocalServerThatDoesNotAnswerDisablesLocalModels() async {
        let store = makeStore()
        store.localModelFetch = { _ in nil }
        store.localAgentsEnabled = true
        store.defaults.set("http://models.invalid", forKey: store.keys.localAgentServer)
        await probe(store)
        for _ in 0..<200 where store.localModelsAsking { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(store.startMenu(for: nil).first?.items.last?.disabledReason, "The local model server isn’t answering.")
        store.detachAll()
    }

    func testTheServerStateListsOnlyModelsWhoseRunnersAreAllReady() {
        let json = #"""
        {"instances": {
          "a": {"MlxInstance": {"shardAssignments": {"modelId": "org/Ready"}, "runners": {"r1": {"RunnerReady": {}}, "r2": "RunnerReady"}}},
          "b": {"shardAssignments": {"modelId": "org/Loading"}, "runners": [{"status": "RunnerReady"}, {"status": "RunnerLoading"}]},
          "c": {"shardAssignments": {"modelId": "bad model"}, "runners": ["RunnerReady"]}
        }}
        """#
        XCTAssertEqual(LocalModels.parse(Data(json.utf8)), ["org/Ready"])
        XCTAssertNil(LocalModels.parse(Data("not json".utf8)))
        XCTAssertEqual(LocalModels.title(of: "org/sub/Model-8bit"), "Local · Model-8bit")
    }

    // MARK: The probe

    func testTheProbeReadsOnlyWhatWasAskedUpToItsEndMark() {
        let end = "<<agentsmate:x:agents>>"
        XCTAssertEqual(AgentProbe.parse("claude\nrm\n\(end)\ncodex\n", programs: ["claude", "codex"], end: end), ["claude"])
        let models = "<<agentsmate:x:models>>"
        let ready = #"{"instances": [{"shardAssignments": {"modelId": "org/M"}, "runners": ["RunnerReady"]}]}"#
        XCTAssertEqual(AgentProbe.parseAnswer("claude\n\(models)\n\(ready)\n\n\(end)\n", programs: ["claude"], end: end, models: models),
                       AgentProbe.Answer(programs: ["claude"], localModels: .ready(["org/M"])))
        XCTAssertEqual(AgentProbe.parseAnswer("\(models)\nnotset\n\n\(end)\n", programs: [], end: end, models: models)?.localModels, .notSet)
        XCTAssertEqual(AgentProbe.parseAnswer("\(models)\n\nunreachable\n\n\(end)\n", programs: [], end: end, models: models)?.localModels,
                       .unreachable)
        XCTAssertTrue(AgentProbe.script(programs: ["claude"], end: end, models: models,
                                        localServer: .init(domain: "app.id", key: "k")).contains("defaults read 'app.id' 'k'"))
        XCTAssertNil(AgentProbe.parse("claude\n", programs: ["claude"], end: end), "no end mark is no answer")
        XCTAssertFalse(AgentProbe.script(programs: ["claude", "a;b", "-x"], end: end).contains("a;b"))
        XCTAssertNil(AgentProbe.command(host: "-oProxyCommand=x", programs: ["claude"], end: end, config: .init()))
        let command = AgentProbe.command(host: "mini", programs: ["claude"], end: end, config: .init())
        XCTAssertTrue(command?.arguments.contains("BatchMode=yes") == true)
    }
}
