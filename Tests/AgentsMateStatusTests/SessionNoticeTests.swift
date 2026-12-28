import XCTest
@testable import AgentsMateStatus

final class SessionNoticeTests: XCTestCase {
    private var home: URL!
    private var folder: NoticeDirectory { NoticeDirectory(url: home.appendingPathComponent("agentsmate/notices")) }
    private let one = "11111111-2222-4333-8444-555555555555"
    private let two = "aaaaaaaa-2222-4333-8444-555555555555"
    private let cli = ["CLAUDE_CODE_ENTRYPOINT": "cli"]

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("notices-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: home) }

    private func target(_ id: String, agent: String = "claude") -> SessionNotice.Target {
        .init(card: "hub\u{1}" + id, title: "Lane " + id.prefix(1), agent: agent, conversationID: id)
    }

    private func notice(_ text: String = "It's 20% left; ramp down `now` $HOME", report: Bool = true, agent: String = "claude") -> SessionNotice {
        SessionNotice(text: text, asksForReport: report, targets: [target(one, agent: agent), target(two, agent: agent)])
    }

    /// Put a notice in place the way the board does: with its shell script.
    @discardableResult
    private func write(_ notice: SessionNotice) throws -> String {
        try sh(XCTUnwrap(NoticeDirectory.writeScript(notice, mark: "OK")))
    }

    private func sh(_ script: String) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.environment = ["XDG_STATE_HOME": home.path, "HOME": home.path, "PATH": "/usr/bin:/bin"]
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func hook(_ event: String, _ session: String, extra: [String: Any] = [:]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["hook_event_name": event, "session_id": session].merging(extra) { $1 })
    }

    private func text(_ output: Data?) throws -> String? {
        guard let output else { return nil }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
        return (object["hookSpecificOutput"] as? [String: Any])?["additionalContext"] as? String
    }

    func testTheScriptWritesTheWholeNoticePrivately() throws {
        let notice = notice("Line one's “quote”\nline two $(touch x) \\n %s")
        XCTAssertEqual(try write(notice).trimmingCharacters(in: .newlines), "OK")
        XCTAssertEqual(folder.notices(), [notice])
        let file = folder.url.appendingPathComponent(notice.id + ".json").path
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int, 0o600)
        XCTAssertFalse(FileManager.default.fileExists(atPath: "x"))
    }

    func testEachSessionHearsItOnceAtAStepOrAPrompt() throws {
        try write(notice())
        let first = try text(folder.deliver(hookInput: hook("PostToolUse", one.uppercased()), agent: "claude", environment: cli))
        XCTAssertTrue(try XCTUnwrap(first).contains("It's 20% left; ramp down `now` $HOME"))
        XCTAssertTrue(try XCTUnwrap(first).contains(SessionNotice.reportPrefix))
        XCTAssertNil(try folder.deliver(hookInput: hook("PostToolUse", one), agent: "claude", environment: cli))
        XCTAssertNotNil(try folder.deliver(hookInput: hook("UserPromptSubmit", two), agent: "claude", environment: cli))
    }

    func testToolsRunningTogetherDeliverOnce() throws {
        try write(notice())
        let input = try hook("PostToolUse", one), folder = folder, cli = cli
        let count = NSLock.Counter()
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            if folder.deliver(hookInput: input, agent: "claude", environment: cli) != nil { count.add() }
        }
        XCTAssertEqual(count.value, 1)
    }

    func testWhoIsPassedOver() throws {
        try write(notice())
        XCTAssertNil(try folder.deliver(hookInput: hook("PostToolUse", one, extra: ["agent_id": "sub"]), agent: "claude", environment: cli))
        XCTAssertNil(try folder.deliver(hookInput: hook("UserPromptSubmit", one), agent: "claude", environment: ["CLAUDE_CODE_ENTRYPOINT": "sdk-cli"]))
        XCTAssertNil(try folder.deliver(hookInput: hook("Stop", one), agent: "claude", environment: cli))
        XCTAssertNil(try folder.deliver(hookInput: hook("PostToolUse", UUID().uuidString), agent: "claude", environment: cli))
        XCTAssertNil(try folder.deliver(hookInput: hook("PostToolUse", one), agent: "codex", environment: cli))
        XCTAssertNotNil(try folder.deliver(hookInput: hook("PostToolUse", one), agent: "claude", environment: cli), "none of those used it up")
    }

    func testEndedExpiredAndDecidedAreNotDelivered() throws {
        var ended = notice(); ended.endedAt = Date()
        try write(ended)
        var decided = notice(); decided.decisions[one] = .carryOn
        try write(decided)
        XCTAssertNil(try folder.deliver(hookInput: hook("PostToolUse", one), agent: "claude", environment: cli))
        XCTAssertNil(try folder.deliver(hookInput: hook("PostToolUse", two), agent: "claude",
                                        now: Date().addingTimeInterval(SessionNotice.lifetime + 5), environment: cli))
        XCTAssertNotNil(try folder.deliver(hookInput: hook("PostToolUse", two), agent: "claude", environment: cli))
    }

    func testReportLine() {
        XCTAssertEqual(SessionNotice.report(in: "Done.\n\n**Left to do:** push the branch"), "push the branch")
        XCTAssertEqual(SessionNotice.report(in: "Left to do: old\ntext\n- left to do: `tests`"), "tests")
        XCTAssertNil(SessionNotice.report(in: "There is work left to do: a lot"))
        XCTAssertNil(SessionNotice.report(in: "Left to do:"))
    }

    func testTheBoardReadsBackWhereEachSessionStands() throws {
        let notice = notice()
        try write(notice)
        func boards() throws -> [NoticeBoard] {
            let marks = AgentBoard.Marks()
            let output = try sh(AgentBoard.script(marks: marks, listsApps: false, listsActivity: false))
            let snapshot = try XCTUnwrap(AgentBoard.parse(output, host: "hub", marks: marks))
            return NoticeBoard.boards(from: [snapshot], cards: [card(one, .working), card(two, .idleOrDone)])
        }
        XCTAssertEqual(try boards().first?.rows.map(\.standing), [.atNextStep, .whenNextUsed])
        // A turn that ends before the notice reached the session says nothing about it.
        folder.claudeTurnEnded(hookInput: try hook("Stop", one, extra: ["last_assistant_message": "Left to do: early"]))
        XCTAssertEqual(try boards().first?.rows.first?.standing, .atNextStep)
        _ = try folder.deliver(hookInput: hook("PostToolUse", one), agent: "claude", environment: cli)
        XCTAssertEqual(try boards().first?.rows.first?.standing, .windingDown)
        folder.claudeTurnEnded(hookInput: try hook("Stop", one, extra: ["last_assistant_message": "Paused.\nLeft to do: two tests"]))
        XCTAssertEqual(try boards().first?.rows.first?.standing, .reported("two tests"))
        folder.claudeTurnEnded(hookInput: try hook("Stop", one, extra: ["last_assistant_message": "Sure."]))
        XCTAssertEqual(try boards().first?.rows.first?.standing, .reported("two tests"))
        XCTAssertEqual(try boards().first?.visibleRows.count, 1)
        XCTAssertEqual(try boards().first?.waitingForUse, 1)
        var ended = notice; ended.endedAt = Date()
        try write(ended)
        XCTAssertEqual(try boards().count, 0)
    }

    func testCodexReportsThroughNotify() throws {
        let notice = notice(agent: "codex")
        try write(notice)
        XCTAssertNotNil(try folder.deliver(hookInput: hook("PostToolUse", one), agent: "codex"))
        folder.codexTurnEnded(notifyPayload: try JSONSerialization.data(withJSONObject: [
            "type": "agent-turn-complete", "thread-id": one, "last-assistant-message": "Left to do: nothing"]))
        let receipt = try NoticeDirectory.decodeReceipt(Data(contentsOf: folder.receiptURL(notice, 0)))
        XCTAssertEqual(receipt?.left, "nothing")
    }

    func testAudience() {
        var codex = card(two, .idleOrDone); codex.agent = "codex"
        var lost = card("x", .working); lost.conversationID = nil
        var shell = card("s", .working); shell.agent = nil
        let cards = [card(one, .working), codex, lost, shell, card("old", .notRunning)]
        let all = SessionNotice.audience(cards)
        XCTAssertEqual(all.byHost["hub"]?.map(\.conversationID), [one, two])
        XCTAssertEqual(all.unknown.map(\.id), ["x"])
        XCTAssertEqual(SessionNotice.audience(cards, workingOnly: true).byHost["hub"]?.count, 1)
        XCTAssertEqual(SessionNotice.audience(cards, agent: "codex").byHost["hub"]?.map(\.conversationID), [two])
    }

    private func card(_ id: String, _ column: AgentBoard.Column) -> AgentBoard.Card {
        AgentBoard.Card(id: id, title: id, column: column, state: .idle, host: "hub", seenOn: "hub", agent: "claude",
                        backend: "claude-bg", conversationID: id, attached: false)
    }
}

private extension NSLock {
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }
}
