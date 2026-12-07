import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A listing that was cut off or failed is not a listing of nothing, and the feed holds an activity while it runs.
@MainActor
final class PresenceAnswerTests: XCTestCase {
    private func script(_ body: String) throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("presence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("tmux")
        try "#!/bin/sh\n\(body)\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file.path
    }

    func testNoServerIsAnAnswerOfNothing() async throws {
        let source = TmuxPresenceSource(tmux: try script("echo 'no server running on /tmp/x' >&2; exit 1"))
        let answer = await source.answer()
        XCTAssertEqual(answer, [])
    }

    func testAnyOtherFailureIsNoAnswer() async throws {
        let source = TmuxPresenceSource(tmux: try script("echo 'something broke' >&2; exit 1"))
        let answer = await source.answer()
        XCTAssertNil(answer)
    }

    func testAListingCutOffByTheTimeoutIsNoAnswer() async throws {
        let source = TmuxPresenceSource(tmux: try script("sleep 30"), timeout: 0.3)
        let answer = await source.answer()
        XCTAssertNil(answer)
    }

    func testASessionListedIsAnAnswer() async throws {
        let source = TmuxPresenceSource(tmux: try script("printf 'cx-a\\t0\\t/w/a\\t1\\n'"))
        let answer = await source.answer()
        XCTAssertEqual(answer?.map(\.name), ["cx-a"])
    }

    private struct Unknown: LanePresenceSource {
        func sessions() async -> [LanePresence] { [] }
        func answer() async -> [LanePresence]? { nil }
    }

    func testTheFeedDoesNotTakeNoAnswerForNothingRunning() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("presence-feed-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let feed = LaneStatusFeed(directory: LaneStatusDirectory(url: dir), presenceSources: [Unknown()])
        feed.start()
        try await Task.sleep(nanoseconds: 600_000_000)
        feed.stop()
        XCTAssertFalse(feed.presenceAnswered, "launch reattach must not judge rows on a listing that never came")
    }

    func testTheFeedHoldsAnActivityWhileItRunsSoTheAppIsNotNapped() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("presence-activity-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let feed = LaneStatusFeed(directory: LaneStatusDirectory(url: dir))
        XCTAssertNil(feed.activity)
        feed.start()
        XCTAssertNotNil(feed.activity)
        feed.stop()
        XCTAssertNil(feed.activity)
    }
}
