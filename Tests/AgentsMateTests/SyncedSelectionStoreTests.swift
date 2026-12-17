import XCTest
@testable import AgentsMate

/// The real store: assigning the selection (what a synced selection does) shows a lane's pane but
/// launches nothing, while the person choosing the lane opens it as usual.
@MainActor
final class SyncedSelectionStoreTests: XCTestCase {
    private func makeStore() -> AgentLaneStore {
        let defaults = UserDefaults(suiteName: "agentsmate-synced-selection-\(UUID().uuidString)")!
        let store = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil),
                                   backends: [CommandLaneBackend.shell], statusFeed: nil, defaults: defaults)
        store.add(AgentLane(id: "r", title: "Repo", backendID: "shell", isClosable: false), open: false)
        store.add(AgentLane(id: "s", title: "Other", backendID: "shell", isClosable: false), open: false)
        return store
    }

    func testAssigningTheSelectionStartsNoSession() {
        let store = makeStore()
        store.selectedID = "r"
        XCTAssertEqual(store.selectedID, "r")
        XCTAssertFalse(store.sessions["r"]?.isStarted ?? true, "nothing was launched")
        XCTAssertFalse(store.sessions["r"]?.isAttached ?? true)
        store.selectedID = "s"
        XCTAssertFalse(store.sessions["s"]?.isStarted ?? true)
        XCTAssertFalse(store.sessions["r"]?.isStarted ?? true)
    }

    func testThePersonChoosingTheSameLaneShowsItAndResumeOpensIt() {
        let store = makeStore()
        store.selectedID = "r"
        XCTAssertFalse(store.sessions["r"]?.isAttached ?? true)
        store.open("r", origin: .person)
        XCTAssertFalse(store.sessions["r"]?.isStarted ?? true, "selecting a lane that is not running starts nothing")
        store.openAction("r")
        XCTAssertTrue(store.sessions["r"]?.isAttached ?? false)
        XCTAssertFalse(store.sessions["s"]?.isStarted ?? true)
        store.detachAll()
    }
}
