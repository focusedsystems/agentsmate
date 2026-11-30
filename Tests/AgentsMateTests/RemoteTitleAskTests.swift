import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// What is asked of another Mac for titles, and how much work asking costs there. Every home, transcript, record
/// and answer is a stand-in value; nothing reads a real transcript or reaches another Mac.
final class RemoteTitleScriptTests: XCTestCase {
    private func uuid(_ n: Int) -> String { String(format: "%08x-0000-4000-8000-%012x", n, n) }

    private func home(transcripts: Range<Int>, statusFiles: Int = 0) throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("title-script-\(UUID().uuidString)")
        let status = home.appendingPathComponent(".local/state/agentsmate/lanes")
        try FileManager.default.createDirectory(at: status, withIntermediateDirectories: true)
        let projects = home.appendingPathComponent(".claude/projects/-work")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        for n in transcripts {
            try (#"{"type":"custom-title","customTitle":"Title \#(n)","sessionId":"s"}"# + "\n")
                .write(to: projects.appendingPathComponent("\(uuid(n)).jsonl"), atomically: true, encoding: .utf8)
        }
        for n in 0..<statusFiles {
            try #"{"agent":"claude","sessionID":"\#(uuid(10_000 + n))"}"#
                .write(to: status.appendingPathComponent("lane-\(n).json"), atomically: true, encoding: .utf8)
        }
        return home
    }

    private func titles(_ ids: [Int], in home: URL, codex: Bool = false) throws -> (RemoteTitles, [String]) {
        let request = HostSessions.TitleRequest(claudeIDs: ids.map(uuid), codex: codex)
        guard let command = HostSessions.titlesCommand(request) else { return (RemoteTitles(), []) }
        let result = try TitleScriptRunner.run(command, home: home)
        return (HostSessions.parseTitles(result.lines), result.processes)
    }

    func testReadsOnlyTheIdsGivenAndMissesNoneForTheNumberOfStatusFiles() throws {
        // 139 status files, as on a busy host, and transcripts for ids no status file names.
        let home = try home(transcripts: 100..<145, statusFiles: 139)
        let asked = Array(100..<140)
        let (found, _) = try titles(asked, in: home)
        XCTAssertEqual(Set(found.claude.keys), Set(asked.map(uuid)), "every id asked for is read, the 40th and the 5th alike")
        XCTAssertEqual(found.claude[uuid(139)], "Title 139")
        XCTAssertNil(found.claude[uuid(140)], "a transcript that was not asked for is not read")
    }

    func testNoIdsRunNothingAtAll() throws {
        let home = try home(transcripts: 0..<10, statusFiles: 139)
        XCTAssertNil(HostSessions.titlesCommand(HostSessions.TitleRequest(claudeIDs: [], codex: false)))
        let (found, processes) = try titles([], in: home)
        XCTAssertTrue(found.claude.isEmpty)
        XCTAssertEqual(processes, [])
    }

    func testProcessesAreBoundedByTheIdsAskedForAndNotByTheStatusFiles() throws {
        let home = try home(transcripts: 0..<60, statusFiles: 139)
        var counts: [Int: Int] = [:]
        for count in [0, 5, 40] {
            let (found, processes) = try titles(Array(0..<count), in: home)
            XCTAssertEqual(found.claude.count, count)
            XCTAssertEqual(processes.count, 2 * count, "\(count) ids: one tail and one awk for each, nothing for the 139 status files")
            XCTAssertTrue(processes.allSatisfy { $0 == "tail" || $0 == "awk" })
            counts[count] = processes.count
        }
        print("TITLE-PROCESS-COUNTS 0 ids: \(counts[0]!), 5 ids: \(counts[5]!), 40 ids: \(counts[40]!)")
        let none = try titles(Array(1000..<1040), in: home)
        XCTAssertEqual(none.1.count, 0, "40 ids with no transcript start no process")
        let withCodex = try titles([0], in: home, codex: true)
        XCTAssertEqual(withCodex.1.count, 2, "no Codex index here, so Codex costs nothing and the one id costs two")
    }

    func testAnIsolatedPathCannotStartAnythingElse() throws {
        // The folder of stand-ins is the whole PATH: a command that is not one of them would fail to start.
        let home = try home(transcripts: 0..<3)
        let command = try XCTUnwrap(HostSessions.titlesCommand(.init(claudeIDs: [uuid(1)], codex: false)))
        let result = try TitleScriptRunner.run(command, home: home, tools: ["tail"])
        XCTAssertTrue(HostSessions.parseTitles(result.lines).claude.isEmpty, "without the awk stand-in the pipeline has nothing to run")
        XCTAssertEqual(result.processes, ["tail"])
    }
}

@MainActor
final class RemoteTitleAskTests: XCTestCase {
    private var folder: URL!
    private let work = "/tmp/title-ask-work"

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("title-ask-\(UUID().uuidString)", isDirectory: true)
        let url = folder!
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    }

    private func uuid(_ n: Int) -> String { String(format: "%08x-0000-4000-8000-%012x", n, n) }

    private func laptop(rows: Int) -> AgentLaneStore {
        let directory = LaneStatusDirectory(url: folder.appendingPathComponent("lanes", isDirectory: true))
        let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"),
                                       .init(name: "laptop", role: .client, platform: "mac")], selfName: "laptop")
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, hostSessions: HostSessionsConfiguration(ssh: "/usr/bin/false", hosts: hosts),
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil,
                                                  sessionOwnerFile: nil)
        let store = AgentLaneStore(configuration: config,
                                   backends: [CommandLaneBackend.tmuxLane(id: "agent", displayName: "Agent", command: "true",
                                                                          statusAgent: "claude")],
                                   statusFeed: LaneStatusFeed(directory: directory),
                                   defaults: UserDefaults(suiteName: "agentsmate-title-ask-\(UUID().uuidString)")!)
        store.sync(lanes: (0..<rows).map { AgentLane(id: "r\($0)", title: "r\($0)", directory: URL(fileURLWithPath: work + "/\($0)"), backendID: "agent") })
        return store
    }

    private func record(_ n: Int, agent: String = "claude", updatedAt: Date = Date(timeIntervalSince1970: 1_000)) -> LaneStatus {
        LaneStatus(agent: agent, state: .done, lane: "x", directory: work, sessionID: uuid(n), event: "Stop", updatedAt: updatedAt)
    }

    private func show(_ store: AgentLaneStore, row: Int, record: LaneStatus, at: Date) {
        store.sessions["r\(row)"]?.update(record: record, polled: nil, remote: .init(host: "hub-mac", at: at, known: true, alive: true))
    }

    func testEveryRowGetsATurnWhenThereAreMoreThanOneAskTakes() {
        let store = laptop(rows: 100)
        for n in 0..<100 { show(store, row: n, record: record(n), at: Date()) }
        let start = Date(timeIntervalSince1970: 5_000_000)
        var seen = Set<String>()
        var asks: [[String]] = []
        for step in 0..<3 {
            let request = store.nextTitleRequest(for: "hub-mac", now: start.addingTimeInterval(Double(step) * 60))
            XCTAssertNotNil(request)
            XCTAssertLessThanOrEqual(request?.claudeIDs.count ?? 0, HostSessions.TitleRequest.maximumIDs)
            asks.append(request?.claudeIDs ?? [])
            seen.formUnion(request?.claudeIDs ?? [])
        }
        XCTAssertEqual(seen, Set((0..<100).map(uuid)), "three asks reach all 100 rows")
        XCTAssertEqual(asks[0], (0..<40).map(uuid), "the first turn")
        XCTAssertEqual(asks[1], (40..<80).map(uuid), "the next starts where it stopped")
        XCTAssertEqual(asks[2], (80..<100).map(uuid) + (0..<20).map(uuid), "and the last wraps round")
    }

    func testFewRowsAreAllAskedEveryTimeAndNotMoreOftenThanOnceAMinute() {
        let store = laptop(rows: 5)
        for n in 0..<5 { show(store, row: n, record: record(n), at: Date()) }
        let start = Date(timeIntervalSince1970: 5_000_000)
        XCTAssertEqual(store.nextTitleRequest(for: "hub-mac", now: start)?.claudeIDs, (0..<5).map(uuid))
        XCTAssertNil(store.nextTitleRequest(for: "hub-mac", now: start.addingTimeInterval(30)), "the 30 second status ask carries no titles")
        XCTAssertNil(store.nextTitleRequest(for: "hub-mac", now: start.addingTimeInterval(59)))
        XCTAssertEqual(store.nextTitleRequest(for: "hub-mac", now: start.addingTimeInterval(60))?.claudeIDs, (0..<5).map(uuid),
                       "a minute on, every row again, so a changed title is read twice within two minutes")
    }

    func testNoRowsOrNoOwnRecordAsksNothingAndUsesNoTurn() {
        let store = laptop(rows: 2)
        let now = Date(timeIntervalSince1970: 5_000_000)
        XCTAssertNil(store.nextTitleRequest(for: "hub-mac", now: now), "no row shows a record")
        show(store, row: 0, record: record(0, agent: "other"), at: now)
        XCTAssertNil(store.nextTitleRequest(for: "hub-mac", now: now), "a record of no agent that has titles")
        show(store, row: 1, record: record(1), at: now)
        XCTAssertEqual(store.nextTitleRequest(for: "hub-mac", now: now)?.claudeIDs, [uuid(1)], "the failed attempts used no time")
    }

    func testCodexIsAskedOnlyWhenACodexRowIsShown() {
        let store = laptop(rows: 2)
        let now = Date(timeIntervalSince1970: 5_000_000)
        show(store, row: 0, record: record(0), at: now)
        XCTAssertEqual(store.nextTitleRequest(for: "hub-mac", now: now)?.codex, false)
        show(store, row: 1, record: record(1, agent: "codex"), at: now)
        let next = store.nextTitleRequest(for: "hub-mac", now: now.addingTimeInterval(60))
        XCTAssertEqual(next?.codex, true)
        XCTAssertEqual(next?.claudeIDs, [uuid(0)], "a Codex row's id is not a Claude id to read")
    }

    func testAnAnswerIsBelievedOnlyForWhatWasAskedAndNothingElseOnItsWord() {
        var listing = HostSessionListing()
        listing.titles = RemoteTitles(claude: [uuid(1): "Asked", uuid(2): "Not asked"], codex: ["t": "Codex"])
        let kept = HostSessions.restrict(listing, to: HostSessions.TitleRequest(claudeIDs: [uuid(1)], codex: false))
        XCTAssertEqual(kept.titles.claude, [uuid(1): "Asked"])
        XCTAssertTrue(kept.titles.codex.isEmpty, "Codex was not asked")
        XCTAssertEqual(kept.titlesAskedFor, [uuid(1)])
        XCTAssertEqual(HostSessions.restrict(listing, to: nil).titles, RemoteTitles(), "nothing asked, nothing believed")
    }

    // MARK: Reading the titles that were kept

    private func session(_ store: AgentLaneStore) throws -> AgentLaneSession { try XCTUnwrap(store.sessions["r0"]) }

    func testAStatusOnlyAnswerKeepsTheTitlesAndTheirTimeAndTitlesExpireAfterTwoMinutes() throws {
        let store = laptop(rows: 1)
        let mine = record(0)
        let t0 = Date(timeIntervalSince1970: 5_000_000)
        var withTitle = HostSessionListing(records: [mine])
        withTitle.titles = RemoteTitles(claude: [uuid(0): "Renamed there"])
        withTitle.titlesAskedFor = [uuid(0)]
        store.receivedStatus(withTitle, from: "hub-mac", now: t0)
        let row = try session(store)
        show(store, row: 0, record: mine, at: t0)
        XCTAssertNil(row.customTitle)
        store.receivedStatus(HostSessionListing(records: [mine]), from: "hub-mac", now: t0.addingTimeInterval(30))
        show(store, row: 0, record: mine, at: t0.addingTimeInterval(30))
        store.adoptRemoteTitles(now: t0.addingTimeInterval(31))
        store.adoptRemoteTitles(now: t0.addingTimeInterval(31))
        XCTAssertNil(row.customTitle, "a status answer with no titles is not a second read of the old one")
        XCTAssertEqual(store.hostStatus["hub-mac"]?.titleTimes[uuid(0)], t0, "and it did not make the title look newer")
        XCTAssertEqual(store.hostStatus["hub-mac"]?.titles.claude[uuid(0)], "Renamed there", "nor did it clear it")
        store.receivedStatus(HostSessionListing(records: [mine]), from: "hub-mac", now: t0.addingTimeInterval(125))
        show(store, row: 0, record: mine, at: t0.addingTimeInterval(125))
        store.adoptRemoteTitles(now: t0.addingTimeInterval(126))
        XCTAssertNil(row.customTitle, "a title read two minutes ago is not believed, though the status is newer")
        XCTAssertNotNil(store.hostStatus["hub-mac"]?.titles.claude[uuid(0)], "it is kept a while, and only believed while recent")
        var again = HostSessionListing(records: [mine])
        again.titles = RemoteTitles(claude: [uuid(0): "Renamed there"])
        again.titlesAskedFor = [uuid(0)]
        store.receivedStatus(again, from: "hub-mac", now: t0.addingTimeInterval(130))
        show(store, row: 0, record: mine, at: t0.addingTimeInterval(130))
        store.adoptRemoteTitles(now: t0.addingTimeInterval(130))
        XCTAssertEqual(row.customTitle, "Renamed there", "the second read, in a second answer")
    }

    func testATitleKeptFromEarlierIsNotBelievedForARecordThatIsNotInTheNewestAnswerOrNotThatSession() throws {
        let store = laptop(rows: 1)
        let mine = record(0)
        let t0 = Date(timeIntervalSince1970: 5_000_000)
        var first = HostSessionListing(records: [mine])
        first.titles = RemoteTitles(claude: [uuid(0): "Renamed there"])
        first.titlesAskedFor = [uuid(0)]
        store.receivedStatus(first, from: "hub-mac", now: t0)
        let row = try session(store)
        // A newer status answer where the host's record for this row is another session, and a record of this Mac's
        // own that has the old session's id but is not in the answer.
        let moved = record(7, updatedAt: Date(timeIntervalSince1970: 2_000))
        store.receivedStatus(HostSessionListing(records: [moved]), from: "hub-mac", now: t0.addingTimeInterval(30))
        show(store, row: 0, record: moved, at: t0.addingTimeInterval(30))
        var second = HostSessionListing(records: [moved])
        second.titles = RemoteTitles(claude: [uuid(0): "Renamed there"])
        second.titlesAskedFor = [uuid(0)]
        store.receivedStatus(second, from: "hub-mac", now: t0.addingTimeInterval(60))
        show(store, row: 0, record: moved, at: t0.addingTimeInterval(60))
        for step in [61.0, 62] { store.adoptRemoteTitles(now: t0.addingTimeInterval(step)) }
        XCTAssertNil(row.customTitle, "the row now shows another session, so the other one's title is not its own")
        let local = record(0, updatedAt: Date(timeIntervalSince1970: 3_000))
        show(store, row: 0, record: local, at: t0.addingTimeInterval(60))
        var third = HostSessionListing(records: [moved])
        third.titles = RemoteTitles(claude: [uuid(0): "Renamed there"])
        third.titlesAskedFor = [uuid(0)]
        store.receivedStatus(third, from: "hub-mac", now: t0.addingTimeInterval(90))
        show(store, row: 0, record: local, at: t0.addingTimeInterval(90))
        store.adoptRemoteTitles(now: t0.addingTimeInterval(91))
        store.adoptRemoteTitles(now: t0.addingTimeInterval(91))
        XCTAssertNil(row.customTitle, "this Mac's own record of the same id is not in the host's newest answer")
    }

    func testATitleReadMoreThanTwoMinutesAgoIsNeitherBelievedNorCountedAsARead() throws {
        let store = laptop(rows: 1)
        let mine = record(0)
        let t0 = Date(timeIntervalSince1970: 5_000_000)
        var first = HostSessionListing(records: [mine])
        first.titles = RemoteTitles(claude: [uuid(0): "Renamed there"])
        first.titlesAskedFor = [uuid(0)]
        store.receivedStatus(first, from: "hub-mac", now: t0)
        for step in [30.0, 60, 90, 125] { store.receivedStatus(HostSessionListing(records: [mine]), from: "hub-mac", now: t0.addingTimeInterval(step)) }
        show(store, row: 0, record: mine, at: t0.addingTimeInterval(125))
        store.adoptRemoteTitles(now: t0.addingTimeInterval(126))
        XCTAssertNil(store.remoteTitleReadAt["r0"], "a read this old was never used, so it does not count")
        XCTAssertNil(try session(store).customTitle)
    }

    func testAnAnswerThatWasAskedForATitleAndGaveNoneClearsTheOldOne() {
        let store = laptop(rows: 1)
        let t0 = Date(timeIntervalSince1970: 5_000_000)
        var first = HostSessionListing(records: [record(0)])
        first.titles = RemoteTitles(claude: [uuid(0): "Old"])
        first.titlesAskedFor = [uuid(0)]
        store.receivedStatus(first, from: "hub-mac", now: t0)
        var empty = HostSessionListing(records: [record(0)])
        empty.titlesAskedFor = [uuid(0)]
        store.receivedStatus(empty, from: "hub-mac", now: t0.addingTimeInterval(60))
        XCTAssertNil(store.hostStatus["hub-mac"]?.titles.claude[uuid(0)], "asked and not given: no title now")
    }

    func testTitlesTooOldToBelieveAreNotKeptForEver() {
        let store = laptop(rows: 1)
        let t0 = Date(timeIntervalSince1970: 5_000_000)
        var first = HostSessionListing(records: [record(0)])
        first.titles = RemoteTitles(claude: [uuid(0): "Old"])
        first.titlesAskedFor = [uuid(0)]
        store.receivedStatus(first, from: "hub-mac", now: t0)
        store.receivedStatus(HostSessionListing(records: [record(0)]), from: "hub-mac", now: t0.addingTimeInterval(AgentLaneStore.remoteTitleKeep + 1))
        XCTAssertNil(store.hostStatus["hub-mac"]?.titles.claude[uuid(0)])
        XCTAssertNil(store.hostStatus["hub-mac"]?.titleTimes[uuid(0)])
    }
}
