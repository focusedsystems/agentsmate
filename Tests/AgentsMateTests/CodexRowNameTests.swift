import XCTest
import AgentsMateStatus
@testable import AgentsMate

private let own = "11111111-1111-4111-8111-111111111111"
private let nested = "22222222-2222-4222-8222-222222222222"
private let other = "33333333-3333-4333-8333-333333333333"

/// A pane of `session` with a shell, and an interactive Codex below it holding `thread`.
private func pane(_ thread: String, session: String, pid: Int32 = 100) -> CodexHostSnapshot {
    var snap = CodexHostSnapshot()
    snap.panes = [CodexTmuxPane(session: session, pid: pid, command: "codex")]
    snap.processes[pid] = CodexHostProcess(pid: pid, parent: 1, tty: "ttys001", started: "s", command: "-zsh")
    snap.processes[pid + 1] = CodexHostProcess(pid: pid + 1, parent: pid, tty: "ttys001", started: "s", command: "/bin/codex")
    snap.holders[thread] = [pid + 1]
    return snap
}

/// A Codex row in the sidebar and its Codex chat carry one name, both ways, whatever kind of row it is: one found by
/// its session, a variant named by its backend, a row an app's registry lists, and one shown from another Mac.
@MainActor
final class CodexRowNameTests: XCTestCase {
    private let box = RulesBox()
    private var home: URL!
    private var statusDir: LaneStatusDirectory!
    private let sent = SentNames()

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("codex-row-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        statusDir = LaneStatusDirectory(url: home.appendingPathComponent("lanes", isDirectory: true))
    }

    override func tearDown() { try? FileManager.default.removeItem(at: home) }

    private var index: URL { home.appendingPathComponent("session_index.jsonl") }

    private func writeIndex(_ names: [(String, String)]) throws {
        let text = names.map { #"{"id":"\#($0.0)","thread_name":"\#($0.1)","updated_at":"x"}"# }.joined(separator: "\n") + "\n"
        try text.write(to: index, atomically: true, encoding: .utf8)
    }

    /// One Codex row. `sessionName` nil leaves the tmux name to the backend (the folder, and the variant if any).
    private func store(id: String = "a", folder: String = "/w/pulse", sessionName: String? = nil, variant: String? = nil,
                       host: String? = nil, records: [LaneStatus] = [], recordRenames: Bool = true) throws -> AgentLaneStore {
        for record in records { try statusDir.write(record) }
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "codexrow.\(UUID().uuidString)."
        let backend = CommandLaneBackend.tmuxLane(
            id: "codex", displayName: "Codex", command: "codex-remote", statusAgent: "codex",
            tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-"), tmux: "tmux"))
        let store = AgentLaneStore(configuration: config, backends: [backend], statusFeed: LaneStatusFeed(directory: statusDir),
                                   defaults: UserDefaults(suiteName: "agentsmate-codexrow-\(UUID().uuidString)")!)
        store.bringSession.startsTerminals = false
        store.codexPaneTmux = FakeCodexPane().runner
        store.codexPanePause = { _ in }
        store.transcripts.environment = ["CODEX_HOME": home.path]
        let box = self.box
        store.codexHolderReader = { box.ask($0) }
        if recordRenames {
            let sent = self.sent
            let home = self.home!
            store.codexThreadRenamer = { thread, name in
                sent.add(thread, name)
                return CodexThreadRename.rename(thread: thread, to: name, environment: ["CODEX_HOME": home.path])
            }
        }
        var lane = AgentLane(id: id, title: (folder as NSString).lastPathComponent, directory: URL(fileURLWithPath: folder),
                             backendID: "codex", isClosable: true)
        lane.sessionName = sessionName
        lane.variant = variant
        lane.host = host
        store.add(lane, focus: false, open: false, origin: .system)
        store.statusFeed?.reload()
        return store
    }

    private func pump(_ store: AgentLaneStore, times: Int = 4) async {
        for _ in 0..<times {
            store.statusFeed?.reload()
            store.refreshTranscripts()
            try? await Task.sleep(nanoseconds: 150_000_000)
            await store.finishBackgroundWork()
        }
    }

    /// Pumps until `done` holds, a title needing two reads. Each pump waits for its work, so the bound is a count.
    private func pump(_ store: AgentLaneStore, until done: () -> Bool) async {
        for _ in 0..<33 where !done() { await pump(store, times: 1) }
    }

    private func codexRecord(lane: String, thread: String, message: String = "done") -> LaneStatus {
        LaneStatus(agent: "codex", state: .done, lane: lane, directory: "/w/pulse", sessionID: thread,
                   message: message, event: "agent-turn-complete")
    }

    // MARK: Finding the row's own chat

    func testAVariantRowFindsItsRecordByLaneIdAndTakesItsChatsNameOverAnOldCopyName() async throws {
        let id = "278B5A8D-0000-4000-8000-00000000A001"
        try writeIndex([(own, "Pulse Freshness")])
        box.snapshot = pane(own, session: "cx-pulse-719252032")
        let store = try store(id: id, variant: "719252032",
                              records: [codexRecord(lane: LaneStatus.appLaneKey(id), thread: own)])
        // A copy made before app-made names were recorded: only its form says so.
        store.setName(id, to: "Status Page 2")
        await pump(store, until: { store.sessions[id]?.customTitle == "Pulse Freshness" })
        XCTAssertEqual(store.sessions[id]?.record?.sessionID, own, "its record is found under the app's lane id")
        XCTAssertEqual(store.codexBindings[id]?.thread, own, "a row named by its backend is matched to its pane's chat")
        XCTAssertEqual(store.sessions[id]?.customTitle, "Pulse Freshness")
    }

    func testARegistryRowIsMatchedByItsIdAsWritten() async throws {
        let id = "demoapp:Work/Repo"
        try writeIndex([(own, "Repo Chat")])
        box.snapshot = pane(own, session: "cx-repo")
        let store = try store(id: id, folder: "/w/repo", sessionName: "cx-repo",
                              records: [codexRecord(lane: LaneStatus.appLaneKey(id), thread: own)])
        await pump(store, until: { store.sessions[id]?.customTitle == "Repo Chat" })
        XCTAssertEqual(store.sessions[id]?.record?.sessionID, own)
        XCTAssertEqual(store.sessions[id]?.customTitle, "Repo Chat")
    }

    func testANestedRunsRecordNeitherNamesTheRowNorIsRenamedNorColoursIt() async throws {
        try writeIndex([(own, "The Lane's Chat"), (nested, "A Summary Run")])
        box.snapshot = pane(own, session: "cx-pulse")
        let store = try store(records: [codexRecord(lane: LaneStatus.appLaneKey("a"), thread: nested, message: #"{"summary":"x"}"#)])
        await pump(store, until: { store.sessions["a"]?.customTitle == "The Lane's Chat" && store.sessions["a"]?.record == nil })
        XCTAssertEqual(store.sessions["a"]?.customTitle, "The Lane's Chat")
        XCTAssertNil(store.sessions["a"]?.record, "a record about another thread than the pane's says nothing about the row")
        store.rename("a", to: "Typed Name")
        await pump(store, times: 3)
        XCTAssertEqual(sent.all.map(\.thread), [own], "the name goes to the pane's chat, never the nested run's")
        let names = SessionTitle.codexNames(in: index)
        XCTAssertEqual(names[own], "Typed Name")
        XCTAssertEqual(names[nested], "A Summary Run")
    }

    func testTwoRowsNeverTakeOneThread() async throws {
        try writeIndex([(own, "Shared")])
        var snap = pane(own, session: "cx-pulse")
        snap.panes.append(CodexTmuxPane(session: "cx-pulse-2", pid: 100, command: "codex"))
        box.snapshot = snap
        let store = try store()
        var second = AgentLane(id: "b", title: "pulse", directory: URL(fileURLWithPath: "/w/pulse"), backendID: "codex", isClosable: true)
        second.variant = "2"
        store.add(second, focus: false, open: false, origin: .system)
        await pump(store)
        XCTAssertNil(store.codexBindings["a"])
        XCTAssertNil(store.codexBindings["b"])
    }

    func testARecordNamingAnotherThreadBringsTheNextLookForward() async throws {
        try writeIndex([(own, "First"), (other, "After New")])
        box.snapshot = pane(own, session: "cx-pulse")
        let store = try store()
        let t0 = Date()
        store.startCodexThreadBinding(now: t0)
        try? await Task.sleep(nanoseconds: 200_000_000)
        await store.finishBackgroundWork()
        XCTAssertEqual(store.codexBindings["a"]?.thread, own)
        box.snapshot = pane(other, session: "cx-pulse")
        store.startCodexThreadBinding(now: t0.addingTimeInterval(10))
        try? await Task.sleep(nanoseconds: 100_000_000)
        await store.finishBackgroundWork()
        XCTAssertEqual(box.programs.count, 1, "matched rows wait two minutes")
        // The pane's Codex started a new chat (/new) and finished a turn in it.
        store.codexRecordThreads["a"] = (other, t0.addingTimeInterval(11))
        store.startCodexThreadBinding(now: t0.addingTimeInterval(12))
        try? await Task.sleep(nanoseconds: 200_000_000)
        await store.finishBackgroundWork()
        XCTAssertEqual(box.programs.count, 2, "a record about another thread is looked at within seconds")
        XCTAssertEqual(store.codexBindings["a"]?.thread, other)
    }

    // MARK: Names the app made, and names a person gave

    func testANameTheAppMadeGivesWayToTheChatsTitle() async throws {
        try writeIndex([(own, "Chat Title")])
        box.snapshot = pane(own, session: "cx-pulse")
        let store = try store()
        store.setAppMadeName("a", to: "Pulse Work 2")
        await pump(store, until: { store.sessions["a"]?.customTitle == "Chat Title" })
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Chat Title")
        XCTAssertNil(store.appMadeNames["a"], "the mark goes with the name")
        XCTAssertEqual(sent.all.count, 0, "an app-made name is never sent")
    }

    func testANameAPersonTypedStaysAndIsSentToTheChat() async throws {
        try writeIndex([(own, "Chat Title")])
        box.snapshot = pane(own, session: "cx-pulse")
        let store = try store()
        store.setAppMadeName("a", to: "Pulse Work 2")
        store.rename("a", to: "My Own Name")
        XCTAssertNil(store.appMadeNames["a"], "a rename by the person clears the mark")
        await pump(store, until: { SessionTitle.codexNames(in: self.index)[own] == "My Own Name" })
        XCTAssertEqual(store.sessions["a"]?.customTitle, "My Own Name")
        XCTAssertEqual(SessionTitle.codexNames(in: index)[own], "My Own Name")
    }

    func testANumberedNameAPersonSettledBeforeIsNotTakenForACopy() async throws {
        try writeIndex([(own, "Chat Title")])
        box.snapshot = pane(own, session: "cx-pulse")
        let store = try store()
        store.setName("a", to: "Sprint 2")
        // The chat's own title was settled with the row before: the person kept their name over it.
        store.sessions["a"]?.titleSync = LaneTitleSync(acknowledged: "Chat Title")
        XCTAssertFalse(store.isAppMadeName("a"))
        await pump(store)
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Sprint 2")
        XCTAssertTrue(AgentLaneStore.looksNumbered("Identity Workflows 3"))
        XCTAssertFalse(AgentLaneStore.looksNumbered("Release 1"))
        XCTAssertFalse(AgentLaneStore.looksNumbered("Version 02"))
    }

    func testANameFromAnotherMacIsNotAppMade() throws {
        let store = try store()
        store.setAppMadeName("a", to: "Pulse 2")
        XCTAssertTrue(store.isAppMadeName("a"))
        store.setName("a", to: "Pulse 2 Renamed", at: Date())
        XCTAssertFalse(store.isAppMadeName("a"))
    }

    // MARK: Pending names

    func testAWaitingNameTheChatAlreadyHasSettlesAndItsNoticeClears() async throws {
        try writeIndex([(own, "Jenkins Work")])
        box.snapshot = pane(own, session: "cx-pulse")
        let store = try store()
        store.setName("a", to: "Jenkins Work")
        let session = try XCTUnwrap(store.sessions["a"])
        session.titleSync = LaneTitleSync(pending: "Jenkins Work")
        session.showRenameNotice("Rename queued: it applies when the agent next runs here", for: nil, kind: .waiting)
        await pump(store, until: { !session.titleSync.hasPending })
        XCTAssertFalse(session.titleSync.hasPending)
        XCTAssertNil(session.renameNotice)
        XCTAssertEqual(sent.all.count, 0, "nothing needed sending")
    }

    func testAWaitingNameFromBeforeStillGoesToTheChat() async throws {
        try writeIndex([(own, "Some Generated Title")])
        box.snapshot = pane(own, session: "cx-pulse")
        let store = try store()
        store.setName("a", to: "Cyber Work")
        store.sessions["a"]?.titleSync = LaneTitleSync(pending: "Cyber Work")
        await pump(store, until: { SessionTitle.codexNames(in: self.index)[own] == "Cyber Work" })
        XCTAssertEqual(store.sessions["a"]?.customTitle, "Cyber Work")
        XCTAssertEqual(SessionTitle.codexNames(in: index)[own], "Cyber Work")
    }

    func testARenameIsWrittenToTheChatWithinSecondsWhileTheAgentIsBusy() async throws {
        try writeIndex([(own, "Before")])
        box.snapshot = pane(own, session: "cx-pulse")
        let store = try store(records: [LaneStatus(agent: "codex", state: .running, lane: LaneStatus.appLaneKey("a"),
                                                   directory: "/w/pulse", sessionID: own, event: "agent-turn-complete")])
        await pump(store, until: { store.codexBindings["a"] != nil })
        store.sessions["a"]?.markStartedForTests()
        let started = Date()
        store.rename("a", to: "Renamed While Busy")
        for _ in 0..<20 where SessionTitle.codexNames(in: index)[own] != "Renamed While Busy" {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(SessionTitle.codexNames(in: index)[own], "Renamed While Busy")
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        // The Codex already open shows it once the turn ends: nothing is typed into a running turn.
        await pump(store, until: { store.sessions["a"]?.renameNotice != nil })
        XCTAssertEqual(store.sessions["a"]?.renameNotice, CodexPaneRename.Wait.busy.notice)
    }

    // MARK: Another Mac

    func testARowOnAnotherMacWritesNothingHereAndSaysWhy() async throws {
        try writeIndex([(own, "Elsewhere")])
        let store = try store(sessionName: "cx-pulse", host: "other-mac")
        store.rename("a", to: "From Here")
        await pump(store, times: 2)
        XCTAssertEqual(sent.all.count, 0)
        XCTAssertEqual(SessionTitle.codexNames(in: index)[own], "Elsewhere")
        XCTAssertEqual(store.sessions["a"]?.renameNotice,
                       "Rename queued: the Mac this Codex chat runs on gives it the name")
    }

    func testARemoteRowFindsItsRecordByLaneIdInThatMacsAnswer() throws {
        let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"),
                                       .init(name: "laptop", role: .client, platform: "mac")], selfName: "laptop")
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, hostSessions: HostSessionsConfiguration(ssh: "/usr/bin/false", hosts: hosts),
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil,
                                                  sessionOwnerFile: nil)
        let backend = CommandLaneBackend.tmuxLane(id: "codex", displayName: "Codex", command: "codex-remote", statusAgent: "codex",
                                                  tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-")))
        let store = AgentLaneStore(configuration: config, backends: [backend], statusFeed: LaneStatusFeed(directory: statusDir),
                                   defaults: UserDefaults(suiteName: "agentsmate-codexrow-\(UUID().uuidString)")!)
        let id = "5D27B436-0000-4000-8000-00000000B002"
        store.sync(lanes: [AgentLane(id: id, title: "pulse", directory: URL(fileURLWithPath: "/w/pulse"), backendID: "codex")])
        XCTAssertEqual(store.remoteStatusHost(for: store.lanes[0]), "hub-mac")
        var listing = HostSessionListing(records: [codexRecord(lane: LaneStatus.appLaneKey(id), thread: own)])
        listing.titles = RemoteTitles(codex: [own: "Named On The Hub"])
        listing.codexTitlesAsked = true
        store.receivedStatus(listing, from: "hub-mac")
        XCTAssertEqual(store.sessions[id]?.record?.sessionID, own)
        store.adoptRemoteTitles()
        XCTAssertEqual(store.sessions[id]?.sessionTitle, "Named On The Hub")
    }
}

/// What the agent's title does to a name that was sent.
final class CodexNameHoldTests: XCTestCase {
    func testATitleJustAfterTheNameShowedSendsItAgainAndALaterOneIsThePersons() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        var sync = LaneTitleSync()
        sync.rowRenamed(to: "Mine")
        sync.typed(now: t0, holding: 90)
        XCTAssertNil(sync.observe(title: "Mine", rowName: "Mine", now: t0.addingTimeInterval(2)))
        XCTAssertEqual(sync.heldName, "Mine")
        XCTAssertNil(sync.observe(title: "Generated", rowName: "Mine", now: t0.addingTimeInterval(5)))
        XCTAssertEqual(sync.pending, "Mine", "sent again")
        sync.typed(now: t0.addingTimeInterval(6), holding: 90)
        XCTAssertNil(sync.observe(title: "Mine", rowName: "Mine", now: t0.addingTimeInterval(8)))
        XCTAssertNil(sync.observe(title: "Typed In Codex", rowName: "Mine", now: t0.addingTimeInterval(200)))
        XCTAssertEqual(sync.observe(title: "Typed In Codex", rowName: "Mine", now: t0.addingTimeInterval(205)), "Typed In Codex")
    }

    func testANameNotHeldBehavesAsBefore() {
        var sync = LaneTitleSync()
        sync.rowRenamed(to: "Mine")
        sync.typed()
        XCTAssertNil(sync.observe(title: "Mine", rowName: "Mine"))
        XCTAssertNil(sync.observe(title: "Other", rowName: "Mine"))
        XCTAssertEqual(sync.observe(title: "Other", rowName: "Mine"), "Other")
    }

    func testAWaitingNameTheAgentAlreadyShowsIsSettled() {
        var sync = LaneTitleSync(pending: "Same")
        XCTAssertFalse(sync.settled(by: "Different"))
        XCTAssertTrue(sync.settled(by: "Same"))
        XCTAssertFalse(sync.hasPending)
        XCTAssertEqual(sync.acknowledged, "Same")
    }
}

/// A Codex run that another Codex started reports nothing under the lane.
final class NestedCodexRunTests: XCTestCase {
    private func lookup(_ table: [Int32: (Int32, String)]) -> (Int32) -> NestedCodexRun.Process? {
        { pid in table[pid].map { NestedCodexRun.Process(pid: pid, parent: $0.0, name: $0.1) } }
    }

    func testTheLanesOwnCodexIsNotNested() {
        let table: [Int32: (Int32, String)] = [50: (40, "codex"), 40: (30, "zsh"), 30: (1, "tmux")]
        XCTAssertFalse(NestedCodexRun.isNested(notifier: 50, lookup: lookup(table)))
    }

    func testACodexExecUnderTheLanesCodexIsNested() {
        let table: [Int32: (Int32, String)] = [70: (60, "codex"), 60: (55, "zsh"), 55: (50, "codex"), 50: (40, "zsh"), 40: (1, "tmux")]
        XCTAssertTrue(NestedCodexRun.isNested(notifier: 70, lookup: lookup(table)))
    }

    func testANotifyWrapperBetweenCodexAndTheProgramChangesNothing() {
        let own: [Int32: (Int32, String)] = [80: (50, "SkyComputerUse"), 50: (40, "codex"), 40: (30, "zsh"), 30: (1, "tmux")]
        XCTAssertFalse(NestedCodexRun.isNested(notifier: 80, lookup: lookup(own)))
        let nested: [Int32: (Int32, String)] = [80: (70, "SkyComputerUse"), 70: (60, "codex"), 60: (55, "zsh"), 55: (50, "codex"),
                                                50: (1, "tmux")]
        XCTAssertTrue(NestedCodexRun.isNested(notifier: 80, lookup: lookup(nested)))
    }

    func testAChatInCodexsDaemonIsFromTheAppServerAndAToolRunUnderItIsNot() {
        let table: [Int32: (Int32, String)] = [90: (80, "SkyComputerUse"), 80: (70, "codex"), 70: (1, "codex"),
                                               60: (55, "codex"), 55: (80, "zsh"), 50: (40, "codex"), 40: (1, "tmux")]
        let arguments: [Int32: [String]] = [80: ["/r/codex", "app-server", "--listen", "unix://"],
                                            70: ["/r/codex", "app-server", "daemon", "pid-update-loop"],
                                            60: ["codex", "exec", "app-server"], 50: ["codex", "--flag", "resume", "x"]]
        func fromServer(_ pid: Int32) -> Bool {
            NestedCodexRun.isFromAppServer(notifier: pid, lookup: lookup(table), arguments: { arguments[$0] ?? [] })
        }
        XCTAssertTrue(fromServer(90))
        XCTAssertTrue(fromServer(80))
        XCTAssertFalse(fromServer(60), "a codex exec a chat in the daemon ran as a tool")
        XCTAssertTrue(NestedCodexRun.isNested(notifier: 60, lookup: lookup(table)))
        XCTAssertFalse(fromServer(50), "a lane's own Codex")
        XCTAssertFalse(fromServer(9), "nothing readable")
        XCTAssertEqual(NestedCodexRun.systemArguments(getpid()), CommandLine.arguments)
    }

    func testAnUnreadableOrLoopingChainIsNotNested() {
        XCTAssertFalse(NestedCodexRun.isNested(notifier: 9, lookup: lookup([:])))
        let loop: [Int32: (Int32, String)] = [9: (8, "codex"), 8: (7, "zsh"), 7: (8, "zsh")]
        XCTAssertFalse(NestedCodexRun.isNested(notifier: 9, lookup: lookup(loop)))
    }

    func testThisProcessReadsItsOwnChain() {
        let me = NestedCodexRun.systemProcess(getpid())
        XCTAssertNotNil(me)
        XCTAssertEqual(me?.parent, getppid())
    }
}

/// Writing a name to Codex.
final class CodexThreadRenameTests: XCTestCase {
    func testWithNoDaemonTheNameIndexGetsTheLine() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("codex-rename-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let index = home.appendingPathComponent("session_index.jsonl")
        try Data().write(to: index)
        let environment = ["CODEX_HOME": home.path]
        XCTAssertNil(CodexThreadRename.controlSocket(environment: environment))
        XCTAssertEqual(CodexThreadRename.rename(thread: own, to: "A\nName", environment: environment), .indexOnly)
        XCTAssertEqual(SessionTitle.codexNames(in: index)[own], "A Name")
        XCTAssertEqual(CodexThreadRename.rename(thread: "not-a-thread", to: "X", environment: environment), .failed)
    }

    func testALinkToAMissingSocketIsNoDaemon() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("codex-rename-\(UUID().uuidString)", isDirectory: true)
        let control = home.appendingPathComponent("app-server-control", isDirectory: true)
        try FileManager.default.createDirectory(at: control, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createSymbolicLink(atPath: control.appendingPathComponent("app-server-control.sock").path,
                                                   withDestinationPath: "/tmp/no-such-codex-daemon-\(UUID().uuidString)")
        XCTAssertNil(CodexThreadRename.controlSocket(environment: ["CODEX_HOME": home.path]))
    }
}

/// A Codex that is a client of Codex's daemon holds no lock itself: its row says so rather than claim no chat is open.
@MainActor
final class CodexDaemonClientNoticeTests: XCTestCase {
    func testAPaneWhoseCodexHoldsNothingIsToldApartFromAnEmptyPane() {
        var snap = CodexHostSnapshot()
        snap.panes = [CodexTmuxPane(session: "cx-one", pid: 100, command: "codex")]
        snap.processes[100] = CodexHostProcess(pid: 100, parent: 1, tty: "ttys001", started: "s", command: "/bin/codex resume x")
        snap.processes[200] = CodexHostProcess(pid: 200, parent: 1, tty: nil, started: "s", command: "/bin/codex app-server --listen unix://")
        snap.holders["11111111-1111-4111-8111-111111111111"] = [200]
        XCTAssertTrue(AgentLaneStore.paneRunsCodexHoldingNothing("cx-one", in: snap))
        XCTAssertEqual(CodexHolders.threads(ofSessions: ["cx-one"], in: snap), [:], "the daemon's lock is never the pane's")
        snap.processes[100] = CodexHostProcess(pid: 100, parent: 1, tty: "ttys001", started: "s", command: "-zsh")
        XCTAssertFalse(AgentLaneStore.paneRunsCodexHoldingNothing("cx-one", in: snap))
    }
}
