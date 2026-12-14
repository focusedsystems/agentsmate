import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A conversation belongs to one row. Two Claude background sessions whose job records resume the same conversation are
/// never both resumed: the row of the stopped one attaches the running one. Every name here is made up.
@MainActor
final class OneConversationOneRowTests: XCTestCase {
    private let conversation = "2ef13358-8c7d-4d06-b44d-73227343fa2d"

    private func rig() throws -> (ClaudeBackgroundLaneBackend, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("am-conv-\(UUID().uuidString)")
        let jobs = dir.appendingPathComponent("jobs")
        for (short, state) in [("78aa5798", "running"), ("3d254c85", "blocked")] {
            let folder = jobs.appendingPathComponent(short)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let object: [String: Any] = ["daemonShort": short, "state": state, "sessionId": "\(short)-0000-4000-8000-000000000000",
                                         "resumeSessionId": conversation, "cwd": "/w/docs"]
            try JSONSerialization.data(withJSONObject: object).write(to: folder.appendingPathComponent("state.json"))
        }
        var backend = ClaudeBackgroundLaneBackend(id: "bg", claude: "claude")
        backend.jobsFolder = jobs
        backend.agentsListCache = dir.appendingPathComponent("claude-agents.json")
        backend.startedIDDirectory = dir.appendingPathComponent("started")
        let listing = #"""
        [{"id":"78aa5798","sessionId":"78aa5798-0000-4000-8000-000000000000","name":"Bankers View","cwd":"/w/docs","kind":"background","state":"working"},
         {"id":"3d254c85","sessionId":"3d254c85-0000-4000-8000-000000000000","name":"Views 2","cwd":"/w/docs","kind":"background","state":"blocked"}]
        """#
        try Data(listing.utf8).write(to: backend.agentsListCache)
        return (backend, dir)
    }

    func testTheRunningSessionHoldsTheConversation() throws {
        let (backend, dir) = try rig()
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(backend.liveHolder(ofConversation: conversation, except: "3d254c85"), "78aa5798")
        XCTAssertEqual(backend.liveHolder(ofConversation: conversation, except: "78aa5798"), "3d254c85")
        XCTAssertNil(backend.liveHolder(ofConversation: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", except: nil))
    }

    func testResumingTheStoppedRowAttachesTheRunningSessionAndNeverResumesTwice() throws {
        let (backend, dir) = try rig()
        defer { try? FileManager.default.removeItem(at: dir) }
        var lane = AgentLane(id: "views2", title: "Views 2", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
        lane.agentSessionID = "3d254c85"
        let line = backend.resumeLaunch(for: lane, shell: "/bin/zsh", stoppingBackground: false).arguments.last ?? ""
        XCTAssertTrue(line.contains("attach '78aa5798'") || line.contains("attach 78aa5798"), line)
        XCTAssertFalse(line.contains("--resume"), "the conversation is not resumed a second time: \(line)")
    }

    func testWithNoOtherRunningHolderTheConversationIsResumedAsBefore() throws {
        let (backend, dir) = try rig()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("[]".utf8).write(to: backend.agentsListCache)
        var lane = AgentLane(id: "views2", title: "Views 2", directory: URL(fileURLWithPath: "/w/docs"), backendID: "bg")
        lane.agentSessionID = "3d254c85"
        let line = backend.resumeLaunch(for: lane, shell: "/bin/zsh", stoppingBackground: false).arguments.last ?? ""
        XCTAssertTrue(line.contains("--resume"), line)
    }
}
