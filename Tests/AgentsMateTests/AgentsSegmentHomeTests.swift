import SwiftUI
import XCTest
@testable import AgentsMate

@MainActor
final class AgentsSegmentHomeTests: XCTestCase {
    private func makeStore(showsHome: Bool = true, lanes: Bool = true) -> AgentLaneStore {
        let defaults = UserDefaults(suiteName: "agentsmate-segment-home-\(UUID().uuidString)")!
        let store = AgentLaneStore(configuration: .init(termProgram: "Test", sessionFileDirectory: nil,
                                                        findsDetachedSessions: false, sharedLanes: nil,
                                                        showsHome: showsHome, launchShows: .selectedLane),
                                   backends: [CommandLaneBackend.shell], statusFeed: nil, defaults: defaults)
        if lanes {
            store.sync(lanes: [AgentLane(id: "a", title: "A", backendID: "shell"),
                               AgentLane(id: "b", title: "B", backendID: "shell")])
        }
        return store
    }

    private func click(_ agent: AgentsToolbarAgent) {
        var selection = "One"
        let binding = Binding(get: { selection }, set: { selection = $0 })
        AgentsSegments.choose(.agents, agent: agent, selection: binding, onSelect: { XCTFail("not a tab") })
    }

    private func assertNothingStarted(_ store: AgentLaneStore, file: StaticString = #filePath, line: UInt = #line) {
        for (id, session) in store.sessions {
            XCTAssertFalse(session.isStarted, "\(id) was started", file: file, line: line)
        }
    }

    func testClickingAgainWhileAgentsShowsShowsAllAgentsAndStartsNothing() {
        let store = makeStore()
        store.selectedID = "b"
        XCTAssertFalse(store.isHomeShown)
        var toggles = 0
        click(AgentsToolbarAgent(isOn: true, store: store) { toggles += 1 })
        XCTAssertTrue(store.isHomeShown)
        XCTAssertEqual(toggles, 0, "Agents mode itself is left as it is")
        XCTAssertEqual(store.selectedID, "b", "the selection is kept")
        assertNothingStarted(store)
    }

    func testClickingAgentsFromAnotherTabEntersWithoutAnyExtraStep() {
        let store = makeStore()
        var toggles = 0
        click(AgentsToolbarAgent(isOn: false, store: store) { toggles += 1 })
        XCTAssertEqual(toggles, 1)
        XCTAssertTrue(store.isHomeShown, "entering has always landed on All Agents")
        assertNothingStarted(store)
    }

    func testClickingAgainDoesNothingWhenTheAppHasNoHome() {
        let store = makeStore(showsHome: false)
        var toggles = 0
        click(AgentsToolbarAgent(isOn: true, store: store) { toggles += 1 })
        XCTAssertFalse(store.isHomeShown)
        XCTAssertEqual(toggles, 0)
        XCTAssertNil(AgentsToolbarAgent(isOn: true, store: store) {}.secondClickHint)
    }

    func testClickingAgainDoesNothingWithoutLanesLikeTheDisabledMenuItem() {
        let store = makeStore(lanes: false)
        click(AgentsToolbarAgent(isOn: true, store: store) {})
        XCTAssertFalse(store.isHomeShown)
        XCTAssertNil(AgentsToolbarAgent(isOn: true, store: store) {}.secondClickHint)
    }

    func testClickingAgainWithoutAStoreDoesNothing() {
        var toggles = 0
        click(AgentsToolbarAgent(isOn: true) { toggles += 1 })
        XCTAssertEqual(toggles, 0)
    }

    func testOnlyTheSelectedAgentsSegmentCarriesTheHint() {
        let store = makeStore()
        let tabs = [CollapsingTab<String>(id: "One", title: "One", systemImage: "circle")]
        let on = AgentsSegments.tabs(agent: AgentsToolbarAgent(isOn: true, store: store) {}, tabs)
        XCTAssertEqual(on.first?.hint, "Click again to show All Agents")
        XCTAssertNil(on.last?.hint)
        let off = AgentsSegments.tabs(agent: AgentsToolbarAgent(isOn: false, store: store) {}, tabs)
        XCTAssertNil(off.first?.hint, "from another tab a click enters Agents, with nothing to explain")
    }
}
