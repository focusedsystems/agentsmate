import XCTest
@testable import AgentsMateStatus

final class AgentBoardTests: XCTestCase {
    private func export(_ bundle: String, rows: [DisplayedExport.Row]) -> DisplayedExport {
        DisplayedExport(app: .init(bundleID: bundle), rows: rows, allAgents: rows)
    }

    func testOneCardPerSessionPreferringTheLocalOwnerCopy() {
        let row = DisplayedExport.Row(title: "Setup", laneID: "a:1", backend: "claude-bg", sessionID: "abc123",
                                      host: "hub", state: .needsYou, column: "needs_you", ownerApp: "app.one")
        var other = row
        other.laneID = "b:1"
        other.ownerApp = "app.one"
        let hub = AgentBoard.HostSnapshot(host: "hub", exports: [export("app.one", rows: [row]), export("app.two", rows: [other])],
                                          runningApps: ["app.one", "app.two"])
        let laptop = AgentBoard.HostSnapshot(host: "laptop", exports: [export("app.one", rows: [row])],
                                             runningApps: ["app.one"])
        let cards = AgentBoard.cards(from: [hub, laptop], localHost: "laptop")
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards[0].seenOn, "laptop")
        XCTAssertEqual(cards[0].app, "app.one")
        XCTAssertEqual(cards[0].column, .needsYou)
    }

    func testExportsOfClosedAppsAreIgnored() {
        let row = DisplayedExport.Row(title: "Old", laneID: "x", backend: "tmux", sessionName: "old", state: .working)
        let snap = AgentBoard.HostSnapshot(host: "hub", exports: [export("app.gone", rows: [row])], runningApps: [])
        XCTAssertTrue(AgentBoard.cards(from: [snap], localHost: "hub").isEmpty)
    }

    func testUnlistedBackgroundSessionsGetTheirOwnCard() {
        let record = LaneStatus(agent: "claude", state: .running, lane: "Loose", directory: "/tmp",
                                sessionID: "11111111-2222-3333-4444-555555555555", message: ClaudeAgentsList.backgroundMessage,
                                event: ClaudeAgentsList.event, updatedAt: Date(), agentID: "loose1")
        let snap = AgentBoard.HostSnapshot(host: "hub", claudeSessions: [record], runningApps: [])
        let cards = AgentBoard.cards(from: [snap], localHost: "hub")
        XCTAssertEqual(cards.count, 1)
        XCTAssertNil(cards[0].app)
        XCTAssertEqual(cards[0].column, .working)
        XCTAssertEqual(cards[0].sessionID, "loose1")
    }

    func testParseNeedsTheEndMarkAndReadsSections() throws {
        let marks = AgentBoard.Marks(nonce: "n")
        let data = try export("app.one", rows: []).encoded()
        let summaries = #"{"K":{"summary":"Doing the thing","generatedAt":"2026-11-25T10:00:00Z","source":"/x/abcdefab-1234-1234-1234-abcdefabcdef.jsonl"}}"#
        let body = [marks.export, String(decoding: data, as: UTF8.self), marks.summariesPrefix, summaries,
                    marks.agents, "[]", marks.apps, "app.one", ""].joined(separator: "\n")
        XCTAssertNil(AgentBoard.parse(body, host: "hub", marks: marks))
        let snap = try XCTUnwrap(AgentBoard.parse(body + marks.end + "\n", host: "hub", marks: marks))
        XCTAssertEqual(snap.exports.count, 1)
        XCTAssertEqual(snap.runningApps, ["app.one"])
        XCTAssertEqual(snap.summaries["abcdefab-1234-1234-1234-abcdefabcdef"]?.text, "Doing the thing")
    }

    func testStopScriptsRefuseUnsafeNames() {
        XCTAssertNil(AgentSessionStop.script(for: .claudeBackground(id: "-rf")))
        XCTAssertNil(AgentSessionStop.script(for: .tmux(name: "a'b")))
        XCTAssertNil(AgentSessionStop.command(script: "true", host: "-oProxyCommand=x"))
        let claude = try? XCTUnwrap(AgentSessionStop.script(for: .claudeBackground(id: "abc123")))
        XCTAssertTrue(claude?.contains("'claude' stop 'abc123'") == true)
        let tmux = AgentSessionStop.script(for: .tmux(name: "lane-a")) ?? ""
        XCTAssertTrue(tmux.contains("-l /exit"))
        XCTAssertTrue(tmux.contains("kill-session -t '=lane-a'"))
    }

    func testLaneRequestRoundTripsAndExpires() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let env = ["XDG_STATE_HOME": dir.path]
        let request = LaneRequest(action: .show, app: "app.one", laneID: "a:1")
        XCTAssertTrue(request.send(environment: env))
        XCTAssertEqual(LaneRequest.take(bundleID: "app.one", environment: env)?.laneID, "a:1")
        XCTAssertNil(LaneRequest.take(bundleID: "app.one", environment: env))
        let old = LaneRequest(action: .close, app: "app.one", at: Date().addingTimeInterval(-600))
        XCTAssertTrue(old.send(environment: env))
        XCTAssertNil(LaneRequest.take(bundleID: "app.one", environment: env))
    }

    private func card(_ title: String, column: String, host: String = "hub", agent: String? = "claude") -> AgentBoard.Card {
        let row = DisplayedExport.Row(title: title, laneID: title, backend: "tmux", agent: agent, sessionName: title,
                                      host: host, state: .working, column: column, ownerApp: "app.one")
        let snap = AgentBoard.HostSnapshot(host: host, exports: [export("app.one", rows: [row])], runningApps: ["app.one"])
        return AgentBoard.cards(from: [snap], localHost: host)[0]
    }

    func testTheBoardKeepsStoppedCardsAndEveryColumn() {
        let cards = [card("run", column: "working"), card("stopped", column: "not_running")]
        let kept = AgentBoard.filter(cards, query: "", host: "", agent: "") { $0 }
        XCTAssertEqual(kept.map(\.title).sorted(), ["run", "stopped"])
        XCTAssertEqual(AgentBoard.columns(kept).map(\.column), AgentBoard.Column.allCases)
        XCTAssertEqual(AgentBoard.columns([]).map(\.column), AgentBoard.Column.allCases)
    }

    func testBoardSearchAndChipsNarrowCardsButNotColumns() {
        let cards = [card("alpha", column: "working"), card("beta", column: "not_running", host: "laptop", agent: "codex")]
        XCTAssertEqual(AgentBoard.filter(cards, query: "bet", host: "", agent: "") { $0 }.map(\.title), ["beta"])
        XCTAssertEqual(AgentBoard.filter(cards, query: "", host: "LAPTOP", agent: "") { $0 }.map(\.title), ["beta"])
        XCTAssertEqual(AgentBoard.filter(cards, query: "", host: "", agent: "claude") { $0 }.map(\.title), ["alpha"])
        let none = AgentBoard.filter(cards, query: "zzz", host: "", agent: "") { $0 }
        XCTAssertEqual(AgentBoard.columns(none).map(\.column), AgentBoard.Column.allCases)
    }

    // MARK: Last active and recap

    private let t1 = Date(timeIntervalSince1970: 1_800_000_000)

    func testAParsedReadCarriesHookRecordsAndTranscriptTimes() throws {
        let marks = AgentBoard.Marks(nonce: "n")
        let record = #"{"agent":"codex","state":"done","lane":"cx-demo","sessionID":"01a00000-0000-7000-8000-000000000001","message":"Done: the demo","event":"agent-turn-complete","updatedAt":"2026-11-25T10:00:00Z"}"#
        let body = [marks.lanes, record, marks.times,
                    "1795000000 /h/.codex/sessions/2026/11/25/rollout-2026-11-25T10-00-00-01a00000-0000-7000-8000-000000000001.jsonl",
                    "not a line", marks.end].joined(separator: "\n") + "\n"
        let snap = try XCTUnwrap(AgentBoard.parse(body, host: "hub", marks: marks))
        XCTAssertEqual(snap.laneRecords.first?.message, "Done: the demo")
        XCTAssertEqual(snap.transcripts?["01a00000-0000-7000-8000-000000000001"]?.modified, Date(timeIntervalSince1970: 1_795_000_000))
        XCTAssertNil(AgentBoard.parse(marks.end + "\n", host: "hub", marks: marks)?.transcripts, "a read that did not look says so")
    }

    func testTheScriptListsActivityOnlyWhenAsked() {
        let marks = AgentBoard.Marks()
        XCTAssertTrue(AgentBoard.script(marks: marks).contains("-name '*.jsonl'"))
        XCTAssertFalse(AgentBoard.script(marks: marks, listsActivity: false).contains("-name '*.jsonl'"))
        XCTAssertTrue(AgentBoard.script(marks: marks, listsActivity: false).contains("lanes/*.json"))
    }

    /// The script itself, run against a folder of its own: every file is read whole, and a file that cannot be read or
    /// is empty does not end the read for those after it.
    func testTheScriptReadsEveryFileAndPassesOverOnesItCannotRead() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("board script \(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let lanes = home.appendingPathComponent("state/agentsmate/lanes", isDirectory: true)
        try FileManager.default.createDirectory(at: lanes, withIntermediateDirectories: true)
        for (file, message) in [("a", "caf\u{e9} \\\\ one"), ("d", "two")] {
            try #"{"agent":"codex",\#n"state":"done","lane":"\#(file)","message":"\#(message)","event":"e","updatedAt":"2026-11-25T10:00:00Z"}"#
                .write(to: lanes.appendingPathComponent(file + ".json"), atomically: true, encoding: .utf8)
        }
        try Data().write(to: lanes.appendingPathComponent("b.json"))
        try FileManager.default.createSymbolicLink(at: lanes.appendingPathComponent("c.json"), withDestinationURL: home.appendingPathComponent("gone"))
        let marks = AgentBoard.Marks()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", AgentBoard.script(marks: marks, listsApps: false, listsActivity: false)]
        process.environment = ["HOME": home.path, "XDG_STATE_HOME": home.appendingPathComponent("state").path, "PATH": "/usr/bin:/bin"]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let snap = try XCTUnwrap(AgentBoard.parse(String(decoding: data, as: UTF8.self), host: "hub", marks: marks))
        XCTAssertEqual(snap.laneRecords.map(\.lane), ["a", "d"])
        XCTAssertEqual(snap.laneRecords.map(\.message), ["caf\u{e9} \\ one", "two"])
        XCTAssertEqual(snap.exports.count, 0)
    }

    func testACodexCardWithNoSummaryGetsItsHooksLastReplyAndLastActiveTime() {
        let row = DisplayedExport.Row(title: "Demo", laneID: "L1", backend: "tmux", agent: "codex", sessionName: "cx-demo",
                                      host: "hub", state: .notAttached)
        let record = LaneStatus(agent: "codex", state: .done, lane: "cx-demo", sessionID: "01A00000-0000-7000-8000-000000000001",
                                message: "**Fixed** the export. Tests pass.", event: "agent-turn-complete", updatedAt: t1)
        let snap = AgentBoard.HostSnapshot(host: "hub", exports: [export("app.one", rows: [row])], runningApps: ["app.one"],
                                           laneRecords: [record])
        let card = AgentBoard.cards(from: [snap], localHost: "hub")[0]
        XCTAssertEqual(card.column, .notRunning)
        XCTAssertEqual(card.lastActiveAt, t1)
        XCTAssertEqual(card.lastReply, "Fixed the export. Tests pass.")
        XCTAssertEqual(card.recap, "Fixed the export. Tests pass.")
    }

    func testTheTranscriptTimeBeatsAnOlderHookRecordAndASummaryBeatsTheReply() {
        let conversation = "01a00000-0000-7000-8000-000000000002"
        let row = DisplayedExport.Row(title: "Demo", laneID: "L1", backend: "tmux", agent: "claude", sessionID: "x1",
                                      attachedSessionID: conversation, sessionName: "demo", host: "hub", state: .idle)
        let record = LaneStatus(agent: "claude", state: .done, lane: "demo", sessionID: conversation, message: "Stopped here",
                                event: "Stop", updatedAt: t1)
        let summary = AgentBoard.Summary(text: "Demo: half done", generatedAt: t1, conversationID: conversation)
        let snap = AgentBoard.HostSnapshot(host: "hub", exports: [export("app.one", rows: [row])], summaries: [conversation: summary],
                                           runningApps: ["app.one"], laneRecords: [record],
                                           transcripts: [conversation: .init(modified: t1.addingTimeInterval(90), path: "/t/x.jsonl")])
        let card = AgentBoard.cards(from: [snap], localHost: "hub")[0]
        XCTAssertEqual(card.lastActiveAt, t1.addingTimeInterval(90))
        XCTAssertNil(card.lastReply)
        XCTAssertEqual(card.recap, "Demo: half done")
        XCTAssertEqual(card.transcriptPath, "/t/x.jsonl")
    }

    func testARecordForAnotherConversationInTheSameTmuxNameIsIgnored() {
        let row = DisplayedExport.Row(title: "Demo", laneID: "L1", backend: "tmux", agent: "claude",
                                      attachedSessionID: "01a00000-0000-7000-8000-00000000000a", sessionName: "demo", host: "hub", state: .idle)
        let record = LaneStatus(agent: "claude", state: .done, lane: "demo", sessionID: "01a00000-0000-7000-8000-00000000000b",
                                message: "An older conversation", event: "Stop", updatedAt: t1)
        let snap = AgentBoard.HostSnapshot(host: "hub", exports: [export("app.one", rows: [row])], runningApps: ["app.one"],
                                           laneRecords: [record])
        let card = AgentBoard.cards(from: [snap], localHost: "hub")[0]
        XCTAssertNil(card.lastActiveAt)
        XCTAssertNil(card.lastReply)
    }

    func testCardsInAColumnSortByLastActiveNewestFirst() {
        func row(_ name: String) -> DisplayedExport.Row {
            DisplayedExport.Row(title: name, laneID: name, backend: "tmux", agent: "codex", sessionName: name, host: "hub", state: .idle)
        }
        func record(_ name: String, _ at: TimeInterval) -> LaneStatus {
            LaneStatus(agent: "codex", state: .done, lane: name, event: "agent-turn-complete", updatedAt: t1.addingTimeInterval(at))
        }
        let snap = AgentBoard.HostSnapshot(host: "hub", exports: [export("app.one", rows: [row("a"), row("b"), row("c")])],
                                           runningApps: ["app.one"], laneRecords: [record("a", 10), record("b", 300), record("c", 100)])
        XCTAssertEqual(AgentBoard.cards(from: [snap], localHost: "hub").map(\.title), ["b", "c", "a"])
    }

    func testARecapLineIsTheFirstSentenceWithoutMarkdownCutAtAWord() {
        XCTAssertEqual(RecapLine.make("## Result\n\n**Merged** the pin PRs. Next is the rebuild."), "Result")
        XCTAssertEqual(RecapLine.make("Merged the four pin pull requests and rebuilt both apps. Next is the rebuild."),
                       "Merged the four pin pull requests and rebuilt both apps")
        XCTAssertNil(RecapLine.make("   \n```\n---"))
        let long = String(repeating: "word ", count: 60)
        let line = RecapLine.make(long)
        XCTAssertLessThanOrEqual(line?.count ?? 999, RecapLine.maxLength)
        XCTAssertTrue(line?.hasSuffix("…") == true)
    }

    func testACodexCardWithAHookRecordGetsItsRolloutTimeEvenWhenStopped() {
        let thread = "01a00000-0000-7000-8000-000000000003"
        let row = DisplayedExport.Row(title: "Demo", laneID: "L1", backend: "tmux", agent: "codex", sessionName: "cx-demo",
                                      host: "hub", state: .notAttached)
        let record = LaneStatus(agent: "codex", state: .done, lane: "cx-demo", sessionID: thread, event: "agent-turn-complete", updatedAt: t1)
        let snap = AgentBoard.HostSnapshot(host: "hub", exports: [export("app.one", rows: [row])], runningApps: ["app.one"],
                                           laneRecords: [record],
                                           transcripts: [thread: .init(modified: t1.addingTimeInterval(600), path: "/t/rollout.jsonl")])
        let card = AgentBoard.cards(from: [snap], localHost: "hub")[0]
        XCTAssertEqual(card.lastActiveAt, t1.addingTimeInterval(600))
        XCTAssertEqual(card.transcriptPath, "/t/rollout.jsonl")
    }

    func testAClaudeStopKeepsItsLastReplyOnADoneRecord() throws {
        let hook = #"{"hook_event_name":"Stop","session_id":"s1","cwd":"/w","last_assistant_message":"Shipped the export. Tests pass.","background_tasks":[]}"#
        let record = try XCTUnwrap(StatusEvents.claude(hookInput: Data(hook.utf8), lane: "demo"))
        XCTAssertEqual(record.state, .done)
        XCTAssertEqual(record.message, "Shipped the export. Tests pass.")
        let asking = #"{"hook_event_name":"Stop","session_id":"s1","last_assistant_message":"Which one should I use?","background_tasks":[]}"#
        XCTAssertEqual(StatusEvents.claude(hookInput: Data(asking.utf8), lane: "demo")?.state, .waitingForInput)
    }

    func testClaudeCodesOwnRecapIsPreferredUntilSomethingNewIsSaid() {
        let reply = #"{"type":"assistant","message":{"content":[{"type":"text","text":"All done here."}]}}"#
        let away = #"{"type":"system","subtype":"away_summary","content":"Export shipped. Next is the rebuild."}"#
        let prompt = #"{"type":"user","message":{"content":"carry on"}}"#
        var transcript = LaneTranscript(path: "", window: nil)
        transcript.consume(Data((reply + "\n" + away + "\n").utf8))
        XCTAssertEqual(transcript.awaySummary, "Export shipped. Next is the rebuild.")
        transcript.consume(Data((prompt + "\n").utf8))
        XCTAssertNil(transcript.awaySummary)
        var card = AgentBoard.Card(id: "a", title: "a", sessionTitle: nil, summary: "Model line", column: .idleOrDone, state: .idle,
                                   app: nil, section: nil, host: "hub", seenOn: "hub", folder: nil, agent: "claude", backend: "tmux",
                                   laneID: nil, sessionID: nil, conversationID: nil, sessionName: nil, updatedAt: nil, attached: false)
        XCTAssertEqual(card.recap, "Model line")
        card.awaySummary = "Export shipped. Next is the rebuild."
        XCTAssertEqual(card.recap, "Export shipped. Next is the rebuild.")
    }
}
