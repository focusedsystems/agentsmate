import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// One terminal per session per Mac: an app defers a running session to a higher-priority app on the same Mac that
/// lists it. The other apps are a stand-in (``AttachPeers``), so nothing here reads the real Mac; every name is made up.
@MainActor
final class OneAttachPerMacTests: XCTestCase {
    /// The Mac the test stands in for: which apps run, what each lists, and what was asked to show.
    final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var running: [String: String] = [:]
        private var exports: [String: DisplayedExport] = [:]
        private var shown: [(OpenElsewhere, LaneRequest)] = []
        private var exportReads = 0
        /// How many times an app's list was read.
        var reads: Int { lock.withLock { exportReads } }

        func launch(_ bundleID: String, name: String, priority: Int, rows: [DisplayedExport.Row], running isRunning: Bool = true) {
            lock.withLock {
                if isRunning { running[bundleID] = name } else { running[bundleID] = nil }
                exports[bundleID] = DisplayedExport(app: .init(bundleID: bundleID, attachPriority: priority), rows: rows)
            }
        }
        func quit(_ bundleID: String) { lock.withLock { running[bundleID] = nil } }
        func setRows(_ bundleID: String, _ rows: [DisplayedExport.Row]) {
            lock.withLock { exports[bundleID]?.rows = rows }
        }
        var requests: [(OpenElsewhere, LaneRequest)] { lock.withLock { shown } }

        func peers(own: String) -> AttachPeers {
            AttachPeers(ownBundleID: own,
                        runningApps: { [self] in lock.withLock { running } },
                        export: { [self] id in lock.withLock { exportReads += 1; return exports[id] } },
                        show: { [self] target, request in lock.withLock { shown.append((target, request)) } })
        }
    }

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

    private func saved(_ lanes: [LaneWorkspace.Lane]) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("one-attach-\(UUID().uuidString).json")
        var content = LaneWorkspaceFile()
        content.restore = LaneWorkspace(name: "Last Session", lanes: lanes)
        try content.save(file)
        cleanup.append { try? FileManager.default.removeItem(at: file) }
        return file
    }

    private func store(file: URL, mac: Mac?, bundleID: String = "com.example.hub", priority: Int = 0) -> AgentLaneStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("one-attach-status-\(UUID().uuidString)")
        let feed = LaneStatusFeed(directory: LaneStatusDirectory(url: dir))
        let suite = "agentsmate-one-attach-\(UUID().uuidString)"
        var config = AgentLaneStore.Configuration(termProgram: "T")
        config.sessionFileDirectory = nil
        config.notifies = false
        config.findsDetachedSessions = false
        config.sharedLanes = nil
        config.workspaceFile = file
        config.defaultsPrefix = "one-attach.\(UUID().uuidString)."
        config.attachPriority = priority
        config.attachPeers = mac?.peers(own: bundleID)
        let store = AgentLaneStore(configuration: config, backends: [tmuxBackend], statusFeed: feed,
                                   defaults: UserDefaults(suiteName: suite)!)
        cleanup.append {
            store.attachDeferralTimer?.invalidate()
            store.detachAll()
            UserDefaults().removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        return store
    }

    private func probe(_ store: AgentLaneStore) {
        for session in store.sessions.values {
            let id = session.id
            session.startProbeForTests = { [unowned self] launch in self.starts[id] = .some(launch) }
        }
    }

    private func row(_ name: String, lane: String = "area-a", state: DisplayedExport.State = .active, host: String? = nil,
                     sessionID: String? = nil) -> DisplayedExport.Row {
        DisplayedExport.Row(title: lane, laneID: lane, backend: "tmux", sessionID: sessionID, sessionName: name, host: host,
                            state: state, attached: true)
    }

    private func running(_ store: AgentLaneStore, _ names: [String]) {
        store.presenceAnswered = true
        store.apply(presence: names.map { LanePresence(name: $0, directory: "/w/\($0)", attachedClients: 0, hasAgent: true) })
    }

    private func launched(_ file: URL, mac: Mac?, priority: Int = 0) throws -> AgentLaneStore {
        let store = store(file: file, mac: mac, priority: priority)
        XCTAssertTrue(store.restoreAtLaunch())
        probe(store)
        return store
    }

    // MARK: Deferral

    func testAHigherPriorityAppListingTheSessionHoldsItAndThisAppAttachesNothing() throws {
        let mac = Mac()
        mac.launch("com.example.area", name: "Area", priority: 10, rows: [row("cx-alpha")])
        let file = try saved([.init(directory: "/w/cx-alpha", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        let store = try launched(file, mac: mac)
        running(store, ["cx-alpha"])
        store.reattachOpenLanes()

        XCTAssertTrue(starts.isEmpty, "the running session is attached in one terminal on this Mac, and not here")
        let session = try XCTUnwrap(store.sessions["a"])
        XCTAssertEqual(session.openElsewhere?.appName, "Area")
        XCTAssertEqual(session.openElsewhere?.bundleID, "com.example.area")
        XCTAssertEqual(session.openElsewhere?.laneID, "area-a")
        XCTAssertTrue(session.isActive, "it still reads as running")
        XCTAssertFalse(session.showsOrphanMark)
        XCTAssertTrue(store.launchReattachPending.isEmpty)
    }

    // MARK: Reading the other apps

    func testOnePassReadsEachOtherAppOnceHoweverManyRowsThereAre() throws {
        let mac = Mac()
        let names = ["cx-alpha", "cx-beta", "cx-gamma", "cx-delta"]
        let file = try saved(names.map { .init(directory: "/w/\($0)", backendID: "cx", sessionName: $0, id: $0) })
        let store = try launched(file, mac: mac)
        running(store, names)
        store.reattachOpenLanes()
        mac.launch("com.example.area", name: "Area", priority: 10, rows: [row("cx-alpha")])
        mac.launch("com.example.other", name: "Other", priority: 5, rows: [])

        let before = mac.reads
        store.refreshAttachDeferrals()
        XCTAssertEqual(mac.reads - before, 2, "two other apps run, so two lists are read, not one for each row")
    }

    // MARK: Yielding to a higher-priority app that holds the session

    func testTheHubAttachesFirstAndThenYieldsItsTerminalToTheHigherPriorityApp() throws {
        let mac = Mac()
        let file = try saved([.init(directory: "/w/cx-alpha", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        let store = try launched(file, mac: mac)
        var now = Date()
        store.attachClock = { now }
        running(store, ["cx-alpha"])
        store.reattachOpenLanes()
        XCTAssertEqual(Set(starts.keys), ["a"], "nobody else listed it, so it attaches here")
        XCTAssertTrue(store.sessions["a"]?.isAttached ?? false)

        mac.launch("com.example.area", name: "Area", priority: 10, rows: [row("cx-alpha")])
        store.refreshAttachDeferrals()
        XCTAssertTrue(store.sessions["a"]?.isAttached ?? false, "a momentary listing drops nothing")
        now.addTimeInterval(AgentLaneStore.yieldDebounce + 1)
        store.refreshAttachDeferrals()
        let session = try XCTUnwrap(store.sessions["a"], "the row stays")
        XCTAssertFalse(session.isAttached, "only this app's terminal ended")
        XCTAssertEqual(session.openElsewhere?.bundleID, "com.example.area")
        XCTAssertTrue(store.lanes.contains { $0.id == "a" })
        XCTAssertEqual(Set(starts.keys), ["a"], "nothing else was started or stopped")
    }

    func testAnUnattachedWinningPeerDoesNotMakeTheHolderDrop() throws {
        let mac = Mac()
        let file = try saved([.init(directory: "/w/cx-alpha", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        let store = try launched(file, mac: mac)
        var now = Date()
        store.attachClock = { now }
        running(store, ["cx-alpha"])
        store.reattachOpenLanes()
        mac.launch("com.example.area", name: "Area", priority: 10,
                   rows: [DisplayedExport.Row(title: "area-a", laneID: "area-a", backend: "tmux", sessionName: "cx-alpha",
                                              state: .notAttached, attached: false)])
        store.refreshAttachDeferrals()
        now.addTimeInterval(AgentLaneStore.yieldDebounce + 60)
        store.refreshAttachDeferrals()
        XCTAssertTrue(store.sessions["a"]?.isAttached ?? false, "never at the cost of no terminal")
        XCTAssertNil(store.sessions["a"]?.openElsewhere)
    }

    // MARK: Grace for a peer that lists the session without a terminal

    func testAPeerListingTheSessionUnattachedDoesNotBlockAfterTheGrace() throws {
        let mac = Mac()
        let unattached = DisplayedExport.Row(title: "area-a", laneID: "area-a", backend: "tmux", sessionName: "cx-alpha",
                                             state: .notAttached, attached: false)
        mac.launch("com.example.area", name: "Area", priority: 10, rows: [unattached])
        let file = try saved([.init(directory: "/w/cx-alpha", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        let store = try launched(file, mac: mac)
        var now = Date()
        store.attachClock = { now }
        running(store, ["cx-alpha"])
        store.reattachOpenLanes()
        XCTAssertTrue(starts.isEmpty, "inside the grace the peer has the first go")
        XCTAssertNotNil(store.sessions["a"]?.openElsewhere)

        now.addTimeInterval(AgentLaneStore.unattachedPeerGrace + 1)
        store.refreshAttachDeferrals()
        XCTAssertNil(store.sessions["a"]?.openElsewhere)
        XCTAssertEqual(Set(starts.keys), ["a"], "after the grace this app attaches")
    }

    func testAPeerWithTheSessionAttachedHoldsItPastTheGrace() throws {
        let mac = Mac()
        mac.launch("com.example.area", name: "Area", priority: 10, rows: [row("cx-alpha")])
        let file = try saved([.init(directory: "/w/cx-alpha", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        let store = try launched(file, mac: mac)
        var now = Date()
        store.attachClock = { now }
        running(store, ["cx-alpha"])
        store.reattachOpenLanes()
        now.addTimeInterval(AgentLaneStore.unattachedPeerGrace + 60)
        store.refreshAttachDeferrals()
        XCTAssertTrue(starts.isEmpty)
        XCTAssertNotNil(store.sessions["a"]?.openElsewhere)
    }

    func testAnAppThatIsNotRunningHoldsNothingEvenWithAnExport() throws {
        let mac = Mac()
        mac.launch("com.example.area", name: "Area", priority: 10, rows: [row("cx-alpha")], running: false)
        let file = try saved([.init(directory: "/w/cx-alpha", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        let store = try launched(file, mac: mac)
        running(store, ["cx-alpha"])
        store.reattachOpenLanes()
        XCTAssertEqual(Set(starts.keys), ["a"], "the file of a closed app is left over, not a terminal")
        XCTAssertNil(store.sessions["a"]?.openElsewhere)
    }

    func testAnAppThatDoesNotListTheSessionHoldsNothing() throws {
        let mac = Mac()
        mac.launch("com.example.area", name: "Area", priority: 10, rows: [row("cx-other")])
        let file = try saved([.init(directory: "/w/cx-alpha", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        let store = try launched(file, mac: mac)
        running(store, ["cx-alpha"])
        store.reattachOpenLanes()
        XCTAssertEqual(Set(starts.keys), ["a"])
    }

    func testALowerPriorityAppNeverHoldsTheSessionOverThisOne() throws {
        let mac = Mac()
        mac.launch("com.example.area", name: "Area", priority: 1, rows: [row("cx-alpha")])
        let file = try saved([.init(directory: "/w/cx-alpha", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        let store = try launched(file, mac: mac, priority: 5)
        running(store, ["cx-alpha"])
        store.reattachOpenLanes()
        XCTAssertEqual(Set(starts.keys), ["a"])
    }

    func testATieGoesToTheLexicallySmallerBundleID() {
        let peers = [AttachPeers.Peer(bundleID: "com.example.b", name: "B", priority: 3, rows: [row("cx-alpha")])]
        let same: (String?, String?) -> Bool = { $0 == $1 }
        var identity = AttachIdentity()
        identity.tmuxName = "cx-alpha"
        XCTAssertNotNil(AttachDeferral.owner(of: identity, ownBundleID: "com.example.c", ownPriority: 3, peers: peers, sameHost: same),
                        "b is smaller than c, so b attaches")
        XCTAssertNil(AttachDeferral.owner(of: identity, ownBundleID: "com.example.a", ownPriority: 3, peers: peers, sameHost: same),
                     "a is smaller than b, so a attaches")
    }

    func testTheBestOfSeveralHoldingAppsIsNamed() {
        let peers = [AttachPeers.Peer(bundleID: "com.example.x", name: "X", priority: 4, rows: [row("cx-alpha")]),
                     AttachPeers.Peer(bundleID: "com.example.y", name: "Y", priority: 9, rows: [row("cx-alpha")])]
        var identity = AttachIdentity()
        identity.tmuxName = "cx-alpha"
        XCTAssertEqual(AttachDeferral.owner(of: identity, ownBundleID: "com.example.hub", ownPriority: 0, peers: peers,
                                            sameHost: { $0 == $1 })?.bundleID, "com.example.y")
    }

    // MARK: Exact matching

    func testOnlyTheExactSessionMatches() {
        let same: (String?, String?) -> Bool = { $0 == $1 }
        var identity = AttachIdentity()
        identity.tmuxName = "cx-alpha"
        identity.ids = ["abc12345"]
        func owner(_ rows: [DisplayedExport.Row]) -> OpenElsewhere? {
            AttachDeferral.owner(of: identity, ownBundleID: "com.example.hub", ownPriority: 0,
                                 peers: [.init(bundleID: "com.example.area", name: "Area", priority: 5, rows: rows)], sameHost: same)
        }
        XCTAssertNil(owner([row("cx-alpha-2"), row("cx-alph"), row("CX-ALPHA"), row("x-cx-alpha")]), "no prefix, suffix or case match")
        XCTAssertNil(owner([DisplayedExport.Row(title: "t", laneID: "l", backend: "tmux", sessionName: "other", folder: "/w/cx-alpha", state: .active)]),
                     "the same folder is not the same session")
        XCTAssertNil(owner([row("cx-alpha", state: .stopped)]), "a row showing its session stopped holds no terminal")
        XCTAssertNil(owner([DisplayedExport.Row(title: "t", laneID: "l", backend: "claude-bg", sessionName: "cx-alpha", state: .active)]),
                     "a name counts only on a tmux row")
        XCTAssertNil(owner([row("zzz", sessionID: "abc1234")]), "a shorter id is another session")
        XCTAssertNotNil(owner([row("zzz", sessionID: "ABC12345")]), "the same Claude session id")
        XCTAssertNotNil(owner([row("cx-alpha")]), "the same tmux name")
    }

    func testTheSameNameOnAnotherMacIsAnotherSession() {
        var identity = AttachIdentity()
        identity.tmuxName = "cx-alpha"
        identity.host = "hub-mac"
        let peers = [AttachPeers.Peer(bundleID: "com.example.area", name: "Area", priority: 5,
                                      rows: [row("cx-alpha", host: "lane-mac"), row("cx-alpha", lane: "b", host: "hub-mac")])]
        let found = AttachDeferral.owner(of: identity, ownBundleID: "com.example.hub", ownPriority: 0, peers: peers, sameHost: { $0 == $1 })
        XCTAssertEqual(found?.laneID, "b", "an ssh attach of the hub's session is held by the app that attaches that same one")
        identity.host = "other-mac"
        XCTAssertNil(AttachDeferral.owner(of: identity, ownBundleID: "com.example.hub", ownPriority: 0, peers: peers, sameHost: { $0 == $1 }))
    }

    // MARK: Opening

    func testThePersonsOpenSendsShowAndAttachesNothing() throws {
        let mac = Mac()
        mac.launch("com.example.area", name: "Area", priority: 10, rows: [row("cx-alpha")])
        let file = try saved([.init(directory: "/w/cx-alpha", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        let store = try launched(file, mac: mac)
        running(store, ["cx-alpha"])
        store.reattachOpenLanes()

        store.open("a", origin: .system)
        XCTAssertTrue(mac.requests.isEmpty, "only the person's open brings the other app forward")
        XCTAssertTrue(starts.isEmpty)

        store.open("a", origin: .person)
        let sent = try XCTUnwrap(mac.requests.first)
        XCTAssertEqual(mac.requests.count, 1)
        XCTAssertEqual(sent.1.action, .show)
        XCTAssertEqual(sent.1.app, "com.example.area")
        XCTAssertEqual(sent.1.laneID, "area-a")
        XCTAssertEqual(sent.1.sessionName, "cx-alpha")
        XCTAssertTrue(sent.1.click)
        XCTAssertEqual(sent.0.bundleID, "com.example.area")
        XCTAssertTrue(starts.isEmpty, "no second terminal")
        XCTAssertEqual(store.selectedID, "a", "the row is selected here too")
    }

    func testTheMenuCommandOpensTheOwnerAndTheRowMenuListsIt() throws {
        var state = LaneMenuState()
        XCTAssertFalse(LaneMenuPlan.commands(state).contains(.openInOwner))
        state.openElsewhereApp = "Area"
        XCTAssertEqual(LaneMenuPlan.commands(state).first, .open)
        XCTAssertTrue(LaneMenuPlan.commands(state).contains(.openInOwner))
        XCTAssertEqual(LaneMenuCommand.openInOwner.title(for: state), "Open in Area")
        XCTAssertEqual(LaneMenuCommand.openInOwner.shortcutAction, .openInOwnerApp)
        XCTAssertNotNil(LaneShortcutBindings().binding(for: .openInOwnerApp))
        state.isDetached = true
        state.isAttached = false
        XCTAssertEqual(LaneMenuPlan.commands(state).first, .openInOwner)

        let mac = Mac()
        mac.launch("com.example.area", name: "Area", priority: 10, rows: [row("cx-alpha")])
        let file = try saved([.init(directory: "/w/cx-alpha", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        let store = try launched(file, mac: mac)
        running(store, ["cx-alpha"])
        store.reattachOpenLanes()
        let session = try XCTUnwrap(store.sessions["a"])
        XCTAssertEqual(store.menuState(for: session).openElsewhereApp, "Area")
        XCTAssertTrue(store.isEnabled(.openInOwner, for: session))
        store.perform(.openInOwner, on: session, openWindow: nil)
        XCTAssertEqual(mac.requests.count, 1)
        XCTAssertTrue(starts.isEmpty)
    }

    // MARK: Following the owner

    func testWhenTheOwnerQuitsThisAppAttachesWithinOnePoll() throws {
        let mac = Mac()
        mac.launch("com.example.area", name: "Area", priority: 10, rows: [row("cx-alpha")])
        let file = try saved([.init(directory: "/w/cx-alpha", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        let store = try launched(file, mac: mac)
        running(store, ["cx-alpha"])
        store.reattachOpenLanes()
        XCTAssertTrue(starts.isEmpty)

        mac.quit("com.example.area")
        store.refreshAttachDeferrals()

        XCTAssertEqual(Set(starts.keys), ["a"])
        let line = try XCTUnwrap(starts["a"]??.arguments.last)
        XCTAssertTrue(line.contains("attach-session") && line.contains("cx-alpha"), line)
        XCTAssertNil(store.sessions["a"]?.openElsewhere)
    }

    func testWhenTheOwnerStopsListingTheSessionThisAppAttaches() throws {
        let mac = Mac()
        mac.launch("com.example.area", name: "Area", priority: 10, rows: [row("cx-alpha")])
        let file = try saved([.init(directory: "/w/cx-alpha", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        let store = try launched(file, mac: mac)
        running(store, ["cx-alpha"])
        store.reattachOpenLanes()
        XCTAssertTrue(starts.isEmpty)

        mac.setRows("com.example.area", [])
        store.refreshAttachDeferrals()
        XCTAssertEqual(Set(starts.keys), ["a"])
    }

    func testARowThatAppearsLateIsDeferredToo() throws {
        let mac = Mac()
        mac.launch("com.example.area", name: "Area", priority: 10, rows: [row("cx-late")])
        let file = try saved([.init(directory: "/w/cx-alpha", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        let store = try launched(file, mac: mac)
        running(store, ["cx-alpha", "cx-late"])
        store.reattachOpenLanes()
        XCTAssertEqual(Set(starts.keys), ["a"])

        var late = AgentLane(id: "late", title: "Late", directory: URL(fileURLWithPath: "/w/cx-late"), backendID: "cx", isClosable: true)
        late.sessionName = "cx-late"
        store.add(late, open: false)
        probe(store)
        store.reattachOpenLanes()
        XCTAssertNil(starts["late"] ?? nil)
        XCTAssertEqual(store.sessions["late"]?.openElsewhere?.appName, "Area")
    }

    func testTheSharedOpenLaneRestoreAttachesNothingForADeferredRow() throws {
        let mac = Mac()
        mac.launch("com.example.area", name: "Area", priority: 10, rows: [row("cx-alpha")])
        let file = try saved([.init(directory: "/w/cx-alpha", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        let store = try launched(file, mac: mac)
        running(store, ["cx-alpha"])
        let line = "exec tmux attach-session -t =cx-alpha"
        XCTAssertFalse(store.startAttach(laneID: "a", line: line, size: nil, operation: OpenLaneOperation(id: 1)),
                       "a sync's attach is refused while the owner holds the session")
        XCTAssertTrue(starts.isEmpty)
        XCTAssertEqual(store.sessions["a"]?.openElsewhere?.appName, "Area")

        mac.quit("com.example.area")
        _ = store.startAttach(laneID: "a", line: line, size: nil, operation: OpenLaneOperation(id: 2))
        // With the owner gone the same attach starts.
        XCTAssertEqual(Set(starts.keys), ["a"])
    }

    func testNoPeersConfiguredLeavesEveryAttachAsItWas() throws {
        let file = try saved([.init(directory: "/w/cx-alpha", backendID: "cx", sessionName: "cx-alpha", id: "a")])
        let store = try launched(file, mac: nil)
        running(store, ["cx-alpha"])
        store.reattachOpenLanes()
        XCTAssertEqual(Set(starts.keys), ["a"])
        XCTAssertNil(AgentLaneStore.Configuration(termProgram: "T").attachPeers, "outside an app bundle nothing is read")
    }

    func testTheExportCarriesTheAppsPriority() throws {
        let app = DisplayedExport.App(bundleID: "com.example.area", attachPriority: 10)
        let export = DisplayedExport(app: app)
        let decoded = try XCTUnwrap(DisplayedExport.decode(export.encoded()))
        XCTAssertEqual(decoded.app.attachPriority, 10)
        let old = DisplayedExport(app: .init(bundleID: "com.example.old"))
        XCTAssertNil(try XCTUnwrap(DisplayedExport.decode(old.encoded())).app.attachPriority, "an older app's file reads as no priority")
    }
}
