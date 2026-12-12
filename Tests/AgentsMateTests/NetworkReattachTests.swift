import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A client row whose attach over ssh the network cut reattaches by itself once the hub answers. Stand-ins only.
@MainActor
final class NetworkReattachTests: XCTestCase {
    private var folder: URL!
    private var attaches: [String] = []
    private var answers: [HostSessionListing?] = []
    private var asked = 0

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("net-\(UUID().uuidString)", isDirectory: true)
        let url = folder!
        attaches = []; answers = []; asked = 0
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    }

    private let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"),
                                           .init(name: "laptop", role: .client, platform: "mac")], selfName: "laptop")

    private func running(_ short: String) -> LaneStatus {
        LaneStatus(agent: "claude", state: .running, lane: "docs", directory: "/w/docs",
                   sessionID: "11111111-1111-4111-8111-111111111111", event: ClaudeAgentsList.event, agentID: short)
    }

    private func makeStore() -> (AgentLaneStore, AgentLaneSession) {
        var claude = ClaudeBackgroundLaneBackend(id: "bg", claude: "/usr/bin/true")
        claude.agentsListCache = folder.appendingPathComponent("agents.json")
        claude.startedIDDirectory = folder.appendingPathComponent("started", isDirectory: true)
        claude.localHostNames = ["laptop"]
        claude.registryHostNames = ["hub-mac", "laptop"]
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  hostSessions: HostSessionsConfiguration(ssh: "/usr/bin/false", hosts: hosts))
        let store = AgentLaneStore(configuration: config, backends: [claude], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-net-\(UUID().uuidString)")!)
        store.sessionStartProbeForTests = { [unowned self] id, launch in
            self.attaches.append(id + " " + (launch?.arguments.joined(separator: " ") ?? ""))
        }
        store.networkRetryDelays = [0.05, 0.05, 0.05, 0.05]
        store.hostListerForTests = { [unowned self] _ in
            self.asked += 1
            return self.answers.isEmpty ? nil : self.answers.removeFirst()
        }
        var lane = AgentLane(id: "row", title: "Docs", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
        lane.agentSessionID = "aaaa1111"
        // In the shared list a row with no host is the hub's: the session runs there.
        store.received(HostSessionListing(claude: [running("aaaa1111")]), from: "hub-mac", hosts: hosts)
        store.add(lane, open: false)
        let session = store.sessions["row"]!
        store.attachInBackground("row")
        attaches = []
        return (store, session)
    }

    private func drop(_ session: AgentLaneSession, _ exit: TerminalExit) {
        session.lastExit = exit
        session.processEnded(ofView: ObjectIdentifier(session.view))
    }

    private func settle(_ seconds: Double = 0.6) async { try? await Task.sleep(for: .seconds(seconds)) }

    func testSshsOwnFailureCodeOrASignalIsADropAndAnyOtherEndIsNot() {
        XCTAssertTrue(TerminalExit.exited(255).looksLikeNetworkDrop)
        XCTAssertTrue(TerminalExit.signaled.looksLikeNetworkDrop)
        XCTAssertFalse(TerminalExit.exited(0).looksLikeNetworkDrop, "/exit")
        XCTAssertFalse(TerminalExit.exited(1).looksLikeNetworkDrop, "the remote command's own code")
        XCTAssertFalse(TerminalExit.unknown.looksLikeNetworkDrop)
        XCTAssertEqual(TerminalExit(waitStatus: 255 << 8), .exited(255))
        XCTAssertEqual(TerminalExit(waitStatus: SIGHUP), .signaled)
    }

    func testADroppedRowWaitsForTheHubAndReattachesInPlace() async {
        let (store, session) = makeStore()
        store.selectedID = nil
        answers = [nil, nil, HostSessionListing(claude: [running("aaaa1111")])]
        drop(session, .exited(255))
        XCTAssertNotNil(store.networkDrops["row"], "it waits for the hub")
        await settle()
        XCTAssertEqual(asked, 3, "asked again while the hub did not answer")
        XCTAssertEqual(attaches.count, 1)
        XCTAssertTrue(attaches.first?.contains("aaaa1111") ?? false, "exactly its own session")
        XCTAssertTrue(store.sessions["row"] === session, "the same row")
        XCTAssertNil(store.selectedID, "nothing is selected by it")
        XCTAssertNil(store.networkDrops["row"])
    }

    func testAnExitTheSessionChoseIsNotReattached() async {
        let (store, session) = makeStore()
        answers = [HostSessionListing(claude: [running("aaaa1111")])]
        drop(session, .exited(0))
        XCTAssertNil(store.networkDrops["row"])
        await settle(0.3)
        XCTAssertTrue(attaches.isEmpty)
    }

    func testClosingOrStoppingTheRowWhileItWaitsEndsTheWaiting() async {
        let (store, session) = makeStore()
        answers = []
        drop(session, .signaled)
        XCTAssertNotNil(store.networkDrops["row"])
        store.cancelNetworkReattach("row")
        answers = [HostSessionListing(claude: [running("aaaa1111")])]
        await settle(0.3)
        XCTAssertTrue(attaches.isEmpty, "the person's Close or Stop is final")
        XCTAssertNil(store.networkDrops["row"])
    }

    /// The hub, just back from an outage, answered before it listed its sessions again. That is not the session ending.
    func testAHubThatFirstAnswersWithoutTheSessionIsAskedAgainBeforeTheRowIsGivenUp() async {
        let (store, session) = makeStore()
        store.selectedID = nil
        answers = [HostSessionListing(claude: []), HostSessionListing(claude: [running("aaaa1111")])]
        drop(session, .exited(255))
        await settle()
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(attaches.count, 1, "reattached once the hub lists it")
        XCTAssertNil(store.networkDrops["row"])
    }

    func testAHubThatAnswersWithoutTheSessionLeavesTheRowToTheEndedRules() async {
        let (store, session) = makeStore()
        answers = [HostSessionListing(claude: []), HostSessionListing(claude: []), HostSessionListing(claude: [])]
        drop(session, .exited(255))
        await settle(0.6)
        XCTAssertTrue(attaches.isEmpty, "nothing is started in its place")
        XCTAssertNil(store.networkDrops["row"])
    }
    func testSeveralRowsWaitingOnTheSameHostAllReattachOnOneAnswer() async {
        let (store, session) = makeStore()
        var lane = AgentLane(id: "row2", title: "Docs 2", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
        lane.agentSessionID = "bbbb2222"
        store.received(HostSessionListing(claude: [running("aaaa1111"), running("bbbb2222")]), from: "hub-mac", hosts: hosts)
        store.add(lane, open: false)
        let second = store.sessions["row2"]!
        store.attachInBackground("row2")
        attaches = []
        // One row's ask is slow and gets the session list; the other's fails at once and backs off. The slow answer
        // then reaches the row that is waiting out its delay, as after a wake on a Mac with several rows on one host.
        let both = HostSessionListing(claude: [running("aaaa1111"), running("bbbb2222")])
        var calls = 0
        store.hostListerForTests = { _ in
            calls += 1
            if calls == 1 { try? await Task.sleep(for: .seconds(0.3)); return both }
            return calls == 2 ? nil : both
        }
        store.networkRetryDelays = [0.05, 30, 30, 30]
        drop(session, .exited(255))
        drop(second, .signaled)
        XCTAssertEqual(store.networkDrops.count, 2, "both wait")
        await settle()
        XCTAssertTrue(store.networkDrops.isEmpty, "one answer settles both, without handing it back and forth")
        XCTAssertEqual(attaches.count, 2)
    }
}
