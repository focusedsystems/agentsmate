import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A saved row that holds a Claude background session, on the hub itself. Stand-ins only: nothing runs.
@MainActor
final class ClaudeRowReattachTests: XCTestCase {
    private var folder: URL!
    private var attaches: [(id: String, line: String)] = []

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("claude-row-\(UUID().uuidString)", isDirectory: true)
        let url = folder!
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    }

    private let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub)], selfName: "hub-mac")

    private func makeStore() -> AgentLaneStore {
        var claude = ClaudeBackgroundLaneBackend(id: "bg", claude: "/usr/bin/true")
        claude.agentsListCache = folder.appendingPathComponent("agents.json")
        claude.startedIDDirectory = folder.appendingPathComponent("started", isDirectory: true)
        claude.localHostNames = ["hub-mac"]
        claude.registryHostNames = ["hub-mac"]
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  hostSessions: HostSessionsConfiguration(ssh: "/usr/bin/false", hosts: hosts))
        let store = AgentLaneStore(configuration: config, backends: [claude], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-claude-row-\(UUID().uuidString)")!)
        store.sessionStartProbeForTests = { [unowned self] id, launch in
            self.attaches.append((id, launch?.arguments.joined(separator: " ") ?? "<backend's own>"))
        }
        return store
    }

    private func running(_ short: String, directory: String) -> LaneStatus {
        LaneStatus(agent: "claude", state: .running, lane: "docs", directory: directory,
                   sessionID: "11111111-1111-4111-8111-111111111111", event: ClaudeAgentsList.event, agentID: short)
    }

    func testASavedRowHoldingARunningSessionOnTheHubAttaches() {
        let store = makeStore()
        var lane = AgentLane(id: "saved", title: "Docs", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
        lane.agentSessionID = "aaaa1111"
        store.received(HostSessionListing(claude: [running("aaaa1111", directory: "/w/docs")]), from: "hub-mac", hosts: hosts)
        store.add(lane, open: false)
        _ = store.restoreAtLaunch()
        XCTAssertEqual(attaches.map(\.id), ["saved"])
        XCTAssertTrue(attaches.first?.line.contains("aaaa1111") ?? false)
    }

    func testATmuxRowIsMatchedByItsSessionNameAndNeverByFolder() {
        let backend = CommandLaneBackend.tmuxLane(
            id: "fx", displayName: "Fx", command: "fx-wrapper", statusAgent: "claude",
            tmuxSessions: TmuxLaneSessions(sessionName: TmuxLaneSessions.folderSessionName()))
        let lane = AgentLane(id: "row", title: "Docs", directory: URL(fileURLWithPath: "/w/docs"), backendID: "fx")
        let match = backend.statusMatch(for: lane)
        XCTAssertEqual(match, .lane("docs"))
        var elsewhere = running("bbbb2222", directory: "/w/docs")
        elsewhere.lane = "something-else"
        XCTAssertNil(match.find(in: [elsewhere]), "a background session working in the same folder is not the row's")
        var own = elsewhere
        own.lane = "docs"
        XCTAssertNotNil(match.find(in: [own]), "the session of its own name is")
    }

    private struct StubRecords: LaneStatusSource {
        var list: [LaneStatus]
        func records() async -> [LaneStatus] { list }
    }

    private struct StubPresence: LanePresenceSource {
        func sessions() async -> [LanePresence] { [] }
    }

    func testTheFirstAnswerOfPresenceFindsTheRecordsOfTheSamePoll() async {
        let dir = folder.appendingPathComponent("status", isDirectory: true)
        let feed = LaneStatusFeed(directory: LaneStatusDirectory(url: dir),
                                  sources: [StubRecords(list: [running("aaaa1111", directory: "/w/docs")])],
                                  presenceSources: [StubPresence()])
        var seen: [Int] = []
        let subscription = feed.$presenceAnswered.sink { answered in
            if answered { MainActor.assumeIsolated { seen.append(feed.records.count) } }
        }
        feed.start()
        let deadline = Date().addingTimeInterval(5)
        while seen.isEmpty, Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        subscription.cancel()
        XCTAssertEqual(seen, [1], "launch reattach runs when presence first answers, and the listed sessions are already published")
    }
}
