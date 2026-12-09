import AppKit
import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// Clicking a stopped workspace whose row is a Claude background session: the row is selected at once, and its conversation
/// is continued in the background by its exact id. Stand-ins only: nothing is started.
@MainActor
final class WorkspaceClickClaudeTests: XCTestCase {
    private var folder: URL!
    private var launches: [String] = []
    private let full = "11111111-2222-4333-8444-555555555555"

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ws-click-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder!
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    }

    func testClickingAStoppedClaudeWorkspaceSelectsItAtOnceAndContinuesIt() async throws {
        var claude = ClaudeBackgroundLaneBackend(id: "bg", claude: "/usr/bin/true")
        claude.agentsListCache = folder.appendingPathComponent("agents.json")
        claude.startedIDDirectory = folder.appendingPathComponent("started", isDirectory: true)
        let jobs = folder.appendingPathComponent("jobs/aaaa1111", isDirectory: true)
        try FileManager.default.createDirectory(at: jobs, withIntermediateDirectories: true)
        try "{\"daemonShort\":\"aaaa1111\",\"resumeSessionId\":\"\(full)\"}".write(to: jobs.appendingPathComponent("state.json"), atomically: true, encoding: .utf8)
        claude.jobsFolder = folder.appendingPathComponent("jobs", isDirectory: true)
        let docs = URL(fileURLWithPath: "/w/docs", isDirectory: true)
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil)
        config.workspaces = { [.init(id: "docs", name: "Docs", folder: docs, section: nil)] }
        let store = AgentLaneStore(configuration: config, backends: [claude], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-ws-click-\(UUID().uuidString)")!)
        store.sessionStartProbeForTests = { [unowned self] _, launch in
            self.launches.append(launch?.arguments.joined(separator: " ") ?? "<backend's own>")
        }
        let done = try JSONSerialization.data(withJSONObject: [["id": "aaaa1111", "kind": "background", "state": "done", "sessionId": full]])
        store.claudeListForTests = { _ in done }
        var row = AgentLane(id: "row", title: "Docs", directory: docs, backendID: "bg", isClosable: true)
        row.agentSessionID = "aaaa1111"
        row.agentConversationID = full
        store.add(row, open: false)
        store.selectedID = nil

        let menu = NewSessionMenuBuilder.makeMenu(store: store, scope: .all, group: LaneGroup(section: nil, lanes: []))
        let item = try XCTUnwrap(menu.items.first { ($0.representedObject as? WorkspaceEntryBox) != nil && !$0.isAlternate })
        _ = (item.target as? NSObject)?.perform(item.action!, with: item)

        XCTAssertEqual(store.selectedID, "row", "the click shows the row before anything is resumed")
        for _ in 0..<250 where launches.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(launches.first?.contains("--resume") == true, launches.first ?? "no launch")
        store.detachAll()
    }
}
