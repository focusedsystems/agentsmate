import AgentsMateStatus
import Combine
import XCTest
@testable import AgentsMate

/// The search for a duplicate's variant always ends, and never takes a
/// variant that is in use.
@MainActor
final class FreeVariantSearchTests: XCTestCase {
    private func store(_ backend: any LaneBackend, occupied: @escaping @Sendable (String) -> Bool) -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false,
                                                  displayedExportFile: nil)
        config.variantOccupied = { _, name, _ in occupied(name) }
        let store = AgentLaneStore(configuration: config, backends: [backend], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-variant-\(UUID().uuidString)")!)
        store.sync(lanes: [AgentLane(id: "row", title: "Depot", directory: URL(fileURLWithPath: "/w/depot"),
                                     backendID: backend.id)])
        return store
    }

    /// The freeze: the name is the folder's whatever the variant, and a
    /// session already has it.
    func testDuplicateEndsWhenEveryVariantSharesOneTakenName() throws {
        let store = store(ClaudeBackgroundLaneBackend(id: "bg", claude: "/usr/bin/false"), occupied: { $0 == "depot" })
        defer { store.detachAll() }
        let copy = try XCTUnwrap(store.duplicate("row", focus: false)).lane
        XCTAssertNil(copy.variant, "a background copy is named, not numbered")
        XCTAssertTrue(copy.startsNewSession)
        XCTAssertEqual(copy.sessionName, "Depot 2")
        let backend = try XCTUnwrap(store.backend(id: "bg") as? ClaudeBackgroundLaneBackend)
        XCTAssertEqual(backend.resolution(for: copy), .none, "a copy never attaches a running session")
        XCTAssertEqual(try XCTUnwrap(store.duplicate("row", focus: false)).lane.sessionName, "Depot 3")
    }

    func testAnOccupiedCheckThatAlwaysSaysYesStillEnds() throws {
        let store = store(VariantNamedBackend(), occupied: { _ in true })
        defer { store.detachAll() }
        let lane = try XCTUnwrap(store.lanes.first)
        let first = try XCTUnwrap(store.freeVariant(for: lane))
        XCTAssertGreaterThan(try XCTUnwrap(Int(first)), AgentLaneStore.maximumVariant)
    }

    func testAnOccupiedNameIsStillSkippedWhenNamesFollowTheVariant() throws {
        let store = store(VariantNamedBackend(), occupied: { $0 == "depot-2" || $0 == "depot-3" })
        defer { store.detachAll() }
        XCTAssertEqual(store.freeVariant(for: try XCTUnwrap(store.lanes.first)), "4")
    }

    /// Measuring the sidebar header must not redraw what watches the store.
    func testReportingTheSidebarHeaderDoesNotPublishTheStore() {
        let store = store(VariantNamedBackend(), occupied: { _ in false })
        defer { store.detachAll() }
        var storeChanges = 0, edgeChanges = 0
        let a = store.objectWillChange.sink { storeChanges += 1 }
        let b = store.sidebarHeader.objectWillChange.sink { edgeChanges += 1 }
        defer { a.cancel(); b.cancel() }
        for value in [136, 136.5, 136, 136.5, 136] as [CGFloat] { store.sidebarHeader.report(value) }
        store.sidebarHeader.report(.nan)
        XCTAssertEqual(store.sidebarHeader.bottom, 136)
        XCTAssertEqual(edgeChanges, 1, "half-point jitter is not a change")
        store.sidebarHeader.report(150)
        store.sidebarHeader.report(nil)
        store.sidebarHeader.report(nil)
        XCTAssertNil(store.sidebarHeader.bottom)
        XCTAssertEqual(edgeChanges, 3)
        XCTAssertEqual(storeChanges, 0)
    }
}

/// A persistent backend whose session name includes the variant, as tmux's does.
private struct VariantNamedBackend: LaneBackend {
    let id = "named"
    let displayName = "Named"
    var keepsRunningWhenDetached: Bool { true }
    func sessionName(for lane: AgentLane) -> String? {
        (lane.path as NSString).lastPathComponent + (lane.variant.map { "-" + $0 } ?? "")
    }
    func statusMatch(for lane: AgentLane) -> LaneStatusMatch { .none }
    func launch(for lane: AgentLane, shell: String) -> TerminalLaunch {
        TerminalLaunch(executable: "/usr/bin/true", arguments: [], directory: lane.path)
    }
}
