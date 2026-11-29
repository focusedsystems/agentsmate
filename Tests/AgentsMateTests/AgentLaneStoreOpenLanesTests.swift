import XCTest
@testable import AgentsMate

/// The real store as the coordinator's host: keys, rows, an attach that takes nothing from the person, a close that
/// ends one view, and a selection that opens nothing.
@MainActor
final class AgentLaneStoreOpenLanesTests: XCTestCase {
    private var store: AgentLaneStore!

    override func setUp() {
        let backend = CommandLaneBackend.tmuxLane(id: "t", displayName: "T", command: "claude-remote", statusAgent: nil,
                                                  tmuxSessions: TmuxLaneSessions(prefixes: ["t-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "t-")))
        let other = CommandLaneBackend.tmuxLane(id: "o", displayName: "O", command: "lane-wrapper", statusAgent: nil,
                                                tmuxSessions: TmuxLaneSessions(prefixes: ["o-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "o-")))
        store = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil), backends: [backend, other, CommandLaneBackend.shell],
                               statusFeed: nil, defaults: UserDefaults(suiteName: "agentsmate-openlanes-\(UUID().uuidString)")!)
        store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"), .init(name: "laptop", role: .client, platform: "mac")], selfName: "laptop"))
        store.add(AgentLane(id: "a", title: "A", directory: URL(fileURLWithPath: "/w/alpha"), backendID: "t", isClosable: true), open: false)
        store.add(AgentLane(id: "s", title: "Shell", directory: URL(fileURLWithPath: "/w/shell"), backendID: "shell", isClosable: true), open: false)
        store.add(AgentLane(id: "r", title: "Remote", directory: URL(fileURLWithPath: "/w/r"), backendID: "t", isClosable: true), open: false)
        store.setHost("r", to: "laptop", reattach: false)
        store.add(AgentLane(id: "w", title: "Wrapper", directory: URL(fileURLWithPath: "/w/w"), backendID: "o", isClosable: true), open: false)
    }

    override func tearDown() { store.detachAll() }

    func testARowHasAKeyOnlyWhenItsHostAndSessionAreKnown() {
        XCTAssertEqual(store.openLaneKey(forLane: "a"), OpenLaneKey(kind: "tmux", host: "hub-mac", session: "t-alpha"), "a lane with no host is on the hub")
        XCTAssertEqual(store.openLaneKey(forLane: "r")?.host, "laptop")
        XCTAssertNil(store.openLaneKey(forLane: "s"), "a shell has no session identity")
        XCTAssertNil(store.openLaneKey(forLane: "missing"))
        store.setAgentHostsForTesting(nil)
        XCTAssertNil(store.openLaneKey(forLane: "a"), "without a registry no host is confirmed")
    }

    /// What the key names is the Mac the session runs on, from the one answer the app has to where a lane runs: the paste
    /// route. A host wrapper's default is the hub from either Mac; any other wrapper is not placed, so it is not shared; a
    /// shell has no session at all. Nothing is guessed from the command's text.
    func testALaneIsKeyedToTheMacTheLaunchRouteSaysItRunsOn() {
        XCTAssertEqual(store.openLaneKey(forLane: "a")?.host, "hub-mac", "a hub-defaulting wrapper, from the laptop")
        XCTAssertNil(store.openLaneKey(forLane: "w"), "another wrapper is not placed, so not shared")
        XCTAssertNil(store.openLaneKey(forLane: "s"), "a shell has no session identity")
        store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"), .init(name: "laptop", role: .client, platform: "mac")], selfName: "hub-mac"))
        XCTAssertEqual(store.openLaneKey(forLane: "a")?.host, "hub-mac", "and on the hub it is this Mac")
        XCTAssertNil(store.openLaneKey(forLane: "w"))
        store.setHost("a", to: "laptop", reattach: false)
        XCTAssertEqual(store.openLaneKey(forLane: "a")?.host, "laptop", "a wrapper told which host to use")
    }

    /// The key comes from where a session was observed, never from where a new one would start. A lane that adopted a session
    /// it found on this Mac is not placed by its wrapper's default (the hub); one reached over ssh to a named host is.
    func testAnAdoptedLaneIsKeyedOnlyFromHowItsSessionWasReached() {
        var adopted = AgentLane(id: "p", title: "P", directory: URL(fileURLWithPath: "/w/p"), backendID: "t", isClosable: true)
        adopted.sessionName = "t-p"
        store.add(adopted, open: false)
        XCTAssertNotNil(store.openLaneKey(forLane: "a"), "a fresh lane under the wrapper is placed by the wrapper")
        XCTAssertNil(store.openLaneKey(forLane: "p"), "found on this Mac while the wrapper defaults to the hub: not shared")

        let remote = CommandLaneBackend.tmuxLane(id: "rt", displayName: "R", command: "claude-remote", statusAgent: nil,
                                                 tmuxSessions: TmuxLaneSessions(prefixes: ["r-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "r-"), host: "laptop"))
        let s = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil), backends: [remote],
                               statusFeed: nil, defaults: UserDefaults(suiteName: "agentsmate-adopt-\(UUID().uuidString)")!)
        s.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"), .init(name: "laptop", role: .client, platform: "mac")], selfName: "hub-mac"))
        var over = AgentLane(id: "q", title: "Q", directory: URL(fileURLWithPath: "/w/q"), backendID: "rt", isClosable: true)
        over.sessionName = "r-q"
        s.add(over, open: false)
        XCTAssertEqual(s.openLaneKey(forLane: "q")?.host, "laptop", "reached over the app's own ssh to a named host: keyed to that host")
        s.add(AgentLane(id: "f", title: "F", directory: URL(fileURLWithPath: "/w/f"), backendID: "rt", isClosable: true), open: false)
        XCTAssertEqual(s.openLaneKey(forLane: "f")?.host, "laptop", "a lane that attaches by name over the app's own ssh is on that host")
        s.detachAll()
    }

    /// Rows are asked for on every sync, catch-up and check; a lane's key is worked out once and kept until its inputs change.
    func testFiftyLanesAreKeyedOncePerLaneHoweverOftenRowsAreRead() {
        for n in 0..<50 { store.add(AgentLane(id: "m\(n)", title: "M", directory: URL(fileURLWithPath: "/w/m\(n)"), backendID: "t", isClosable: true), open: false) }
        let before = store.openLaneKeyResolutions
        for _ in 0..<20 { _ = store.openLaneRows() }
        let lanes = store.lanes.filter { $0.accessory == nil }.count
        XCTAssertEqual(store.openLaneKeyResolutions - before, lanes, "one resolution per lane, not per read")
        // A change to a lane is a new resolution for that lane alone.
        store.setHost("m3", to: "laptop", reattach: false)
        _ = store.openLaneRows()
        XCTAssertEqual(store.openLaneKeyResolutions - before, lanes + 1)
    }

    /// Backend-side state changes a key without the lane changing: the session name the backend gives a lane is part of what
    /// a held key was made from, so it is never used stale; and there is no expiry by time.
    func testAHeldKeyFollowsTheBackendsSessionNameAndHasNoTimeExpiry() {
        let seen = LockedValue("t-first")
        let backend = CommandLaneBackend.tmuxLane(id: "dyn", displayName: "D", command: "claude-remote", statusAgent: nil,
                                                  tmuxSessions: TmuxLaneSessions(prefixes: ["t-"], sessionName: { _ in seen.value }))
        let s = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil), backends: [backend],
                               statusFeed: nil, defaults: UserDefaults(suiteName: "agentsmate-dyn-\(UUID().uuidString)")!)
        s.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"), .init(name: "laptop", role: .client, platform: "mac")], selfName: "laptop"))
        s.add(AgentLane(id: "d", title: "D", directory: URL(fileURLWithPath: "/w/d"), backendID: "dyn", isClosable: true), open: false)
        XCTAssertEqual(s.openLaneKey(forLane: "d")?.session, "t-first")
        let n = s.openLaneKeyResolutions
        _ = s.openLaneKey(forLane: "d")
        XCTAssertEqual(s.openLaneKeyResolutions, n, "held while nothing changed")
        seen.update { $0 = "t-second" }
        XCTAssertEqual(s.openLaneKey(forLane: "d")?.session, "t-second", "the backend's name changed, the lane did not")
        s.detachAll()
    }

    /// Only the Macs that sync are named in a key: a lane on a lane host or a worker, whose tmux path and `self` file this
    /// does not know, is not shared.
    func testALaneOnAHostThatIsNeitherTheHubNorAClientIsNotShared() {
        let remote = CommandLaneBackend.tmuxLane(id: "rt", displayName: "R", command: "claude-remote", statusAgent: nil,
                                                 tmuxSessions: TmuxLaneSessions(prefixes: ["r-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "r-"), host: "mini-1"))
        let s = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil), backends: [remote],
                               statusFeed: nil, defaults: UserDefaults(suiteName: "agentsmate-mini-\(UUID().uuidString)")!)
        s.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"), .init(name: "laptop", role: .client, platform: "mac"),
                                                     .init(name: "mini-1", role: .lane, platform: "mac")], selfName: "hub-mac"))
        var lane = AgentLane(id: "q", title: "Q", directory: URL(fileURLWithPath: "/w/q"), backendID: "rt", isClosable: true)
        lane.sessionName = "r-q"
        s.add(lane, open: false)
        XCTAssertNil(s.openLaneKey(forLane: "q"))
        s.detachAll()
    }

    /// The wrapper behind `env` or `caffeinate` is not the first word, so it is not placed: not shared, never guessed.
    func testAWrapperHiddenBehindAnotherProgramIsNotShared() {
        for command in ["env claude-remote", "caffeinate claude-remote", "/usr/bin/env claude-remote"] {
            let backend = CommandLaneBackend.tmuxLane(id: "h", displayName: "H", command: command, statusAgent: nil,
                                                      tmuxSessions: TmuxLaneSessions(prefixes: ["h-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "h-")))
            let s = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil), backends: [backend],
                                   statusFeed: nil, defaults: UserDefaults(suiteName: "agentsmate-hidden-\(UUID().uuidString)")!)
            s.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"), .init(name: "laptop", role: .client, platform: "mac")], selfName: "laptop"))
            s.add(AgentLane(id: "x", title: "X", directory: URL(fileURLWithPath: "/w/x"), backendID: "h", isClosable: true), open: false)
            XCTAssertNil(s.openLaneKey(forLane: "x"), command)
            s.detachAll()
        }
    }

    /// A Claude background lane with no host runs `claude` on this Mac, so on the laptop it is the laptop's and never the hub's.
    func testAClaudeBackgroundLaneWithNoHostIsKeyedToThisMac() {
        var backend = ClaudeBackgroundLaneBackend(id: "claude-bg", displayName: "Claude (background)")
        backend.localHostNames = ["laptop"]
        backend.agentsListCache = FileManager.default.temporaryDirectory.appendingPathComponent("no-list-\(UUID().uuidString).json")
        backend.discoversSessions = false
        let s = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil), backends: [backend],
                               statusFeed: nil, defaults: UserDefaults(suiteName: "agentsmate-bg-\(UUID().uuidString)")!)
        s.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"), .init(name: "laptop", role: .client, platform: "mac")], selfName: "laptop"))
        var lane = AgentLane(id: "g", title: "G", directory: URL(fileURLWithPath: "/w/g"), backendID: "claude-bg", isClosable: true)
        lane.agentSessionID = "abc12345"
        s.add(lane, open: false)
        XCTAssertEqual(s.openLaneKey(forLane: "g")?.host, "laptop")
        s.setHost("g", to: "LAPTOP", reattach: false)
        XCTAssertEqual(s.openLaneKey(forLane: "g")?.host, "laptop", "this Mac's own name, in any case, is this Mac")
    }

    /// An automatic attach runs through the same governed terminal as a click, and its image paste goes nowhere guessed.
    func testAnAutomaticAttachUsesTheGovernedTerminalAndTheSafePasteTarget() {
        let view = store.sessions["a"]!.view
        let cutsBefore = view.scrollback.cuts
        XCTAssertTrue(store.startAttach(laneID: "a", line: "exec sleep 30", size: (columns: 300, rows: 80), operation: OpenLaneOperation(id: 1)))
        XCTAssertEqual(view.scrollback.cuts, cutsBefore, "a size hint on a view that never ran cuts no history")
        XCTAssertEqual(view.pasteConfiguration.target, .uncertain, "no guessed place for an image")
        // A view that has run is not resized directly: its layout does that, through the governor.
        store.sessions["a"]?.detach()
        let before = view.getTerminal().cols
        XCTAssertTrue(store.startAttach(laneID: "a", line: "exec sleep 30", size: (columns: 120, rows: 40), operation: OpenLaneOperation(id: 2)))
        XCTAssertEqual(view.getTerminal().cols, before)
    }

    func testRowsCarryTheKeyAndWhetherTheTerminalIsAttached() {
        let rows = store.openLaneRows()
        XCTAssertEqual(rows.map(\.laneID).sorted(), ["a", "r", "s", "w"])
        XCTAssertTrue(rows.allSatisfy { !$0.isAttached })
    }

    func testAnAutomaticAttachStartsAViewAndTakesNothingFromThePerson() {
        let before = (store.selectedID, store.dockVisible)
        let op = OpenLaneOperation(id: 1)
        XCTAssertTrue(store.startAttach(laneID: "a", line: "exec sleep 30", size: nil, operation: op))
        XCTAssertTrue(store.sessions["a"]?.isAttached ?? false)
        XCTAssertEqual(store.selectedID, before.0, "the selection did not move")
        XCTAssertEqual(store.dockVisible, before.1, "no dock or window opened")
        XCTAssertFalse(store.sessions["a"]?.wantsFocus ?? true, "no focus taken")
        XCTAssertFalse(store.startAttach(laneID: "a", line: "exec sleep 30", size: nil, operation: op), "never twice")
        XCTAssertFalse(store.startAttach(laneID: "missing", line: "true", size: nil, operation: op))
    }

    func testClosingAViewEndsOnlyTheViewAndOnlyTheOneAnOperationStarted() {
        XCTAssertTrue(store.startAttach(laneID: "a", line: "exec sleep 30", size: nil, operation: OpenLaneOperation(id: 7)))
        XCTAssertFalse(store.closeView(laneID: "a", operation: OpenLaneOperation(id: 8), ifStartedBy: OpenLaneOperation(id: 99)), "not the view that attempt started")
        XCTAssertTrue(store.sessions["a"]?.isAttached ?? false)
        XCTAssertTrue(store.closeView(laneID: "a", operation: OpenLaneOperation(id: 9), ifStartedBy: OpenLaneOperation(id: 7)))
        XCTAssertFalse(store.sessions["a"]?.isAttached ?? true)
        XCTAssertTrue(store.lanes.contains { $0.id == "a" }, "the row stays")
        XCTAssertFalse(store.closeView(laneID: "a", operation: OpenLaneOperation(id: 10), ifStartedBy: nil), "nothing left to close")
    }

    func testASelectionOnlyAssignsAndTheLaneIsNotOpened() {
        XCTAssertTrue(store.selectLane("a", operation: OpenLaneOperation(id: 1)))
        XCTAssertEqual(store.selectedID, "a")
        XCTAssertFalse(store.sessions["a"]?.isStarted ?? true)
        XCTAssertFalse(store.selectLane("missing", operation: OpenLaneOperation(id: 2)))
    }

    func testTheHostGatesATypingPersonAndTheReopenSetting() {
        XCTAssertFalse(store.hasUnsentText)
        store.lastUserInteraction = Date()
        XCTAssertTrue(store.hasUnsentText)
        store.lastUserInteraction = Date().addingTimeInterval(-60)
        XCTAssertFalse(store.hasUnsentText)
        XCTAssertTrue(store.reopensLanes)
        store.defaults.set(false, forKey: store.keys.reopenLast)
        XCTAssertFalse(store.reopensLanes)
    }
}
