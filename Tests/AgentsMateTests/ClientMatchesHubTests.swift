import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A client lists the same rows as the hub, in the same states: the hub's found sessions whichever way the app's
/// scope names the Mac its folders are on, and every row whose session runs on the hub attached here.
/// Everything here is a stand-in: no ssh, tmux or Claude runs.
@MainActor
final class ClientMatchesHubTests: XCTestCase {
    private var folder: URL!
    private var attaches: [(id: String, line: String)] = []

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("client-hub-\(UUID().uuidString)", isDirectory: true)
        let url = folder!
        attaches = []
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    }

    private func hosts(me: String) -> AgentHosts {
        AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"), .init(name: "laptop", role: .client, platform: "mac")],
                   selfName: me)
    }

    /// How an app's scope names the Mac its folders are on.
    enum ScopeStyle {
        /// The registry says each folder is on the hub: counted only for sessions reported from the hub, or for
        /// sessions with no host when this Mac is the hub.
        case foldersOnTheHub
        /// The folders name no Mac: counted only for sessions with no host, as this Mac's own.
        case foldersNameNoMac
    }

    private func makeStore(me: String = "laptop", scope style: ScopeStyle = .foldersOnTheHub,
                           bindings: Bool = false) -> AgentLaneStore {
        let folders: Set<String> = ["/w/data", "/w/docs"]
        let scope: @Sendable (String?, String?) -> Bool = { directory, host in
            guard let directory, folders.contains(directory) else { return false }
            switch style {
            case .foldersOnTheHub: return (host ?? me) == "hub-mac"
            case .foldersNameNoMac: return host == nil
            }
        }
        var claude = ClaudeBackgroundLaneBackend(id: "claude-bg", claude: "/usr/bin/true")
        claude.agentsListCache = folder.appendingPathComponent("agents.json")
        claude.startedIDDirectory = folder.appendingPathComponent("started", isDirectory: true)
        claude.isRelevant = { @Sendable session in scope(session.directory, session.host) }
        let codex = CommandLaneBackend.tmuxLane(
            id: "codex", displayName: "Codex", command: "codex-remote", statusAgent: "codex", variantFlag: "-n",
            variantStatusName: { @Sendable lane in lane.variant == nil ? nil : TmuxLaneSessions.folderSessionName(prefix: "cx-")(lane) },
            tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"],
                                           isRelevant: { @Sendable session in
                                               session.name.hasPrefix("cx-") && scope(session.directory, session.host)
                                           },
                                           sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-"), tmux: "/usr/bin/true"))
        var config = AgentLaneStore.Configuration(
            termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
            hostSessions: HostSessionsConfiguration(bindingsCommand: bindings ? "/usr/bin/true" : nil, ssh: "/usr/bin/false",
                                                    hosts: hosts(me: me)))
        config.sessionScope = scope
        let store = AgentLaneStore(configuration: config, backends: [claude, codex], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-client-hub-\(UUID().uuidString)")!)
        store.sessionStartProbeForTests = { [unowned self] (id: AgentLane.ID, launch: TerminalLaunch?) in
            self.attaches.append((id, launch?.arguments.joined(separator: " ") ?? "<backend's own>"))
        }
        return store
    }

    private func background(_ name: String, short: String, directory: String, state: LaneState = .waitingForInput) -> LaneStatus {
        LaneStatus(agent: "claude", state: state, lane: name, directory: directory,
                   sessionID: short + "-0000-4000-8000-000000000000", event: ClaudeAgentsList.event, agentID: short)
    }

    private func answer(_ store: AgentLaneStore, claude: [LaneStatus] = [], tmux: [String] = [],
                        folders: [String: String] = [:], bindings: [String: String] = [:], me: String = "laptop") {
        var listing = HostSessionListing(claude: claude, tmux: tmux, bindings: bindings)
        listing.tmuxFolders = folders
        store.received(listing, from: "hub-mac", hosts: hosts(me: me))
    }

    private func foundTitles(_ store: AgentLaneStore) -> [String] {
        store.detachedIDs.compactMap { id in store.lanes.first { $0.id == id }?.title }.sorted()
    }

    private func answerWithFoundSessions(_ store: AgentLaneStore, me: String = "laptop") {
        answer(store, claude: [background("Docs API", short: "ad14d703", directory: "/w/docs", state: .done),
                               background("Elsewhere", short: "bbbb2222", directory: "/w/other")],
               tmux: ["cx-docs", "cx-other"], folders: ["cx-docs": "/w/docs", "cx-other": "/w/other"], me: me)
    }

    func testAClientListsTheHubsFoundSessionsWhenTheAppsFoldersAreOnTheHub() {
        let store = makeStore(scope: .foldersOnTheHub)
        answerWithFoundSessions(store)
        XCTAssertEqual(foundTitles(store), ["Docs API", "cx-docs"],
                       "the hub's sessions in the app's folders are listed here too, and nothing outside them")
        for id in store.detachedIDs {
            XCTAssertEqual(store.lanes.first { $0.id == id }?.host, "hub-mac")
            XCTAssertEqual(store.sessions[id]?.isActive, true, "a running session on the hub is attached here")
        }
    }

    func testAClientListsTheHubsFoundSessionsWhenTheAppsFoldersNameNoMac() {
        let store = makeStore(scope: .foldersNameNoMac)
        answerWithFoundSessions(store)
        XCTAssertEqual(foundTitles(store), ["Docs API", "cx-docs"],
                       "the app's scope counts the hub's sessions as this Mac's own folders")
    }

    func testTheHubsOwnFoundRowsAreUnchanged() {
        for style in [ScopeStyle.foldersOnTheHub, .foldersNameNoMac] {
            let store = makeStore(me: "hub-mac", scope: style)
            answerWithFoundSessions(store, me: "hub-mac")
            XCTAssertTrue(store.hubFound.isEmpty, "the hub lists what its own backends find")
            XCTAssertTrue(store.detachedIDs.isEmpty)
        }
    }

    func testAClientAttachesASharedHostlessClaudeLaneOnceTheHubListsIt() throws {
        let store = makeStore()
        var lane = AgentLane(id: "overnight", title: "Overnight push", directory: URL(fileURLWithPath: "/w/data"),
                             backendID: "claude-bg")
        lane.agentSessionID = "3744482e"
        lane.sessionName = "Error Checks 2"
        // Added before the hub answers, as at launch: the lane has no host, so it is read as this Mac's for now.
        store.add(lane, open: false)
        XCTAssertTrue(attaches.isEmpty)
        answer(store, claude: [background("Overnight push", short: "3744482e", directory: "/w/root")])
        let line = try XCTUnwrap(attaches.first { $0.id == "overnight" }?.line, "attached once the hub lists it")
        XCTAssertTrue(line.contains("hub-mac") && line.contains("attach") && line.contains("3744482e"), line)
        XCTAssertFalse(line.contains("--bg"), "nothing is started in its place")
        XCTAssertEqual(store.sessions["overnight"]?.isActive, true, "the Active filter shows it, as on the hub")
        answer(store, claude: [background("Overnight push", short: "3744482e", directory: "/w/root")])
        XCTAssertEqual(attaches.count, 1, "the next answer attaches nothing again")
    }

    func testAClientAttachesACodexLaneOnTheHubThatKeepsAClaudeBindingByItsTmuxName() throws {
        let store = makeStore(bindings: true)
        var lane = AgentLane(id: "full-review", title: "Full Review", directory: URL(fileURLWithPath: "/w/data"),
                             backendID: "codex")
        lane.host = "hub-mac"
        lane.variant = "3"
        store.add(lane, open: false)
        // The lane ran Claude before it was reopened as Codex, so the hub's bindings still name a Claude session.
        answer(store, tmux: ["cx-data-3"], folders: ["cx-data-3": "/w/data"], bindings: ["full-review": "1bca8603"])
        let line = try XCTUnwrap(attaches.first { $0.id == "full-review" }?.line, "attached by its tmux name")
        XCTAssertTrue(line.contains("hub-mac") && line.contains("attach-session") && line.contains("=cx-data-3"), line)
        XCTAssertFalse(line.contains("1bca8603"))
        XCTAssertEqual(store.sessions["full-review"]?.isActive, true)
    }

    func testAClientNeverAttachesAClaudeSessionIntoACodexLaneThatKeepsItsBinding() throws {
        let store = makeStore(bindings: true)
        var lane = AgentLane(id: "print", title: "Print API", directory: URL(fileURLWithPath: "/w/data"),
                             backendID: "codex")
        lane.host = "hub-mac"
        store.add(lane, open: false)
        answer(store, claude: [background("Print API", short: "31bbf37b", directory: "/w/data", state: .running)],
               tmux: ["cx-data"], folders: ["cx-data": "/w/data"], bindings: ["print": "31bbf37b"])
        let line = try XCTUnwrap(attaches.first { $0.id == "print" }?.line)
        XCTAssertTrue(line.contains("attach-session") && line.contains("=cx-data"), line)
        XCTAssertFalse(line.contains("31bbf37b"), "a Codex row attaches its own tmux session, never the Claude one")
    }

    func testAFoundRowOnTheHubIsDroppedWhenAHostlessRowAttachesTheSameTmuxSession() throws {
        let store = makeStore()
        answer(store, tmux: ["cx-docs"], folders: ["cx-docs": "/w/docs"])
        let found = try XCTUnwrap(store.detachedIDs.first, "listed and attached before any row holds it")
        XCTAssertEqual(store.sessions[found]?.isAttached, true)
        // A row the person opened in the folder, with no host: in the shared list that is the hub.
        let lane = AgentLane(id: "locking", title: "Locking Review", directory: URL(fileURLWithPath: "/w/docs"),
                             backendID: "codex")
        store.add(lane, open: false)
        answer(store, tmux: ["cx-docs"], folders: ["cx-docs": "/w/docs"])
        XCTAssertEqual(store.sessions["locking"]?.isAttached, true, "the row attaches its session on the hub")
        XCTAssertFalse(store.detachedIDs.contains(found),
                       "the found row on the same session goes, as it does on the hub: one terminal on one session")
    }

    // MARK: A host-less lane holds what the hub reports for it

    func testAHostLessCodexLaneHoldsTheClaudeSessionItNamesWhenTheHubReportsIt() {
        let codex = CommandLaneBackend.tmuxLane(id: "cx", displayName: "Cx", command: "cx-wrapper", statusAgent: "codex")
        var lane = AgentLane(id: "review", title: "Review", directory: URL(fileURLWithPath: "/w/docs"), backendID: "cx")
        lane.agentSessionID = "9a8b7c6d"
        let fromHub = DetachedSessions.Found(backendID: "claude-bg", session: DiscoveredSession(
            kind: ClaudeBackgroundLaneBackend.kind, name: "docs-1234", directory: "/w/docs", host: "hub",
            sessionID: "9a8b7c6d-1111-2222", agentID: "9a8b7c6d"))
        let backends: [String: any LaneBackend] = ["cx": codex, "claude-bg": ClaudeBackgroundLaneBackend(id: "claude-bg")]
        XCTAssertTrue(DetachedSessions.unclaimed([fromHub], lanes: [lane], backends: backends, exactHosts: ["hub"]).isEmpty,
                      "the lane runs on the hub, so it holds the session there as the hub's own lane does")
        var elsewhere = lane
        elsewhere.host = "node"
        XCTAssertEqual(DetachedSessions.unclaimed([fromHub], lanes: [elsewhere], backends: backends, exactHosts: ["hub"]).count, 1,
                       "a lane that runs on another host holds nothing on the hub")
        XCTAssertEqual(DetachedSessions.unclaimed([fromHub], lanes: [lane], backends: backends).count, 1,
                       "without the hub's listing the rule is as before")
    }

    // MARK: A Codex lane holds no Claude session, on the hub too

    func testACodexLaneDropsTheClaudeSessionIDItKeptAndTheListStopsCarryingIt() {
        let store = makeStore(me: "hub-mac", bindings: true)
        var lane = AgentLane(id: "review", title: "Review", directory: URL(fileURLWithPath: "/w/docs"), backendID: "codex",
                             isClosable: true)
        lane.agentSessionID = "9a8b7c6d"
        store.add(lane, open: false)
        store.recordBackgroundSessionIDs([])
        XCTAssertNil(store.lanes.first { $0.id == "review" }?.agentSessionID)
        XCTAssertNil(store.sharedLaneEntries().first { $0.id == "review" }?.agentSessionID)
    }

    func testReopeningAClaudeLaneAsCodexLetsItsClaudeSessionGo() {
        let store = makeStore(me: "hub-mac")
        var lane = AgentLane(id: "notes", title: "Notes", directory: URL(fileURLWithPath: "/w/docs"), backendID: "claude-bg",
                             isClosable: true)
        lane.agentSessionID = "9a8b7c6d"
        store.add(lane, open: false)
        store.reopen("notes", as: "codex")
        XCTAssertNil(store.lanes.first { $0.id == "notes" }?.agentSessionID)
    }

    func testTheHubAttachesACodexLaneThatKeepsAClaudeBindingByItsTmuxName() throws {
        let store = makeStore(me: "hub-mac", bindings: true)
        let lane = AgentLane(id: "print", title: "Print API", directory: URL(fileURLWithPath: "/w/data"), backendID: "codex",
                             isClosable: true)
        store.add(lane, open: false)
        store.received(HostSessionListing(claude: [background("Print API", short: "31bbf37b", directory: "/w/data", state: .running)],
                                          tmux: ["cx-data"], bindings: ["print": "31bbf37b"]),
                       from: "hub-mac", hosts: hosts(me: "hub-mac"))
        XCTAssertFalse(attaches.contains { $0.line.contains("31bbf37b") }, "the hub never attaches the Claude session into it")
    }
}
