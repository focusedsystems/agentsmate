import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// An app that gives one row per folder (`<app>:<path>` ids, no session name of their own) on a tmux lane backend
/// named `cx-<folder>`, with a second lane per folder named by its variant. Stand-ins only: nothing runs.
@MainActor
final class FolderNamedCodexRowTests: XCTestCase {
    private var starts: [String: TerminalLaunch?] = [:]

    private struct Listed: LanePresenceSource {
        var list: [LanePresence]
        func sessions() async -> [LanePresence] { list }
    }

    private func makeStore(presence: [any LanePresenceSource] = [], workspace: URL? = nil) -> AgentLaneStore {
        let name = TmuxLaneSessions.folderSessionName(prefix: "cx-")
        let backend = CommandLaneBackend.tmuxLane(
            id: "app.codex", displayName: "Codex", command: "codex-remote", statusAgent: "codex", variantFlag: "-n",
            variantStatusName: { @Sendable lane in lane.variant == nil ? nil : name(lane) },
            tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"],
                                           isRelevant: { @Sendable session in session.name.hasPrefix("cx-") },
                                           sessionName: name))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("folder-named-\(UUID().uuidString)")
        let suite = "agentsmate-folder-named-\(UUID().uuidString)"
        var config = AgentLaneStore.Configuration(termProgram: "T")
        config.sessionFileDirectory = nil
        config.notifies = false
        config.sharedLanes = nil
        if let workspace { config.workspaceFile = workspace }
        config.defaultsPrefix = "folder-named.\(UUID().uuidString)."
        let feed = LaneStatusFeed(directory: LaneStatusDirectory(url: dir), presenceSources: presence)
        let store = AgentLaneStore(configuration: config, backends: [backend], statusFeed: feed,
                                   defaults: UserDefaults(suiteName: suite)!)
        addTeardownBlock {
            store.detachAll()
            UserDefaults().removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        store.sessionStartProbeForTests = { [unowned self] id, launch in self.starts[id] = .some(launch) }
        return store
    }

    private func lanes() -> [AgentLane] {
        func lane(_ id: String, _ path: String, variant: String? = nil) -> AgentLane {
            var lane = AgentLane(id: id, title: (path as NSString).lastPathComponent, directory: URL(fileURLWithPath: path),
                                 backendID: "app.codex", isClosable: false, statusMatch: nil, section: "Cloud")
            lane.variant = variant
            return lane
        }
        return [lane("app:/w/Cloud", "/w/Cloud"), lane("app:/w/Cloud/Azure", "/w/Cloud/Azure"),
                lane("second", "/w/Cloud/Azure", variant: "800279848"), lane("app:/w/Cloud/Idle", "/w/Cloud/Idle")]
    }

    func testRowsNamedByFolderArePresentAndAttachedWhenPresenceListsThem() throws {
        let store = makeStore()
        store.sync(lanes: lanes())
        _ = store.restoreAtLaunch()
        store.presenceAnswered = true
        store.apply(presence: [LanePresence(name: "cx-cloud", directory: "/w/Cloud", attachedClients: 0, hasAgent: true),
                               LanePresence(name: "cx-azure", directory: "/w/Cloud/Azure", attachedClients: 0, hasAgent: true),
                               LanePresence(name: "cx-azure-800279848", directory: "/w/Cloud/Azure", attachedClients: 0, hasAgent: true)])
        store.reattachOpenLanes()
        for id in ["app:/w/Cloud", "app:/w/Cloud/Azure", "second"] {
            XCTAssertTrue(store.sessions[id]?.isPresent ?? false, "\(id) is running")
        }
        XCTAssertFalse(store.sessions["app:/w/Cloud/Idle"]?.isPresent ?? true)
        XCTAssertEqual(Set(starts.keys), ["app:/w/Cloud", "app:/w/Cloud/Azure", "second"])
        XCTAssertTrue(try XCTUnwrap(starts["second"]??.arguments.last).contains("cx-azure-800279848"))
    }

    func testTheFeedsFirstPresenceAnswerAttachesTheRowsThatAppearedBeforeIt() async throws {
        let store = makeStore(presence: [Listed(list: [
            LanePresence(name: "cx-cloud", directory: "/w/Cloud", attachedClients: 0, hasAgent: true),
            LanePresence(name: "cx-azure", directory: "/w/Cloud/Azure", attachedClients: 0, hasAgent: true)])])
        store.sync(lanes: lanes())
        _ = store.restoreAtLaunch()
        let deadline = Date().addingTimeInterval(5)
        while starts.count < 2, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(Set(starts.keys), ["app:/w/Cloud", "app:/w/Cloud/Azure"])
    }
}
