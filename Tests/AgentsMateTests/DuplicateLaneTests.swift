import XCTest
@testable import AgentsMate

@MainActor
final class DuplicateLaneTests: XCTestCase {
    private func codex() -> CommandLaneBackend {
        .tmuxLane(id: "cmd:codex-remote", displayName: "Codex", command: "codex-remote", statusAgent: "codex",
                  variantFlag: "-n",
                  tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-")))
    }

    private func store() -> AgentLaneStore {
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false,
                                                  displayedExportFile: nil)
        return AgentLaneStore(configuration: config, backends: [codex()], statusFeed: nil,
                              defaults: UserDefaults(suiteName: "agentsmate-dups-\(UUID().uuidString)")!)
    }

    private func entry(_ id: String, order: Int, variant: String? = nil, dir: String = "~/w/Orchard",
                       title: String? = nil, updated: Date = Date(timeIntervalSince1970: 1_000)) -> SharedLaneList.Lane {
        SharedLaneList.Lane(id: id, title: title, directory: dir, backendID: "cmd:codex-remote", command: "codex-remote",
                            variantFlag: "-n", variant: variant, order: order, updated: updated)
    }

    func testMergeKeepsTheOldestOfRowsOnOneSession() {
        let list = SharedLaneList(lanes: [entry("b", order: 2), entry("a", order: 1), entry("c", order: 3),
                                          entry("other", order: 4, dir: "~/w/Compass"),
                                          entry("second", order: 5, variant: "2")], closed: [])
        let merged = SharedLaneList.merge([list], now: Date(timeIntervalSince1970: 2_000))
        XCTAssertEqual(merged.lanes.map(\.id), ["a", "other", "second"])
        XCTAssertEqual(Set(merged.closed.map(\.id)), ["b", "c"], "the others are told to drop them")
        let again = SharedLaneList.merge([merged, list], now: Date(timeIntervalSince1970: 2_001))
        XCTAssertEqual(again.lanes.map(\.id), ["a", "other", "second"], "a stale copy cannot bring them back")
    }

    func testRowsWithOneSessionNameOrAgentIDAreOneRow() {
        var a = entry("a", order: 1, dir: "~/w/A")
        var b = entry("b", order: 2, dir: "~/w/B")
        a.sessionName = "cx-x"; b.sessionName = "cx-x"
        XCTAssertEqual(SharedLaneList.duplicates(in: [a, b]), ["b": "a"])
        var c = entry("c", order: 3, dir: "~/w/C"), d = entry("d", order: 4, dir: "~/w/D")
        c.agentSessionID = "01a2"; d.agentSessionID = "01a2"
        XCTAssertEqual(SharedLaneList.duplicates(in: [c, d]), ["d": "c"])
        var overlay = entry("o", order: 5); overlay.overlay = true
        XCTAssertTrue(SharedLaneList.duplicates(in: [entry("p", order: 1), overlay]).isEmpty)
    }

    func testASharedListWithDuplicatesMakesOneRow() {
        let store = store()
        let list = SharedLaneList(lanes: (1...7).map { entry("id\($0)", order: $0) }, closed: [])
        store.applyShared(list, captured: [], skipping: [])
        XCTAssertEqual(store.lanes.map(\.id), ["id1"])
        store.detachAll()
    }

    func testLoadRepairsDuplicateRowsAlreadyHere() {
        let store = store()
        let dir = URL(fileURLWithPath: "/w/Orchard")
        store.sync(lanes: ["old", "new1", "new2"].map {
            AgentLane(id: $0, title: "x", directory: dir, backendID: "cmd:codex-remote", isClosable: true)
        })
        store.sync(lanes: [])
        XCTAssertEqual(store.lanes.count, 3, "opened by the person, so they stay")
        store.applyShared(SharedLaneList(lanes: [], closed: []), captured: [], skipping: [])
        XCTAssertEqual(store.lanes.map(\.id), ["old"])
        store.detachAll()
    }

    func testANewLaneInAnOccupiedFolderGetsTheNextVariant() {
        let store = store()
        let dir = URL(fileURLWithPath: "/w/Orchard")
        for id in ["a", "b", "c"] {
            store.add(AgentLane(id: id, title: id, directory: dir, backendID: "cmd:codex-remote", isClosable: true),
                      focus: false, open: false)
        }
        XCTAssertEqual(store.lanes.map(\.variant), [nil, "2", "3"])
        store.detachAll()
    }

    func testARowKeepsItsTitleWhenAnotherRowAttachesTheSameSession() {
        let store = store()
        let dir = URL(fileURLWithPath: "/w/Orchard")
        store.sync(lanes: [AgentLane(id: "a", title: "A", directory: dir, backendID: "cmd:codex-remote", isClosable: true),
                           AgentLane(id: "b", title: "B", directory: dir, backendID: "cmd:codex-remote", isClosable: true)])
        for _ in 0..<3 { store.adopt(sessionTitle: "Fix Install Errors", for: "a") }
        XCTAssertNil(store.sessions["a"]?.customTitle)
        XCTAssertNil(store.sessions["b"]?.customTitle)
        store.detachAll()
    }

    func testAGeneratedRowIsNeverCollapsedAndWinsOverAUserLane() {
        let rows = [entry("a", order: 1), entry("repo:orchard", order: 2), entry("b", order: 3)]
        XCTAssertEqual(SharedLaneList.duplicates(in: rows, generated: ["repo:orchard"]), ["a": "repo:orchard", "b": "repo:orchard"])
        XCTAssertTrue(SharedLaneList.duplicates(in: [entry("repo:1", order: 1), entry("repo:2", order: 2)],
                                                generated: ["repo:1", "repo:2"]).isEmpty)
        let merged = SharedLaneList.merge([SharedLaneList(lanes: rows, closed: [])], now: Date(timeIntervalSince1970: 2_000),
                                          generated: ["repo:orchard"])
        XCTAssertEqual(merged.lanes.map(\.id), ["repo:orchard"])
        XCTAssertFalse(merged.closed.map(\.id).contains("repo:orchard"))
    }

    func testTheStoreKeepsARowTheAppListsAndClosesTheUserLaneBesideIt() {
        let store = store()
        let dir = URL(fileURLWithPath: "/w/Orchard")
        store.sync(lanes: [AgentLane(id: "repo:orchard", title: "Orchard", directory: dir, backendID: "cmd:codex-remote", isClosable: true)])
        let list = SharedLaneList(lanes: [entry("user", order: 0, dir: "/w/Orchard"), entry("repo:orchard", order: 1, dir: "/w/Orchard")],
                                  closed: [.init(id: "repo:orchard", at: Date(timeIntervalSince1970: 5_000))])
        store.applyShared(list, captured: [], skipping: [])
        XCTAssertEqual(store.lanes.map(\.id), ["repo:orchard"], "never closed, and the user lane is not added beside it")
        store.detachAll()
    }
}

@MainActor
final class DuplicateFixesTests: XCTestCase {
    private func wrapper(_ id: String, _ name: String, command: String, agent: String, prefix: String) -> CommandLaneBackend {
        .tmuxLane(id: id, displayName: name, command: command, statusAgent: agent, variantFlag: "-n",
                  tmuxSessions: TmuxLaneSessions(prefixes: prefix.isEmpty ? [] : [prefix],
                                                 sessionName: TmuxLaneSessions.folderSessionName(prefix: prefix)))
    }

    private func store(_ backends: [any LaneBackend], rows: [AgentLane]) -> AgentLaneStore {
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false,
                                                  displayedExportFile: nil)
        let store = AgentLaneStore(configuration: config, backends: backends, statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-dupfix-\(UUID().uuidString)")!)
        store.sync(lanes: rows)
        return store
    }

    func testACopyCarriesNoSessionIdentityFromItsSource() throws {
        var background = ClaudeBackgroundLaneBackend(id: "app.bg", claude: "/usr/bin/false")
        background.localHostNames = ["this-mac"]
        var row = AgentLane(id: "row", title: "Harbor", directory: URL(fileURLWithPath: "/w/Harbor"), backendID: "app.bg")
        row.sessionName = "Harbor"
        row.agentSessionID = "abcd1234"
        row.agentConversationID = "0e249dbf-0000-4000-8000-000000000001"
        row.variant = "7"
        let store = store([background], rows: [row])
        store.liveSelfNameOverride = "this-mac"
        let copy = try XCTUnwrap(store.duplicate("row", focus: false, origin: .person)).lane
        XCTAssertNil(copy.agentConversationID)
        XCTAssertNil(copy.agentSessionID)
        XCTAssertNil(copy.statusMatch)
        XCTAssertNotEqual(copy.sessionName, "Harbor")
        XCTAssertEqual(store.lanes.first { $0.id == "row" }?.agentConversationID, "0e249dbf-0000-4000-8000-000000000001",
                       "the source keeps its own")
        store.detachAll()
    }

    func testSameAgentIsTheSourcesOwnBackendWhateverNewSessionsChooses() throws {
        let backends = ["cmd:claude-remote", "cmd:codex-remote"].map { CommandLaneBackend(id: $0, displayName: $0, command: "true") }
        let store = AgentLaneStore(configuration: .init(termProgram: "Test", reopenChoices: [
            .sameAgent(),
            LaneReopenChoice("Claude (remote)", backendID: "cmd:claude-remote", kind: .claudeRemote),
            LaneReopenChoice("Codex (remote)", backendID: "cmd:codex-remote", kind: .codexRemote),
        ]), backends: backends, statusFeed: nil, defaults: UserDefaults(suiteName: "agentsmate-dupfix-\(UUID().uuidString)")!)
        store.configuration.allowedAgents = Set(LaneAgentKind.allCases)
        store.configuration.agentAllowedForFolder = { _, _ in true }
        store.sync(lanes: [AgentLane(id: "row", title: "Harbor", directory: URL(fileURLWithPath: "/w/Harbor"),
                                     backendID: "cmd:codex-remote")])
        store.newSessionAgent = .claudeRemote
        XCTAssertEqual(store.newSessionPlan(preferring: "cmd:codex-remote", in: URL(fileURLWithPath: "/w/Harbor")).backendID, "cmd:claude-remote",
                       "a new session does follow the choice")
        XCTAssertEqual(store.duplicateBackendID(for: store.lanes[0], in: store.lanes[0].directory), "cmd:codex-remote")
        XCTAssertTrue(store.canDuplicate("row"))
        store.detachAll()
    }

    func testARowWithNoSessionTellsThePersonAndAnAutomaticCallStaysQuiet() {
        let store = store([CommandLaneBackend.shell], rows: [])
        var alerts: [String] = []
        store.presentStartFailure = { alerts.append($0) }
        store.lanes.append(AgentLane(id: "row", title: "Row", backendID: "shell"))
        XCTAssertNil(store.sessions["row"])
        XCTAssertNil(store.duplicate("row", focus: false, origin: .person))
        XCTAssertEqual(alerts.count, 1)
        XCTAssertNil(store.duplicate("row", focus: false, origin: .system))
        XCTAssertEqual(alerts.count, 1, "an automatic call shows nothing")
        XCTAssertEqual(store.lanes.count, 1)
        store.detachAll()
    }

    func testACopyOfAPinnedRowIsPinnedAndInTheSameSectionBesideIt() throws {
        let store = store([CommandLaneBackend.shell], rows: [AgentLane(id: "a", title: "A", backendID: "shell", section: "Work"),
                                                              AgentLane(id: "b", title: "B", backendID: "shell")])
        store.layout.setPinned("a", true)
        let copy = try XCTUnwrap(store.duplicate("a", focus: false, origin: .person))
        XCTAssertTrue(store.layout.pinned.contains(copy.id))
        XCTAssertEqual(store.layout.assignments[copy.id], "Work")
        let unpinned = try XCTUnwrap(store.duplicate("b", focus: false, origin: .person))
        XCTAssertFalse(store.layout.pinned.contains(unpinned.id))
        XCTAssertEqual(store.displayOrder.map(\.id).prefix(2), [store.lanes[0].id, copy.id])
        store.detachAll()
    }
}
