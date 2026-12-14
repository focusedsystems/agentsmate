import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A backend that reports the Claude background sessions a test says are
/// running, and counts every stop.
private final class FoundBox: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [DiscoveredSession] = []
    private var stopped = 0
    var list: [DiscoveredSession] {
        get { lock.lock(); defer { lock.unlock() }; return sessions }
        set { lock.lock(); sessions = newValue; lock.unlock() }
    }
    var stops: Int { lock.lock(); defer { lock.unlock() }; return stopped }
    func stop() { lock.lock(); stopped += 1; lock.unlock() }
}

private struct FoundSource: LaneBackend {
    var id = "claude-bg"
    var displayName = "Claude (background)"
    var box: FoundBox
    var keepsRunningWhenDetached: Bool { true }
    var canStop: Bool { true }
    var renameCommand: String? { "/rename %@" }
    func stop(_ lane: AgentLane) { box.stop() }
    func launch(for lane: AgentLane, shell: String) -> TerminalLaunch {
        TerminalLaunch(executable: "/bin/sh", arguments: ["-c", "sleep 30"], directory: "/tmp")
    }
    func statusMatch(for lane: AgentLane) -> LaneStatusMatch { .none }
    func discoverSessions() async -> [DiscoveredSession] { box.list }
}

/// A saved lane and the found rows for its sessions, with ledger files shaped
/// like the ones a lane wrapper and Claude Code keep, under made-up names.
@MainActor
final class FoundRowCleanupTests: XCTestCase {
    private let laneID = "0A1B2C3D-0000-4000-8000-00000000AAAA"
    private let folder = "/w/area"
    private let ownShort = "aaaa1111"
    private let ownFull = "aaaa1111-0000-4000-8000-000000000001"
    private let resumedFull = "bbbb2222-0000-4000-8000-000000000002"
    private let staleShort = "cccc3333"
    private let otherShort = "dddd4444"
    private let otherFull = "dddd4444-0000-4000-8000-000000000004"

    private var root: URL!
    private var ledger: URL { root.appendingPathComponent("area-lanes", isDirectory: true) }
    private var jobs: URL { root.appendingPathComponent("jobs", isDirectory: true) }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: ledger.appendingPathComponent("by-lane"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: jobs, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    // MARK: Fixtures

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func writeByLane(_ id: String) throws {
        try write(id + "\n", to: ledger.appendingPathComponent("by-lane/\(laneID)"))
        try write(laneID + "\n", to: ledger.appendingPathComponent("by-lane/\(laneID).key"))
    }

    private func writeNameLedger(_ id: String) throws { try write(id + "\n", to: ledger.appendingPathComponent("area-2")) }

    /// A job record in Claude Code's folder; `lane` goes in the settings the
    /// session was started with, as the wrapper puts it.
    private func writeJob(short: String, full: String, resumed: String? = nil, lane: String? = nil) throws {
        var flags: [Any] = ["--model", "some-model"]
        if let lane {
            let settings = try JSONSerialization.data(withJSONObject: ["env": ["CLAUDE_LANE": lane]])
            flags += ["--settings", String(data: settings, encoding: .utf8)!]
        }
        let object: [String: Any] = ["daemonShort": short, "sessionId": full, "resumeSessionId": resumed ?? full,
                                     "respawnFlags": flags, "cwd": folder, "state": "working"]
        try write(String(data: try JSONSerialization.data(withJSONObject: object), encoding: .utf8)!,
                  to: jobs.appendingPathComponent("\(short)/state.json"))
    }

    private func session(_ short: String, _ full: String, name: String = "Area Work") -> DiscoveredSession {
        DiscoveredSession(kind: ClaudeBackgroundLaneBackend.kind, name: name, directory: folder, sessionID: full, agentID: short)
    }

    private struct Rig {
        var store: AgentLaneStore
        var box: FoundBox
        var defaults: UserDefaults
    }

    private func rig(defaults: UserDefaults? = nil, lane staleID: String? = nil, ledgerOn: Bool = true) -> Rig {
        let defaults = defaults ?? UserDefaults(suiteName: "agentsmate-cleanup-\(UUID().uuidString)")!
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil)
        config.sessionLedger = ledgerOn ? SessionLedgerSource(folderPatterns: [ledger.path], jobsFolder: jobs) : nil
        let wrapper = CommandLaneBackend.tmuxLane(id: "area.claude", displayName: "Area", command: "claude-remote", statusAgent: "claude",
                                                  variantFlag: "-n",
                                                  tmuxSessions: TmuxLaneSessions(sessionName: { @Sendable _ in "area-2" }))
        let box = FoundBox()
        let store = AgentLaneStore(configuration: config, backends: [wrapper, FoundSource(box: box)], statusFeed: nil, defaults: defaults)
        var lane = AgentLane(id: laneID, title: "Area Work", directory: URL(fileURLWithPath: folder), backendID: "area.claude",
                             isClosable: true, section: "Systems")
        lane.variant = "2"
        lane.agentSessionID = staleID
        store.add(lane, open: false)
        return Rig(store: store, box: box, defaults: defaults)
    }

    private func sweep(_ store: AgentLaneStore) async {
        for _ in 0..<300 where store.sweepingSessions { try? await Task.sleep(for: .milliseconds(10)) }
        let before = store.lastDiscoveryFinishedAt
        store.sweepForDetachedSessions()
        for _ in 0..<300 where store.sweepingSessions || store.lastDiscoveryFinishedAt == before {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// A second session in the folder. With only one running there, a lane that
    /// knows no session id is taken to hold it, so the tests that need a found
    /// row keep this one beside it.
    private var sibling: DiscoveredSession { session("eeee5555", "eeee5555-0000-4000-8000-000000000005", name: "Sibling Work") }

    private func foundID(_ store: AgentLaneStore, _ short: String) throws -> AgentLane.ID {
        try XCTUnwrap(store.lanes.first { store.isDetached($0.id) && DetachedSessions.ownAgentID(ofLaneID: $0.id) == short }?.id)
    }

    private func foundRows(_ store: AgentLaneStore) -> [String] {
        store.lanes.filter { store.isDetached($0.id) }.compactMap { DetachedSessions.ownAgentID(ofLaneID: $0.id) }.sorted()
    }

    // MARK: Dedupe

    func testAFoundRowGoesOnceAnotherAttachedRowHoldsItsSessionById() async throws {
        let rig = rig()
        rig.box.list = [session(otherShort, otherFull, name: "Other Work"), sibling]
        await sweep(rig.store)
        let store = rig.store
        let foundID = try foundID(store, otherShort)
        store.sessions[foundID]?.markStartedForTests()
        var holder = AgentLane(id: "holder", title: "Holder", directory: URL(fileURLWithPath: folder), backendID: "area.claude",
                               isClosable: true, section: "Systems")
        holder.agentSessionID = otherShort
        store.add(holder, open: false)
        store.sessions["holder"]?.markStartedForTests()
        await sweep(store)
        XCTAssertFalse(foundRows(store).contains(otherShort), "one session is one row")
    }

    func testASessionTheLanesOwnFileNamesIsNeverAlsoAFoundRow() async throws {
        try writeByLane(ownShort)
        try writeJob(short: ownShort, full: ownFull)
        let rig = rig()
        rig.box.list = [session(ownShort, ownFull)]
        await sweep(rig.store)
        XCTAssertEqual(foundRows(rig.store), [], "the lane owns the session, so it has no row of its own")
        XCTAssertEqual(rig.store.ownedSession(for: rig.store.lanes[0]), .init(host: nil, agentID: ownShort))
        XCTAssertEqual(rig.store.lanes.map(\.id), [laneID])
        XCTAssertEqual(rig.box.stops, 0)
    }

    func testTheFileForTheLanesSessionNameSettlesItWhenTheLaneHasNoFileOfItsOwn() async throws {
        try writeNameLedger(ownShort)
        try writeJob(short: ownShort, full: ownFull)
        let rig = rig()
        rig.box.list = [session(ownShort, ownFull)]
        await sweep(rig.store)
        XCTAssertEqual(foundRows(rig.store), [])
        XCTAssertEqual(rig.store.ownedSession(for: rig.store.lanes[0])?.agentID, ownShort)
    }

    func testTheLaneNameAJobWasStartedForSettlesItWhenNoFileDoes() async throws {
        try writeJob(short: ownShort, full: ownFull, lane: "area-2")
        let rig = rig()
        rig.box.list = [session(ownShort, ownFull)]
        await sweep(rig.store)
        XCTAssertEqual(foundRows(rig.store), [])
        XCTAssertEqual(rig.store.ownedSession(for: rig.store.lanes[0])?.agentID, ownShort)
    }

    func testALaneNameTwoRunningSessionsWereStartedForSettlesNothing() async throws {
        try writeJob(short: ownShort, full: ownFull, lane: "area-2")
        try writeJob(short: otherShort, full: otherFull, lane: "area-2")
        let rig = rig()
        rig.box.list = [session(ownShort, ownFull), session(otherShort, otherFull)]
        await sweep(rig.store)
        XCTAssertEqual(foundRows(rig.store), [ownShort, otherShort].sorted(), "either could be the lane's, so both stay")
        XCTAssertNil(rig.store.ownedSession(for: rig.store.lanes[0]))
    }

    func testAnIDThatChangedAfterResumeStillFindsTheSameSession() async throws {
        // The ledger kept the conversation id the session had before a resume;
        // the job record ties it to the short id the daemon lists.
        try writeByLane(resumedFull)
        try writeJob(short: ownShort, full: ownFull, resumed: resumedFull)
        let rig = rig()
        rig.box.list = [session(ownShort, ownFull)]
        await sweep(rig.store)
        XCTAssertEqual(foundRows(rig.store), [])
        XCTAssertEqual(rig.store.ownedSession(for: rig.store.lanes[0])?.agentID, ownShort)
    }

    func testAStaleSavedIDGivesWayToTheLiveSessionTheLedgerNames() async throws {
        try writeByLane(ownShort)
        try writeJob(short: ownShort, full: ownFull)
        try writeJob(short: staleShort, full: "cccc3333-0000-4000-8000-000000000003")
        let rig = rig(lane: staleShort)
        rig.box.list = [session(ownShort, ownFull)]
        await sweep(rig.store)
        let row = try XCTUnwrap(rig.store.sessions[laneID])
        XCTAssertEqual(rig.store.ownedSession(for: row.lane)?.agentID, ownShort, "the ledger wins over what the lane saved")
        let records = [LaneStatus(agent: "claude", state: .running, lane: "Area Work", directory: folder, sessionID: ownFull,
                                  event: ClaudeAgentsList.event, agentID: ownShort)]
        XCTAssertEqual(rig.store.statusMatch(for: row, records: records), .session(ownFull),
                       "so the row shows that session's state and title")
        XCTAssertEqual(rig.store.laneHolding(sessionID: ownShort), laneID, "and Open Session by ID finds the row rather than adding one")
        XCTAssertEqual(foundRows(rig.store), [])
    }

    func testALedgerIDNoSessionIsRunningUnderChangesNothing() async throws {
        try writeByLane(ownShort)
        let rig = rig(lane: staleShort)
        rig.box.list = [session(otherShort, otherFull), sibling]
        await sweep(rig.store)
        XCTAssertNil(rig.store.ownedSession(for: rig.store.lanes[0]), "a stopped session is not adopted; the lane keeps what it has")
        XCTAssertEqual(foundRows(rig.store), ["dddd4444", "eeee5555"])
    }

    func testTwoSessionsThatOnlyShareTheFolderAndTheTitleStaySeparateRows() async throws {
        try writeByLane(ownShort)
        try writeJob(short: ownShort, full: ownFull)
        let rig = rig()
        rig.box.list = [session(ownShort, ownFull, name: "Area Work"), session(otherShort, otherFull, name: "Area Work")]
        await sweep(rig.store)
        XCTAssertEqual(foundRows(rig.store), [otherShort], "same folder, same title, a different session: its own row")
        let found = try XCTUnwrap(rig.store.lanes.first { rig.store.isDetached($0.id) })
        XCTAssertEqual(found.title.hasPrefix("Area Work"), true)
    }

    func testALedgerFileWrittenForAnotherLaneThatSanitisesTheSameIsNotThisLanes() async throws {
        try write(ownShort + "\n", to: ledger.appendingPathComponent("by-lane/\(laneID)"))
        try write("0A1B2C3D:0000:4000:8000:00000000AAAA\n", to: ledger.appendingPathComponent("by-lane/\(laneID).key"))
        try writeJob(short: ownShort, full: ownFull)
        let rig = rig()
        rig.box.list = [session(ownShort, ownFull), sibling]
        await sweep(rig.store)
        XCTAssertNil(rig.store.ownedSession(for: rig.store.lanes[0]))
        XCTAssertEqual(foundRows(rig.store), [ownShort, "eeee5555"])
    }

    func testNothingIsReadWithoutALedgerSource() async throws {
        try writeByLane(ownShort)
        let rig = rig(ledgerOn: false)
        rig.box.list = [session(ownShort, ownFull), sibling]
        await sweep(rig.store)
        XCTAssertEqual(foundRows(rig.store), [ownShort, "eeee5555"])
    }

    // MARK: Migration

    func testAFoundRowAlreadyListedFoldsIntoTheLaneItBelongsTo() async throws {
        let rig = rig()
        rig.box.list = [session(ownShort, ownFull), sibling]
        await sweep(rig.store)
        let store = rig.store
        let foundID = try foundID(store, ownShort)
        // The person had styled the found row and was working in it.
        store.setName(foundID, to: "Area Work")
        store.layout.setPinned(foundID, true)
        store.layout.move(foundID, to: "Other")
        store.setIcon(LaneIcon.symbol("bolt"), tint: "#112233", for: foundID)
        store.rename(laneID, to: "Area Work")
        store.move(laneID, to: "Systems")
        store.selectedID = foundID
        XCTAssertEqual(rig.box.stops, 0)

        try writeByLane(ownShort)
        try writeJob(short: ownShort, full: ownFull)
        await sweep(store)

        XCTAssertEqual(foundRows(store), ["eeee5555"], "the duplicate row is gone on the next load, the other session stays")
        XCTAssertEqual(store.selectedID, laneID, "the selection moved to the lane")
        XCTAssertEqual(store.layout.section(of: store.lanes[0]), "Systems", "the lane keeps its section")
        XCTAssertEqual(store.layout.names[laneID], "Area Work")
        XCTAssertFalse(store.layout.pinned.contains(foundID))
        XCTAssertNil(store.layout.assignments[foundID])
        XCTAssertNil(store.layout.names[foundID])
        XCTAssertNil(store.layout.icons[foundID])
        XCTAssertFalse(store.sharedLaneEntries().contains { $0.id == foundID }, "no overlay entry is left for the row")
        XCTAssertEqual(rig.box.stops, 0, "nothing is stopped")
    }

    func testTheLaneKeepsItsOwnPinNameAndPlaceAndTakesAFoundNameOnlyWhenItHasNone() async throws {
        let rig = rig()
        rig.box.list = [session(ownShort, ownFull), sibling]
        await sweep(rig.store)
        let store = rig.store
        let foundID = try foundID(store, ownShort)
        store.setName(foundID, to: "From the found row")
        store.layout.setPinned(laneID, true)
        try writeByLane(ownShort)
        try writeJob(short: ownShort, full: ownFull)
        await sweep(store)
        XCTAssertEqual(store.layout.names[laneID], "From the found row")
        XCTAssertTrue(store.layout.pinned.contains(laneID))
    }

    // MARK: Close

    func testClosingAFoundRowHidesItAcrossRefreshesWithoutStoppingItAndOpeningItAgainBringsItBack() async throws {
        let rig = rig()
        rig.box.list = [session(otherShort, otherFull), sibling]
        await sweep(rig.store)
        let store = rig.store
        let foundID = try foundID(store, otherShort)
        store.close(foundID)
        XCTAssertEqual(foundRows(store), ["eeee5555"])
        await sweep(store)
        await sweep(store)
        XCTAssertEqual(foundRows(store), ["eeee5555"], "it stays hidden across refreshes, the other session stays listed")
        XCTAssertEqual(rig.box.stops, 0, "and the session is not stopped")

        // A new store with the same defaults, as after a relaunch.
        let again = self.rig(defaults: rig.defaults)
        again.box.list = [session(otherShort, otherFull), sibling]
        await sweep(again.store)
        XCTAssertEqual(foundRows(again.store), ["eeee5555"], "hidden across a relaunch too")

        var reopened = AgentLane(id: "opened", title: "Area Work", directory: URL(fileURLWithPath: folder),
                                 backendID: "claude-bg", isClosable: true)
        reopened.agentSessionID = otherShort
        again.store.add(reopened, open: false)
        XCTAssertFalse(again.defaults.stringArray(forKey: again.store.keys.hiddenSessions)?.contains("id:" + otherShort) ?? false,
                       "opening the session again, as Open Past Session… does, shows it again")
    }

    func testClosingASavedLaneKeepsItsRunningSessionHidden() async throws {
        try writeByLane(ownShort)
        try writeJob(short: ownShort, full: ownFull)
        let rig = rig()
        rig.box.list = [session(ownShort, ownFull)]
        await sweep(rig.store)
        rig.store.close(laneID)
        XCTAssertTrue(rig.store.lanes.isEmpty)
        await sweep(rig.store)
        XCTAssertEqual(foundRows(rig.store), [], "closing the lane does not turn its session into a found row")
        XCTAssertEqual(rig.box.stops, 0)
    }

    func testAnAppsOwnRowCanBeClosedToEndItsTerminalAndStaysListed() throws {
        let rig = rig()
        rig.store.sync(lanes: [AgentLane(id: "fixed", title: "Fixed", directory: URL(fileURLWithPath: "/w/fixed"),
                                         backendID: "area.claude")])
        rig.store.close("fixed")
        XCTAssertTrue(rig.store.lanes.contains { $0.id == "fixed" })
        XCTAssertEqual(rig.box.stops, 0)
    }

    // MARK: Merge Into

    func testMergeIntoPointsTheLaneAtTheSessionAndLeavesItsOldSessionReachable() async throws {
        try writeByLane(ownShort)
        try writeJob(short: ownShort, full: ownFull)
        let rig = rig()
        rig.box.list = [session(ownShort, ownFull), session(otherShort, otherFull, name: "Other Work")]
        await sweep(rig.store)
        let store = rig.store
        let foundID = try foundID(store, otherShort)
        XCTAssertEqual(DetachedSessions.ownAgentID(ofLaneID: foundID), otherShort)
        XCTAssertEqual(store.mergeTargets[foundID], [laneID], "the saved lane in the same folder is offered")
        store.selectedID = foundID

        store.merge(foundID, into: laneID)

        XCTAssertEqual(store.ownedSession(for: store.lanes[0]), .init(host: nil, agentID: otherShort), "the merge outranks the ledger")
        XCTAssertEqual(store.lanes[0].agentSessionID, otherShort)
        XCTAssertEqual(store.selectedID, laneID, "the selection moves with it")
        XCTAssertEqual(foundRows(store), [ownShort], "the lane's old session is not stopped and is listed again")
        XCTAssertEqual(rig.box.stops, 0)
        await sweep(store)
        XCTAssertEqual(foundRows(store), [ownShort])
        XCTAssertEqual(rig.defaults.dictionary(forKey: store.keys.mergedSessions) as? [String: String], [laneID: otherShort],
                       "the merge is kept")
    }

    func testMergingAnotherConversationDropsTheQueuedRenameButTheSameConversationKeepsIt() async throws {
        for sameConversation in [false, true] {
            try writeByLane(ownShort)
            try writeJob(short: ownShort, full: ownFull)
            let rig = rig()
            rig.box.list = [session(ownShort, ownFull), session(otherShort, sameConversation ? ownFull : otherFull, name: "Other Work")]
            await sweep(rig.store)
            let store = rig.store
            let foundID = try foundID(store, otherShort)
            store.rename(laneID, to: "Mine")
            let row = try XCTUnwrap(store.sessions[laneID])
            if let at = store.lanes.firstIndex(where: { $0.id == laneID }) { store.lanes[at].agentConversationID = ownFull }
            XCTAssertEqual(row.titleSync.pending, "Mine")
            let before = row.renameBinding
            store.merge(foundID, into: laneID)
            XCTAssertGreaterThan(row.renameBinding, before, "a run started for the old id no longer applies")
            XCTAssertEqual(row.titleSync.pending, sameConversation ? "Mine" : nil,
                           sameConversation ? "the same conversation under a new short id keeps its queued name" : "another conversation")
        }
    }

    func testARecordMatchedOnlyByFolderIsNotProofOfTheRowsConversation() async throws {
        try writeByLane(ownShort)
        try writeJob(short: ownShort, full: ownFull)
        let rig = rig()
        rig.box.list = [session(ownShort, ownFull), session(otherShort, otherFull, name: "Other Work")]
        await sweep(rig.store)
        let store = rig.store
        let foundID = try foundID(store, otherShort)
        store.rename(laneID, to: "Mine")
        let row = try XCTUnwrap(store.sessions[laneID])
        // A record that says the found session's conversation, matched to the row by its folder.
        row.update(record: LaneStatus(agent: "claude", state: .done, lane: "x", directory: folder, sessionID: otherFull,
                                      event: "Stop"), polled: nil)
        store.merge(foundID, into: laneID)
        XCTAssertNil(row.titleSync.pending, "nothing proves which conversation the row held, so the queued name goes")
    }

    func testAFoundRowsQueuedRenameGoesOnOnlyToTheOwnerOfThatExactSessionAndSaysSoOtherwise() async throws {
        for ownerNamed in [false, true] {
            try writeByLane(ownShort)
            try writeJob(short: ownShort, full: ownFull)
            let rig = rig()
            rig.box.list = [session(ownShort, ownFull), session(otherShort, otherFull, name: "Other Work")]
            await sweep(rig.store)
            let store = rig.store
            store.setAgentHostsForTesting(AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac")], selfName: "hub-mac"))
            store.liveSelfNameOverride = "hub-mac"
            let foundID = try foundID(store, otherShort)
            if ownerNamed { store.setName(laneID, to: "Owner's own name") }
            store.rename(foundID, to: "Found row name")
            XCTAssertEqual(store.sessions[foundID]?.titleSync.pending, "Found row name")
            store.merge(foundID, into: laneID)
            let owner = try XCTUnwrap(store.sessions[laneID])
            if ownerNamed {
                XCTAssertEqual(owner.customTitle, "Owner's own name")
                XCTAssertNotEqual(owner.titleSync.pending, "Found row name")
                XCTAssertNotNil(owner.renameNotice, "the dropped rename is said")
            } else {
                XCTAssertEqual(owner.customTitle, "Found row name")
                XCTAssertEqual(owner.titleSync.pending, "Found row name", "same exact session in the same place")
            }
        }
    }

    func testAFoundRowsQueuedRenameIsNotCarriedWhenWhereTheOwnerRunsCannotBeConfirmed() async throws {
        try writeByLane(ownShort)
        try writeJob(short: ownShort, full: ownFull)
        let rig = rig()
        rig.box.list = [session(ownShort, ownFull), session(otherShort, otherFull, name: "Other Work")]
        await sweep(rig.store)
        let store = rig.store
        let foundID = try foundID(store, otherShort)
        store.rename(foundID, to: "Found row name")
        store.merge(foundID, into: laneID)
        let owner = try XCTUnwrap(store.sessions[laneID])
        XCTAssertEqual(owner.customTitle, "Found row name", "the name is taken as before")
        XCTAssertNil(owner.titleSync.pending, "but a wrapper row with no registry may be on another Mac, so nothing is queued")
        XCTAssertNotNil(owner.renameNotice)
    }

    func testAFoundSessionOutsideEveryLanesFolderHasNothingToMergeInto() async throws {
        let rig = rig()
        rig.box.list = [DiscoveredSession(kind: ClaudeBackgroundLaneBackend.kind, name: "Elsewhere", directory: "/w/elsewhere",
                                          sessionID: otherFull, agentID: otherShort)]
        await sweep(rig.store)
        let foundID = try XCTUnwrap(rig.store.lanes.first { rig.store.isDetached($0.id) }?.id)
        XCTAssertNil(rig.store.mergeTargets[foundID])
        let state = rig.store.menuState(for: try XCTUnwrap(rig.store.sessions[foundID]))
        XCTAssertFalse(state.canMerge)
    }

    func testTheMenuStateOfAFoundRowOffersMergeAndClose() async throws {
        let rig = rig()
        rig.box.list = [session(otherShort, otherFull), sibling]
        await sweep(rig.store)
        let foundID = try foundID(rig.store, otherShort)
        let state = rig.store.menuState(for: try XCTUnwrap(rig.store.sessions[foundID]))
        XCTAssertTrue(state.canMerge)
        let commands = LaneMenuPlan.items(state)
        XCTAssertTrue(commands.contains(.submenu(.mergeInto)))
        XCTAssertTrue(commands.contains(.command(.close)))
        XCTAssertTrue(commands.contains(.command(.stop)), "Stop Agent stays its own command")
        XCTAssertEqual(LaneMenuCommand.close.title(for: state), "Close (Keep Running)")
    }

    // MARK: Reading the files

    func testJobRecordsGiveTheLaneNameFromTheSettingsOrAnEnvOfTheirOwn() throws {
        let settings = #"{"env":{"CLAUDE_LANE":"area-2","OTHER":"1"}}"#
        XCTAssertEqual(SessionLedger.laneName(in: ["respawnFlags": ["--model", "m", "--settings", settings]]), "area-2")
        XCTAssertEqual(SessionLedger.laneName(in: ["env": ["CLAUDE_LANE": "area-3"]]), "area-3")
        XCTAssertNil(SessionLedger.laneName(in: ["respawnFlags": ["--settings", "not json"]]))
    }

    func testTheLedgerReadsOnlyIDsAndSkipsWhatIsNotOne() throws {
        try write("not an id!\n", to: ledger.appendingPathComponent("junk"))
        try write(ownShort + "\n", to: ledger.appendingPathComponent("good"))
        let read = SessionLedger.read(SessionLedgerSource(folderPatterns: [ledger.path], jobsFolder: jobs))
        XCTAssertEqual(read.byName, ["good": ownShort])
    }
}

