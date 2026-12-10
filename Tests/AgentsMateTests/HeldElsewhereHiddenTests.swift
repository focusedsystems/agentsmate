import SwiftUI
import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A row another app on this Mac holds is left out of the sidebar, its counts, the ⌘1–9 keys and the Dock badge, and
/// stays a lane in its place in the shared list. Stores use private preferences; nothing runs and every name is made up.
@MainActor
final class HeldElsewhereHiddenTests: XCTestCase {
    private func makeStore() -> AgentLaneStore {
        let codex = CommandLaneBackend.tmuxLane(id: "cx", displayName: "Cx", command: "cx-wrapper", statusAgent: "codex")
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil)
        config.notifies = false
        let store = AgentLaneStore(configuration: config, backends: [codex], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-heldelsewhere-\(UUID().uuidString)")!)
        store.sessionStartProbeForTests = { _, _ in }
        store.sync(lanes: ["one", "two", "three"].map {
            AgentLane(id: $0, title: $0.capitalized, directory: URL(fileURLWithPath: "/w/\($0)"), backendID: "cx")
        })
        for id in ["one", "two", "three"] { store.layout.setPinned(id, true) }
        return store
    }

    private let other = OpenElsewhere(appName: "Other", bundleID: "com.example.other")

    private func sidebar(_ store: AgentLaneStore) -> [String] {
        AgentLaneSidebar<EmptyView>.visibleLanes(store: store, query: "", filters: []).map(\.id)
    }

    func testARowAnotherAppHoldsIsLeftOutOfTheSidebarAndItsKeys() throws {
        let store = makeStore()
        let before = store.sharedLaneEntries().map(\.id)
        XCTAssertEqual(store.numberedLanes.map(\.id), ["one", "two", "three"])

        try XCTUnwrap(store.sessions["two"]).update(openElsewhere: other)
        XCTAssertEqual(sidebar(store), ["one", "three"])
        XCTAssertEqual(store.numberedLanes.map(\.id), ["one", "three"], "the rows after it take its number")
        XCTAssertEqual(store.lanes.map(\.id).sorted(), ["one", "three", "two"], "nothing is closed")
        XCTAssertEqual(store.sharedLaneEntries().map(\.id), before, "the shared list keeps it in its place")
        XCTAssertTrue(store.layout.pinned.contains("two"), "its pin is kept")

        store.sessions["two"]?.update(openElsewhere: nil)
        XCTAssertEqual(sidebar(store), ["one", "two", "three"], "it comes back where it was")
        XCTAssertEqual(store.numberedLanes.map(\.id), ["one", "two", "three"])
    }

    func testASearchDoesNotBringItBack() throws {
        let store = makeStore()
        try XCTUnwrap(store.sessions["two"]).update(openElsewhere: other)
        XCTAssertEqual(AgentLaneSidebar<EmptyView>.visibleLanes(store: store, query: "Two", filters: []).map(\.id), [])
    }

    func testARowAttachedHereIsNeverLeftOut() throws {
        let store = makeStore()
        let session = try XCTUnwrap(store.sessions["two"])
        session.markStartedForTests()
        session.update(openElsewhere: other)
        XCTAssertTrue(sidebar(store).contains("two"))
    }
}
