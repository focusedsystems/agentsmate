import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// The last reasons a second Mac's sidebar differed from the hub's. Everything is a stand-in: listings are built
/// by hand, stores use private preferences, and no ssh, tmux, Claude or Codex runs and no app state is read.
@MainActor
final class LaptopGapsTests: XCTestCase {
    private let sessionID = "22222222-2222-4222-8222-222222222222"
    private let hubHome = "/Users/hubuser"
    private var folder: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("laptop-gaps-\(UUID().uuidString)", isDirectory: true)
        let url = folder!
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    }

    private var home: String { FileManager.default.homeDirectoryForCurrentUser.path }

    private func hosts(me: String) -> AgentHosts {
        AgentHosts(hosts: [.init(name: "hub-mac", role: .hub), .init(name: "laptop", role: .client)], selfName: me)
    }

    /// An app that only lists sessions working under `areas` in this Mac's home, as an area app does.
    /// With `thisMacOnly`, the rules turn down any session reported from another host, as an app's scope of its own
    /// folders does.
    private func makeStore(me: String = "laptop", thisMacOnly: Bool = false,
                           scope: (@Sendable (String?, String?) -> Bool)? = nil) -> AgentLaneStore {
        let root = home + "/areas"
        var claude = ClaudeBackgroundLaneBackend(id: "bg", claude: "/usr/bin/true")
        claude.agentsListCache = folder.appendingPathComponent("agents.json")
        claude.startedIDDirectory = folder.appendingPathComponent("started", isDirectory: true)
        claude.localHostNames = ["laptop"]
        claude.registryHostNames = ["laptop"]
        claude.isRelevant = { (thisMacOnly ? $0.host == nil : true) && $0.isInside(anyOf: [root]) }
        let tmux = CommandLaneBackend.tmuxLane(id: "t", displayName: "T", command: "wrapper", statusAgent: "claude",
                                               tmuxSessions: TmuxLaneSessions(isRelevant: { (thisMacOnly ? $0.host == nil : true) && $0.isInside(anyOf: [root]) },
                                                                              tmux: "/usr/bin/true"))
        let codex = CommandLaneBackend.tmuxLane(id: "cx", displayName: "Cx", command: "cx-wrapper", statusAgent: "codex")
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  hostSessions: HostSessionsConfiguration(ssh: "/usr/bin/false", hosts: hosts(me: me)))
        config.sessionScope = scope
        return AgentLaneStore(configuration: config, backends: [claude, tmux, codex], statusFeed: nil,
                              defaults: UserDefaults(suiteName: "agentsmate-laptopgaps-\(UUID().uuidString)")!)
    }

    private func background(_ name: String, short: String, directory: String) -> LaneStatus {
        LaneStatus(agent: "claude", state: .running, lane: name, directory: directory,
                   sessionID: sessionID, event: ClaudeAgentsList.event, agentID: short)
    }

    /// Every attach a row made by itself, by row title, as the launch it was started with.
    private var attaches: [(title: String, line: String)] = []

    private func probed(_ store: AgentLaneStore) {
        store.sessionStartProbeForTests = { [unowned self, unowned store] id, launch in
            self.attaches.append((store.lanes.first { $0.id == id }?.title ?? id, launch?.arguments.joined(separator: " ") ?? "<backend's own>"))
        }
    }

    /// Listing started only exact attaches of what the hub runs, once each, and nothing was started, resumed or created.
    private func assertOnlyExactAttaches(_ store: AgentLaneStore, expected: [String: String], _ message: String = "",
                                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(attaches.map(\.title).sorted(), expected.keys.sorted(), "one attach per listed row, none doubled", file: file, line: line)
        for (title, needle) in expected {
            let text = attaches.first { $0.title == title }?.line ?? ""
            XCTAssertTrue(text.contains("hub-mac") && text.contains(needle), "\(title): \(text)", file: file, line: line)
            for word in ["--bg", "new-session", "--resume", "--continue", "kill-", "respawn", "send-keys"] {
                XCTAssertFalse(text.contains(word), "\(title): \(word)", file: file, line: line)
            }
        }
        let rows = Set(store.lanes.filter { expected.keys.contains($0.title) }.map(\.id))
        XCTAssertTrue(rows.allSatisfy { store.sessions[$0]?.isStarted == true }, "the listed rows attach", file: file, line: line)
        XCTAssertTrue(store.sessions.filter { !rows.contains($0.key) }.allSatisfy { !$0.value.isStarted }, "nothing else starts", file: file, line: line)
    }

    private func titles(_ store: AgentLaneStore) -> [String] {
        store.detachedIDs.compactMap { id in store.lanes.first { $0.id == id }?.title }.sorted()
    }

    // MARK: 1. Saved lanes in the shared list

    func testASavedLaneInTheListAlwaysShowsEvenWhenTheAppsScopeWouldKeepItOut() {
        let store = makeStore(scope: { _, _ in false })
        let list = SharedLaneList(lanes: [
            .init(id: "saved-claude", title: "Docs", directory: "~/anywhere/docs", backendID: "bg", agentSessionID: "aaaa1111", order: 0),
            .init(id: "saved-codex", title: "Notes", directory: "~/anywhere/notes", backendID: "cx", command: "cx-wrapper", order: 1),
        ])
        store.applyShared(list, captured: [], skipping: [])
        XCTAssertEqual(store.lanes.map(\.id), ["saved-claude", "saved-codex"], "neither is dropped by the scope")
        XCTAssertTrue(store.sessions.values.allSatisfy { $0.unavailableReason == nil })
        XCTAssertTrue(store.sessions.values.allSatisfy { !$0.isStarted && !$0.isAttached }, "adding them starts nothing")
    }

    func testALaneWhoseAgentThisMacLacksShowsDimmedWithAReasonAndNeverStarts() throws {
        let store = makeStore()
        let list = SharedLaneList(lanes: [
            .init(id: "saved-unknown", title: "Far", directory: "~/anywhere/far", backendID: "no-such-agent",
                  command: "far-wrapper", variantFlag: "-n", variant: "2", order: 0),
        ])
        store.applyShared(list, captured: [], skipping: [])
        let session = try XCTUnwrap(store.sessions["saved-unknown"], "the row is there")
        XCTAssertTrue(try XCTUnwrap(session.unavailableReason).contains("no-such-agent"))
        var launches: [TerminalLaunch?] = []
        session.startProbeForTests = { launches.append($0) }
        store.open("saved-unknown", focus: false, origin: .person)
        XCTAssertTrue(launches.isEmpty)
        XCTAssertFalse(session.isStarted)
        let entry = try XCTUnwrap(store.sharedLaneEntries().first { $0.id == "saved-unknown" })
        XCTAssertEqual(entry.backendID, "no-such-agent", "written back as it was")
        XCTAssertEqual(entry.command, "far-wrapper")
        XCTAssertEqual(entry.variantFlag, "-n")
    }

    func testALaneAnotherRowAlreadyHoldsIsStillOneRow() {
        let store = makeStore()
        let list = SharedLaneList(lanes: [
            .init(id: "first", directory: "~/anywhere/docs", backendID: "bg", sessionName: "docs", order: 0),
            .init(id: "second", directory: "~/anywhere/docs", backendID: "bg", sessionName: "docs", order: 1),
        ])
        store.applyShared(list, captured: [], skipping: [])
        XCTAssertEqual(store.lanes.map(\.id), ["first"], "one session is one row")
    }

    // MARK: 2. tmux folders from the hub

    func testTheHostListingAsksForEachTmuxSessionsFolderAndTheHostsHomeInTheSameCall() throws {
        let config = HostSessionsConfiguration()
        let script = HostSessions.script(config, marks: .init(nonce: "n0nce"))
        XCTAssertTrue(script.contains("list-sessions -F '#{session_name}\t#{pane_current_path}'"))
        XCTAssertTrue(script.contains(" -u list-sessions"), "a tab stays a tab without a UTF-8 locale")
        XCTAssertTrue(script.contains(#"printf '%s\n' "$HOME""#))
        let remote = try XCTUnwrap(HostSessions.command(host: "hub-mac", config: config))
        XCTAssertEqual(remote.arguments.filter { $0 == "hub-mac" }.count, 1, "one ssh call")
    }

    func testParsingReadsFoldersAndHomeAndStillReadsAnOlderListing() throws {
        let marks = HostSessions.Marks(nonce: "n0nce")
        let tail = marks.bindings + "\n" + marks.status + "0\n" + marks.end + "\n"
        let new = "[]\n" + marks.tmux + "\nlane-a\t\(hubHome)/areas/a\nbare\nodd\trelative\n" + marks.home + "\n\(hubHome)\n" + tail
        let listing = try XCTUnwrap(HostSessions.parse(new, marks: marks))
        XCTAssertEqual(listing.tmux, ["lane-a", "bare", "odd"])
        XCTAssertEqual(listing.tmuxFolders, ["lane-a": "\(hubHome)/areas/a"], "only an absolute folder is kept")
        XCTAssertEqual(listing.home, hubHome)
        let old = "[]\n" + marks.tmux + "\nlane-a\nbare\n" + tail
        let older = try XCTUnwrap(HostSessions.parse(old, marks: marks))
        XCTAssertEqual(older.tmux, ["lane-a", "bare"])
        XCTAssertTrue(older.tmuxFolders.isEmpty)
        XCTAssertNil(older.home)
        let misplaced = "[]\n" + marks.tmux + "\nlane-a\n" + marks.bindings + "\n" + marks.home + "\n/x\n" + marks.status + "0\n" + marks.end + "\n"
        XCTAssertNil(HostSessions.parse(misplaced, marks: marks), "a mark out of order is no frame")
    }

    func testAHubTmuxSessionShowsWhenTheBackendsRuleNeedsItsFolder() {
        let store = makeStore()
        probed(store)
        var listing = HostSessionListing(tmux: ["hub-docs", "hub-other", "no-folder"])
        listing.tmuxFolders = ["hub-docs": hubHome + "/areas/docs", "hub-other": hubHome + "/elsewhere/x"]
        listing.home = hubHome
        store.received(listing, from: "hub-mac", hosts: hosts(me: "laptop"))
        XCTAssertEqual(titles(store), ["hub-docs"], "the folder is read under this Mac's home; the rest are not the app's")
        assertOnlyExactAttaches(store, expected: ["hub-docs": "attach-session"])
        XCTAssertTrue(attaches.first?.line.contains("hub-docs") ?? false)
        let row = store.lanes.first { $0.title == "hub-docs" }
        XCTAssertNil(row?.directory, "a row for a session on the hub never takes a folder here")
        XCTAssertEqual(row?.host, "hub-mac")
    }

    func testAHubTmuxSessionShowsWhenTheRuleKeepsOnlyThisMacsFolders() {
        let store = makeStore(thisMacOnly: true)
        probed(store)
        var listing = HostSessionListing(claude: [background("hub-bg", short: "aaaa1111", directory: hubHome + "/areas/bg")],
                                         tmux: ["hub-docs", "hub-other"])
        listing.tmuxFolders = ["hub-docs": hubHome + "/areas/docs", "hub-other": hubHome + "/elsewhere/x"]
        listing.home = hubHome
        store.received(listing, from: "hub-mac", hosts: hosts(me: "laptop"))
        XCTAssertEqual(titles(store), ["hub-bg", "hub-docs"], "the rule is asked about the folder as this Mac's own")
        XCTAssertEqual(store.lanes.first { $0.title == "hub-docs" }?.host, "hub-mac", "the row still runs on the hub")
        assertOnlyExactAttaches(store, expected: ["hub-bg": "aaaa1111", "hub-docs": "attach-session"])
    }

    func testAnOlderListingWithNoFoldersListsWhatNeedsNone() {
        let store = makeStore()
        store.received(HostSessionListing(tmux: ["hub-docs"]), from: "hub-mac", hosts: hosts(me: "laptop"))
        XCTAssertTrue(titles(store).isEmpty, "no folder, no guess: nothing is matched by folder")
    }

    func testFoldersAreMovedBetweenHomesOnlyWhenInsideTheHostsHome() {
        XCTAssertEqual(HostSessions.folder("/Users/h/a/b", onHostWithHome: "/Users/h", as: "/Users/me"), "/Users/me/a/b")
        XCTAssertEqual(HostSessions.folder("/Users/h", onHostWithHome: "/Users/h/", as: "/Users/me"), "/Users/me")
        XCTAssertEqual(HostSessions.folder("/Users/hh/a", onHostWithHome: "/Users/h", as: "/Users/me"), "/Users/hh/a")
        XCTAssertEqual(HostSessions.folder("/srv/a", onHostWithHome: "/Users/h", as: "/Users/me"), "/srv/a")
        XCTAssertEqual(HostSessions.folder("/Users/h/a", onHostWithHome: nil, as: "/Users/me"), "/Users/h/a")
        XCTAssertNil(HostSessions.folder(nil, onHostWithHome: "/Users/h", as: "/Users/me"))
    }

    // MARK: 3. Claude background sessions from the hub

    func testAHubClaudeSessionShowsWhenTheRuleReadsFoldersUnderThisMacsHome() {
        let store = makeStore()
        probed(store)
        var listing = HostSessionListing(claude: [
            background("hub-docs", short: "aaaa1111", directory: hubHome + "/areas/docs"),
            background("hub-other", short: "bbbb2222", directory: hubHome + "/elsewhere/x"),
        ])
        listing.home = hubHome
        store.received(listing, from: "hub-mac", hosts: hosts(me: "laptop"))
        XCTAssertEqual(titles(store), ["hub-docs"])
        assertOnlyExactAttaches(store, expected: ["hub-docs": "aaaa1111"])
    }

    // MARK: 4. The host a hub row exports

    func testAHubFoundRowExportsTheHubAndTheLaptopsOwnRowExportsTheLaptop() throws {
        let store = makeStore()
        var listing = HostSessionListing(claude: [background("hub-docs", short: "aaaa1111", directory: hubHome + "/areas/docs")],
                                         tmux: ["hub-two"])
        listing.tmuxFolders = ["hub-two": hubHome + "/areas/two"]
        listing.home = hubHome
        store.received(listing, from: "hub-mac", hosts: hosts(me: "laptop"))
        XCTAssertEqual(store.detachedIDs.count, 2)
        for id in store.detachedIDs {
            let lane = try XCTUnwrap(store.lanes.first { $0.id == id })
            XCTAssertEqual(store.liveHost(for: lane), "hub-mac", "\(lane.title) runs on the hub")
        }
        var own = AgentLane(id: "own", title: "Own", directory: URL(fileURLWithPath: home + "/areas/own"), backendID: "bg")
        own.agentSessionID = "cccc3333"
        store.add(own, open: false)
        XCTAssertEqual(store.liveHost(for: own), "laptop", "a session that runs on this Mac stays labelled with this Mac")
    }
}
