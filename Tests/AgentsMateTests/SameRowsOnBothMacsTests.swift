import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A row's host and the rows an app lists are decided the same way on the hub and on a client. Stand-ins only.
@MainActor
final class SameRowsOnBothMacsTests: XCTestCase {
    private var folder: URL!
    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("same-\(UUID().uuidString)", isDirectory: true)
        let url = folder!
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    }

    private func hosts(me: String) -> AgentHosts {
        AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"),
                           .init(name: "laptop", role: .client, platform: "mac")], selfName: me)
    }

    private func makeStore(me: String) -> AgentLaneStore {
        var claude = ClaudeBackgroundLaneBackend(id: "bg", claude: "/usr/bin/true")
        claude.agentsListCache = folder.appendingPathComponent("agents.json")
        claude.startedIDDirectory = folder.appendingPathComponent("started", isDirectory: true)
        claude.localHostNames = [me]
        claude.registryHostNames = ["hub-mac", "laptop"]
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  hostSessions: HostSessionsConfiguration(ssh: "/usr/bin/false", hosts: hosts(me: me)))
        let store = AgentLaneStore(configuration: config, backends: [claude], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-same-\(UUID().uuidString)")!)
        store.sessionStartProbeForTests = { _, _ in }
        return store
    }

    private func running(_ short: String, name: String = "docs") -> LaneStatus {
        LaneStatus(agent: "claude", state: .running, lane: name, directory: "/w/docs",
                   sessionID: "\(short)-1111-4111-8111-111111111111", message: "background session",
                   event: ClaudeAgentsList.event, agentID: short)
    }

    func testAHostLessLaneTheHubsBindingsTieToAHubSessionIsTheHubsOnAClient() {
        let store = makeStore(me: "laptop")
        var listing = HostSessionListing(claude: [running("aaaa1111")], bindings: ["lane-1": "aaaa1111"], bindingsKnown: true)
        listing.home = "/Users/h"
        store.received(listing, from: "hub-mac", hosts: hosts(me: "laptop"))
        let lane = AgentLane(id: "lane-1", title: "Docs", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
        store.add(lane, open: false)
        XCTAssertEqual(store.sessionHost(for: lane), "hub-mac")
    }

    func testAHostLessLaneWhoseSavedSessionRunsOnTheClientIsTheClientsOnTheHub() {
        let store = makeStore(me: "hub-mac")
        store.received(HostSessionListing(claude: []), from: "hub-mac", hosts: hosts(me: "hub-mac"))
        store.received(HostSessionListing(claude: [running("bbbb2222")]), from: "laptop", hosts: hosts(me: "hub-mac"))
        var lane = AgentLane(id: "lane-2", title: "Ares", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
        lane.agentSessionID = "bbbb2222"
        store.add(lane, open: false)
        XCTAssertEqual(store.sessionHost(for: lane), "laptop")
        XCTAssertEqual(store.liveHost(for: lane), "laptop")
    }

    func testASessionThisMacRunsStaysThisMacsEvenWhenAnotherListsTheSameId() {
        let store = makeStore(me: "hub-mac")
        store.received(HostSessionListing(claude: [running("cccc3333")]), from: "hub-mac", hosts: hosts(me: "hub-mac"))
        store.received(HostSessionListing(claude: [running("cccc3333")]), from: "laptop", hosts: hosts(me: "hub-mac"))
        var lane = AgentLane(id: "lane-3", title: "Docs", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
        lane.agentSessionID = "cccc3333"
        store.add(lane, open: false)
        XCTAssertEqual(store.sessionHost(for: lane), "hub-mac")
    }

    func testTheHubAsksTheClientsAndAClientDoesNot() {
        let hub = HostSessions.askedHosts(hosts(me: "hub-mac")).map(\.name)
        XCTAssertEqual(Set(hub), ["hub-mac", "laptop"])
        let client = HostSessions.askedHosts(hosts(me: "laptop")).map(\.name)
        XCTAssertEqual(Set(client), ["hub-mac"])
    }

    // MARK: A client that does not answer

    func testTheHubAsksAClientWithAShortConnectTimeoutAndAnyoneElseWithTheUsualOne() throws {
        let config = HostSessionsConfiguration(ssh: "/usr/bin/ssh", hosts: hosts(me: "hub-mac"))
        let quick = try XCTUnwrap(HostSessions.command(host: "laptop", config: config, quick: true))
        XCTAssertTrue(quick.arguments.contains("ConnectTimeout=3"))
        let usual = try XCTUnwrap(HostSessions.command(host: "laptop", config: config))
        XCTAssertTrue(usual.arguments.contains("ConnectTimeout=\(config.connectTimeout)"))
    }

    func testAClientThatDoesNotAnswerKeepsItsRowsWhereTheyWereAndEndsNothing() {
        let store = makeStore(me: "hub-mac")
        store.received(HostSessionListing(claude: []), from: "hub-mac", hosts: hosts(me: "hub-mac"))
        store.received(HostSessionListing(claude: [running("bbbb2222")]), from: "laptop", hosts: hosts(me: "hub-mac"))
        var lane = AgentLane(id: "lane-2", title: "Ares", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
        lane.agentSessionID = "bbbb2222"
        store.add(lane, open: false)
        XCTAssertEqual(store.sessionHost(for: lane), "laptop")

        store.received(nil, from: "laptop")
        XCTAssertEqual(store.sessionHost(for: lane), "laptop", "the row stays on the client that last said it runs it")
        XCTAssertTrue(store.unknownHosts.contains("laptop"), "so nothing is attached or ended on its word")
        XCTAssertTrue(store.lanes.contains { $0.id == "lane-2" })

        store.received(HostSessionListing(claude: [running("bbbb2222")]), from: "laptop", hosts: hosts(me: "hub-mac"))
        XCTAssertFalse(store.unknownHosts.contains("laptop"))
    }

    func testAClientsSilenceNeverHoldsUpTheHubsOwnListing() async {
        let config = HostSessionsConfiguration(ssh: "/bin/sleep", connectTimeout: 1, timeout: 60, hosts: hosts(me: "hub-mac"))
        let started = Date()
        let answer = await HostSessions.list(host: "laptop", config: config, quick: true)
        XCTAssertNil(answer)
        XCTAssertLessThan(Date().timeIntervalSince(started), HostSessions.quickTimeout + 5, "a client that is away costs seconds, not the full wait")
    }

    func testALaneSavedWithAHostAndOneSavedWithoutAgreeOnWhereTheSessionRuns() {
        for me in ["hub-mac", "laptop"] {
            let store = makeStore(me: me)
            store.received(HostSessionListing(claude: [running("eeee5555")]), from: "hub-mac", hosts: hosts(me: me))
            store.received(HostSessionListing(claude: []), from: "laptop", hosts: hosts(me: me))
            var named = AgentLane(id: "named", title: "Vantage", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
            named.host = "hub-mac"
            named.agentSessionID = "eeee5555"
            var bare = AgentLane(id: "bare", title: "Vantage", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
            bare.agentSessionID = "eeee5555"
            store.add(named, open: false)
            store.add(bare, open: false)
            XCTAssertEqual(store.sessionHost(for: named), "hub-mac", "as seen from \(me)")
            XCTAssertEqual(store.sessionHost(for: bare), "hub-mac", "as seen from \(me)")
        }
    }

    func testARowThatKnowsNoSessionIdTakesTheMacThatRunsTheOneSessionInItsFolder() {
        for me in ["hub-mac", "laptop"] {
            let store = makeStore(me: me)
            store.received(HostSessionListing(claude: [running("ffff6666")]), from: "hub-mac", hosts: hosts(me: me))
            store.received(HostSessionListing(claude: []), from: "laptop", hosts: hosts(me: me))
            let lane = AgentLane(id: "folder", title: "Triage", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
            store.add(lane, open: false)
            XCTAssertEqual(store.sessionHost(for: lane), "hub-mac", "as seen from \(me)")
        }
    }

    func testARowWhoseSessionRunsNowhereShowsTheSameHostOnEveryMac() {
        for me in ["hub-mac", "laptop"] {
            let store = makeStore(me: me)
            store.received(HostSessionListing(claude: []), from: "hub-mac", hosts: hosts(me: me))
            store.received(HostSessionListing(claude: []), from: "laptop", hosts: hosts(me: me))
            var bare = AgentLane(id: "bare", title: "License Server 2", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
            bare.agentSessionID = "aaaa9999"
            var named = bare
            named.id = "named"
            named.host = "laptop"
            store.add(bare, open: false)
            store.add(named, open: false)
            XCTAssertEqual(store.sessionHost(for: bare), "hub-mac", "no host recorded: the hub, as seen from \(me)")
            XCTAssertEqual(store.sessionHost(for: named), "laptop", "the host it last ran on, as seen from \(me)")
            XCTAssertTrue(store.lanes.contains { $0.id == "bare" }, "the row is not hidden")
        }
    }

    func testARowIsNotMovedWhileAMacHasNotAnswered() {
        let store = makeStore(me: "laptop")
        store.received(HostSessionListing(claude: []), from: "laptop", hosts: hosts(me: "laptop"))
        var lane = AgentLane(id: "bare", title: "Docs", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
        lane.agentSessionID = "aaaa9999"
        store.add(lane, open: false)
        XCTAssertEqual(store.sessionHost(for: lane), "laptop", "the hub has not answered, so nothing is said about where it ran")
    }

    // MARK: One conversation on the hub, seen from a client

    func testAClientDropsAHubFoundRowWhoseConversationARunningHubSessionHolds() {
        let store = makeStore(me: "laptop")
        let conversation = "2ef13358-8c7d-4d06-b44d-73227343fa2d"
        var ledger = SessionLedger()
        var runningJob = SessionLedger.Job(short: "78aa5798", sessionID: "78aa5798-0000-4000-8000-000000000000", resumeID: conversation)
        runningJob.state = "running"
        var blockedJob = SessionLedger.Job(short: "3d254c85", sessionID: "3d254c85-0000-4000-8000-000000000000", resumeID: conversation)
        blockedJob.state = "blocked"
        ledger.jobs = ["78aa5798": runningJob, "3d254c85": blockedJob]
        var listing = HostSessionListing(claude: [running("78aa5798"), running("3d254c85")])
        listing.ledger = ledger
        store.received(listing, from: "hub-mac", hosts: hosts(me: "laptop"))
        func found(_ short: String) -> DetachedSessions.Found {
            .init(backendID: "bg", session: DiscoveredSession(kind: ClaudeBackgroundLaneBackend.kind, name: short, directory: "/w/docs",
                                                              host: "hub-mac", sessionID: "\(short)-0000-4000-8000-000000000000", agentID: short))
        }
        XCTAssertTrue(store.duplicatesRunningConversation(found("3d254c85")), "the blocked one shares the running one's conversation")
        XCTAssertFalse(store.duplicatesRunningConversation(found("78aa5798")), "the running one stays")
    }

    func testARowWithAnyBackendTakesTheMacThatRunsItsSavedSession() {
        for me in ["hub-mac", "laptop"] {
            let store = makeStore(me: me)
            store.received(HostSessionListing(claude: [running("9999aaaa")]), from: "hub-mac", hosts: hosts(me: me))
            store.received(HostSessionListing(claude: []), from: "laptop", hosts: hosts(me: me))
            var lane = AgentLane(id: "cmd", title: "Triage", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
            lane.agentSessionID = "9999aaaa"
            store.add(lane, open: false)
            XCTAssertEqual(store.sessionHost(for: lane), "hub-mac", "as seen from \(me)")
        }
    }

    func testAClientThatIsNotAskedForItsOwnSessionsStillDecidesARowThatRunsNowhere() {
        let dir = folder.appendingPathComponent("feed", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var claude = ClaudeBackgroundLaneBackend(id: "bg", claude: "/usr/bin/true")
        claude.agentsListCache = folder.appendingPathComponent("agents.json")
        claude.startedIDDirectory = folder.appendingPathComponent("started", isDirectory: true)
        claude.localHostNames = ["laptop"]
        claude.registryHostNames = ["hub-mac", "laptop"]
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  hostSessions: HostSessionsConfiguration(ssh: "/usr/bin/false", hosts: hosts(me: "laptop")))
        let store = AgentLaneStore(configuration: config, backends: [claude], statusFeed: LaneStatusFeed(directory: LaneStatusDirectory(url: dir)),
                                   defaults: UserDefaults(suiteName: "agentsmate-same-\(UUID().uuidString)")!)
        store.sessionStartProbeForTests = { _, _ in }
        store.received(HostSessionListing(claude: []), from: "hub-mac", hosts: hosts(me: "laptop"))
        var bare = AgentLane(id: "bare", title: "License Server 2", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
        bare.agentSessionID = "aaaa9999"
        store.add(bare, open: false)
        XCTAssertEqual(store.sessionHost(for: bare), "hub-mac", "the hub, as on the hub itself")
    }
}
