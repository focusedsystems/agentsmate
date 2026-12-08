import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A row run by a tmux wrapper whose bindings own a Claude background session. Every name here is made up.
@MainActor
final class TmuxRowBoundSessionTests: XCTestCase {
    private let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac")], selfName: "hub-mac")
    private let folder = "/w/juniper"
    private let short = "f4eced18"
    private var starts: [String: TerminalLaunch?] = [:]

    override func tearDown() {
        starts = [:]
        super.tearDown()
    }

    private func store(defaults: UserDefaults? = nil, prefix: String = "tmux-bound.", closesWhenEnded: Bool = false) -> AgentLaneStore {
        let defaults = defaults ?? UserDefaults(suiteName: "agentsmate-tmux-bound-\(UUID().uuidString)")!
        var config = AgentLaneStore.Configuration(
            termProgram: "T", defaultsPrefix: prefix, sessionFileDirectory: nil, sharedLanes: nil,
            hostSessions: HostSessionsConfiguration(claude: "/usr/bin/true", tmux: "/usr/bin/true",
                                                    bindingsCommand: "/usr/bin/true", ssh: "/usr/bin/true", hosts: hosts))
        config.findsDetachedSessions = false
        if closesWhenEnded { config.closesLaneWhenSessionEnds = { _ in true } }
        let wrapper = CommandLaneBackend.tmuxLane(id: "area", displayName: "Area", command: "wrapper", statusAgent: "claude",
                                                  tmuxSessions: TmuxLaneSessions(sessionName: { @Sendable _ in "juniper" }))
        let store = AgentLaneStore(configuration: config, backends: [wrapper], statusFeed: nil, defaults: defaults)
        store.add(AgentLane(id: "Juniper", title: "Juniper", directory: URL(fileURLWithPath: folder), backendID: "area"),
                  open: false)
        for session in store.sessions.values {
            let id = session.id
            session.startProbeForTests = { [unowned self] launch in self.starts[id] = .some(launch) }
        }
        return store
    }

    private func listing(live: Bool) -> HostSessionListing {
        let running = LaneStatus(agent: "claude", state: .running, lane: "Juniper", directory: folder,
                                 sessionID: short + "-1111-2222", event: ClaudeAgentsList.event, agentID: short)
        return HostSessionListing(claude: live ? [running] : [], bindings: ["Juniper": short])
    }

    func testARowLaunchFoundNothingToAttachTakesItsBoundSessionOnceItRuns() throws {
        let store = store()
        store.received(listing(live: false), from: "hub-mac", hosts: hosts)
        XCTAssertTrue(starts.isEmpty, "nothing runs yet")
        XCTAssertTrue(store.reattachAwaiting.contains("Juniper"))

        // Nothing else is waiting on the row: only the awaiting set can bring it back.
        store.reattachWaiting = [:]
        store.launchReattachPending = []
        store.received(listing(live: true), from: "hub-mac", hosts: hosts)

        let launch = try XCTUnwrap(starts["Juniper"] ?? nil, "the bound session is attached through the background backend")
        XCTAssertTrue(launch.arguments.last?.hasSuffix("attach '\(short)'") == true, "\(launch.arguments)")
    }

    func testARowTheAppPutAwayIsNotBroughtBack() throws {
        let store = store()
        store.received(listing(live: false), from: "hub-mac", hosts: hosts)
        XCTAssertTrue(store.reattachAwaiting.contains("Juniper"))
        store.collapse("Juniper")
        XCTAssertFalse(store.reattachAwaiting.contains("Juniper"))
    }

    func testAClaudeRowsEndedCheckIsNotKeptAcrossALaunch() {
        let suite = "agentsmate-tmux-bound-ended-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let prefix = "tmux-bound-ended."
        defaults.set(["Juniper"], forKey: prefix + "endedSessions")
        let store = store(defaults: defaults, prefix: prefix, closesWhenEnded: true)
        XCTAssertNil(store.sessions["Juniper"]?.endedSession, "its session may have kept running while the app was closed")
        XCTAssertEqual(defaults.stringArray(forKey: store.keys.endedSessions) ?? [], [], "the stale entry is dropped")

        store.setEndedSession(.unconfirmed, on: store.sessions["Juniper"]!)
        XCTAssertEqual(defaults.stringArray(forKey: store.keys.endedSessions) ?? [], [], "and a new one is not written")
    }

    func testACodexRowsEndedCheckIsStillKept() {
        let codex = CommandLaneBackend.tmuxLane(id: "cx", displayName: "Cx", command: "wrapper", statusAgent: "codex",
                                                tmuxSessions: TmuxLaneSessions(sessionName: { @Sendable _ in "x" }))
        XCTAssertTrue(AgentLaneStore.keepsEndedSessionAcrossLaunch(codex))
        XCTAssertFalse(AgentLaneStore.keepsEndedSessionAcrossLaunch(ClaudeBackgroundLaneBackend(id: "claude-bg")))
    }

    // MARK: One session, two spellings of its id

    private func peer(priority: Int, sessionID: String?, attachedID: String?) -> AttachPeers.Peer {
        let row = DisplayedExport.Row(title: "Area", laneID: "area", backend: "claude-bg", sessionID: sessionID,
                                      attachedSessionID: attachedID, sessionName: "juniper", host: nil, state: .active, attached: true)
        return .init(bundleID: "com.example.area", name: "Area", priority: priority, rows: [row])
    }

    func testTheShortIdAndTheConversationIdOfOneSessionAreTheSameSession() {
        let full = short + "-0000-4000-8000-000000000001"
        var byShort = AttachIdentity()
        byShort.ids = [short]
        var byFull = AttachIdentity()
        byFull.ids = [full]
        for identity in [byShort, byFull] {
            for row in [peer(priority: 10, sessionID: short, attachedID: nil), peer(priority: 10, sessionID: nil, attachedID: full)] {
                let owner = AttachDeferral.owner(of: AttachIdentity(ids: Set(identity.ids.flatMap(AttachIdentity.forms(of:)))),
                                                 ownBundleID: "com.example.hub", ownPriority: 0, peers: [row], sameHost: { _, _ in true })
                XCTAssertEqual(owner?.bundleID, "com.example.area")
            }
        }
    }

    func testAnotherSessionWithTheSameShortPrefixOnlyIsNotTheSame() {
        var identity = AttachIdentity()
        identity.ids = Set(AttachIdentity.forms(of: short + "-0000-4000-8000-000000000001"))
        let other = peer(priority: 10, sessionID: "f4eced19", attachedID: nil)
        XCTAssertNil(AttachDeferral.owner(of: identity, ownBundleID: "com.example.hub", ownPriority: 0, peers: [other],
                                          sameHost: { _, _ in true }))
        XCTAssertNil(AttachIdentity.shortForm(of: "f4eced18"))
        XCTAssertNil(AttachIdentity.shortForm(of: "f4eced18-not-a-uuid"))
    }
}
