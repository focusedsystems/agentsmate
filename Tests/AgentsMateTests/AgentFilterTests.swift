import XCTest
import SwiftUI
import AgentsMateStatus
@testable import AgentsMate

@MainActor
final class AgentFilterTests: XCTestCase {
    private var cleanup: [() -> Void] = []

    override func tearDown() {
        cleanup.forEach { $0() }
        cleanup = []
        super.tearDown()
    }

    private func lane(_ id: String, backend: String) -> AgentLane {
        AgentLane(id: id, title: "Lane \(id)", directory: URL(fileURLWithPath: "/w/\(id)"), backendID: backend, isClosable: true)
    }

    private func makeStore(lanes: [AgentLane], suite: String = "agentsmate-agentfilter-\(UUID().uuidString)") -> (AgentLaneStore, UserDefaults) {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, notifies: false,
                                                  findsDetachedSessions: false, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "agentfilter.\(UUID().uuidString)."
        let backends = [
            CommandLaneBackend.tmuxLane(id: "cx", displayName: "Cx", command: "codex-wrapper", statusAgent: "codex"),
            CommandLaneBackend.tmuxLane(id: "cl", displayName: "Cl", command: "claude-wrapper", statusAgent: "claude"),
            CommandLaneBackend(id: "sh", displayName: "Shell", command: "zsh", statusAgent: nil),
            CommandLaneBackend(id: "gm", displayName: "Gem", command: "gemini", statusAgent: nil),
        ]
        let defaults = UserDefaults(suiteName: suite)!
        let store = AgentLaneStore(configuration: config, backends: backends, statusFeed: nil, defaults: defaults)
        store.sync(lanes: lanes)
        cleanup.append {
            store.detachAll()
            UserDefaults().removePersistentDomain(forName: suite)
        }
        return (store, defaults)
    }

    private var rows: [AgentLane] {
        [lane("a", backend: "cl"), lane("b", backend: "cx"), lane("c", backend: "sh"), lane("d", backend: "cx"), lane("e", backend: "gm")]
    }

    private func ids(_ store: AgentLaneStore, _ kinds: Set<AgentKindFilter>) -> [String] {
        AgentLaneSidebar<EmptyView>.visibleLanes(store: store, query: "", filters: [], agents: kinds).map(\.id).sorted()
    }

    func testEachKindShowsOnlyItsRows() {
        let (store, _) = makeStore(lanes: rows)
        XCTAssertEqual(ids(store, []), ["a", "b", "c", "d", "e"])
        XCTAssertEqual(ids(store, [.claude]), ["a"])
        XCTAssertEqual(ids(store, [.codex]), ["b", "d"])
        XCTAssertEqual(ids(store, [.other]), ["c", "e"], "a terminal and an agent that is not listed")
        XCTAssertEqual(ids(store, [.local]), [])
    }

    func testSeveralKindsAddUp() {
        let (store, _) = makeStore(lanes: rows)
        XCTAssertEqual(ids(store, [.claude, .codex]), ["a", "b", "d"])
        XCTAssertEqual(ids(store, [.codex, .other]), ["b", "c", "d", "e"])
    }

    func testALocalModelRowIsLocalWhateverItsCommand() {
        let (store, _) = makeStore(lanes: [])
        XCTAssertEqual(store.agentFilterKind(of: lane("x", backend: LocalModels.backendPrefix + "m")), .local)
        XCTAssertEqual(store.agentFilterKind(of: lane("y", backend: "cx")), .codex)
        XCTAssertEqual(AgentKindFilter.kind(agent: nil, isLocalModel: false), .other)
        XCTAssertEqual(AgentKindFilter.kind(agent: "Claude", isLocalModel: false), .claude)
    }

    func testAllClearsTheKindsAndTheValuesAreSaved() {
        let (store, defaults) = makeStore(lanes: rows)
        store.setAgentFilter(.codex, true)
        store.setAgentFilter(.claude, true)
        XCTAssertEqual(store.agentFilterKinds, [.codex, .claude])
        XCTAssertTrue(defaults.bool(forKey: store.keys.agentFilter(.codex)))
        store.clearAgentFilter()
        XCTAssertEqual(store.agentFilterKinds, [])
        XCTAssertFalse(defaults.bool(forKey: store.keys.agentFilter(.codex)))
    }

    func testGroupsLeftEmptyAreHiddenAndTheStatusTotalsStay() {
        let (store, _) = makeStore(lanes: rows)
        store.move("a", to: "Work")
        store.move("b", to: "Play")
        let snapshot = store.listSnapshot
        let visible = Set(ids(store, [.claude]))
        let groups = AgentLaneSidebar<EmptyView>.displayedGroups(snapshot, flat: false, visible: visible, filtering: true)
        XCTAssertFalse(groups.contains { $0.lanes.isEmpty })
        XCTAssertEqual(groups.flatMap(\.lanes).map(\.id), ["a"])
        XCTAssertEqual(store.sidebarLanes.count, 5, "the status counts read every row, not the filtered ones")
    }

    func testTheFilterIsSharedBetweenMacsLikeTheOthers() {
        XCTAssertTrue(SharedLaneList.Filters.names.contains("agentCodex"))
        let (store, defaults) = makeStore(lanes: [])
        store.setAgentFilter(.codex, true)
        XCTAssertEqual(store.sharedFilterValues()["agentCodex"], true)
        XCTAssertEqual(store.sharedFilterValues()["agentClaude"], false)
        let remote = SharedLaneList.Filters(entries: ["agentClaude": .init(on: true, updated: Date())])
        store.applySharedFilters(remote, captured: store.sharedFilterValues())
        XCTAssertTrue(defaults.bool(forKey: store.keys.agentFilter(.claude)))
    }

    func testTheSearchFieldSaysWhatIsFiltered() {
        XCTAssertNil(AgentKindFilter.summary([]))
        XCTAssertEqual(AgentKindFilter.summary([.codex]), "Codex only")
        XCTAssertEqual(AgentKindFilter.summary([.codex, .claude]), "Claude and Codex only")
        XCTAssertEqual(AgentKindFilter.summary([.claude, .codex, .other]), "Claude, Codex and Other only")
    }

    /// Draws the filtered sidebar offscreen, light and dark. Set `AGENTSMATE_RENDER_DIR` to keep the PNGs.
    func testRenderTheFilteredSidebar() throws {
        guard let dir = ProcessInfo.processInfo.environment["AGENTSMATE_RENDER_DIR"] else { return }
        let (store, _) = makeStore(lanes: rows)
        store.move("a", to: "Work")
        store.move("b", to: "Play")
        store.setAgentFilter(.codex, true)
        // The views read the app's standard defaults, as they do in an app.
        let key = store.keys.agentFilter(.codex)
        UserDefaults.standard.set(true, forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for scheme in [ColorScheme.light, .dark] {
            let view = AgentLaneSidebar(store: store).environment(\.colorScheme, scheme)
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            host.frame = NSRect(x: 0, y: 0, width: 300, height: 420)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: true)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("agent-filter-sidebar-\(scheme == .dark ? "dark" : "light").png"))
        }
    }
}
