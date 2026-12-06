import XCTest
@testable import AgentsMate

/// A stopped background session leaves `claude agents --json`, so its full
/// conversation id is read from Claude's job record, which outlives the stop.
final class ConversationIDFromJobTests: XCTestCase {
    private let short = "6c1e81b2"
    private let full = "6c1e81b2-076c-48ba-b8c5-aaf87702b1b9"

    private func backend(job: String?, list: String = "[]") throws -> ClaudeBackgroundLaneBackend {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("am-job-\(UUID().uuidString)")
        let jobs = root.appendingPathComponent("jobs", isDirectory: true)
        try FileManager.default.createDirectory(at: jobs.appendingPathComponent(short), withIntermediateDirectories: true)
        if let job { try Data(job.utf8).write(to: jobs.appendingPathComponent(short).appendingPathComponent("state.json")) }
        var backend = ClaudeBackgroundLaneBackend(id: "bg")
        backend.localHostNames = ["this-mac"]
        backend.agentsListCache = root.appendingPathComponent("claude-agents.json")
        try Data(list.utf8).write(to: backend.agentsListCache)
        backend.jobsFolder = jobs
        return backend
    }

    private func lane() -> AgentLane {
        var lane = AgentLane(id: "row", title: "Row", directory: FileManager.default.temporaryDirectory, backendID: "bg")
        lane.agentSessionID = short
        return lane
    }

    func testAStoppedSessionResumesFromItsJobRecord() throws {
        let backend = try backend(job: #"{"daemonShort":"\#(short)","sessionId":"\#(full)","resumeSessionId":"\#(full)","state":"stopped"}"#)
        XCTAssertEqual(backend.conversationID(for: lane()), full)
        let line = backend.resumeLaunch(for: lane(), shell: "/bin/zsh", stoppingBackground: false).arguments.last ?? ""
        XCTAssertTrue(line.contains("--resume '\(full)'") || line.contains("--resume \(full)"), line)
    }

    func testTheResumeIdWinsOverTheSessionId() throws {
        let other = "11111111-2222-4333-8444-555555555555"
        let backend = try backend(job: #"{"sessionId":"\#(full)","resumeSessionId":"\#(other)"}"#)
        XCTAssertEqual(backend.conversationID(for: lane()), other)
    }

    func testARecordForAnotherShortIdIsIgnored() throws {
        let backend = try backend(job: #"{"daemonShort":"deadbeef","sessionId":"\#(full)"}"#)
        XCTAssertNil(backend.conversationID(for: lane()))
    }

    func testNoRecordAndNoFolderStillSayItIsNotKnown() throws {
        XCTAssertNil(try backend(job: nil).conversationID(for: lane()))
        var none = try backend(job: #"{"sessionId":"\#(full)"}"#)
        none.jobsFolder = nil
        XCTAssertNil(none.conversationID(for: lane()))
    }

    func testAnInvalidIdInTheRecordIsNotUsed() throws {
        XCTAssertNil(try backend(job: #"{"sessionId":"$(touch pwned)"}"#).conversationID(for: lane()))
    }
}
