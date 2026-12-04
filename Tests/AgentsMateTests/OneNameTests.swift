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

final class PlaceholderTitlerTests: XCTestCase {
    func testAReplyOfTheRightFormIsKeptAndOthersAreNot() {
        XCTAssertEqual(PlaceholderTitler.clean("Sample · Fix Login Redirect Loop\n", area: "Sample"), "Sample · Fix Login Redirect Loop")
        XCTAssertEqual(PlaceholderTitler.clean("\"Other · Fix Login\"", area: "Sample"), "Sample · Fix Login", "the area is always the row's own")
        XCTAssertEqual(PlaceholderTitler.clean("Fix Login", area: nil), "Fix Login")
        XCTAssertNil(PlaceholderTitler.clean("Fix Login", area: "Sample"))
        XCTAssertNil(PlaceholderTitler.clean("Sample · One Two Three Four Five Six Seven", area: "Sample"))
        XCTAssertNil(PlaceholderTitler.clean("", area: "Sample"))
    }

    func testAStubbedCommandIsRunWithThePromptAndAFailureGivesNothing() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("titler-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let ok = dir.appendingPathComponent("ok.sh"), bad = dir.appendingPathComponent("bad.sh"), slow = dir.appendingPathComponent("slow.sh")
        try "#!/bin/sh\nprintf 'Sample · Fix Login\\n'\n".write(to: ok, atomically: true, encoding: .utf8)
        try "#!/bin/sh\nexit 1\n".write(to: bad, atomically: true, encoding: .utf8)
        try "#!/bin/sh\nexec sleep 30\n".write(to: slow, atomically: true, encoding: .utf8)
        for file in [ok, bad, slow] { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path) }
        let made = await PlaceholderTitler.generator(command: [ok.path])("Sample", "fix the login loop")
        XCTAssertEqual(made, "Sample · Fix Login")
        let failed = await PlaceholderTitler.generator(command: [bad.path])("Sample", "fix the login loop")
        XCTAssertNil(failed)
        let late = await PlaceholderTitler.run(executable: slow, leading: [], prompt: "x", timeout: 1)
        XCTAssertNil(late, "a call that does not finish in time gives nothing")
    }

    func testThePromptCarriesTheAreaAndTheRequestAndAsksForTheForm() {
        let text = PlaceholderTitler.prompt(area: "Sample", request: "fix the login loop")
        XCTAssertTrue(text.contains("Area: Sample") && text.contains("fix the login loop") && text.contains("Area · Short Task Title"))
    }
}
