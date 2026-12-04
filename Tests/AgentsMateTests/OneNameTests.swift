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

final class PlaceholderNameTests: XCTestCase {
    func testPlaceholdersAreFolderNamesCountersIdsAndBareTmuxNames() {
        let folder = "/w/sample-app"
        for name in ["sample-app", "Sample App", "sample-app-33", "sample-app-688026163", "sample-app 4", "cx-sample", "sample-app-0a1b2c3d", ""] {
            XCTAssertTrue(PlaceholderName.isPlaceholder(name, folder: folder), name)
        }
        for name in ["Sample · Fix Login Redirect", "sample-app-extras", "Release Pipeline", "sample-app-2x"] {
            XCTAssertFalse(PlaceholderName.isPlaceholder(name, folder: folder), name)
        }
    }

    func testATitleComesFromTheFirstRequestAndSaysNothingForACommand() {
        XCTAssertEqual(PlaceholderName.title(fromPrompt: "please fix the login redirect loop on the settings page. thanks"),
                       "Fix The Login Redirect Loop On The")
        XCTAssertNil(PlaceholderName.title(fromPrompt: "/clear"))
        XCTAssertNil(PlaceholderName.title(fromPrompt: "yes"))
        XCTAssertEqual(PlaceholderName.compose(area: "Sample", title: "Fix Login"), "Sample · Fix Login")
        XCTAssertEqual(PlaceholderName.compose(area: nil, title: "Fix Login"), "Fix Login")
    }

    func testACodexThreadIsNamedInItsIndexWithoutTouchingOthers() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("codex-index-\(UUID().uuidString).jsonl")
        let other = UUID().uuidString.lowercased(), mine = UUID().uuidString.lowercased()
        try "{\"id\":\"\(other)\",\"thread_name\":\"Other\",\"updated_at\":\"2026-01-01T00:00:00Z\"}".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertTrue(SessionTitle.renameCodexThread(id: mine, to: "Sample · New Name", index: file))
        let names = SessionTitle.codexNames(in: file)
        XCTAssertEqual(names[mine], "Sample · New Name")
        XCTAssertEqual(names[other], "Other")
        XCTAssertFalse(SessionTitle.renameCodexThread(id: "not-an-id", to: "x", index: file))
        XCTAssertFalse(SessionTitle.renameCodexThread(id: mine, to: "x", index: file.appendingPathExtension("none")))
    }
}
