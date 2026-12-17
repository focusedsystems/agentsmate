import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A rename made before a row's first start is kept when the app prepares that start for another agent or Mac;
/// once the row has had a session, preparing it for another one still ends the queued rename.
/// Every backend here is a stand-in program; no session is touched.
@MainActor
final class RenameFirstStartTests: XCTestCase {
    private func store(defaults: UserDefaults? = nil, prefix: String = UUID().uuidString) -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "firststart.\(prefix)."
        let local = CommandLaneBackend(id: "local", displayName: "Local", command: "true", statusAgent: "claude")
        let remote = CommandLaneBackend(id: "remote", displayName: "Remote", command: "true", statusAgent: "claude")
        let store = AgentLaneStore(configuration: config, backends: [local, remote], statusFeed: nil,
                                   defaults: defaults ?? UserDefaults(suiteName: "firststart-\(UUID().uuidString)")!)
        store.bringSession.startsTerminals = false
        return store
    }

    private func lane(sessionName: String? = nil, agentSessionID: String? = nil) -> AgentLane {
        var lane = AgentLane(id: "r", title: "R", directory: URL(fileURLWithPath: "/w/r"), backendID: "local", isClosable: true)
        lane.sessionName = sessionName
        lane.agentSessionID = agentSessionID
        return lane
    }

    /// What FleetMate's preparation does: a local agent becomes the remote wrapper, and the row gets its host.
    private func routeToAnotherMac(_ store: AgentLaneStore) {
        store.willStartLane = { lane in var lane = lane; lane.backendID = "remote"; lane.host = "mac-b"; return lane }
    }

    func testARenameBeforeTheFirstStartIsKeptWhenPreparingItChangesTheBackendAndHost() throws {
        let store = store()
        store.add(lane(), focus: false, open: false, origin: .system)
        store.rename("r", to: "Mine")
        let session = try XCTUnwrap(store.sessions["r"])
        XCTAssertEqual(session.titleSync.pending, "Mine")
        let binding = session.renameBinding
        routeToAnotherMac(store)
        store.open("r", focus: false, origin: .system, intent: .resume)
        XCTAssertEqual(store.lanes[0].backendID, "remote", "the preparation did change what the row runs")
        XCTAssertEqual(store.lanes[0].host, "mac-b")
        XCTAssertNotNil(session.backend.renameCommand, "and the new agent supports renames")
        XCTAssertEqual(session.titleSync.pending, "Mine", "a row that never had a session was not switched")
        XCTAssertEqual(session.renameBinding, binding)
        XCTAssertEqual(session.customTitle, "Mine")
    }

    func testARowThatHasHadASessionStillLosesItsRenameWhenPreparedForAnotherAgent() throws {
        enum Proof: CaseIterable { case savedSessionName, savedSessionID, aRecord, aTitleOnceRead, startedAndDetached, restartWithSavedDetails }
        for proof in Proof.allCases {
            let defaults = UserDefaults(suiteName: "firststart-proof-\(UUID().uuidString)")!
            var store = store(defaults: defaults, prefix: "\(proof)")
            var row = lane()
            if proof == .savedSessionName { row.sessionName = "wrapper-one" }
            if proof == .savedSessionID || proof == .restartWithSavedDetails { row.agentSessionID = "zzfirst0" }
            store.add(row, focus: false, open: false, origin: .system)
            var session = try XCTUnwrap(store.sessions["r"])
            switch proof {
            case .aTitleOnceRead:
                store.adopt(sessionTitle: "Old", for: "r")
                store.adopt(sessionTitle: "Old", for: "r")
            case .aRecord:
                session.update(record: LaneStatus(agent: "claude", state: .running, lane: "r", directory: "/w/r", event: "SessionStart"))
            default: break
            }
            store.rename("r", to: "Mine")
            if proof == .startedAndDetached {
                store.open("r", focus: false, origin: .system, intent: .resume)
                XCTAssertEqual(session.titleSync.pending, "Mine", "an ordinary first start changes nothing")
                store.detachAll()
                XCTAssertNil(session.record, "nothing was recorded for it")
            }
            if proof == .restartWithSavedDetails {
                let restarted = self.store(defaults: defaults, prefix: "\(proof)")
                restarted.add(row, focus: false, open: false, origin: .system)
                store = restarted
                session = try XCTUnwrap(store.sessions["r"])
                XCTAssertEqual(session.titleSync.pending, "Mine", "the name came back from the saved state")
            }
            XCTAssertEqual(session.titleSync.pending, "Mine", "\(proof): queued before the switch")
            routeToAnotherMac(store)
            store.open("r", focus: false, origin: .system, intent: .resume)
            XCTAssertNil(session.titleSync.pending, "\(proof): a row that had a session is switched, so its queued name is dropped")
            XCTAssertNil(session.titleSync.acknowledged, "\(proof)")
        }
    }

    func testARowWithNoSessionDetailsAndNoRecordIsStillSwitchedByARealSessionChange() throws {
        let store = store()
        store.add(lane(), focus: false, open: false, origin: .system)
        store.rename("r", to: "Mine")
        let session = try XCTUnwrap(store.sessions["r"])
        store.willStartLane = { lane in var lane = lane; lane.sessionName = "wrapper-one"; return lane }
        store.open("r", focus: false, origin: .system, intent: .resume)
        XCTAssertEqual(session.titleSync.pending, "Mine", "a name the row did not have yet is not a switch")
        store.detachAll()
        store.willStartLane = { lane in var lane = lane; lane.sessionName = "wrapper-two"; return lane }
        store.open("r", focus: false, origin: .system, intent: .resume)
        XCTAssertNil(session.titleSync.pending, "another session than the row had, with a nil record")
    }
}
