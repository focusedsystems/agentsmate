import XCTest
import AgentsMateStatus
@testable import AgentsMate

private func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + seconds) }

private func lane(_ id: String = "1", title: String? = nil, named: TimeInterval? = nil, pinned: Bool? = nil,
                  updated: TimeInterval) -> SharedLaneList.Lane {
    SharedLaneList.Lane(id: id, title: title, directory: "~/work", backendID: "w", command: "lane-wrapper",
                        variantFlag: "-n", variant: "v\(id)", pinned: pinned, titleUpdated: named.map(date),
                        order: 0, updated: date(updated))
}

final class NameMergeTests: XCTestCase {
    private func merged(_ copies: [SharedLaneList.Lane], now: TimeInterval = 1000) -> SharedLaneList.Lane? {
        SharedLaneList.merge(copies.map { SharedLaneList(lanes: [$0]) }, now: date(now)).lane("1")
    }

    func testANewerNameSurvivesAPinMadeElsewhereWithTheOldName() {
        let renamed = lane(title: "New", named: 50, updated: 50)
        let pinned = lane(title: "Old", named: 10, pinned: true, updated: 60)
        for copies in [[renamed, pinned], [pinned, renamed]] {
            let result = merged(copies)
            XCTAssertEqual(result?.title, "New")
            XCTAssertEqual(result?.pinned, true, "the rest of the lane still follows the newest copy")
        }
    }

    func testACopyWithNoTimeForItsNameNeverBeatsOneWithATime() {
        let old = lane(title: "Old", updated: 90)
        let named = lane(title: "Named", named: 5, updated: 10)
        XCTAssertEqual(merged([old, named])?.title, "Named")
        XCTAssertEqual(merged([named, old])?.title, "Named")
        let bare = merged([lane(title: "A", updated: 10), lane(title: "B", updated: 20)])
        XCTAssertEqual(bare?.title, "B", "with no times at all the newest copy of the lane decides, as before")
        XCTAssertNil(bare?.titleUpdated)
    }

    func testTheSameTimeGivesEveryMacTheSameName() {
        let a = lane(title: "Alpha", named: 30, updated: 30)
        let b = lane(title: "Beta", named: 30, updated: 31)
        XCTAssertEqual(merged([a, b])?.title, "Beta")
        XCTAssertEqual(merged([b, a])?.title, "Beta")
        XCTAssertEqual(merged([lane(title: nil, named: 30, updated: 30), a])?.title, "Alpha")
    }

    func testClearingANameIsAChange() {
        let cleared = lane(title: nil, named: 40, updated: 40)
        let named = lane(title: "Name", named: 20, updated: 50)
        XCTAssertNil(merged([cleared, named])?.title)
        XCTAssertEqual(merged([cleared, named])?.titleUpdated, date(40))
    }

    func testAClockRunningFarAheadCannotHoldANameForLong() {
        let fast = lane(title: "Fast", named: 100_000, updated: 10)
        let later = lane(title: "Later", named: 1000 + SharedLaneList.maxClockSkew + 1, updated: 10)
        XCTAssertEqual(merged([fast, later], now: 1000)?.title, "Later", "past the allowed skew both count as the same time, and the greater name wins")
        XCTAssertEqual(merged([fast], now: 1000)?.titleUpdated, date(1000 + SharedLaneList.maxClockSkew))
    }

    func testTheFieldIsOptionalInTheFile() throws {
        let old = Data(#"{"version":1,"lanes":[{"id":"1","backendID":"w","title":"T","order":0,"updated":"2026-01-01T00:00:00Z"}],"closed":[],"restore":true}"#.utf8)
        let list = try SharedLaneList.decode(old)
        XCTAssertNil(list.lane("1")?.titleUpdated)
        XCTAssertFalse(String(decoding: try list.encoded(), as: UTF8.self).contains("titleUpdated"))
        let withTime = SharedLaneList(lanes: [lane(title: "T", named: 5, updated: 5)])
        let back = try SharedLaneList.decode(try withTime.encoded())
        XCTAssertEqual(back.lane("1")?.titleUpdated, date(5))
    }

    func testAnOldBuildThatDropsTheTimeCannotStopTheNewestNameFromWinning() {
        // The hub's copy lost its time when an old build rewrote it with a stale name.
        let rewritten = lane(title: "Stale", updated: 500)
        let mine = lane(title: "Mine", named: 400, updated: 400)
        XCTAssertEqual(merged([rewritten, mine])?.title, "Mine")
    }

    func testAPinHereWithTheNameThisMacLastSawKeepsTheNewerNameFromTheHub() {
        let base = SharedLaneList(lanes: [lane(title: "Old", named: 10, updated: 10)])
        let remote = SharedLaneList(lanes: [lane(title: "New", named: 50, updated: 50)])
        var pinnedHere = lane(title: "Old", pinned: true, updated: 0)
        pinnedHere.titleUpdated = nil
        let result = SharedLaneList.reconcile(local: [pinnedHere], base: base, remote: remote, closing: [], now: date(100))
        XCTAssertEqual(result.lane("1")?.title, "New")
        XCTAssertEqual(result.lane("1")?.pinned, true)
    }

    func testARenameMadeOfflineIsTimedWhenMadeNotWhenSynced() {
        let base = SharedLaneList(lanes: [lane(title: "Old", named: 10, updated: 10)])
        let remote = SharedLaneList(lanes: [lane(title: "Other Mac", named: 300, updated: 300)])
        let offline = lane(title: "Offline", named: 200, updated: 0)
        let result = SharedLaneList.reconcile(local: [offline], base: base, remote: remote, closing: [], now: date(1000))
        XCTAssertEqual(result.lane("1")?.title, "Other Mac", "the other Mac renamed later, though this one synced last")
        let sooner = lane(title: "Offline", named: 400, updated: 0)
        XCTAssertEqual(SharedLaneList.reconcile(local: [sooner], base: base, remote: remote, closing: [], now: date(1000)).lane("1")?.title, "Offline")
    }

    func testAChangedNameWithNoTimeIsTimedNow() {
        let base = SharedLaneList(lanes: [lane(title: "Old", named: 10, updated: 10)])
        let result = SharedLaneList.reconcile(local: [lane(title: "Fresh", updated: 0)], base: base, remote: base, closing: [], now: date(100))
        XCTAssertEqual(result.lane("1")?.titleUpdated, date(100))
    }
}

final class SessionOrRowWinsTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 2_000_000)

    func testASessionRenamedAfterTheRowWinsAndTheQueuedNameIsNotTypedOverIt() {
        var sync = LaneTitleSync(acknowledged: "Old")
        sync.rowRenamed(to: "Row name")
        XCTAssertNil(sync.observe(title: "Old", rowName: "Row name", now: t0))
        XCTAssertTrue(sync.hasPending)
        XCTAssertNil(sync.observe(title: "Session name", rowName: "Row name", now: t0))
        XCTAssertTrue(sync.hasPending, "one read is not enough")
        XCTAssertEqual(sync.observe(title: "Session name", rowName: "Row name", now: t0), "Session name")
        XCTAssertFalse(sync.hasPending, "the session's own newer rename wins")
    }

    func testASessionTitleThatWasNeverSeenUnchangedDoesNotBeatTheRow() {
        var sync = LaneTitleSync()
        sync.rowRenamed(to: "Row name")
        for _ in 0..<3 { XCTAssertNil(sync.observe(title: "Something", rowName: "Row name", now: t0)) }
        XCTAssertTrue(sync.hasPending, "it may be older than the row's rename, so the row keeps its name")
    }

    func testANameFromAnotherMacIsNotUndoneByTheTitleTheSessionAlreadyHad() {
        var sync = LaneTitleSync()
        sync.nameSetElsewhere(sessionTitle: nil)
        for _ in 0..<3 { XCTAssertNil(sync.observe(title: "Old session title", rowName: "Named elsewhere", now: t0)) }
        XCTAssertNil(sync.observe(title: "Changed in the session", rowName: "Named elsewhere", now: t0))
        XCTAssertEqual(sync.observe(title: "Changed in the session", rowName: "Named elsewhere", now: t0), "Changed in the session")
        var known = LaneTitleSync()
        known.nameSetElsewhere(sessionTitle: "Known")
        for _ in 0..<3 { XCTAssertNil(known.observe(title: "Known", rowName: "Named elsewhere", now: t0)) }
    }
}

final class RemoteTitleTests: XCTestCase {
    private let marks = HostSessions.Marks(nonce: "n0nce")
    private let sid = "6db6dcf2-295a-489f-ba55-67beb2d1de68"

    private func tempHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("titles-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".local/state/agentsmate/lanes"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude/projects/-work"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }

    private func run(home: URL) throws -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", HostSessions.titlesCommand]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
    }

    private func record(_ home: URL, name: String, agent: String = "claude", id: String, path: String) throws {
        let json = #"{"agent":"\#(agent)","directory":"/work","event":"Stop","lane":"x","sessionID":"\#(id)","state":"done","transcriptPath":"\#(path)","updatedAt":"2026-01-01T00:00:00Z"}"#
        try json.write(to: home.appendingPathComponent(".local/state/agentsmate/lanes/\(name).json"), atomically: true, encoding: .utf8)
    }

    func testTheHostsOwnFilesGiveTheTitleForExactlyThatSession() throws {
        let home = try tempHome()
        let file = home.appendingPathComponent(".claude/projects/-work/\(sid).jsonl")
        let lines = [
            #"{"type":"custom-title","customTitle":"Typed name","sessionId":"s"}"#,
            #"{"type":"agent-name","agentName":"Typed name","sessionId":"s"}"#,
        ].joined(separator: "\n") + "\n"
        try lines.write(to: file, atomically: true, encoding: .utf8)
        try record(home, name: "a", id: sid, path: file.path)
        // A record whose path is outside the projects folder, or climbs out of it, is never read.
        try record(home, name: "b", id: "11111111-1111-1111-1111-111111111111", path: "/etc/passwd")
        try record(home, name: "c", id: "22222222-2222-2222-2222-222222222222",
                   path: home.path + "/.claude/projects/../../x/22222222-2222-2222-2222-222222222222.jsonl")
        let output = try run(home: home)
        let titles = HostSessions.parseTitles(output)
        XCTAssertEqual(titles.claude, [sid: "Typed name"])
        XCTAssertEqual(titles.title(sessionID: sid, agent: "claude"), "Typed name")
        XCTAssertNil(titles.title(sessionID: sid, agent: "codex"), "another agent's table never answers")
    }

    func testNothingInTheRemoteCommandComesFromARecordAndTheWholeScriptIsQuotedOnce() throws {
        // The text sent to another Mac is this fixed script, quoted as one word; a session id,
        // a path or a title read from a record or a file is only ever data the script prints.
        let config = HostSessionsConfiguration(claude: "/opt/it's here/claude", tmux: "/opt/tmux")
        let script = HostSessions.script(config, marks: marks, statusOnly: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf '%s' " + ShellQuote.quote(HostSessions.titlesCommand)]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let echoed = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(echoed, HostSessions.titlesCommand, "the snippet survives quoting byte for byte")
        XCTAssertTrue(script.contains(ShellQuote.quote(HostSessions.titlesCommand)))
    }

    func testATitleClaudeGeneratedIsNotReadAsOnePersonGave() throws {
        let home = try tempHome()
        let file = home.appendingPathComponent(".claude/projects/-work/\(sid).jsonl")
        try [#"{"type":"ai-title","aiTitle":"Generated","sessionId":"s"}"#,
             #"{"type":"agent-name","agentName":"Generated","sessionId":"s"}"#].joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        try record(home, name: "a", id: sid, path: file.path)
        XCTAssertTrue(HostSessions.parseTitles(try run(home: home)).claude.isEmpty)
    }

    func testAnAgentNameWhoseGeneratedTitleLineWasCutOffByTheHostsTailIsNotTaken() {
        let lines = [#"{"type":"agent-name","agentName":"Generated","sessionId":"s"}"#,
                     #"{"type":"custom-title","customTitle":"Typed","sessionId":"s"}"#,
                     #"{"type":"agent-name","agentName":"Typed","sessionId":"s"}"#]
        XCTAssertEqual(HostSessions.parseTitles(["@claude \(sid)"] + [lines[0]]).claude, [:])
        XCTAssertEqual(HostSessions.parseTitles(["@claude \(sid)"] + lines).claude, [sid: "Typed"])
    }

    func testCodexNamesComeFromTheIndexAndAMissingOneIsNotKnown() throws {
        let home = try tempHome()
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try [#"{"id":"t1","thread_name":"First","updated_at":"x"}"#, #"{"id":"t1","thread_name":"Second","updated_at":"y"}"#]
            .joined(separator: "\n").write(to: home.appendingPathComponent(".codex/session_index.jsonl"), atomically: true, encoding: .utf8)
        let titles = HostSessions.parseTitles(try run(home: home))
        XCTAssertEqual(titles.title(sessionID: "t1", agent: "codex"), "Second")
        XCTAssertNil(titles.title(sessionID: "t2", agent: "codex"))
    }

    func testTheAnswerCarriesTitlesAndAnOlderAnswerWithoutThemStillReads() throws {
        let body = [
            "[]", "", marks.tmux, "main", "", marks.bindings, "", marks.records, "", marks.titles,
            "@claude \(sid)", #"{"type":"custom-title","customTitle":"From host","sessionId":"s"}"#,
            "", marks.status + "0", marks.end,
        ].joined(separator: "\n")
        let listing = try XCTUnwrap(HostSessions.parse(body, marks: marks))
        XCTAssertEqual(listing.titles.claude[sid], "From host")
        let without = body.components(separatedBy: "\n").filter { $0 != marks.titles && !$0.hasPrefix("@claude") && !$0.contains("customTitle") }
            .joined(separator: "\n")
        XCTAssertEqual(try XCTUnwrap(HostSessions.parse(without, marks: marks)).titles, RemoteTitles())
    }

    @MainActor
    func testARowTakesTheOtherMacsTitleForItsExactSessionOnlyWhileTheAnswerIsRecent() throws {
        let defaults = UserDefaults(suiteName: "remote-title-\(UUID().uuidString)")!
        let store = AgentLaneStore(configuration: .init(termProgram: "test", sessionFileDirectory: nil, summaryCacheFile: nil,
                                                        pullRequestLedgerFile: nil, pullRequestSeedFile: nil),
                                   backends: [CommandLaneBackend(id: "claude", displayName: "Claude", command: "claude")],
                                   statusFeed: nil, defaults: defaults)
        store.sync(lanes: [AgentLane(id: "a", title: "A", backendID: "claude")])
        var listing = HostSessionListing()
        listing.titles = RemoteTitles(claude: [sid: "Renamed there", "other-session": "Not mine"])
        let now = Date()
        store.receivedStatus(listing, from: "other-mac", now: now)
        let session = try XCTUnwrap(store.sessions["a"])
        let record = LaneStatus(agent: "claude", state: .done, lane: "x", directory: "/work", sessionID: sid, event: "Stop")
        session.update(record: record, polled: nil, remote: .init(host: "other-mac", at: now, known: true, alive: true))
        store.adoptRemoteTitles(now: now.addingTimeInterval(HostSessionsTitleAge.tooOld + 1))
        store.adoptRemoteTitles(now: now.addingTimeInterval(HostSessionsTitleAge.tooOld + 1))
        XCTAssertNil(session.customTitle, "an old answer is not believed")
        store.adoptRemoteTitles(now: now)
        store.adoptRemoteTitles(now: now)
        XCTAssertNil(session.customTitle, "one answer is one read, however often the rows are swept")
        let next = now.addingTimeInterval(30)
        store.receivedStatus(listing, from: "other-mac", now: next)
        session.update(record: record, polled: nil, remote: .init(host: "other-mac", at: next, known: true, alive: true))
        store.adoptRemoteTitles(now: next)
        XCTAssertEqual(session.customTitle, "Renamed there", "the same title in a second answer")
        XCTAssertFalse(session.titleSync.hasPending)
    }
}

private enum HostSessionsTitleAge { static let tooOld: TimeInterval = 120 }
