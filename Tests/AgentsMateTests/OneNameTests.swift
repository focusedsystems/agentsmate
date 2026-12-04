import XCTest
@testable import AgentsMate

/// One name per lane: what the row says when a rename is queued, and which name a found row shows. Every name is made up.
@MainActor
final class OneNameTests: XCTestCase {
    func testAQueuedRenameSaysItIsQueuedAndNeverThatItWaits() {
        let outcomes: [AgentRenameOutcome] = [.notAttached, .agentNotInForeground, .busy, .askingPermission,
                                              .inputNotEmpty, .inputUnknown, .cannotSendThroughTmux]
        for outcome in outcomes {
            let notice = outcome.notice ?? ""
            XCTAssertTrue(notice.hasPrefix("Rename queued: "), notice)
            XCTAssertFalse(notice.contains("waits"), notice)
        }
        XCTAssertNil(AgentRenameOutcome.sent.notice)
    }

    func testAFoundCodexRowShowsTheThreadNameNotTheTmuxName() {
        let backend = CommandLaneBackend.tmuxLane(
            id: "cx", displayName: "Cx", command: "cx-wrapper", statusAgent: "codex",
            tmuxSessions: TmuxLaneSessions(sessionName: { @Sendable lane in lane.sessionName }))
        let lane = AgentLane(id: "found", title: "cx-sample", directory: URL(fileURLWithPath: "/w/sample"), backendID: "cx",
                             isClosable: false)
        let session = AgentLaneSession(lane: lane, backend: backend)
        XCTAssertEqual(session.title, "cx-sample")
        session.update(sessionTitle: "Sample thread")
        XCTAssertEqual(session.title, "Sample thread")
        session.customTitle = "Mine"
        XCTAssertEqual(session.title, "Mine", "a name the person gave still wins")
    }
}
