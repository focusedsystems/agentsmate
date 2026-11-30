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

    private let other = "11111111-1111-4111-8111-111111111111"

    private func tempHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("titles-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".local/state/agentsmate/lanes"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude/projects/-work"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }

    /// Runs the real command in a temporary home and returns what it printed.
    private func run(home: URL, ids: [String], codex: Bool = false) throws -> [String] {
        let command = try XCTUnwrap(HostSessions.titlesCommand(.init(claudeIDs: ids, codex: codex)))
        return try TitleScriptRunner.run(command, home: home).lines
    }

    private func transcript(_ home: URL, id: String, project: String = "-work", lines: [String]) throws -> URL {
        let folder = home.appendingPathComponent(".claude/projects/\(project)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("\(id).jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    private let typed = [#"{"type":"custom-title","customTitle":"Typed name","sessionId":"s"}"#,
                         #"{"type":"agent-name","agentName":"Typed name","sessionId":"s"}"#]

    func testTheHostReadsTheFileOfExactlyTheSessionAskedFor() throws {
        let home = try tempHome()
        _ = try transcript(home, id: sid, lines: typed)
        _ = try transcript(home, id: other, lines: [#"{"type":"custom-title","customTitle":"Not asked","sessionId":"s"}"#])
        let titles = HostSessions.parseTitles(try run(home: home, ids: [sid]))
        XCTAssertEqual(titles.claude, [sid: "Typed name"], "the other transcript was not asked for")
        XCTAssertEqual(titles.title(sessionID: sid, agent: "claude"), "Typed name")
        XCTAssertNil(titles.title(sessionID: sid, agent: "codex"), "another agent's table never answers")
    }

    func testNothingIsReadWithNoIdsAndTheStatusFilesAreNeverReadForTitles() throws {
        let home = try tempHome()
        _ = try transcript(home, id: sid, lines: typed)
        let status = home.appendingPathComponent(".local/state/agentsmate/lanes/a.json")
        try #"{"agent":"claude","sessionID":"\#(sid)","transcriptPath":"\#(home.path)/.claude/projects/-work/\#(sid).jsonl"}"#
            .write(to: status, atomically: true, encoding: .utf8)
        XCTAssertNil(HostSessions.titlesCommand(.init(claudeIDs: [], codex: false)), "no ids and no Codex row: nothing to run")
        XCTAssertNil(HostSessions.titlesCommand(.init(claudeIDs: ["../../etc/passwd", "short", sid.uppercased() + "x"], codex: false)),
                     "ids that are not whole session ids are dropped, and then nothing is asked")
        let script = HostSessions.script(HostSessionsConfiguration(claude: "claude", tmux: "tmux"), marks: marks, statusOnly: true)
        XCTAssertFalse(script.contains(marks.titles), "a status ask with no titles asked for has no titles section")
    }

    func testNoMatchSeveralMatchesAndALinkGiveNothing() throws {
        let home = try tempHome()
        XCTAssertTrue(HostSessions.parseTitles(try run(home: home, ids: [sid])).claude.isEmpty, "no file")
        _ = try transcript(home, id: sid, project: "-one", lines: typed)
        _ = try transcript(home, id: sid, project: "-two", lines: typed)
        XCTAssertTrue(HostSessions.parseTitles(try run(home: home, ids: [sid])).claude.isEmpty, "two files for one id: not told which")
        let linked = try tempHome()
        let real = try transcript(linked, id: other, project: "-real", lines: typed)
        try FileManager.default.createDirectory(at: linked.appendingPathComponent(".claude/projects/-link"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linked.appendingPathComponent(".claude/projects/-link/\(sid).jsonl"), withDestinationURL: real)
        XCTAssertTrue(HostSessions.parseTitles(try run(home: linked, ids: [sid])).claude.isEmpty, "a link is not followed")
    }

    func testTheIdsAreCheckedDroppedOnceAndKeptToTheLimit() {
        let ids = (0..<60).map { String(format: "%08x-0000-4000-8000-000000000000", $0) }
        let request = HostSessions.TitleRequest(claudeIDs: [sid, "not an id", sid, "-r", "$(touch x)", sid.uppercased()] + ids, codex: false)
        XCTAssertEqual(request.claudeIDs.first, sid)
        XCTAssertEqual(request.claudeIDs.count, HostSessions.TitleRequest.maximumIDs)
        XCTAssertEqual(Set(request.claudeIDs).count, request.claudeIDs.count, "no repeats")
        XCTAssertTrue(request.claudeIDs.allSatisfy(HostSessions.isValidSessionID))
        XCTAssertTrue(HostSessions.isValidSessionID(sid.uppercased()), "hex digits in either case")
        XCTAssertFalse(HostSessions.isValidSessionID("6db6dcf2-295a-489f-ba55-67beb2d1de6"), "one digit short")
        XCTAssertFalse(HostSessions.isValidSessionID(sid + "\n"))
    }

    func testTheCommandSurvivesBeingQuotedForBothShellsAndGivesBackTheSameText() throws {
        // The text sent to another Mac is a fixed script plus ids that passed the check, quoted as one
        // word for the login shell and again for the `sh` inside it.
        let request = HostSessions.TitleRequest(claudeIDs: [sid, other], codex: true)
        let command = try XCTUnwrap(HostSessions.titlesCommand(request))
        let config = HostSessionsConfiguration(claude: "/opt/it's here/claude", tmux: "/opt/tmux")
        let script = HostSessions.script(config, marks: marks, statusOnly: true, titles: request)
        XCTAssertTrue(script.contains(ShellQuote.quote(command)))
        for outer in ["/bin/sh", "/bin/zsh"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: outer)
            process.arguments = ["-c", "printf '%s' " + ShellQuote.quote(command)]
            let out = Pipe()
            process.standardOutput = out
            try process.run()
            let echoed = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            XCTAssertEqual(echoed, command, "\(outer): the command survives quoting byte for byte")
        }
        XCTAssertTrue(command.contains("'\(sid)'") && command.contains("'\(other)'"), "each id is a quoted word of its own")
    }

    func testATitleClaudeGeneratedIsNotReadAsOnePersonGave() throws {
        let home = try tempHome()
        _ = try transcript(home, id: sid, lines: [#"{"type":"ai-title","aiTitle":"Generated","sessionId":"s"}"#,
                                                  #"{"type":"agent-name","agentName":"Generated","sessionId":"s"}"#])
        XCTAssertTrue(HostSessions.parseTitles(try run(home: home, ids: [sid])).claude.isEmpty)
    }

    func testAnAgentNameWhoseGeneratedTitleLineWasCutOffByTheHostsTailIsNotTaken() {
        let lines = [#"{"type":"agent-name","agentName":"Generated","sessionId":"s"}"#,
                     #"{"type":"custom-title","customTitle":"Typed","sessionId":"s"}"#,
                     #"{"type":"agent-name","agentName":"Typed","sessionId":"s"}"#]
        XCTAssertEqual(HostSessions.parseTitles(["@claude \(sid)"] + [lines[0]]).claude, [:])
        XCTAssertEqual(HostSessions.parseTitles(["@claude \(sid)"] + lines).claude, [sid: "Typed"])
    }

    func testOnlyTheLastTitleLinesOfTheLastQuarterMegabyteAreReadAndLongLinesAreCut() throws {
        let home = try tempHome()
        let old = #"{"type":"custom-title","customTitle":"Too old","sessionId":"s"}"#
        let filler = String(repeating: #"{"type":"queue-operation","pad":"x"}"# + "\n", count: 9_000)
        let long = #"{"type":"custom-title","customTitle":""# + String(repeating: "L", count: 3_000) + #"","sessionId":"s"}"#
        let file = home.appendingPathComponent(".claude/projects/-work/\(sid).jsonl")
        try (old + "\n" + filler + long + "\n").write(to: file, atomically: true, encoding: .utf8)
        let output = try run(home: home, ids: [sid])
        XCTAssertFalse(output.contains { $0.contains("Too old") }, "a title before the last 256 KB is not read")
        XCTAssertTrue(output.allSatisfy { $0.count <= 1000 }, "every line is cut")
    }

    func testCodexNamesComeFromTheIndexOnlyWhenAskedAndAMissingOneIsNotKnown() throws {
        let home = try tempHome()
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try [#"{"id":"t1","thread_name":"First","updated_at":"x"}"#, #"{"id":"t1","thread_name":"Second","updated_at":"y"}"#]
            .joined(separator: "\n").write(to: home.appendingPathComponent(".codex/session_index.jsonl"), atomically: true, encoding: .utf8)
        _ = try transcript(home, id: sid, lines: typed)
        let off = HostSessions.parseTitles(try run(home: home, ids: [sid], codex: false))
        XCTAssertTrue(off.codex.isEmpty, "Codex's index is not read when no Codex row needs it")
        let on = HostSessions.parseTitles(try run(home: home, ids: [], codex: true))
        XCTAssertEqual(on.title(sessionID: "t1", agent: "codex"), "Second")
        XCTAssertNil(on.title(sessionID: "t2", agent: "codex"))
        XCTAssertTrue(on.claude.isEmpty, "and no Claude id asked, none read")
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
        let record = LaneStatus(agent: "claude", state: .done, lane: "x", directory: "/work", sessionID: sid, event: "Stop")
        listing.records = [record]
        let now = Date()
        store.receivedStatus(listing, from: "other-mac", now: now)
        let session = try XCTUnwrap(store.sessions["a"])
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

/// Runs a titles command through `/bin/sh` in a temporary home, with a folder of counting stand-ins as the whole PATH:
/// the only commands it can start are the ones with a stand-in, and each start is written to a log.
enum TitleScriptRunner {
    static func run(_ command: String, home: URL, tools: [String] = ["tail", "awk"]) throws -> (lines: [String], processes: [String]) {
        let bin = home.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let log = home.appendingPathComponent("started.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        for tool in tools {
            let real = ["/usr/bin/\(tool)", "/bin/\(tool)"].first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/\(tool)"
            let wrapper = bin.appendingPathComponent(tool)
            try "#!/bin/sh\necho \(tool) >> \"$STARTED_LOG\"\nexec \(real) \"$@\"\n".write(to: wrapper, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = ["HOME": home.path, "PATH": bin.path, "STARTED_LOG": log.path]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let started = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        return (String(decoding: data, as: UTF8.self).components(separatedBy: "\n"), started)
    }
}
