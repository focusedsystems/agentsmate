import XCTest
@testable import AgentsMateStatus

final class SessionOpeningTests: XCTestCase {
    private let id = "f0de2c3d-f9b1-4c17-a003-d050ab484282"

    func testARunningSessionIsAttached() {
        XCTAssertEqual(SessionOpening.decide(isRunning: true, canAttach: true, canResume: true), .attach)
        XCTAssertEqual(SessionOpening.decide(isRunning: true, canAttach: true, canResume: false), .attach)
    }

    func testAnEndedSessionWithAConversationIsResumed() {
        XCTAssertEqual(SessionOpening.decide(isRunning: false, canAttach: true, canResume: true), .resume)
        XCTAssertEqual(SessionOpening.decide(isRunning: true, canAttach: false, canResume: true), .resume)
    }

    func testNothingToAttachOrResumeIsAFailureNotAWindow() {
        XCTAssertEqual(SessionOpening.decide(isRunning: false, canAttach: true, canResume: false), .unavailable)
        XCTAssertEqual(SessionOpening.decide(isRunning: false, canAttach: false, canResume: false), .unavailable)
    }

    func testTheResumeLineRunsClaudeInTheFolder() throws {
        let line = try XCTUnwrap(LaneAsk.resumeCommand(agent: "claude", session: id, folder: "/Users/me/work dir",
                                                       host: "mac", isLocal: true))
        XCTAssertTrue(line.hasPrefix("exec /bin/zsh -lc "))
        XCTAssertTrue(line.contains("claude --resume"))
        XCTAssertTrue(line.contains(id))
        XCTAssertTrue(line.contains("work dir"))
        XCTAssertNil(LaneAsk.resumeCommand(agent: "claude", session: "x; rm -rf /", folder: "/a", host: "mac", isLocal: true))
        XCTAssertNil(LaneAsk.resumeCommand(agent: "claude", session: id, folder: "relative", host: "mac", isLocal: true))
        XCTAssertNil(LaneAsk.resumeCommand(agent: "claude", session: nil, folder: "/a", host: "mac", isLocal: true))
    }

    func testTheResumeLineEntersTheFolderAndRunsClaude() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fake-\(UUID().uuidString)")
        let work = dir.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let fake = dir.appendingPathComponent("claude")
        try "#!/bin/sh\necho \"claude $* in $(pwd -P)\"\n".write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let line = try XCTUnwrap(LaneAsk.resumeCommand(agent: "claude", session: id, folder: work.path, host: "mac", isLocal: true))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", line]
        process.environment = ["PATH": dir.path + ":/usr/bin:/bin", "HOME": dir.path, "ZDOTDIR": dir.path]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        process.waitUntilExit()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(text.contains("claude --resume \(id) in "), text)
        XCTAssertTrue(text.contains((work.path as NSString).lastPathComponent), text)
    }

    private func projects(folder: String?, name: String? = nil) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("projects-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("-some-project")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var text = "{\"type\":\"queue-operation\"}\n"
        if let folder { text += "{\"type\":\"user\",\"cwd\":\"\(folder)\"}\n" }
        try text.write(to: dir.appendingPathComponent((name ?? id) + ".jsonl"), atomically: true, encoding: .utf8)
        return root
    }

    func testTheFolderComesFromTheTranscript() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("work-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let root = try projects(folder: work.path)
        XCTAssertEqual(ClaudeConversation.folder(forSession: id, projects: root), work.path)
        XCTAssertEqual(ClaudeConversation.folder(forSession: id.uppercased(), projects: root), work.path)
    }

    func testNoTranscriptOrNoFolderFindsNothing() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("work-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        XCTAssertNil(ClaudeConversation.folder(forSession: id, projects: try projects(folder: work.path, name: "other")))
        XCTAssertNil(ClaudeConversation.folder(forSession: id, projects: try projects(folder: nil)))
        XCTAssertNil(ClaudeConversation.folder(forSession: id, projects: try projects(folder: "/no/such/folder-\(UUID().uuidString)")))
        XCTAssertNil(ClaudeConversation.folder(forSession: "ab12cd34", projects: try projects(folder: work.path)))
        XCTAssertNil(ClaudeConversation.folder(forSession: "../../etc/passwd", projects: try projects(folder: work.path)))
    }
}
