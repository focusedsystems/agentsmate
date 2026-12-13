import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A row on this Mac whose terminal was ended by something other than the person reattaches by itself while its session
/// still runs. Stand-ins only: no ssh, tmux or Claude runs.
@MainActor
final class LocalReattachTests: XCTestCase {
    private var folder: URL!
    private var attaches: [String] = []
    private var answers: [HostSessionListing?] = []
    private var asked = 0

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("local-\(UUID().uuidString)", isDirectory: true)
        let url = folder!
        attaches = []; answers = []; asked = 0
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    }

    private let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"),
                                           .init(name: "laptop", role: .client, platform: "mac")], selfName: "hub-mac")

    private func running(_ short: String) -> LaneStatus {
        LaneStatus(agent: "claude", state: .running, lane: "docs", directory: "/w/docs",
                   sessionID: "11111111-1111-4111-8111-111111111111", message: "background session",
                   event: ClaudeAgentsList.event, agentID: short)
    }

    private func makeStore() -> (AgentLaneStore, AgentLaneSession) {
        var claude = ClaudeBackgroundLaneBackend(id: "bg", claude: "/usr/bin/true")
        claude.agentsListCache = folder.appendingPathComponent("agents.json")
        claude.startedIDDirectory = folder.appendingPathComponent("started", isDirectory: true)
        claude.localHostNames = ["hub-mac"]
        claude.registryHostNames = ["hub-mac", "laptop"]
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  hostSessions: HostSessionsConfiguration(ssh: "/usr/bin/false", hosts: hosts))
        let store = AgentLaneStore(configuration: config, backends: [claude], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-local-\(UUID().uuidString)")!)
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
        store.received(HostSessionListing(claude: [running("aaaa1111")]), from: "hub-mac", hosts: hosts)
        store.add(lane, open: false)
        let session = store.sessions["row"]!
        store.attachInBackground("row")
        attaches = []
        return (store, session)
    }

    private func end(_ session: AgentLaneSession, _ exit: TerminalExit) {
        session.lastExit = exit
        session.processEnded(ofView: ObjectIdentifier(session.view))
    }

    private func settle(_ seconds: Double = 0.6) async { try? await Task.sleep(for: .seconds(seconds)) }

    func testAKilledAttachClientOnThisMacIsReattachedToItsRunningSession() async {
        let (store, session) = makeStore()
        store.selectedID = nil
        answers = [HostSessionListing(claude: [running("aaaa1111")])]
        end(session, .signaled)
        XCTAssertNotNil(store.networkDrops["row"], "it waits for the listing")
        await settle()
        XCTAssertEqual(attaches.count, 1)
        XCTAssertTrue(attaches.first?.contains("aaaa1111") ?? false, "exactly its own session")
        XCTAssertFalse(attaches.first?.contains("ssh") ?? true, "this Mac's own session needs no ssh")
        XCTAssertNil(store.selectedID, "nothing is selected by it")
        XCTAssertTrue(store.sessions["row"] === session, "the same row")
    }

    func testAFailureCodeIsReattachedButACleanExitIsThePersonLeaving() async {
        let (store, session) = makeStore()
        answers = [HostSessionListing(claude: [running("aaaa1111")])]
        end(session, .exited(0))
        XCTAssertNil(store.networkDrops["row"])
        await settle(0.3)
        XCTAssertTrue(attaches.isEmpty)

        let (second, other) = makeStore()
        answers = [HostSessionListing(claude: [running("aaaa1111")])]
        end(other, .exited(1))
        XCTAssertNotNil(second.networkDrops["row"])
        await settle()
        XCTAssertEqual(attaches.count, 1)
    }

    func testLeavingTheSessionInsideItIsNeverReattached() async {
        let (store, session) = makeStore()
        answers = [HostSessionListing(claude: [running("aaaa1111")])]
        session.leftClaudeSession = true
        end(session, .signaled)
        XCTAssertNil(store.networkDrops["row"])
        await settle(0.3)
        XCTAssertTrue(attaches.isEmpty)
    }

    func testASessionTheListingNoLongerShowsIsNotAttached() async {
        let (store, session) = makeStore()
        answers = [HostSessionListing(claude: []), HostSessionListing(claude: []), HostSessionListing(claude: [])]
        end(session, .signaled)
        await settle()
        XCTAssertTrue(attaches.isEmpty, "nothing starts a session that ended")
        XCTAssertNil(store.networkDrops["row"], "the row is handed to the ended-session rules")
    }

    func testARowWhoseAttachKeepsFailingStopsBeingRetried() async {
        let (store, session) = makeStore()
        var tries = 0
        for _ in 0..<(AgentLaneStore.localReattachLimit + 3) {
            answers = [HostSessionListing(claude: [running("aaaa1111")])]
            end(session, .exited(1))
            if store.networkDrops["row"] == nil { break }
            tries += 1
            await settle(0.3)
        }
        XCTAssertEqual(tries, AgentLaneStore.localReattachLimit)
    }

    func testAKilledProcessOnAnotherMacIsReattachedToo() {
        XCTAssertTrue(TerminalExit.exited(143).wasKilled)
        XCTAssertTrue(TerminalExit.signaled.wasKilled)
        XCTAssertFalse(TerminalExit.exited(1).wasKilled)
        XCTAssertFalse(TerminalExit.exited(0).endedAbnormally)
        XCTAssertTrue(TerminalExit.exited(1).endedAbnormally)
        XCTAssertFalse(TerminalExit.unknown.endedAbnormally)
    }
}
