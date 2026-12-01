import AgentsMateStatus
import XCTest
@testable import AgentsMate

/// Stop and Close: stops one row's exact Claude background session and closes the row only once Claude no longer
/// lists it.
///
/// Nothing here runs `claude`, `codex`, tmux or ssh, reads or writes real app state, or touches another Mac. The
/// stop is a stand-in the test controls, the store has its own private defaults suite, folders and files are made
/// in a private temporary folder, and `SHELL` points at a private script that only records that it was run, so a
/// start that should not happen shows up as a recorded call instead of a real terminal command.
@MainActor
final class StopAndCloseTests: XCTestCase {
    private let id = "7c4cc4bb"
    private var root: URL!
    private var oldShell: String?
    private var suites: [String] = []
    private var stores: [AgentLaneStore] = []

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("am-stop-close-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("work", isDirectory: true), withIntermediateDirectories: true)
        let shell = root.appendingPathComponent("shell")
        try "#!/bin/sh\necho started >> \"\(root.path)/shell-calls\"\nexit 0\n".write(to: shell, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell.path)
        oldShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", shell.path, 1)
    }

    override func tearDown() async throws {
        for store in stores { store.detachAll() }
        stores = []
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        if let oldShell { setenv("SHELL", oldShell, 1) } else { unsetenv("SHELL") }
        try? FileManager.default.removeItem(at: root)
    }

    private var shellCalls: Int {
        ((try? String(contentsOf: root.appendingPathComponent("shell-calls"), encoding: .utf8)) ?? "").split(separator: "\n").count
    }

    // MARK: Stand-ins

    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        var outcomes: [String: AgentSessionStop.Outcome] = [:]
        var gate: AsyncStream<Void>?
        var offers = true
        var protected: Set<String> = []
        var offerQueries = 0
        var reports: [(String, String)] = []

        var runs: [String] { lock.lock(); defer { lock.unlock() }; return calls }
        func record(_ text: String) { lock.lock(); calls.append(text); lock.unlock() }
    }

    private struct Rig {
        var store: AgentLaneStore
        var backend: ClaudeBackgroundLaneBackend
        var box: Box
        var sync: SharedLaneSync
    }

    private final class Closes: @unchecked Sendable { var list: [String] = [] }
    private var closes = Closes()

    private struct NoTransport: SharedLaneTransport {
        func read() throws -> Data? { nil }
        func write(_ data: Data) throws {}
    }

    private func rig(offers: Bool = true, finds: Bool = false, extra: [any LaneBackend] = [], suite existing: String? = nil) -> Rig {
        let suite = existing ?? "agentsmate-stop-close-\(UUID().uuidString)"
        if existing == nil { suites.append(suite) }
        var backend = ClaudeBackgroundLaneBackend(id: "bg", claude: root.appendingPathComponent("no-claude").path)
        backend.localHostNames = ["this-mac"]
        backend.registryHostNames = []
        backend.discoversSessions = false
        backend.startedIDDirectory = root.appendingPathComponent("started")
        backend.agentsListCache = root.appendingPathComponent("claude-agents.json")
        let box = Box()
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: finds,
                                                  sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        if offers {
            config.offersStopAndClose = { lane in
                box.offerQueries += 1
                return box.offers && !box.protected.contains(lane.id)
            }
        }
        let store = AgentLaneStore(configuration: config, backends: [backend] + extra, statusFeed: nil,
                                   defaults: UserDefaults(suiteName: suite)!, preferencesDomain: suite)
        stores.append(store)
        // A made-up registry, so the store never reads the real hosts files.
        store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "made-up-hub", role: .hub, platform: "mac"),
                                                         .init(name: "other-mac", role: .client, platform: "mac")], selfName: "made-up-hub"))
        // A store that looks for found sessions has finished its first look.
        if finds { store.firstSweepFinished = true }
        let sync = SharedLaneSync(store: store, transport: NoTransport(), cacheFile: nil)
        store.sharedLanes = sync
        store.stopRunner = { target, host, claude in
            if case .claudeBackground(let id) = target { box.record("\(id)|\(host ?? "-")|\(claude)") }
            if let gate = box.gate { for await _ in gate { break } }
            if case .claudeBackground(let id) = target, let outcome = box.outcomes[id] { return outcome }
            return AgentSessionStop.Outcome(stopped: false, message: nil)
        }
        store.reportStopAndClose = { box.reports.append(($0, $1)) }
        let closes = Closes()
        self.closes = closes
        store.didCloseLane = { lane, decision in closes.list.append(lane.id + (decision == .remove ? ":remove" : ":keep")) }
        return Rig(store: store, backend: backend, box: box, sync: sync)
    }

    private var dir: URL { root.appendingPathComponent("work", isDirectory: true) }

    private func addLane(_ r: Rig, _ laneID: String, short: String? = nil, host: String? = nil, exact: Bool = true,
                         closable: Bool = true, backendID: String = "bg") {
        var lane = AgentLane(id: laneID, title: "Row \(laneID)", directory: dir, backendID: backendID, isClosable: closable)
        lane.agentSessionID = short ?? id
        lane.host = host
        r.store.add(lane, open: false, origin: .system)
        if exact { r.store.recordExactSession(laneID: laneID, host: host, id: short ?? id) }
    }

    private func confirmed() -> AgentSessionStop.Outcome {
        AgentSessionStop.Outcome(stopped: true, message: "Claude no longer lists that session.", result: .confirmed)
    }

    private func outcome(_ result: AgentSessionStop.Result, _ message: String? = nil) -> AgentSessionStop.Outcome {
        AgentSessionStop.Outcome(stopped: false, message: message, result: result)
    }

    private func pending(_ r: Rig, _ laneID: String) throws -> LaneMenuPresentation.PendingStopAndClose {
        r.store.askStopAndClose(laneID)
        return try XCTUnwrap(r.store.menus.pendingStopAndClose, "the person is asked first")
    }

    private func runAttempt(_ r: Rig, _ laneID: String) async throws {
        let p = try pending(r, laneID)
        r.store.menus.pendingStopAndClose = nil
        await r.store.confirmStopAndClose(p)?.value
    }

    private func noCloseRecord(_ r: Rig, _ laneID: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(r.sync.pendingClosed[laneID], "no shared close record", file: file, line: line)
        XCTAssertTrue(r.store.lanes.contains { $0.id == laneID }, "the row stays", file: file, line: line)
        XCTAssertTrue(r.store.hiddenSessions.isEmpty, "nothing hidden", file: file, line: line)
        XCTAssertTrue(closes.list.isEmpty, "the app was not told of a close", file: file, line: line)
        XCTAssertTrue(r.store.stopClosedTombstones.isEmpty, file: file, line: line)
    }

    // MARK: Off by default, and only where the app opts in

    func testItIsOffByDefaultAndPlainStopIsUnchanged() throws {
        let r = rig(offers: false)
        addLane(r, "a")
        XCTAssertNil(r.store.stopAndCloseTarget(for: "a"))
        let session = try XCTUnwrap(r.store.sessions["a"])
        XCTAssertFalse(r.store.isEnabled(.stopAndClose, for: session))
        let commands = LaneMenuPlan.commands(r.store.menuState(for: session))
        XCTAssertTrue(commands.contains(.stop))
        XCTAssertFalse(commands.contains(.stopAndClose))
        r.store.perform(.stopAndClose, on: session, openWindow: nil)
        XCTAssertNil(r.store.menus.pendingStopAndClose)
    }

    func testAProtectedLaneKeepsStopAgentAndAnOpenOneGetsStopAndClose() throws {
        let r = rig()
        r.box.protected = ["keep"]
        addLane(r, "keep", short: "aaaa1111")
        addLane(r, "free", short: "bbbb2222")
        let kept = LaneMenuPlan.commands(r.store.menuState(for: try XCTUnwrap(r.store.sessions["keep"])))
        XCTAssertTrue(kept.contains(.stop)); XCTAssertFalse(kept.contains(.stopAndClose))
        let free = LaneMenuPlan.commands(r.store.menuState(for: try XCTUnwrap(r.store.sessions["free"])))
        XCTAssertTrue(free.contains(.stopAndClose)); XCTAssertFalse(free.contains(.stop))
    }

    func testTheMenuPlanPutsItWhereStopAgentWasAndNowhereElse() {
        var state = LaneMenuState()
        state.canStop = true
        let before = LaneMenuPlan.items(state)
        state.offersStopAndClose = true
        let after = LaneMenuPlan.items(state)
        XCTAssertEqual(after, before.map { $0 == .command(.stop) ? .command(.stopAndClose) : $0 })
        // A found row that is not open here keeps the list it always had.
        var found = LaneMenuState()
        found.isDetached = true; found.isAttached = false; found.canStop = true
        let foundBefore = LaneMenuPlan.items(found)
        found.offersStopAndClose = true
        XCTAssertEqual(LaneMenuPlan.items(found), foundBefore)
        XCTAssertEqual(LaneMenuCommand.stopAndClose.title(for: state), "Stop and Close…")
        XCTAssertNil(LaneMenuCommand.stopAndClose.shortcutAction, "Stop Agent… has no key, so neither does this")
    }

    func testBothMenusListItAndAMenuThatHidesStopAgentHidesIt() {
        var state = LaneMenuState()
        state.offersStopAndClose = true
        let items = LaneMenuPlan.items(state)
        let contextual = LaneContextMenu.visible(items, hiding: LaneContextMenu.hiddenCommands([], hidesUnavailable: true, isAttached: false))
        let bar = LaneContextMenu.visible(items, hiding: LaneContextMenu.hiddenCommands([], hidesUnavailable: false, isAttached: true))
        XCTAssertTrue(contextual.contains(.command(.stopAndClose)))
        XCTAssertTrue(bar.contains(.command(.stopAndClose)))
        XCTAssertFalse(contextual.contains(.command(.stop)))
        let hidden = LaneContextMenu.visible(items, hiding: LaneContextMenu.hiddenCommands([.stop], hidesUnavailable: true, isAttached: false))
        XCTAssertFalse(hidden.contains(.command(.stopAndClose)))
    }

    func testOnlyClosableSavedClaudeBackgroundRowsAreEligible() throws {
        let tmux = CommandLaneBackend.tmuxLane(id: "tm", displayName: "Tmux", command: "true", statusAgent: nil,
                                               tmuxSessions: TmuxLaneSessions(prefixes: ["t-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "t-")))
        let r = rig(finds: true, extra: [tmux, CommandLaneBackend.shell])
        addLane(r, "tmux", backendID: "tm")
        addLane(r, "shell", backendID: "shell")
        addLane(r, "always", short: "cccc3333", closable: false)
        addLane(r, "good", short: "dddd4444")
        XCTAssertNil(r.store.stopAndCloseTarget(for: "tmux"))
        XCTAssertNil(r.store.stopAndCloseTarget(for: "shell"))
        XCTAssertNil(r.store.stopAndCloseTarget(for: "always"))
        XCTAssertNotNil(r.store.stopAndCloseTarget(for: "good"))
        let found = DetachedSessions.Found(backendID: "bg", session: DiscoveredSession(kind: ClaudeBackgroundLaneBackend.kind, name: "away", directory: dir.path,
                                                                                         sessionID: "eeee5555-0000-4000-8000-000000000005", agentID: "eeee5555"))
        r.store.received(found: [found])
        let foundID = try XCTUnwrap(r.store.lanes.first { r.store.isDetached($0.id) }?.id)
        r.store.recordExactSession(laneID: foundID, host: nil, id: "eeee5555")
        XCTAssertNil(r.store.stopAndCloseTarget(for: foundID), "a found (Detached) row is never offered it")
    }

    // MARK: What counts as proof of the exact session

    func testOnlyAnIdThisAppRecordedForThisRowOnThisHostIsProof() throws {
        let r = rig()
        // Known only by its id field: no record that it is this row's own.
        addLane(r, "legacy", short: "aaaa1111", exact: false)
        XCTAssertNil(r.store.stopAndCloseTarget(for: "legacy"))
        // Known by name and folder only: the list names a session exactly like the row, and still no id.
        try Data(#"[{"id":"bbbb2222","name":"Row named","cwd":"\#(dir.path)","kind":"background","state":"working"}]"#.utf8)
            .write(to: r.backend.agentsListCache)
        var named = AgentLane(id: "named", title: "Row named", directory: dir, backendID: "bg", isClosable: true)
        named.sessionName = "Row named"
        r.store.add(named, open: false, origin: .system)
        XCTAssertNil(r.store.stopAndCloseTarget(for: "named"))
        // The id a start wrote to its file but nothing has bound.
        try FileManager.default.createDirectory(at: r.backend.startedIDDirectory, withIntermediateDirectories: true)
        try "cccc3333\n".write(to: r.backend.startedIDFile(for: named), atomically: true, encoding: .utf8)
        XCTAssertNil(r.store.stopAndCloseTarget(for: "named"))
        // Recorded for another id, or for another host.
        addLane(r, "moved", short: "dddd4444")
        r.store.recordExactSession(laneID: "moved", host: nil, id: "other999")
        XCTAssertNil(r.store.stopAndCloseTarget(for: "moved"))
        addLane(r, "wrong-host", short: "eeee5555")
        r.store.recordExactSession(laneID: "wrong-host", host: "other-mac", id: "eeee5555")
        XCTAssertNil(r.store.stopAndCloseTarget(for: "wrong-host"))
        // An id that is not a Claude id.
        addLane(r, "odd", short: "-bad id")
        XCTAssertNil(r.store.stopAndCloseTarget(for: "odd"))
        // A host that cannot be named safely.
        addLane(r, "unsafe", short: "ffff6666", host: "-oProxyCommand=x")
        XCTAssertNil(r.store.stopAndCloseTarget(for: "unsafe"))
        // And the one that is proved.
        addLane(r, "good", short: "99990000")
        XCTAssertEqual(r.store.stopAndCloseTarget(for: "good")?.agentID, "99990000")
    }

    func testTwoRowsWithOneIdOnOneHostAreNeverEligibleButTheSameIdOnTwoHostsIs() {
        let r = rig()
        addLane(r, "one"); addLane(r, "two")
        XCTAssertNil(r.store.stopAndCloseTarget(for: "one"))
        XCTAssertNil(r.store.stopAndCloseTarget(for: "two"))
        let s = rig()
        addLane(s, "here"); addLane(s, "there", host: "other-mac")
        XCTAssertNil(s.store.stopAndCloseTarget(for: "there"), "another Mac's listing has not been read")
        s.store.hostListings["other-mac"] = HostSessionListing()
        XCTAssertNotNil(s.store.stopAndCloseTarget(for: "here"))
        XCTAssertEqual(s.store.stopAndCloseTarget(for: "there")?.host, "other-mac")
    }

    func testTheProofIsSavedInTheStoresOwnDefaults() throws {
        let r = rig()
        addLane(r, "a")
        let saved = try XCTUnwrap(UserDefaults(suiteName: suites[0])?.dictionary(forKey: r.store.keys.exactSessions) as? [String: String])
        XCTAssertEqual(saved["a"], "\u{1}\(id)")
    }

    // MARK: The app is asked again

    func testTheAppIsAskedWhenTheMenuIsShownAtConfirmAndBeforeTheStop() async throws {
        let r = rig()
        addLane(r, "a")
        r.box.outcomes[id] = confirmed()
        let session = try XCTUnwrap(r.store.sessions["a"])
        let state = r.store.menuState(for: session)
        XCTAssertTrue(state.offersStopAndClose)
        XCTAssertGreaterThan(r.box.offerQueries, 0)
        let p = try pending(r, "a")
        // It changes its mind after the confirmation is shown and before the person confirms.
        r.box.offers = false
        XCTAssertNil(r.store.confirmStopAndClose(p))
        XCTAssertTrue(r.box.runs.isEmpty)
        noCloseRecord(r, "a")
        // And once more, after the person confirmed and before the stop runs.
        r.box.offers = true
        let task = try XCTUnwrap(r.store.confirmStopAndClose(try pending(r, "a")))
        r.box.offers = false
        await task.value
        XCTAssertTrue(r.box.runs.isEmpty, "it said no just before the stop, so nothing ran")
        noCloseRecord(r, "a")
        XCTAssertFalse(try XCTUnwrap(r.store.sessions["a"]).startBlocked, "nothing was started or held for a stop that never ran")
        XCTAssertEqual(shellCalls, 0)
    }

    // MARK: Cancel, double click, two rows

    func testCancelAndADoubleClickAndTwoRows() async throws {
        let r = rig()
        addLane(r, "a", short: "aaaa1111"); addLane(r, "b", short: "bbbb2222")
        // Cancel: the person was asked and said no.
        _ = try pending(r, "a")
        r.store.menus.pendingStopAndClose = nil
        XCTAssertTrue(r.box.runs.isEmpty)
        XCTAssertTrue(r.store.stopAndCloseAttempts.isEmpty)
        noCloseRecord(r, "a")
        // A second click while one attempt runs does nothing, and the menu shows it as running.
        let (gate, release) = AsyncStream<Void>.makeStream()
        r.box.gate = gate
        r.box.outcomes["aaaa1111"] = confirmed()
        r.box.outcomes["bbbb2222"] = confirmed()
        let pa = try pending(r, "a"), pb = try pending(r, "b")
        let first = try XCTUnwrap(r.store.confirmStopAndClose(pa))
        XCTAssertNil(r.store.confirmStopAndClose(pa))
        XCTAssertFalse(r.store.canStopAndClose("a"))
        XCTAssertTrue(r.store.offersStopAndClose("a"), "plain Stop does not appear beside a running attempt")
        let second = try XCTUnwrap(r.store.confirmStopAndClose(pb), "another row is its own attempt")
        r.store.menus.pendingStopAndClose = nil
        r.store.askStopAndClose("a")
        XCTAssertNil(r.store.menus.pendingStopAndClose, "no new question while it runs")
        await Task.yield()
        release.yield(); release.yield()
        await first.value; await second.value
        XCTAssertEqual(r.box.runs.sorted(), ["aaaa1111|-|\(r.backend.claude)", "bbbb2222|-|\(r.backend.claude)"])
        XCTAssertFalse(r.store.lanes.contains { $0.id == "a" || $0.id == "b" })
        XCTAssertNotNil(r.sync.pendingClosed["a"]); XCTAssertNotNil(r.sync.pendingClosed["b"])
    }

    // MARK: Results

    func testNothingIsWrittenWhileTheStopRunsAndConfirmedClosesTheRowAsAPersonsClose() async throws {
        let r = rig()
        addLane(r, "a")
        r.box.outcomes[id] = confirmed()
        let (gate, release) = AsyncStream<Void>.makeStream()
        r.box.gate = gate
        let session = try XCTUnwrap(r.store.sessions["a"])
        let titleBefore = session.title
        let task = try XCTUnwrap(r.store.confirmStopAndClose(try pending(r, "a")))
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(r.box.runs, ["\(id)|-|\(r.backend.claude)"])
        noCloseRecord(r, "a")
        XCTAssertEqual(session.title, titleBefore)
        XCTAssertTrue(r.store.discovered.isEmpty)
        XCTAssertTrue(r.box.reports.isEmpty)
        XCTAssertEqual(shellCalls, 0)
        release.yield()
        await task.value
        XCTAssertFalse(r.store.lanes.contains { $0.id == "a" })
        XCTAssertNotNil(r.sync.pendingClosed["a"], "one shared close record, after the result")
        XCTAssertEqual(closes.list, ["a:remove"])
        XCTAssertTrue(r.store.hiddenSessions.isEmpty, "its session is not hidden")
        XCTAssertNil(r.store.exactSessions["a"])
        XCTAssertTrue(r.box.reports.isEmpty)
        XCTAssertEqual(shellCalls, 0)
    }

    func testEveryResultButConfirmedKeepsTheRowAndSaysWhatIsKnown() async throws {
        let results: [(AgentSessionStop.Outcome, String)] = [
            (outcome(.stillListed, "Claude still lists session x"), "still lists"),
            (outcome(.notListedBefore), "did not include"),
            (outcome(.ambiguous), "more than once"),
            (outcome(.unknown, "It did not finish in time"), "could not be confirmed"),
            (outcome(.unknown, "ssh did not answer"), "could not be confirmed"),
            (AgentSessionStop.Outcome(stopped: true, message: "noise", result: .unknown), "could not be confirmed"),
        ]
        for (result, text) in results {
            let r = rig()
            addLane(r, "a")
            r.box.outcomes[id] = result
            try await runAttempt(r, "a")
            noCloseRecord(r, "a")
            XCTAssertEqual(r.box.reports.count, 1, text)
            let message = r.box.reports[0].1
            XCTAssertTrue(message.contains(text), message)
            XCTAssertTrue(message.contains("row stays"), message)
            for word in ["ended", "exited", "can't restart", "cannot restart", "never"] {
                XCTAssertFalse(message.lowercased().contains(word), "\(word) in \(message)")
            }
            XCTAssertEqual(r.box.runs.count, 1, "no automatic retry")
            XCTAssertTrue(r.store.stopAndCloseAttempts.isEmpty)
            XCTAssertEqual(shellCalls, 0, "nothing started")
        }
    }

    // MARK: Nothing starts the row, until the person opens it

    func testNoAutomaticPathStartsTheRowWhileItRunsOrAfterAnUnclearResultButThePersonCan() async throws {
        let r = rig()
        addLane(r, "a")
        let (gate, release) = AsyncStream<Void>.makeStream()
        r.box.gate = gate
        r.box.outcomes[id] = outcome(.unknown, "error")
        let task = try XCTUnwrap(r.store.confirmStopAndClose(try pending(r, "a")))
        for _ in 0..<5 { await Task.yield() }
        func tryEverything() {
            r.store.open("a", origin: .system)
            r.store.openSelected(origin: .system)
            r.store.attachInBackground("a")
            r.store.reattach("a", origin: .system)
            XCTAssertFalse(r.store.startAttach(laneID: "a", line: "true", size: nil, operation: OpenLaneOperation(id: 7)))
            // Even the person's own open does not start it while the stop runs.
            r.store.open("a", origin: .person)
        }
        tryEverything()
        XCTAssertFalse(try XCTUnwrap(r.store.sessions["a"]).isStarted)
        release.yield()
        await task.value
        XCTAssertEqual(r.box.reports.count, 1)
        XCTAssertTrue(try XCTUnwrap(r.store.sessions["a"]).startBlocked, "held after an unclear result")
        r.store.open("a", origin: .system)
        r.store.openSelected(origin: .system)
        r.store.attachInBackground("a")
        r.store.reattach("a", origin: .system)
        XCTAssertFalse(r.store.startAttach(laneID: "a", line: "true", size: nil, operation: OpenLaneOperation(id: 8)))
        XCTAssertFalse(try XCTUnwrap(r.store.sessions["a"]).isStarted)
        XCTAssertEqual(shellCalls, 0)
        // Clicking it does not lift the hold; the Open command does.
        r.store.open("a", origin: .person)
        XCTAssertTrue(try XCTUnwrap(r.store.sessions["a"]).startBlocked)
        r.store.perform(.open, on: try XCTUnwrap(r.store.sessions["a"]), openWindow: nil)
        XCTAssertFalse(try XCTUnwrap(r.store.sessions["a"]).startBlocked)
        XCTAssertTrue(try XCTUnwrap(r.store.sessions["a"]).isStarted)
    }

    // MARK: The row changed while waiting

    func testARowThatChangedWhileWaitingIsNotClosed() async throws {
        enum Change: CaseIterable { case closed, reboundToAnotherID, movedToAnotherHost, replacedByAnotherAgent }
        for change in Change.allCases {
            let r = rig(extra: [CommandLaneBackend.shell])
            addLane(r, "a")
            r.box.outcomes[id] = confirmed()
            let (gate, release) = AsyncStream<Void>.makeStream()
            r.box.gate = gate
            let task = try XCTUnwrap(r.store.confirmStopAndClose(try pending(r, "a")))
            for _ in 0..<5 { await Task.yield() }
            switch change {
            case .closed: r.store.close("a", origin: .person)
            case .reboundToAnotherID: r.store.recordExactSession(laneID: "a", host: nil, id: "other999")
            case .movedToAnotherHost: r.store.recordExactSession(laneID: "a", host: "other-mac", id: id)
            case .replacedByAnotherAgent: r.store.switchBackend("a", to: "shell")
            }
            let hiddenBefore = r.store.hiddenSessions
            let closesBefore = closes.list
            let recordBefore = r.sync.pendingClosed["a"]
            release.yield()
            await task.value
            XCTAssertEqual(r.store.hiddenSessions, hiddenBefore, "\(change)")
            XCTAssertEqual(closes.list, closesBefore, "\(change): no second close")
            XCTAssertEqual(r.sync.pendingClosed["a"], recordBefore, "\(change)")
            XCTAssertTrue(r.store.stopClosedTombstones.isEmpty, "\(change)")
            if change != .closed { XCTAssertTrue(r.store.lanes.contains { $0.id == "a" }, "\(change): the row stays") }
            XCTAssertEqual(shellCalls, 0, "\(change)")
        }
    }

    func testAStoreThatIsGoneWhenTheResultArrivesClosesNothing() async throws {
        var r: Rig? = rig()
        addLane(r!, "a")
        r!.box.outcomes[id] = confirmed()
        let (gate, release) = AsyncStream<Void>.makeStream()
        r!.box.gate = gate
        let box = r!.box, sync = r!.sync
        weak var weakStore = r!.store
        let task = try XCTUnwrap(r!.store.confirmStopAndClose(try pending(r!, "a")))
        for _ in 0..<5 { await Task.yield() }
        stores.removeAll()
        r = nil
        XCTAssertNil(weakStore, "nothing but the running attempt may hold the store")
        release.yield()
        await task.value
        XCTAssertNil(sync.pendingClosed["a"])
        XCTAssertEqual(box.runs.count, 1)
        XCTAssertTrue(box.reports.isEmpty)
    }

    // MARK: After a confirmed stop

    func testAnOldCachedListDoesNotBringTheRowOrAGhostBackAndARealRunningSessionIsFoundAgain() async throws {
        let r = rig(finds: true)
        addLane(r, "a")
        // A plain Close of another row on this id hid it; that must not hide it now.
        addLane(r, "old", exact: false)
        r.store.close("old", origin: .person)
        XCTAssertFalse(r.store.hiddenSessions.isEmpty)
        XCTAssertNotNil(r.store.stopAndCloseTarget(for: "a"))
        let session = DiscoveredSession(kind: ClaudeBackgroundLaneBackend.kind, name: "Row a", directory: dir.path,
                                        sessionID: "7c4cc4bb-0000-4000-8000-000000000001", agentID: id)
        let found = DetachedSessions.Found(backendID: "bg", session: session)
        r.store.received(found: [found], sweptAt: Date())
        r.box.outcomes[id] = confirmed()
        try await runAttempt(r, "a")
        XCTAssertFalse(r.store.lanes.contains { $0.id == "a" })
        XCTAssertTrue(r.store.hiddenSessions.isEmpty, "the earlier hidden entry is gone too")
        XCTAssertTrue(r.store.lanes.filter { r.store.isDetached($0.id) }.isEmpty, "no ghost from the list taken before")
        XCTAssertTrue(r.store.discovered.isEmpty)
        // A sweep that began before the stop, arriving late with the old list.
        r.store.received(found: [found], sweptAt: Date().addingTimeInterval(-60))
        XCTAssertTrue(r.store.lanes.filter { r.store.isDetached($0.id) }.isEmpty, "an old cached list puts nothing back")
        // A real listing taken afterwards shows the session again, as a found row.
        r.store.received(found: [found], sweptAt: Date().addingTimeInterval(60))
        XCTAssertEqual(r.store.lanes.filter { r.store.isDetached($0.id) }.compactMap { DetachedSessions.ownAgentID(ofLaneID: $0.id) }, [id])
    }

    func testOrdinaryCloseStillHidesAndStopsNothing() throws {
        let r = rig()
        addLane(r, "a")
        r.store.close("a", origin: .person)
        XCTAssertEqual(r.store.hiddenSessions, [AgentLaneStore.hiddenID(host: nil, id: id)])
        XCTAssertTrue(r.box.runs.isEmpty)
        XCTAssertNotNil(r.sync.pendingClosed["a"])
        XCTAssertNil(r.store.exactSessions["a"])
    }

    func testTheOtherMacClosingItsCopyStartsAndStopsNothing() async throws {
        let r = rig()
        addLane(r, "a")
        r.store.removeSharedLane("a")
        XCTAssertFalse(r.store.lanes.contains { $0.id == "a" })
        XCTAssertTrue(r.box.runs.isEmpty)
        XCTAssertEqual(shellCalls, 0)
        XCTAssertTrue(r.store.hiddenSessions.isEmpty)
    }

    // MARK: What the person reads

    func testNoMessageSaysEndedOrExitedOrThatItCannotRestart() {
        for result in [AgentSessionStop.Result.stillListed, .notListedBefore, .ambiguous, .unknown, .confirmed] {
            let text = AgentLaneStore.stopAndCloseMessage(AgentSessionStop.Outcome(stopped: false, message: "x", result: result)).lowercased()
            for word in ["ended", "exited", "can't restart", "cannot restart"] { XCTAssertFalse(text.contains(word), text) }
        }
    }

    // MARK: Fix 1: the session the row really uses

    private func lane(_ r: Rig, _ laneID: String) -> AgentLane { r.store.lanes.first { $0.id == laneID }! }

    private func setRecord(_ r: Rig, _ laneID: String, agentID: String) {
        r.store.sessions[laneID]?.update(record: LaneStatus(agent: "claude", state: .running, lane: "x", directory: dir.path,
                                                           sessionID: nil, event: "agents", agentID: agentID))
    }

    private enum Source: CaseIterable { case merge, ledger, resolvedOwner, ownedByStatus, binding, record, attachOnly, sibling, held }

    /// Makes one source name `other` for the row, on this Mac unless `host` says otherwise.
    private func conflict(_ source: Source, _ r: Rig, _ laneID: String, with other: String = "bbbb2222") {
        switch source {
        case .merge: r.store.mergedSessions[laneID] = other
        case .ledger: r.store.ledgerSessions[laneID] = .init(host: nil, agentID: other)
        case .resolvedOwner: r.store.resolvedOwners[laneID] = .init(host: nil, agentID: other)
        case .ownedByStatus: r.store.ownedSessionIDs[laneID] = .init(host: nil, agentID: other)
        case .binding:
            var hostSessions = HostSessionsConfiguration(bindingsCommand: "/usr/bin/false", ssh: "/usr/bin/false")
            hostSessions.claude = root.appendingPathComponent("no-claude").path
            r.store.configuration.hostSessions = hostSessions
            r.store.knownBindings[""] = [hostSessions.bindingKey(lane(r, laneID)): other]
        case .record: setRecord(r, laneID, agentID: other)
        case .attachOnly:
            r.store.sessions[laneID]?.attachOnlyLaunch = TerminalLaunch(executable: "/usr/bin/true", arguments: [], directory: dir.path)
        case .sibling: r.store.laneSiblings[laneID] = [.init(host: nil, agentID: id)]
        case .held: r.store.heldSessionIDs[laneID] = [other]
        }
    }

    func testAnySourceNamingAnotherSessionRefusesTheRow() throws {
        for source in Source.allCases {
            let r = rig()
            addLane(r, "a")
            XCTAssertNotNil(r.store.stopAndCloseTarget(for: "a"), "\(source): proved before")
            conflict(source, r, "a")
            XCTAssertNil(r.store.stopAndCloseTarget(for: "a"), "\(source): the row can show another session")
            XCTAssertFalse(LaneMenuPlan.commands(r.store.menuState(for: try XCTUnwrap(r.store.sessions["a"]))).contains(.stopAndClose), "\(source)")
        }
    }

    func testSourcesThatAgreeAndAnOutOfDateOwnerDoNotRefuse() {
        let r = rig()
        addLane(r, "a")
        r.store.mergedSessions["a"] = id
        r.store.ledgerSessions["a"] = .init(host: nil, agentID: id)
        r.store.ownedSessionIDs["a"] = .init(host: nil, agentID: id)
        setRecord(r, "a", agentID: id)
        XCTAssertNotNil(r.store.stopAndCloseTarget(for: "a"))
        // A missing owner proves nothing either way: the raw sources above are what is read.
        r.store.resolvedOwners["a"] = nil
        XCTAssertNotNil(r.store.stopAndCloseTarget(for: "a"))
    }

    func testAnotherRowUsingTheSameSessionThroughAnySourceIsADuplicate() {
        for source in [Source.merge, .ledger, .resolvedOwner, .ownedByStatus, .record] {
            let r = rig()
            addLane(r, "a")
            addLane(r, "b", short: "bbbb2222")
            conflict(source, r, "b", with: id)
            XCTAssertNil(r.store.stopAndCloseTarget(for: "a"), "\(source)")
        }
        let s = rig()
        addLane(s, "a"); addLane(s, "b", short: "bbbb2222")
        s.store.laneSiblings["b"] = [.init(host: nil, agentID: id)]
        XCTAssertNil(s.store.stopAndCloseTarget(for: "a"), "listed as another row's other session")
    }

    func testAnAttachedTerminalIsNeverOfferedWhateverItsRecordSays() throws {
        // Whoever is in the terminal could switch the conversation without any record naming another job, so no
        // record, an old one, a matching one or a conflicting one makes an attached row eligible.
        for state in ["none", "noID", "old", "match", "conflict"] {
            let r = rig()
            addLane(r, "a")
            let session = try XCTUnwrap(r.store.sessions["a"])
            switch state {
            case "noID": session.update(record: LaneStatus(agent: "claude", state: .running, lane: "x", directory: dir.path, event: "agents"))
            case "old": setRecord(r, "a", agentID: "0ld00000")
            case "match": setRecord(r, "a", agentID: id)
            case "conflict": setRecord(r, "a", agentID: "bbbb2222")
            default: break
            }
            session.isStarted = true
            XCTAssertTrue(session.isAttached)
            XCTAssertNil(r.store.stopAndCloseTarget(for: "a"), state)
            XCTAssertFalse(r.store.offersStopAndClose("a"), state)
            XCTAssertTrue(LaneMenuPlan.commands(r.store.menuState(for: session)).contains(.stop), "\(state): Stop Agent… stays")
            session.isStarted = false
        }
        // Not attached, with a matching record: offered.
        let r = rig()
        addLane(r, "a")
        setRecord(r, "a", agentID: id)
        XCTAssertNotNil(r.store.stopAndCloseTarget(for: "a"))
    }

    func testARowAttachedAgainWhileTheStopRunsStaysOpen() async throws {
        let r = rig()
        addLane(r, "a")
        r.box.outcomes[id] = confirmed()
        let (gate, release) = AsyncStream<Void>.makeStream()
        r.box.gate = gate
        let session = try XCTUnwrap(r.store.sessions["a"])
        let task = try XCTUnwrap(r.store.confirmStopAndClose(try pending(r, "a")))
        for _ in 0..<5 { await Task.yield() }
        session.isStarted = true
        release.yield()
        await task.value
        session.isStarted = false
        noCloseRecord(r, "a")
        XCTAssertEqual(r.box.reports.count, 1)
        XCTAssertTrue(r.box.reports.first?.1.contains("changed") == true, r.box.reports.first?.1 ?? "no report")
        XCTAssertFalse(r.box.reports.first?.1.contains("app kept") == true)
        XCTAssertNotNil(r.store.stopHolds["a"], "a changed row stays held")
    }

    func testAConflictAtAnyStageStopsTheAttemptBeforeOrKeepsTheRowAfter() async throws {
        enum Stage: CaseIterable { case beforeMenu, whileDialogOpen, justBeforeStop, whileRunning }
        for stage in Stage.allCases {
            let r = rig()
            addLane(r, "a")
            r.box.outcomes[id] = confirmed()
            if stage == .beforeMenu {
                conflict(.merge, r, "a")
                XCTAssertFalse(r.store.offersStopAndClose("a"))
                r.store.askStopAndClose("a")
                XCTAssertNil(r.store.menus.pendingStopAndClose)
                continue
            }
            let p = try pending(r, "a")
            if stage == .whileDialogOpen {
                conflict(.ledger, r, "a")
                XCTAssertNil(r.store.confirmStopAndClose(p))
                XCTAssertTrue(r.box.runs.isEmpty)
                noCloseRecord(r, "a")
                continue
            }
            let (gate, release) = AsyncStream<Void>.makeStream()
            r.box.gate = gate
            let task = try XCTUnwrap(r.store.confirmStopAndClose(p))
            if stage == .justBeforeStop {
                conflict(.record, r, "a")
                release.yield()
                await task.value
                XCTAssertTrue(r.box.runs.isEmpty, "a conflict just before the stop sends nothing")
            } else {
                for _ in 0..<5 { await Task.yield() }
                conflict(.ledger, r, "a")
                release.yield()
                await task.value
                XCTAssertEqual(r.box.runs.count, 1)
            }
            noCloseRecord(r, "a")
            XCTAssertEqual(shellCalls, 0)
        }
    }

    // MARK: Fix 2: an old record is not proof again

    func testARecordForAIsGoneOnceTheRowChangedToBEvenIfItComesBackToA() {
        let r = rig()
        addLane(r, "a", short: "aaaa1111")
        let i = r.store.lanes.firstIndex { $0.id == "a" }!
        r.store.lanes[i].agentSessionID = "bbbb2222"
        XCTAssertNil(r.store.stopAndCloseTarget(for: "a"))
        r.store.lanes[i].agentSessionID = "aaaa1111"
        XCTAssertNil(r.store.stopAndCloseTarget(for: "a"), "a name match back to A is not the record it replaced")
        XCTAssertNil(r.store.exactSessions["a"])
    }

    func testClearingHostBackendOrIdDeletesTheRecordAndSettingItBackDoesNotRestoreIt() {
        for change in 0..<3 {
            let r = rig(extra: [CommandLaneBackend.shell])
            addLane(r, "a")
            let i = r.store.lanes.firstIndex { $0.id == "a" }!
            let original = r.store.lanes[i]
            switch change {
            case 0: r.store.lanes[i].agentSessionID = nil
            case 1: r.store.lanes[i].host = "other-mac"
            default: r.store.lanes[i].backendID = "shell"
            }
            r.store.lanes[i] = original
            XCTAssertNil(r.store.exactSessions["a"], "change \(change)")
            XCTAssertNil(r.store.stopAndCloseTarget(for: "a"), "change \(change)")
        }
    }

    func testARowRemovedAndAddedAgainBySyncWithTheSameIdIsNotProved() {
        let r = rig()
        addLane(r, "a")
        let original = lane(r, "a")
        r.store.lanes.removeAll { $0.id == "a" }
        XCTAssertNil(r.store.exactSessions["a"])
        r.store.add(original, open: false, origin: .system)
        XCTAssertNil(r.store.stopAndCloseTarget(for: "a"), "a reused lane id inherits nothing")
    }

    func testAMergeChangesTheIdAndDeletesTheRecord() throws {
        let r = rig(finds: true)
        addLane(r, "a")
        let found = DetachedSessions.Found(backendID: "bg", session: DiscoveredSession(kind: ClaudeBackgroundLaneBackend.kind, name: "away", directory: dir.path,
                                                                                         sessionID: "eeee5555-0000-4000-8000-000000000005", agentID: "eeee5555"))
        r.store.received(found: [found])
        let foundID = try XCTUnwrap(r.store.lanes.first { r.store.isDetached($0.id) }?.id)
        guard r.store.mergeTargets[foundID]?.contains("a") == true else { throw XCTSkip("not a merge target here") }
        r.store.merge(foundID, into: "a")
        XCTAssertNil(r.store.exactSessions["a"])
        XCTAssertNil(r.store.stopAndCloseTarget(for: "a"))
    }

    // MARK: Fix 3 is in StopAndCloseScriptTests

    // MARK: Fix 4: the app keeps the row after a confirmed stop

    private func keepsRow(_ r: Rig, _ decision: AgentLaneStore.CloseDecision, _ during: (@MainActor (AgentLane) -> Void)? = nil) -> Closes {
        let calls = Closes()
        r.store.willCloseLane = { lane, _ in
            calls.list.append("will:" + lane.id + ":close-record=\(r.sync.pendingClosed[lane.id] != nil)")
            during?(lane)
            return decision
        }
        return calls
    }

    func testKeepRowAfterAConfirmedStopKeepsTheRowItsHoldAndEverythingElse() async throws {
        let r = rig(finds: true)
        addLane(r, "a")
        let session = DiscoveredSession(kind: ClaudeBackgroundLaneBackend.kind, name: "Row a", directory: dir.path,
                                        sessionID: "7c4cc4bb-0000-4000-8000-000000000001", agentID: id)
        r.store.received(found: [DetachedSessions.Found(backendID: "bg", session: session)])
        let discoveredBefore = r.store.discovered.count
        let will = keepsRow(r, .keepRow)
        r.box.outcomes[id] = confirmed()
        try await runAttempt(r, "a")
        XCTAssertEqual(will.list, ["will:a:close-record=false"], "asked once, with no close record yet")
        XCTAssertTrue(r.store.lanes.contains { $0.id == "a" })
        XCTAssertNil(r.sync.pendingClosed["a"])
        XCTAssertTrue(r.store.hiddenSessions.isEmpty)
        XCTAssertTrue(r.store.stopClosedTombstones.isEmpty)
        XCTAssertEqual(r.store.discovered.count, discoveredBefore)
        XCTAssertNotNil(r.store.exactSessions["a"])
        XCTAssertEqual(r.box.reports.count, 1)
        XCTAssertTrue(r.box.reports.first?.1.contains("kept the row") == true, r.box.reports.first?.1 ?? "no report")
        // Still held, for the row and for a replacement session.
        XCTAssertTrue(try XCTUnwrap(r.store.sessions["a"]).startBlocked)
        r.store.open("a", origin: .system)
        r.store.openSelected(origin: .system)
        XCTAssertFalse(r.store.startAttach(laneID: "a", line: "true", size: nil, operation: OpenLaneOperation(id: 3)))
        XCTAssertEqual(shellCalls, 0)
    }

    func testWillCloseLaneAllowingRemovalClosesAfterItAnsweredAndOnlyOnce() async throws {
        let r = rig()
        addLane(r, "a")
        let will = keepsRow(r, .remove)
        r.box.outcomes[id] = confirmed()
        try await runAttempt(r, "a")
        XCTAssertEqual(will.list, ["will:a:close-record=false"])
        XCTAssertFalse(r.store.lanes.contains { $0.id == "a" })
        XCTAssertNotNil(r.sync.pendingClosed["a"])
        XCTAssertTrue(r.store.hiddenSessions.isEmpty)
        XCTAssertNil(r.store.stopAndCloseHeld.first, "removed, so nothing is held")
        XCTAssertTrue(r.store.stopHolds.isEmpty)
    }

    func testARowTheCallbackChangedOrRemovedIsNotClosedAgain() async throws {
        for change in 0..<4 {
            let r = rig()
            addLane(r, "a")
            _ = keepsRow(r, .remove) { _ in
                let i = r.store.lanes.firstIndex { $0.id == "a" }
                switch change {
                case 0: r.store.lanes[i!].title = "Renamed by the app"
                case 1: r.store.lanes[i!].agentSessionID = "bbbb2222"
                case 2: r.store.lanes.removeAll { $0.id == "a" }
                default: r.store.ledgerSessions["a"] = .init(host: nil, agentID: "bbbb2222")
                }
            }
            r.box.outcomes[id] = confirmed()
            try await runAttempt(r, "a")
            XCTAssertNil(r.sync.pendingClosed["a"], "change \(change): no close record")
            XCTAssertTrue(r.store.hiddenSessions.isEmpty, "change \(change)")
            XCTAssertTrue(r.store.stopClosedTombstones.isEmpty, "change \(change)")
            XCTAssertEqual(shellCalls, 0)
            let text = r.box.reports.first?.1 ?? ""
            if change == 2 {
                XCTAssertTrue(text.contains("removed by something else"), text)
            } else {
                XCTAssertTrue(text.contains("changed while it was being closed"), "change \(change): \(text)")
            }
            XCTAssertFalse(text.contains("app kept"), "change \(change): \(text)")
        }
    }

    // MARK: Fix 5: the hold survives a restart

    func testTheHoldIsSavedBeforeTheStopAndAFailedSaveSendsNoStopAndDoesNotEndTheTerminal() async throws {
        let r = rig()
        addLane(r, "a")
        r.box.outcomes[id] = confirmed()
        var calls = 0
        // The first save fails; the put-back of the earlier (empty) state works.
        r.store.holdWriter = { _, _, _, _ in calls += 1; return calls > 1 }
        let session = try XCTUnwrap(r.store.sessions["a"])
        session.isStarted = false
        try await runAttempt(r, "a")
        XCTAssertTrue(r.box.runs.isEmpty, "no stop without a saved hold")
        XCTAssertEqual(r.box.reports.count, 1)
        noCloseRecord(r, "a")
        XCTAssertFalse(session.startBlocked, "nothing was sent and the earlier state was put back, so nothing stays held")
        XCTAssertTrue(r.store.stopHolds.isEmpty)
        XCTAssertTrue(r.store.stopAndCloseAttempts.isEmpty)
    }

    func testAFailedSaveWhoseEarlierStateCannotBePutBackKeepsTheRowBlocked() async throws {
        let r = rig()
        addLane(r, "a")
        r.store.holdWriter = { _, _, _, _ in false }
        try await runAttempt(r, "a")
        XCTAssertTrue(r.box.runs.isEmpty)
        XCTAssertTrue(try XCTUnwrap(r.store.sessions["a"]).startBlocked, "the earlier value could not be checked, so it stays blocked")
        XCTAssertTrue(r.box.reports.first?.1.contains("stays blocked") == true, r.box.reports.first?.1 ?? "no report")
    }

    func testANewAttemptNeverRemovesAnOlderHold() async throws {
        let r = rig()
        addLane(r, "a")
        r.box.outcomes[id] = outcome(.unknown, "no answer")
        try await runAttempt(r, "a")
        let old = try XCTUnwrap(r.store.stopHolds["a"])
        let session = try XCTUnwrap(r.store.sessions["a"])
        XCTAssertTrue(session.startBlocked)
        // Each result that proves no stop was sent, a changed row, a failed save and a failed put-back.
        for result in [AgentSessionStop.Result.notListedBefore, .ambiguous] {
            r.box.outcomes[id] = outcome(result)
            try await runAttempt(r, "a")
            XCTAssertEqual(r.store.stopHolds["a"], old, "\(result)")
            XCTAssertTrue(session.startBlocked, "\(result)")
        }
        r.store.holdWriter = { _, _, _, _ in false }
        try await runAttempt(r, "a")
        XCTAssertEqual(r.store.stopHolds["a"], old)
        XCTAssertTrue(session.startBlocked, "a failed save leaves the older hold")
        r.store.holdWriter = AgentLaneStore.saveHolds
        // Removed between confirming and the stop.
        let task = try XCTUnwrap(r.store.confirmStopAndClose(try pending(r, "a")))
        r.store.lanes.removeAll { $0.id == "a" }
        await task.value
        XCTAssertEqual(r.store.stopHolds["a"], old)
        XCTAssertTrue(r.store.stopAndCloseAttempts.isEmpty, "no old attempt left behind")
        // A new store made from the same preferences still blocks the row.
        let later = rig(suite: suites[0])
        addLane(later, "a", exact: false)
        XCTAssertTrue(try XCTUnwrap(later.store.sessions["a"]).startBlocked)
        later.store.open("a", origin: .system)
        XCTAssertEqual(shellCalls, 0)
    }

    func testAFreshRowsOwnHoldGoesWhenNoStopWasSent() async throws {
        for result in [AgentSessionStop.Result.notListedBefore, .ambiguous] {
            let r = rig()
            addLane(r, "a")
            r.box.outcomes[id] = outcome(result)
            try await runAttempt(r, "a")
            XCTAssertFalse(try XCTUnwrap(r.store.sessions["a"]).startBlocked, "\(result)")
            XCTAssertTrue(r.store.stopHolds.isEmpty, "\(result)")
            let later = rig(suite: suites.last!)
            addLane(later, "a", exact: false)
            XCTAssertFalse(try XCTUnwrap(later.store.sessions["a"]).startBlocked, "\(result)")
        }
    }

    func testARowReplacedBetweenConfirmingAndTheStopSendsNothingAndKeepsEarlierState() async throws {
        let r = rig()
        addLane(r, "a")
        let original = lane(r, "a")
        let task = try XCTUnwrap(r.store.confirmStopAndClose(try pending(r, "a")))
        r.store.lanes.removeAll { $0.id == "a" }
        r.store.add(original, open: false, origin: .system)
        await task.value
        XCTAssertTrue(r.box.runs.isEmpty, "the new row has no proof")
        XCTAssertTrue(r.store.stopAndCloseAttempts.isEmpty)
        XCTAssertFalse(try XCTUnwrap(r.store.sessions["a"]).startBlocked, "it was not held before")
    }

    func testTheDefaultSaveReadsTheNamedDomainBackAndNothingElse() {
        let suite = "agentsmate-stop-close-writer-\(UUID().uuidString)"
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        XCTAssertTrue(AgentLaneStore.saveHolds(["a": "x"], defaults: defaults, key: "holds", domain: suite))
        XCTAssertFalse(AgentLaneStore.saveHolds(["a": "x"], defaults: defaults, key: "holds", domain: "unrelated-\(UUID().uuidString)"),
                       "a read of another domain does not give the value back")
        XCTAssertFalse(AgentLaneStore.saveHolds(["a": "x"], defaults: defaults, key: "holds", domain: nil))
        XCTAssertTrue(AgentLaneStore.saveHolds([:], defaults: defaults, key: "holds", domain: suite))
    }

    func testAHoldThatCannotBeRemovedStaysBlockedNowAndAfterARestart() async throws {
        let r = rig()
        addLane(r, "a")
        r.box.outcomes[id] = outcome(.unknown, "no answer")
        try await runAttempt(r, "a")
        let session = try XCTUnwrap(r.store.sessions["a"])
        r.store.holdWriter = { _, _, _, _ in false }
        r.store.perform(.open, on: session, openWindow: nil)
        XCTAssertTrue(session.startBlocked)
        XCTAssertFalse(session.isStarted)
        XCTAssertNotNil(r.store.stopHolds["a"])
        XCTAssertTrue(session.renameNotice?.contains("stays blocked") == true, session.renameNotice ?? "silent")
        let later = rig(suite: suites[0])
        addLane(later, "a", exact: false)
        XCTAssertTrue(try XCTUnwrap(later.store.sessions["a"]).startBlocked)
        XCTAssertEqual(shellCalls, 0)
    }

    func testARowRemovedAndAddedAgainDuringAnyResultStaysHeldAndIsNotClosed() async throws {
        for result in [confirmed(), outcome(.unknown, "no answer")] {
            let startsBefore = shellCalls
            let r = rig()
            addLane(r, "a")
            let original = lane(r, "a")
            r.box.outcomes[id] = result
            let (gate, release) = AsyncStream<Void>.makeStream()
            r.box.gate = gate
            let task = try XCTUnwrap(r.store.confirmStopAndClose(try pending(r, "a")))
            for _ in 0..<5 { await Task.yield() }
            r.store.lanes.removeAll { $0.id == "a" }
            r.store.add(original, open: false, origin: .system)
            release.yield()
            await task.value
            XCTAssertTrue(r.store.lanes.contains { $0.id == "a" }, "the new row is not closed by the old attempt")
            XCTAssertNil(r.sync.pendingClosed["a"])
            XCTAssertNotNil(r.store.stopHolds["a"])
            let session = try XCTUnwrap(r.store.sessions["a"])
            XCTAssertTrue(session.startBlocked)
            r.store.open("a", origin: .system)
            r.store.attachInBackground("a")
            XCTAssertEqual(shellCalls, startsBefore)
            // Open from the row's menu is how it is lifted.
            r.store.perform(.open, on: session, openWindow: nil)
            XCTAssertFalse(session.startBlocked)
        }
    }

    // MARK: Fix 2: sources that load later

    private func withBindings(_ state: Int) -> Rig {
        let r = rig()
        addLane(r, "a")
        var hostSessions = HostSessionsConfiguration(bindingsCommand: "/usr/bin/false", ssh: "/usr/bin/false")
        hostSessions.claude = root.appendingPathComponent("no-claude").path
        r.store.configuration.hostSessions = hostSessions
        switch state {
        case 1: r.store.bindingsFailing = [""]; r.store.knownBindings[""] = [:]
        case 2: r.store.knownBindings[""] = [:]
        case 3: r.store.knownBindings[""] = [hostSessions.bindingKey(lane(r, "a")): id]
        case 4: r.store.knownBindings[""] = [hostSessions.bindingKey(lane(r, "a")): "bbbb2222"]
        default: break
        }
        return r
    }

    func testBindingsThatAreNotLoadedOrFailedAreNotAgreement() {
        XCTAssertNil(withBindings(0).store.stopAndCloseTarget(for: "a"), "never read")
        XCTAssertNil(withBindings(1).store.stopAndCloseTarget(for: "a"), "the latest read failed")
        XCTAssertNotNil(withBindings(2).store.stopAndCloseTarget(for: "a"), "read, and no binding for the row")
        XCTAssertNotNil(withBindings(3).store.stopAndCloseTarget(for: "a"), "read, and it names the same session")
        XCTAssertNil(withBindings(4).store.stopAndCloseTarget(for: "a"), "read, and it names another session")
        let notUsed = rig()
        addLane(notUsed, "a")
        XCTAssertNotNil(notUsed.store.stopAndCloseTarget(for: "a"), "an app with no bindings is not blocked by them")
    }

    func testALedgerThatHasNotBeenReadOrIsEmptyIsNotAgreement() {
        func ledgerRig(sweepDone: Bool, jobs: Bool, configured: Bool = true) -> Rig {
            let r = rig()
            addLane(r, "a")
            if configured {
                r.store.configuration.sessionLedger = SessionLedgerSource(folderPatterns: [root.appendingPathComponent("made-up-ledger").path], jobsFolder: nil)
            }
            r.store.firstSweepFinished = sweepDone
            if jobs { r.store.ledger.jobs["zzzz9999"] = SessionLedger.Job(short: "zzzz9999") }
            return r
        }
        XCTAssertNil(ledgerRig(sweepDone: false, jobs: false).store.stopAndCloseTarget(for: "a"), "not read yet")
        XCTAssertNil(ledgerRig(sweepDone: true, jobs: false).store.stopAndCloseTarget(for: "a"), "an empty read cannot be told from a failed one")
        XCTAssertNotNil(ledgerRig(sweepDone: true, jobs: true).store.stopAndCloseTarget(for: "a"), "read, with jobs, and none of them this row's")
        XCTAssertNotNil(ledgerRig(sweepDone: false, jobs: false, configured: false).store.stopAndCloseTarget(for: "a"), "an app with no ledger is not blocked")
    }

    func testARowOnAnotherMacNeedsThatMacsListingAndItsLedgerWhenOneIsUsed() {
        let r = rig()
        addLane(r, "a", host: "other-mac")
        XCTAssertNil(r.store.stopAndCloseTarget(for: "a"))
        r.store.unknownHosts = ["other-mac"]
        r.store.hostListings["other-mac"] = HostSessionListing()
        XCTAssertNil(r.store.stopAndCloseTarget(for: "a"), "that Mac did not answer")
        r.store.unknownHosts = []
        XCTAssertNotNil(r.store.stopAndCloseTarget(for: "a"))
        r.store.configuration.sessionLedger = SessionLedgerSource(folderPatterns: [root.appendingPathComponent("made-up-ledger").path], jobsFolder: nil)
        r.store.firstSweepFinished = true
        XCTAssertNil(r.store.stopAndCloseTarget(for: "a"), "no ledger from that Mac")
        r.store.hostLedgers["other-mac"] = SessionLedger()
        XCTAssertNil(r.store.stopAndCloseTarget(for: "a"), "an empty ledger from that Mac")
        var ledger = SessionLedger()
        ledger.jobs["zzzz9999"] = SessionLedger.Job(short: "zzzz9999")
        r.store.hostLedgers["other-mac"] = ledger
        XCTAssertNotNil(r.store.stopAndCloseTarget(for: "a"))
    }

    func testAStoreMadeFromTheSamePreferencesDuringOrAfterTheStopStartsNothing() async throws {
        let r = rig()
        addLane(r, "a")
        r.box.outcomes[id] = outcome(.unknown, "no answer")
        let (gate, release) = AsyncStream<Void>.makeStream()
        r.box.gate = gate
        let task = try XCTUnwrap(r.store.confirmStopAndClose(try pending(r, "a")))
        for _ in 0..<5 { await Task.yield() }
        let suite = suites[0]
        // The app quit during the stop: a new store reads what was saved.
        let during = rig(suite: suite)
        addLane(during, "a", exact: false)
        XCTAssertTrue(try XCTUnwrap(during.store.sessions["a"]).startBlocked)
        during.store.open("a", origin: .system)
        during.store.attachInBackground("a")
        XCTAssertEqual(shellCalls, 0)
        release.yield()
        await task.value
        // And after an unclear result.
        let after = rig(suite: suite)
        addLane(after, "a", exact: false)
        XCTAssertTrue(try XCTUnwrap(after.store.sessions["a"]).startBlocked)
        after.store.open("a", origin: .system)
        after.store.openSelected(origin: .system)
        XCTAssertEqual(shellCalls, 0)
    }

    func testAConfirmedRemovalClearsTheSavedHold() async throws {
        let r = rig()
        addLane(r, "a")
        r.box.outcomes[id] = confirmed()
        try await runAttempt(r, "a")
        let later = rig(suite: suites[0])
        addLane(later, "a", exact: false)
        XCTAssertFalse(try XCTUnwrap(later.store.sessions["a"]).startBlocked)
    }

    func testNothingAutomaticClearsTheHoldButAnExplicitOpenCommandDoes() async throws {
        let r = rig()
        addLane(r, "a")
        r.box.outcomes[id] = outcome(.unknown, "no answer")
        try await runAttempt(r, "a")
        let session = try XCTUnwrap(r.store.sessions["a"])
        // Clicking away and back, a changed name, shared sync and automatic opens.
        r.store.open("a", origin: .person)
        r.store.rename("a", to: "Another name")
        r.store.sync(lanes: [])
        r.store.open("a", origin: .system)
        XCTAssertTrue(session.startBlocked)
        XCTAssertEqual(shellCalls, 0)
        XCTAssertFalse(session.isStarted)
        // The deliberate commands.
        r.store.perform(.open, on: session, openWindow: nil)
        XCTAssertFalse(session.startBlocked)
        XCTAssertTrue(r.store.stopHolds.isEmpty)
        XCTAssertTrue(session.isStarted)
    }

    func testSwitchingAgentAndBringSessionHereRefuseWhileHeldAndStartNothing() async throws {
        let r = rig()
        addLane(r, "a")
        r.box.outcomes[id] = outcome(.unknown, "no answer")
        try await runAttempt(r, "a")
        let session = try XCTUnwrap(r.store.sessions["a"])
        for command in [LaneMenuCommand.switchToClaude, .switchToCodex, .bringSessionHere] {
            session.showRenameNotice(nil)
            r.store.perform(command, on: session, openWindow: nil)
            XCTAssertTrue(session.renameNotice?.contains("held") == true, "\(command) refuses out loud: \(session.renameNotice ?? "silent")")
        }
        XCTAssertTrue(session.startBlocked)
        XCTAssertFalse(r.store.stopHolds.isEmpty)
        XCTAssertEqual(shellCalls, 0)
    }

    // MARK: The shared list and a late old copy

    func testALateOldListShowsTheSessionOnlyUntilAFreshOneAndNothingOpensIt() async throws {
        let r = rig(finds: true)
        let cache = r.backend.agentsListCache
        let old = #"[{"id":"7c4cc4bb","name":"x","cwd":"\#(dir.path)","kind":"background","state":"working"}]"#
        try Data(old.utf8).write(to: cache)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: cache.path)
        addLane(r, "a")
        r.box.outcomes[id] = confirmed()
        try await runAttempt(r, "a")
        XCTAssertEqual(try Data(contentsOf: cache), Data(old.utf8), "the shared file is not edited after the stop")
        let session = DiscoveredSession(kind: ClaudeBackgroundLaneBackend.kind, name: "Row a", directory: dir.path,
                                        sessionID: "7c4cc4bb-0000-4000-8000-000000000001", agentID: id)
        let found = DetachedSessions.Found(backendID: "bg", session: session)
        // A sweep that began after the stop, but read the old copy of the list.
        r.store.received(found: [found], sweptAt: Date().addingTimeInterval(60))
        XCTAssertTrue(r.store.lanes.filter { r.store.isDetached($0.id) }.isEmpty, "the copy is older than the stop")
        // The list is written again, later: a job that really restarted is found.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(30)], ofItemAtPath: cache.path)
        r.store.received(found: [found], sweptAt: Date().addingTimeInterval(60))
        let foundRows = r.store.lanes.filter { r.store.isDetached($0.id) }
        XCTAssertEqual(foundRows.count, 1)
        XCTAssertFalse(try XCTUnwrap(r.store.sessions[foundRows[0].id]).isStarted, "finding it opens nothing")
        XCTAssertEqual(shellCalls, 0)
        // And a fresh list without the id shows nothing.
        r.store.received(found: [], sweptAt: Date().addingTimeInterval(90))
        XCTAssertTrue(r.store.lanes.filter { r.store.isDetached($0.id) }.isEmpty)
    }

    // MARK: Plain Stop and ordinary Close do not change

    private struct SpyStopBackend: LaneBackend {
        var id = "spy"
        var displayName = "Spy"
        var keepsRunningWhenDetached = true
        var canStop: Bool { true }
        let calls: Closes
        func stop(_ lane: AgentLane) { calls.list.append("stop:" + lane.id) }
        func launch(for lane: AgentLane, shell: String) -> TerminalLaunch {
            TerminalLaunch(executable: "/usr/bin/true", arguments: [], directory: lane.path)
        }
        func statusMatch(for lane: AgentLane) -> LaneStatusMatch { .none }
    }

    func testPlainStopStillStopsOnceWritesNoCloseRecordAndHidesNothing() {
        let calls = Closes()
        let r = rig(extra: [SpyStopBackend(calls: calls)])
        var lane = AgentLane(id: "s", title: "S", directory: dir, backendID: "spy", isClosable: true)
        lane.agentSessionID = "ssss0001"
        r.store.add(lane, open: false, origin: .system)
        r.store.stop("s")
        XCTAssertEqual(calls.list, ["stop:s"])
        XCTAssertTrue(r.store.lanes.contains { $0.id == "s" })
        XCTAssertNil(r.sync.pendingClosed["s"])
        XCTAssertTrue(r.store.hiddenSessions.isEmpty)
        XCTAssertTrue(r.store.stopAndCloseAttempts.isEmpty)
        XCTAssertTrue(r.store.stopHolds.isEmpty)
    }
}
