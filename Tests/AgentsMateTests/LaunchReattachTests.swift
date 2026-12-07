import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// What launch reattaches after the restore brings the rows back. A started terminal is a closure that records the
/// launch it was given, so nothing here runs tmux, a shell, ssh or an agent; every name is made up.
@MainActor
final class LaunchReattachTests: XCTestCase {
    private var cleanup: [() -> Void] = []
    private var starts: [String: TerminalLaunch?] = [:]

    override func tearDown() {
        cleanup.forEach { $0() }
        cleanup = []
        starts = [:]
        super.tearDown()
    }

    private let tmuxBackend = CommandLaneBackend.tmuxLane(
        id: "cx", displayName: "Cx", command: "cx-wrapper", statusAgent: "codex",
        tmuxSessions: TmuxLaneSessions(sessionName: { @Sendable lane in lane.sessionName }))
    private let plainBackend = CommandLaneBackend(id: "plain", displayName: "Plain", command: "plain-agent", statusAgent: "codex")

    private let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"),
                                           .init(name: "lane-mac", role: .lane, platform: "mac"),
                                           .init(name: "laptop", role: .client, platform: "mac")], selfName: "laptop")

    private func saved(_ lanes: [LaneWorkspace.Lane]) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("reattach-\(UUID().uuidString).json")
        var content = LaneWorkspaceFile()
        content.restore = LaneWorkspace(name: "Last Session", lanes: lanes)
        try content.save(file)
        cleanup.append { try? FileManager.default.removeItem(at: file) }
        return file
    }

    private func store(file: URL, reattaches: Bool = true, hostSessions: HostSessionsConfiguration? = nil,
                       sharedLanes: SharedLaneSettings? = nil) -> AgentLaneStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reattach-status-\(UUID().uuidString)")
        let feed = LaneStatusFeed(directory: LaneStatusDirectory(url: dir))
        let suite = "agentsmate-reattach-\(UUID().uuidString)"
        var config = AgentLaneStore.Configuration(termProgram: "T")
        config.sessionFileDirectory = nil
        config.notifies = false
        config.findsDetachedSessions = false
        config.sharedLanes = sharedLanes
        config.workspaceFile = file
        config.hostSessions = hostSessions
        config.reattachesOpenLanesAtLaunch = reattaches
        config.defaultsPrefix = "reattach.\(UUID().uuidString)."
        let store = AgentLaneStore(configuration: config, backends: [tmuxBackend, plainBackend], statusFeed: feed,
                                   defaults: UserDefaults(suiteName: suite)!)
        cleanup.append {
            store.detachAll()
            UserDefaults().removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        return store
    }

    private func probe(_ store: AgentLaneStore) {
        store.sessionStartProbeForTests = { [unowned self] id, launch in self.starts[id] = .some(launch) }
        for session in store.sessions.values {
            let id = session.id
            session.startProbeForTests = { [unowned self] launch in self.starts[id] = .some(launch) }
        }
    }

    func testTheSettingIsOnByDefaultAndKeepsLaunchShowsApart() {
        let config = AgentLaneStore.Configuration(termProgram: "T")
        XCTAssertTrue(config.reattachesOpenLanesAtLaunch)
        XCTAssertEqual(config.launchShows, .home)
    }

    func testARunningTmuxSessionIsReattachedAndNothingElseIs() throws {
        let file = try saved([
            .init(directory: "/w/a", backendID: "cx", sessionName: "cx-alpha", id: "a"),
            .init(directory: "/w/b", backendID: "cx", sessionName: "cx-beta", selected: true, id: "b"),
            .init(directory: "/w/c", backendID: "plain", sessionName: "cx-gamma", id: "c"),
        ])
        let store = store(file: file)
        XCTAssertTrue(store.restoreAtLaunch())
        probe(store)
        XCTAssertEqual(store.launchReattachPending, ["a", "b"], "the plain backend is never in the set")
        XCTAssertTrue(starts.isEmpty, "the restore alone attaches nothing")

        store.presenceAnswered = true
        store.apply(presence: [LanePresence(name: "cx-alpha", directory: "/w/a", attachedClients: 0, hasAgent: true),
                               LanePresence(name: "cx-gamma", directory: "/w/c", attachedClients: 0, hasAgent: true)])
        store.reattachOpenLanes()

        XCTAssertEqual(Set(starts.keys), ["a"], "only the running session of a tmux lane")
        let line = try XCTUnwrap(starts["a"]??.arguments.last)
        XCTAssertTrue(line.contains("attach-session") && line.contains("cx-alpha"), line)
        for word in ["new-session", "kill-", "send-keys", "respawn", "--resume", "--continue"] {
            XCTAssertFalse(line.contains(word), word)
        }
        XCTAssertTrue(store.launchReattachPending.isEmpty, "the ended session's row stays inactive and is let go")
        XCTAssertFalse(store.sessions["b"]?.isStarted ?? true)
        XCTAssertFalse(store.sessions["c"]?.isStarted ?? true)
        XCTAssertEqual(store.selectedID, "b", "what is selected does not change")
        XCTAssertFalse(store.sessions["a"]?.wantsFocus ?? true, "no focus")
        XCTAssertFalse(store.sessions["a"]?.resumeOnStart ?? true)
    }

    func testNothingIsAttachedBeforeThePresenceSourcesHaveAnswered() throws {
        let file = try saved([.init(directory: "/w/a", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        let store = store(file: file)
        _ = store.restoreAtLaunch()
        probe(store)
        XCTAssertEqual(store.launchReattachPending, ["a"], "not listed yet, so waiting for the first answer")
        XCTAssertTrue(starts.isEmpty, "nothing is attached for a session nobody has listed")
        store.apply(presence: [LanePresence(name: "cx-alpha", directory: "/w/a", attachedClients: 0, hasAgent: true)])
        store.reattachOpenLanes()
        XCTAssertEqual(Set(starts.keys), ["a"], "a session listed as running attaches as soon as it is listed")
        XCTAssertTrue(store.launchReattachPending.isEmpty)
        let line = try XCTUnwrap(starts["a"]??.arguments.last)
        XCTAssertTrue(line.contains("attach-session") && line.contains("cx-alpha"), line)
    }

    func testAPaneWithNoAgentIsNotARunningSession() throws {
        let file = try saved([.init(directory: "/w/a", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        let store = store(file: file)
        _ = store.restoreAtLaunch()
        probe(store)
        store.presenceAnswered = true
        store.apply(presence: [LanePresence(name: "cx-alpha", directory: "/w/a", attachedClients: 0, hasAgent: false)])
        store.reattachOpenLanes()
        XCTAssertTrue(starts.isEmpty)
        XCTAssertTrue(store.launchReattachPending.isEmpty)
    }

    func testTheSettingOffReattachesNothing() throws {
        let file = try saved([.init(directory: "/w/a", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        let store = store(file: file, reattaches: false)
        _ = store.restoreAtLaunch()
        probe(store)
        XCTAssertTrue(store.launchReattachPending.isEmpty)
        store.presenceAnswered = true
        store.apply(presence: [LanePresence(name: "cx-alpha", directory: "/w/a", attachedClients: 0, hasAgent: true)])
        store.reattachOpenLanes()
        XCTAssertTrue(starts.isEmpty)
    }

    func testALaneAlreadyStartedOrWithAnEndedSessionIsLeftAlone() throws {
        let file = try saved([.init(directory: "/w/a", backendID: "cx", sessionName: "cx-alpha", id: "a"),
                              .init(directory: "/w/b", backendID: "cx", sessionName: "cx-beta", id: "b")])
        let store = store(file: file)
        _ = store.restoreAtLaunch()
        probe(store)
        store.sessions["a"]?.markStartedForTests()
        store.sessions["b"]?.endedSession = .unconfirmed
        store.presenceAnswered = true
        store.apply(presence: [LanePresence(name: "cx-alpha", directory: "/w/a", attachedClients: 0, hasAgent: true),
                               LanePresence(name: "cx-beta", directory: "/w/b", attachedClients: 0, hasAgent: true)])
        store.reattachOpenLanes()
        XCTAssertTrue(starts.isEmpty, "a started lane is never attached a second time, and an ended session starts nothing")
        XCTAssertTrue(store.launchReattachPending.isEmpty)
    }

    func testAHostAttachesWhatItListsAfterItAnswersAndLeavesTheRest() throws {
        let inert = HostSessionsConfiguration(claude: "/usr/bin/true", tmux: "/usr/bin/true", ssh: "/usr/bin/true", hosts: hosts)
        let file = try saved([
            .init(directory: "/w/a", backendID: "cx", sessionName: "repo", id: "a"),
            .init(directory: "/w/b", backendID: "cx", sessionName: "gone", id: "b"),
            .init(directory: "/w/c", backendID: "cx", sessionName: "other", id: "c", host: "lane-mac"),
            .init(directory: "/w/d", backendID: "plain", sessionName: "repo", id: "d"),
        ])
        let store = store(file: file, hostSessions: inert)
        _ = store.restoreAtLaunch()
        probe(store)
        XCTAssertEqual(store.launchReattachPending, ["a", "b", "c"])

        store.received(.init(tmux: ["repo", "other"]), from: "hub-mac", hosts: hosts)
        XCTAssertEqual(Set(starts.keys), ["a"], "the same name on the same host; 'other' is on lane-mac, which has not answered")
        let line = try XCTUnwrap(starts["a"]??.arguments.last)
        XCTAssertTrue(line.contains("hub-mac") && line.contains("attach"), line)
        XCTAssertFalse(line.contains("||"), "no fallback that starts a session")
        XCTAssertEqual(store.launchReattachPending, ["c"], "b is not listed and is let go; c waits for its own host")

        store.received(nil, from: "lane-mac", hosts: hosts)
        XCTAssertEqual(Set(starts.keys), ["a"], "an unanswered host is unknown, not a reason to attach")
        XCTAssertTrue(store.launchReattachPending.isEmpty)
        XCTAssertFalse(store.sessions["b"]?.isStarted ?? true)
        XCTAssertFalse(store.sessions["c"]?.isStarted ?? true)
        XCTAssertFalse(store.sessions["d"]?.isStarted ?? true)
    }

    // MARK: Recovery after a host did not answer

    private func hostStore(_ lanes: [LaneWorkspace.Lane]) throws -> AgentLaneStore {
        let inert = HostSessionsConfiguration(claude: "/usr/bin/true", tmux: "/usr/bin/true", ssh: "/usr/bin/true", hosts: hosts)
        let store = store(file: try saved(lanes), hostSessions: inert)
        _ = store.restoreAtLaunch()
        probe(store)
        return store
    }

    func testLaunchWhileTheHubIsUnknownAttachesTheRowsWhenItAnswers() throws {
        let store = try hostStore([.init(directory: "/w/a", backendID: "cx", sessionName: "repo", id: "a"),
                                   .init(directory: "/w/b", backendID: "cx", sessionName: "repo-two", id: "b")])
        store.received(nil, from: "hub-mac", hosts: hosts)
        XCTAssertTrue(starts.isEmpty, "an unanswered host is unknown, not a reason to attach")
        XCTAssertTrue(store.launchReattachPending.isEmpty)

        store.received(.init(tmux: ["repo", "repo-two"]), from: "hub-mac", hosts: hosts)
        XCTAssertEqual(Set(starts.keys), ["a", "b"], "the rows were still waiting for the host")
        XCTAssertTrue(store.reattachWaiting.isEmpty)
    }

    func testARowMissingFromTheFirstListingAttachesWhenALaterOneHasIt() throws {
        let store = try hostStore([.init(directory: "/w/a", backendID: "cx", sessionName: "repo", id: "a")])
        store.received(.init(tmux: []), from: "hub-mac", hosts: hosts)
        XCTAssertTrue(starts.isEmpty)
        XCTAssertEqual(store.reattachWaiting["a"], "hub-mac")
        store.received(.init(tmux: []), from: "hub-mac", hosts: hosts)
        XCTAssertTrue(starts.isEmpty)
        XCTAssertEqual(store.reattachWaiting["a"], "hub-mac", "still waiting after a second listing without it")

        store.received(.init(tmux: ["repo"]), from: "hub-mac", hosts: hosts)
        XCTAssertEqual(Set(starts.keys), ["a"])
    }

    func testARowThePersonClosedIsNotReattachedWhenTheHostRecovers() throws {
        let store = try hostStore([.init(directory: "/w/a", backendID: "cx", sessionName: "repo", id: "a"),
                                   .init(directory: "/w/b", backendID: "cx", sessionName: "repo-two", id: "b")])
        store.received(nil, from: "hub-mac", hosts: hosts)
        store.close("a", origin: .person)
        store.received(.init(tmux: ["repo", "repo-two"]), from: "hub-mac", hosts: hosts)
        XCTAssertEqual(Set(starts.keys), ["b"], "only the row nobody closed attaches")
    }

    func testARegistryRowThatAppearsAfterTheFirstPassIsAttached() throws {
        let store = try hostStore([.init(directory: "/w/a", backendID: "cx", sessionName: "repo", id: "a")])
        store.received(.init(tmux: ["repo", "late"]), from: "hub-mac", hosts: hosts)
        XCTAssertEqual(Set(starts.keys), ["a"])
        let list = SharedLaneList(lanes: [.init(id: "late-row", title: "Late", directory: "/w/late", backendID: "cx",
                                                sessionName: "late", order: 0)])
        store.applyShared(list, captured: [], skipping: [])
        probe(store)
        XCTAssertNotNil(store.sessions["late-row"])
        XCTAssertEqual(Set(starts.keys), ["a", "late-row"], "the row the list added is attached without waiting for the next listing")
    }

    func testARowOfAnotherHostWaitsForItsOwnHost() throws {
        let store = try hostStore([.init(directory: "/w/a", backendID: "cx", sessionName: "repo", id: "a"),
                                   .init(directory: "/w/c", backendID: "cx", sessionName: "other", id: "c", host: "lane-mac")])
        store.received(nil, from: "hub-mac", hosts: hosts)
        store.received(nil, from: "lane-mac", hosts: hosts)
        store.received(.init(tmux: ["repo", "other"]), from: "hub-mac", hosts: hosts)
        XCTAssertEqual(Set(starts.keys), ["a"])
        store.received(.init(tmux: ["other"]), from: "lane-mac", hosts: hosts)
        XCTAssertEqual(Set(starts.keys), ["a", "c"])
    }

    // MARK: Shared lanes with no host sessions setting

    private final class IdleTransport: SharedLaneTransport, @unchecked Sendable {
        func read() throws -> Data? { nil }
        func write(_ data: Data) throws {}
    }

    private func sharedSettings() -> SharedLaneSettings {
        SharedLaneSettings(appID: "example.app",
                           cacheFile: FileManager.default.temporaryDirectory.appendingPathComponent("c-\(UUID().uuidString).json"),
                           restores: false, transport: IdleTransport(), hosts: hosts, ownerTransport: IdleTransport())
    }

    func testAnAppWithSharedLanesAndNoHostSessionsReattachesAHubRowOnceTheHubAnswers() throws {
        let previous = (AgentLaneStore.fallbackHostSessions, AgentLaneStore.sharedLanesStartDelay)
        AgentLaneStore.fallbackHostSessions = HostSessionsConfiguration(claude: "/usr/bin/true", tmux: "/usr/bin/true",
                                                                        ssh: "/usr/bin/true", hosts: hosts)
        AgentLaneStore.sharedLanesStartDelay = 3600
        defer { (AgentLaneStore.fallbackHostSessions, AgentLaneStore.sharedLanesStartDelay) = previous }
        let store = store(file: try saved([.init(directory: "/w/a", backendID: "cx", sessionName: "repo", id: "a")]),
                          sharedLanes: sharedSettings())
        _ = store.restoreAtLaunch()
        probe(store)
        XCTAssertNotNil(store.effectiveHostSessions)
        store.received(nil, from: "hub-mac", hosts: hosts)
        XCTAssertTrue(starts.isEmpty)
        store.received(.init(tmux: ["repo"]), from: "hub-mac", hosts: hosts)
        XCTAssertEqual(Set(starts.keys), ["a"])
        let line = try XCTUnwrap(starts["a"]??.arguments.last)
        XCTAssertTrue(line.contains("hub-mac") && line.contains("attach"), line)
    }

    func testAnAppWithNeitherSharedLanesNorHostSessionsListsNothingRemotely() throws {
        let store = store(file: try saved([.init(directory: "/w/a", backendID: "cx", sessionName: "repo", id: "a")]))
        _ = store.restoreAtLaunch()
        probe(store)
        XCTAssertNil(store.effectiveHostSessions)
        XCTAssertNil(store.listingHosts, "nothing asked a host")
        store.received(.init(tmux: ["repo"]), from: "hub-mac", hosts: hosts)
        XCTAssertTrue(starts.isEmpty, "no setting, so nothing is attached on another host")
    }

    func testARunningRowCountsAsActiveOnlyWhileItIsAttachingOrAttached() throws {
        let file = try saved([.init(directory: "/w/a", backendID: "cx", sessionName: "cx-alpha", id: "a"),
                              .init(directory: "/w/b", backendID: "cx", sessionName: "cx-beta", id: "b"),
                              .init(directory: "/w/c", backendID: "cx", sessionName: "cx-gamma", id: "c")])
        let store = store(file: file)
        _ = store.restoreAtLaunch()
        probe(store)
        XCTAssertEqual(store.launchReattachPending, ["a", "b", "c"])
        XCTAssertFalse(store.sessions["a"]?.isActive ?? true, "nothing known to run yet")

        store.presenceAnswered = true
        store.apply(presence: [LanePresence(name: "cx-alpha", directory: "/w/a", attachedClients: 0, hasAgent: true),
                               LanePresence(name: "cx-beta", directory: "/w/b", attachedClients: 0, hasAgent: true)])
        store.reattachOpenLanes()
        XCTAssertEqual(Set(starts.keys), ["a", "b"])
        XCTAssertTrue(store.launchReattachPending.isEmpty)
        XCTAssertFalse(store.sessions["a"]?.isAttachPending ?? true)
        XCTAssertTrue(store.sessions["a"]?.isActive ?? false, "running and attached")
        XCTAssertTrue(store.sessions["b"]?.isActive ?? false, "running and attached")
        XCTAssertFalse(store.sessions["c"]?.isActive ?? true, "not running, so nothing is attached or attaching")
        XCTAssertNil(starts["c"], "and nothing is started for it")
    }

    func testARowThatAppearsAfterTheRestoreJoinsTheReattach() throws {
        let file = try saved([.init(directory: "/w/a", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        let store = store(file: file)
        _ = store.restoreAtLaunch()
        probe(store)
        store.presenceAnswered = true
        store.apply(presence: [LanePresence(name: "cx-alpha", directory: "/w/a", attachedClients: 0, hasAgent: true),
                               LanePresence(name: "cx-late", directory: "/w/l", attachedClients: 0, hasAgent: true)])
        store.reattachOpenLanes()
        XCTAssertEqual(Set(starts.keys), ["a"])

        var late = AgentLane(id: "late", title: "Late", directory: URL(fileURLWithPath: "/w/l"), backendID: "cx")
        late.sessionName = "cx-late"
        _ = store.add(late, focus: false, open: false, origin: .system)
        probe(store)
        store.apply(presence: [LanePresence(name: "cx-late", directory: "/w/l", attachedClients: 0, hasAgent: true)])
        store.reattachOpenLanes()
        XCTAssertEqual(Set(starts.keys), ["a", "late"], "a lane that was not in the restore snapshot attaches too")
        let line = try XCTUnwrap(starts["late"]??.arguments.last)
        XCTAssertTrue(line.contains("attach-session") && line.contains("cx-late"), line)
    }
    /// An app whose backend names its sessions after the folder and gives no variant status name matches a row to its
    /// status by folder, so the row holds no session name; the exact derived name still attaches, and a session that
    /// only shares the folder does not.
    func testARowNamedByItsFolderAttachesTheSessionOfThatExactName() throws {
        let folderBackend = CommandLaneBackend.tmuxLane(
            id: "fx", displayName: "Fx", command: "fx-wrapper", statusAgent: "codex", variantFlag: "-n",
            tmuxSessions: TmuxLaneSessions(prefixes: ["fx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "fx-")))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reattach-status-\(UUID().uuidString)")
        let suite = "agentsmate-reattach-\(UUID().uuidString)"
        var config = AgentLaneStore.Configuration(termProgram: "T")
        config.sessionFileDirectory = nil
        config.notifies = false
        config.findsDetachedSessions = false
        config.sharedLanes = nil
        config.defaultsPrefix = "reattach.\(UUID().uuidString)."
        let store = AgentLaneStore(configuration: config, backends: [folderBackend],
                                   statusFeed: LaneStatusFeed(directory: LaneStatusDirectory(url: dir)),
                                   defaults: UserDefaults(suiteName: suite)!)
        cleanup.append {
            store.detachAll()
            UserDefaults().removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let folder = URL(fileURLWithPath: "/w/Alpha")
        var second = AgentLane(id: "second", title: "Alpha 2", directory: folder, backendID: "fx")
        second.variant = "4242"
        store.sync(lanes: [AgentLane(id: "first", title: "Alpha", directory: folder, backendID: "fx"), second,
                           AgentLane(id: "idle", title: "Beta", directory: URL(fileURLWithPath: "/w/Beta"), backendID: "fx")])
        _ = store.restoreAtLaunch()
        probe(store)
        XCTAssertEqual(store.launchReattachPending, ["first", "second", "idle"])

        store.presenceAnswered = true
        store.apply(presence: [LanePresence(name: "fx-alpha", directory: "/w/Alpha", attachedClients: 0, hasAgent: true),
                               LanePresence(name: "fx-alpha-4242", directory: "/w/Alpha", attachedClients: 0, hasAgent: true),
                               LanePresence(name: "fx-other", directory: "/w/Beta", attachedClients: 0, hasAgent: true)])
        store.reattachOpenLanes()

        XCTAssertEqual(Set(starts.keys), ["first", "second"], "each by its own name; a session of another name in the folder is not the row's")
        XCTAssertTrue(try XCTUnwrap(starts["first"]??.arguments.last).contains("fx-alpha"))
        let line = try XCTUnwrap(starts["second"]??.arguments.last)
        XCTAssertTrue(line.contains("attach-session") && line.contains("fx-alpha-4242"), line)
        XCTAssertFalse(line.contains("||"), "no fallback that starts a session")
        XCTAssertNil(starts["idle"])
        XCTAssertTrue(store.launchReattachPending.isEmpty)
    }
}
