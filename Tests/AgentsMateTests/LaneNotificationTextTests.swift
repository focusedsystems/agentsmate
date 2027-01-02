import XCTest
@testable import AgentsMate
import AgentsMateStatus

final class LaneNotificationTextTests: XCTestCase {
    private var home: URL!
    private let conversation = "ab12cd34-0000-4000-8000-000000000001"

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("notification-\(UUID().uuidString)", isDirectory: true)
        let url = home!
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    }

    private func write(_ text: String, to path: String) throws {
        let file = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func job(_ fields: String) throws { try write("{\"state\": \"blocked\", \(fields)}", to: "jobs/ab12cd34/state.json") }

    private func say(_ reply: String) throws {
        let content: [String: Any] = ["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": reply]]]]
        let line = String(decoding: try JSONSerialization.data(withJSONObject: content), as: UTF8.self)
        try write(line + "\n", to: "projects/-work-repo/\(conversation).jsonl")
    }

    /// The record Claude's own list gives for a background session that waits.
    private func polled(_ state: String = "blocked") throws -> LaneStatus {
        let list = """
        [{"id": "ab12cd34", "sessionId": "\(conversation)", "cwd": "/work/repo", "name": "Lane one", "kind": "background", "state": "\(state)"}]
        """
        let record = try XCTUnwrap(ClaudeAgentsList.parse(Data(list.utf8), isResting: { _ in false }, hasSubagents: { _ in false },
                                                          isIdleAtPrompt: { _ in false }).first)
        XCTAssertTrue(record.isBackgroundSession)
        return record
    }

    private func body(_ record: LaneStatus?, isLocal: Bool = true, note: String? = nil, summary: String? = nil) -> String {
        LaneNotificationText(record: record, isLocal: isLocal, note: note, summary: summary, state: "Waiting for you",
                             environment: ["CLAUDE_CONFIG_DIR": home.path]).body()
    }

    func testABackgroundSessionSaysTheQuestionInItsJobFile() throws {
        try job(#""needsAsk": {"text": "Sign in again so I can finish?"}, "detail": "waiting on a sign-in""#)
        try say("Something else.")
        XCTAssertEqual(body(try polled()), "Sign in again so I can finish?")
    }

    func testWithoutOneItSaysTheQuestionItsReplyEndsOnOrTheReply() throws {
        try job(#""detail": "design agreed; waiting on an answer""#)
        try say("The design is agreed.\n\nShould the points expire?")
        XCTAssertEqual(body(try polled()), "Should the points expire?")
        try say("**Done**\n\n- Merged.\n- Next: `swift test`\n\n```\nlet last = 1\n```")
        XCTAssertEqual(body(try polled("done")), "Done Merged. Next: swift test")
    }

    func testMarkdownIsPlainText() {
        func said(_ message: String) -> String { body(LaneStatus(agent: "claude", state: .done, message: message, event: "Stop")) }
        XCTAssertEqual(said("**Done** 1. **Long legends** fit ([PR #72](https://example.com/pull/72)), in *one* line"),
                       "Done 1. Long legends fit (PR #72), in one line")
        XCTAssertEqual(said("Merged in [PR #72](https://example.com/pu…"), "Merged in PR #72", "a message cut inside a link")
        XCTAssertEqual(said("Keep snake_case_names and 2 * 3 * 4"), "Keep snake_case_names and 2 * 3 * 4")
        XCTAssertEqual(said("# Result\n\n| a | b |\n|---|---|\n\nAll _good_."), "Result All good.")
    }

    func testWithNoConversationItSaysWhereTheJobStands() throws {
        try job(#""detail": "design agreed; waiting on an answer""#)
        XCTAssertEqual(body(try polled()), "design agreed; waiting on an answer")
    }

    func testTheKindOfSessionIsNeverTheText() throws {
        XCTAssertNil(try polled().said)
        XCTAssertEqual(body(try polled()), "Waiting for you")
        XCTAssertEqual(body(try polled(), note: " ", summary: "Reviewing the plan"), "Reviewing the plan")
        XCTAssertEqual(body(nil), "Waiting for you")
    }

    func testAHooksOwnMessageComesFirstAndAPermissionPromptNeverShowsTheLastReply() throws {
        try say("All tests pass.")
        var record = LaneStatus(agent: "claude", state: .permissionRequested, lane: "one", directory: "/work/repo", sessionID: conversation,
                                message: "Claude needs your permission to use Bash", event: "Notification")
        XCTAssertEqual(body(record), "Claude needs your permission to use Bash")
        record.message = nil
        XCTAssertEqual(body(record), "Waiting for you")
    }

    func testASessionOnAnotherMacReadsNoFileHere() throws {
        try job(#""needsAsk": {"text": "Not this Mac's session?"}"#)
        XCTAssertEqual(body(try polled(), isLocal: false), "Waiting for you")
    }

    func testALongTextIsCutAtAWordOnOneLine() throws {
        try job("\"needsAsk\": {\"text\": \"" + String(repeating: "word ", count: 100) + "\\nend\"}")
        let text = body(try polled())
        XCTAssertLessThanOrEqual(text.count, LaneNotificationText.maxLength)
        XCTAssertTrue(text.hasSuffix("word…"))
    }
}
