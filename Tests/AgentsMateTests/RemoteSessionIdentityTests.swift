import XCTest
import AgentsMateStatus
@testable import AgentsMate

private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var value: [DiscoveredSession] = []
    var list: [DiscoveredSession] {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

private struct FoundBackend: LaneBackend {
    var id = "claude-bg"
    var displayName = "Claude (background)"
    var box: Box
    var keepsRunningWhenDetached: Bool { true }
    var canStop: Bool { true }
    func launch(for lane: AgentLane, shell: String) -> TerminalLaunch {
        TerminalLaunch(executable: "/bin/sh", arguments: ["-c", "sleep 30"], directory: "/tmp")
    }
    func statusMatch(for lane: AgentLane) -> LaneStatusMatch { .none }
    func discoverSessions() async -> [DiscoveredSession] { box.list }
}

private struct StubSource: LaneStatusSource {
    var list: [LaneStatus]
    func records() async -> [LaneStatus] { list }
}

/// Lanes on another Mac are matched to their sessions by what that Mac says,
/// and the same fixtures run as local and as remote.
@MainActor
final class RemoteSessionIdentityTests: XCTestCase {
    private let folder = "/w/orchard"
    private let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"),
                                           .init(name: "other-mac", role: .lane, platform: "mac"),
                                           .init(name: "laptop", role: .client, platform: "mac")], selfName: "laptop")
    private let claudeShort = "aaaa1111"
    private var claudeFull: String { claudeShort + "-0000-4000-8000-000000000001" }
    private let savedLane = "31535797-0000-4000-8000-00000000AAAA"
    private let registryLane = "repo:/w/orchard"
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("remote-id-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("pebble-lanes/by-lane"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("jobs"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func record(_ short: String, name: String, state: LaneState = .running) -> LaneStatus {
        LaneStatus(agent: "claude", state: state, lane: name, directory: folder, sessionID: short + "-0000-4000-8000-000000000001",
                   message: ClaudeAgentsList.backgroundMessage, event: ClaudeAgentsList.event, updatedAt: Date(), agentID: short)
    }

    private func listingText(_ lines: [String]) -> SessionLedger { SessionLedger.parse(listing: lines) }

    /// The ledger lines a host prints for the FleetMate setup: the saved lane's
    /// file and the registry row's file name one session, as does the name file.
    private var fleetLines: [String] {
        ["L\t\(savedLane)\t\(claudeShort)", "K\t\(savedLane)\t\(savedLane)",
         "L\t\(registryLane.replacingOccurrences(of: ":", with: "_").replacingOccurrences(of: "/", with: "_"))\t\(claudeShort)",
         "N\torchard\t\(claudeShort)",
         "J\t\(claudeShort)\t\(claudeFull)\t\(claudeFull)\torchard\t1\tblocked\t0\t2026-11-28T19:00:00.000Z"]
    }

    private enum Place { case local, remote }

    private struct Rig {
        var store: AgentLaneStore
        var box: Box
        var feed: LaneStatusFeed?
    }

    private func rig(_ place: Place, records: [LaneStatus]) -> Rig {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil)
        config.hostSessions = place == .remote
            ? HostSessionsConfiguration(claude: "/usr/bin/true", tmux: "/usr/bin/true", ssh: "/usr/bin/true", hosts: hosts) : nil
        config.sessionLedger = place == .local
            ? SessionLedgerSource(folderPatterns: [root.appendingPathComponent("pebble-lanes").path], jobsFolder: root.appendingPathComponent("jobs"))
            : nil
        let claude = CommandLaneBackend.tmuxLane(id: "cmd.claude", displayName: "Claude", command: "claude-remote", statusAgent: "claude",
                                                 tmuxSessions: TmuxLaneSessions(sessionName: { @Sendable _ in "orchard" }))
        let codex = CommandLaneBackend.tmuxLane(id: "cmd.codex", displayName: "Codex", command: "codex-remote", statusAgent: nil,
                                                tmuxSessions: TmuxLaneSessions(sessionName: { @Sendable _ in "cx-orchard" }))
        let box = Box()
        var feed: LaneStatusFeed?
        if place == .local {
            feed = LaneStatusFeed(directory: LaneStatusDirectory(url: FileManager.default.temporaryDirectory
                .appendingPathComponent("status-\(UUID().uuidString)")), sources: [StubSource(list: records)])
        }
        let store = AgentLaneStore(configuration: config, backends: [claude, codex, FoundBackend(box: box)], statusFeed: feed,
                                   defaults: UserDefaults(suiteName: "agentsmate-remote-\(UUID().uuidString)")!)
        return Rig(store: store, box: box, feed: feed)
    }

    private func addFleetRows(_ store: AgentLaneStore) {
        let url = URL(fileURLWithPath: folder)
        // The registry row's saved backend is Codex, and it matches status by folder.
        store.add(AgentLane(id: registryLane, title: "Orchard", directory: url, backendID: "cmd.codex", isClosable: false,
                            statusMatch: .directory(folder, agent: nil)), open: false)
        store.add(AgentLane(id: savedLane, title: "Orchard · Prep", directory: url, backendID: "cmd.claude", isClosable: true), open: false)
        // A Codex lane whose title the person chose, which happens to equal the Claude session's.
        store.add(AgentLane(id: "46D14DB1", title: "Orchard · Faster Mac Speed", directory: url, backendID: "cmd.codex", isClosable: true,
                            statusMatch: .directory(folder, agent: nil)), open: false)
        store.setName("46D14DB1", to: "Orchard · Faster Mac Speed")
    }

    private func sweep(_ store: AgentLaneStore) async {
        for _ in 0..<300 where store.sweepingSessions { try? await Task.sleep(for: .milliseconds(10)) }
        let before = store.lastDiscoveryFinishedAt
        store.sweepForDetachedSessions()
        for _ in 0..<300 where store.sweepingSessions || store.lastDiscoveryFinishedAt == before {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func settle(_ place: Place, _ rig: Rig) async throws {
        let store = rig.store
        switch place {
        case .local:
            try "\(claudeShort)\n".write(to: root.appendingPathComponent("pebble-lanes/orchard"), atomically: true, encoding: .utf8)
            try "\(claudeShort)\n".write(to: root.appendingPathComponent("pebble-lanes/by-lane/\(savedLane)"), atomically: true, encoding: .utf8)
            try "\(savedLane)\n".write(to: root.appendingPathComponent("pebble-lanes/by-lane/\(savedLane).key"), atomically: true, encoding: .utf8)
            rig.feed?.start()
            for _ in 0..<200 where store.sessions[savedLane]?.record == nil { try await Task.sleep(for: .milliseconds(20)) }
            await sweep(store)
        case .remote:
            var listing = HostSessionListing(claude: [record(claudeShort, name: "Orchard · Prep for 27.3")])
            listing.ledger = listingText(fleetLines)
            store.received(listing, from: "hub-mac", hosts: hosts)
        }
    }

    // MARK: FleetMate's setup

    private func checkFleet(_ place: Place) async throws {
        let rig = rig(place, records: [record(claudeShort, name: "Orchard · Prep for 27.3")])
        addFleetRows(rig.store)
        try await settle(place, rig)
        let store = rig.store
        let host: String? = place == .remote ? "hub-mac" : nil

        XCTAssertEqual(store.ownedSession(for: try XCTUnwrap(store.lanes.first { $0.id == savedLane }))?.agentID, claudeShort)
        XCTAssertEqual(store.ownedSession(for: store.lanes.first { $0.id == savedLane }!)?.host, host)
        XCTAssertNil(store.ownedSession(for: store.lanes.first { $0.id == registryLane }!), "the registry row, on Codex, keeps no Claude session")
        XCTAssertNil(store.ownedSession(for: store.lanes.first { $0.id == "46D14DB1" }!))
        // One attach: only the saved Claude lane attaches the session.
        let attaching = store.lanes.filter { lane in store.sessions[lane.id].flatMap(store.boundSessionLaunch(for:)) != nil }.map(\.id)
        XCTAssertEqual(attaching, [savedLane], "one row and one attach per session")
        if place == .remote {
            let launch = try XCTUnwrap(store.boundSessionLaunch(for: try XCTUnwrap(store.sessions[savedLane])))
            XCTAssertTrue(launch.arguments.joined(separator: " ").contains("hub-mac"), "opening goes to the host that owns it")
        }
        XCTAssertNil(store.sessions[registryLane]?.record, "no Claude status on the Codex registry row")
        XCTAssertNil(store.sessions["46D14DB1"]?.record)
        XCTAssertEqual(store.sessions["46D14DB1"]?.title, "Orchard · Faster Mac Speed", "the Codex row keeps the name it has")
        XCTAssertEqual(store.layout.names["46D14DB1"], "Orchard · Faster Mac Speed", "and a name chosen for it is never overwritten")
        XCTAssertEqual(store.lanes.count, 3, "no row is merged or closed")
        store.detachAll()
    }

    func testFleetMateSetupLocal() async throws { try await checkFleet(.local) }
    func testFleetMateSetupRemote() async throws { try await checkFleet(.remote) }

    // MARK: Quill remote

    func testRemoteKeepsEverySessionAndNeverPicksTheEmptyOne() throws {
        let empty = "1111aaaa", older = "2222bbbb", newer = "3333cccc"
        let lines = ["N\tpebble\t\(empty)",
                     "J\t\(empty)\t\(empty)-0000-4000-8000-000000000001\t\(empty)-0000-4000-8000-000000000001\tpebble\t0\tworking\t1\t2026-11-28T19:30:00.000Z",
                     "J\t\(older)\t\(older)-0000-4000-8000-000000000001\t\(older)-0000-4000-8000-000000000001\tpebble\t1\tblocked\t0\t2026-11-28T18:00:00.000Z",
                     "J\t\(newer)\t\(newer)-0000-4000-8000-000000000001\t\(newer)-0000-4000-8000-000000000001\tpebble\t1\tblocked\t0\t2026-11-28T19:00:00.000Z"]
        let rig = rig(.remote, records: [])
        let store = rig.store
        let pebbleBackend = CommandLaneBackend.tmuxLane(id: "cmd.pebble", displayName: "Pebble", command: "claude-remote", statusAgent: "claude",
                                                      tmuxSessions: TmuxLaneSessions(sessionName: { @Sendable _ in "pebble" }))
        store.register(pebbleBackend)
        store.add(AgentLane(id: "pebble", title: "Pebble", directory: URL(fileURLWithPath: "/w/pebble"), backendID: "cmd.pebble", isClosable: true),
                  open: false)
        var listing = HostSessionListing(claude: [empty, older, newer].map { record($0, name: "s-\($0)") })
        listing.ledger = listingText(lines)
        store.received(listing, from: "hub-mac", hosts: hosts)
        store.received(found: [empty, older, newer].map {
            .init(backendID: "claude-bg", session: DiscoveredSession(kind: ClaudeBackgroundLaneBackend.kind, name: "s-\($0)",
                                                                       directory: "/w/pebble", host: "hub-mac",
                                                                       sessionID: $0 + "-0000-4000-8000-000000000001", agentID: $0))
        })
        XCTAssertEqual(store.ownedSession(for: store.lanes[0]), .init(host: "hub-mac", agentID: newer), "the empty session is not primary")
        let others = store.lanes.filter { store.isDetached($0.id) }.compactMap { DetachedSessions.ownSession(ofLaneID: $0.id)?.id }.sorted()
        XCTAssertEqual(others, [empty, older], "both the other sessions stay reachable, none merged or stopped")
        XCTAssertEqual(store.siblingRows["pebble"]?.count, 2)
    }

    // MARK: Host safety

    func testTheSameIDOnTwoMacsIsTwoSessions() throws {
        let rig = rig(.remote, records: [])
        let store = rig.store
        var listing = HostSessionListing(claude: [record(claudeShort, name: "A")])
        listing.ledger = listingText(["N\torchard\t\(claudeShort)"])
        store.add(AgentLane(id: savedLane, title: "Orchard", directory: URL(fileURLWithPath: folder), backendID: "cmd.claude", isClosable: true),
                  open: false)
        store.received(listing, from: "hub-mac", hosts: hosts)
        store.received(HostSessionListing(claude: [record(claudeShort, name: "B")]), from: "other-mac", hosts: hosts)
        store.received(found: [.init(backendID: "claude-bg", session: DiscoveredSession(
            kind: ClaudeBackgroundLaneBackend.kind, name: "Same id elsewhere", directory: folder, host: "other-mac",
            sessionID: claudeFull, agentID: claudeShort))])
        XCTAssertEqual(store.ownedSession(for: store.lanes[0]), .init(host: "hub-mac", agentID: claudeShort))
        XCTAssertEqual(store.lanes.filter { store.isDetached($0.id) }.count, 1, "the same id on the other Mac is its own row")
    }

    func testAnUnreachableHostKeepsItsLastGoodGroupingAndMissingDataChangesNothing() throws {
        let rig = rig(.remote, records: [])
        let store = rig.store
        store.add(AgentLane(id: savedLane, title: "Orchard", directory: URL(fileURLWithPath: folder), backendID: "cmd.claude", isClosable: true),
                  open: false)
        var listing = HostSessionListing(claude: [record(claudeShort, name: "A")])
        listing.ledger = listingText(["N\torchard\t\(claudeShort)"])
        store.received(listing, from: "hub-mac", hosts: hosts)
        let owned = store.ownedSession(for: store.lanes[0])
        XCTAssertEqual(owned, .init(host: "hub-mac", agentID: claudeShort))
        store.received(nil, from: "hub-mac")
        XCTAssertEqual(store.ownedSession(for: store.lanes[0]), owned, "an unreachable host keeps the last good grouping")
        var bare = HostSessionListing(claude: [record(claudeShort, name: "A")])
        bare.ledger = nil
        store.received(bare, from: "hub-mac")
        XCTAssertEqual(store.ownedSession(for: store.lanes[0]), owned, "an answer with no ledger moves nothing")
        XCTAssertEqual(store.lanes.count, 1)
    }

    // MARK: The listing

    func testTheListingParsesAndRefusesWhatDoesNotFit() {
        let ledger = SessionLedger.parse(listing: [
            "L\tfile-one\taaaa1111", "K\tfile-one\tthe key", "L\tbad\tnot an id!", "N\tname\tbbbb2222",
            "J\tcccc3333\tcccc3333-0000-4000-8000-000000000001\t\tlane-x\t1\tblocked\t0\t2026-11-28T19:00:00.000Z",
            "J\tnot an id\t\t\t\t0\t\t0\t", "X\twhatever", "J\ttoo\tfew",
            "J\tdddd4444\t\t\tbad lane name\t1\tworking\t0\t2026-11-28T19:00:00Z",
        ])
        XCTAssertEqual(ledger.byLane["file-one"], SessionLedger.LaneEntry(id: "aaaa1111", key: "the key"))
        XCTAssertNil(ledger.byLane["bad"])
        XCTAssertEqual(ledger.byName, ["name": "bbbb2222"])
        XCTAssertEqual(ledger.jobs["cccc3333"]?.lane, "lane-x")
        XCTAssertEqual(ledger.jobs["cccc3333"]?.isWaiting, true)
        XCTAssertNil(ledger.jobs["not an id"])
        XCTAssertNil(ledger.jobs["dddd4444"]?.lane, "a lane name with other characters is dropped")
        XCTAssertEqual(ledger.jobs["dddd4444"]?.isWorking, true)
        let big = (0..<5000).map { "N\tn\($0)\taaaa\($0 % 10)111" }
        XCTAssertLessThanOrEqual(SessionLedger.parse(listing: big).byName.count, 4000)
    }

    func testTheHostScriptCarriesTheLedgerAfterTheRecordsAndOnlyInTheFullAsk() throws {
        let config = HostSessionsConfiguration(hosts: hosts)
        let marks = HostSessions.Marks(nonce: "n0nce")
        let full = HostSessions.script(config, marks: marks)
        XCTAssertTrue(full.contains(marks.ledger))
        XCTAssertFalse(HostSessions.script(config, marks: marks, statusOnly: true).contains(marks.ledger))
        let output = ["[]", marks.tmux, "orchard", marks.bindings, marks.records, marks.ledger,
                      "N\torchard\t\(claudeShort)", marks.status + "0", marks.end].joined(separator: "\n")
        let listing = try XCTUnwrap(HostSessions.parse(output, marks: marks))
        XCTAssertEqual(listing.ledger?.byName, ["orchard": claudeShort])
        let old = ["[]", marks.tmux, marks.bindings, marks.records, marks.status + "0", marks.end].joined(separator: "\n")
        XCTAssertNil(try XCTUnwrap(HostSessions.parse(old, marks: marks)).ledger, "a host that sends no ledger is still read")
    }
}
