import XCTest
@testable import AgentsMate

@MainActor
final class FreshVariantTests: XCTestCase {
    private func backend() -> CommandLaneBackend {
        .tmuxLane(id: "app.codex", displayName: "Codex", command: "codex-remote", statusAgent: "codex", variantFlag: "-n",
                  tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-")))
    }

    private func store(occupied: (@Sendable (String, String, String?) -> Bool)? = nil) -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false,
                                                  displayedExportFile: nil)
        config.variantOccupied = occupied
        let store = AgentLaneStore(configuration: config, backends: [backend()], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-fresh-\(UUID().uuidString)")!)
        store.sync(lanes: [AgentLane(id: "row", title: "Orchard", directory: URL(fileURLWithPath: "/w/Orchard"), backendID: "app.codex")])
        return store
    }

    func testAVariantWhoseSessionIsLiveElsewhereIsSkipped() throws {
        let base = "cx-" + (store().lanes[0].path as NSString).lastPathComponent.lowercased()
        let store = store { _, name, _ in name == "\(base)-1000002" }
        store.variantNumberSource = countingVariants()
        XCTAssertEqual(try XCTUnwrap(store.duplicate("row", focus: false)).lane.variant, "1000003")
        store.detachAll()
    }

    func testAVariantAResumeEntryStillNamesIsSkipped() throws {
        let base = "cx-" + (store().lanes[0].path as NSString).lastPathComponent.lowercased()
        let ledger: Set<String> = ["\(base)-1000002", "\(base)-1000003"]
        let store = store { _, name, host in ledger.contains(name) && host == nil }
        store.variantNumberSource = countingVariants()
        XCTAssertEqual(try XCTUnwrap(store.duplicate("row", focus: false)).lane.variant, "1000004")
        store.detachAll()
    }

    func testAClosedLanesVariantIsNotReused() throws {
        let store = store()
        // The source offers the closed lane's number again before a new one.
        var offers = [1_000_002, 1_000_002, 1_000_003]
        store.variantNumberSource = { offers.isEmpty ? 9_000_000 : offers.removeFirst() }
        let first = try XCTUnwrap(store.duplicate("row", focus: false))
        XCTAssertEqual(first.lane.variant, "1000002")
        store.close(first.lane.id)
        XCTAssertEqual(try XCTUnwrap(store.duplicate("row", focus: false)).lane.variant, "1000003")
        store.detachAll()
    }

    func testANewLaneAsksTheWrapperForAFreshSession() throws {
        let store = store()
        XCTAssertTrue(try XCTUnwrap(store.duplicate("row", focus: false)).lane.startsNewSession)
        XCTAssertFalse(try XCTUnwrap(store.sessions["row"]).lane.startsNewSession, "the first lane is left as it was")
        store.detachAll()
    }
}
