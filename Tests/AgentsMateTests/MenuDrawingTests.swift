import SwiftUI
import XCTest
@testable import AgentsMate

/// Drawing a menu only reads settings. Choosing an item is what picks a name, asks the app's occupancy check and says
/// why a start failed.
@MainActor
final class MenuDrawingTests: XCTestCase {
    private func rig() throws -> (store: AgentLaneStore, dir: URL, checks: Locked<Int>, numbers: Locked<Int>, alerts: Locked<[String]>) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("am-draw-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("depot", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A list cache that could be read, so a read shows up as a scan.
        var background = ClaudeBackgroundLaneBackend(id: "bg", claude: "claude-stub")
        background.agentsListCache = root.appendingPathComponent("claude-agents.json")
        try Data("[]".utf8).write(to: background.agentsListCache)
        let wrapper = CommandLaneBackend.tmuxLane(id: "app.claude", displayName: "Claude", command: "claude-wrapper", statusAgent: "claude",
                                                  variantFlag: "-n",
                                                  tmuxSessions: TmuxLaneSessions(prefixes: [], sessionName: TmuxLaneSessions.folderSessionName()))
        let checks = Locked(0), numbers = Locked(0), alerts = Locked<[String]>([])
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false,
                                                  displayedExportFile: nil, mainFolder: dir)
        // The standard check returns false outside an app, so the test supplies one that always says in use.
        config.variantOccupied = { _, _, _ in checks.bump(); return true }
        // The folder chooser is the app's; a test answers it, never the real open panel (which blocks the process).
        config.chooseFolder = { _ in dir }
        let suite = "agentsmate-draw-\(UUID().uuidString)"
        let store = AgentLaneStore(configuration: config, backends: [wrapper, background], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: suite)!)
        UserDefaults(suiteName: suite)!.set("app.claude", forKey: store.keys.newLaneBackend)
        store.variantNumberSource = { numbers.bump(); return 5_000_000 + numbers.value }
        store.presentStartFailure = { alerts.append($0) }
        store.sync(lanes: [AgentLane(id: "row", title: "Core", directory: dir, backendID: "app.claude")])
        return (store, dir, checks, numbers, alerts)
    }

    func testDrawingBothMenusManyTimesRunsNothingAndChangesNothing() throws {
        let (store, _, checks, numbers, alerts) = try rig()
        let lanes = store.lanes
        let scans = store.takenNameScans
        for _ in 0..<50 {
            _ = store.newSessionMenuEntries()
            _ = store.newSessionMenuEntries(includingMainFolder: false)
            XCTAssertTrue(store.canStartInMainFolder)
            XCTAssertNotNil(store.mainFolderItemTitle)
            XCTAssertTrue(store.canDuplicate("row"))
            // The two menus' own view bodies, and the Agent menu's.
            _ = NewSessionMenuItems(store: store, group: LaneGroup(section: nil, lanes: [])).body
            _ = NewSessionMenuItems(store: store, group: LaneGroup(section: nil, lanes: []), includingMainFolder: false).body
            _ = AgentLaneCommands(store: store).body
        }
        XCTAssertEqual(checks.value, 0, "the app's occupancy check is never run by drawing")
        XCTAssertEqual(numbers.value, 0, "no number is drawn")
        XCTAssertEqual(store.takenNameScans, scans, "no list of names is gathered, so no cache is read")
        XCTAssertEqual(store.lanes, lanes, "no lane is added")
        XCTAssertTrue(alerts.value.isEmpty, "nothing is said when nobody tried to start anything")
        store.detachAll()
    }

    func testChoosingTheItemOnceAsksAtMostThreeTimesAddsNothingAndSaysSoOnce() throws {
        let (store, _, checks, _, alerts) = try rig()
        let lanes = store.lanes
        XCTAssertNil(store.newSessionInMainFolder(focus: false, origin: .person))
        XCTAssertGreaterThan(checks.value, 0)
        XCTAssertLessThanOrEqual(checks.value, AgentLaneStore.separateOutsideChecks)
        XCTAssertEqual(store.lanes, lanes)
        XCTAssertEqual(alerts.value.count, 1)
        store.detachAll()
    }

    func testAMissingMainFolderOffersNothingAndStartsNothingWithoutAlerts() throws {
        let (store, dir, checks, numbers, alerts) = try rig()
        try FileManager.default.removeItem(at: dir)
        XCTAssertFalse(store.canStartInMainFolder)
        XCTAssertNil(store.mainFolderItemTitle)
        XCTAssertNil(store.newSessionInMainFolder(focus: false, origin: .person))
        XCTAssertEqual(checks.value + numbers.value, 0)
        XCTAssertTrue(alerts.value.isEmpty)
        store.detachAll()
    }

    func testAFailedStartReachedByAnythingAutomaticNeverShowsAnAlert() async throws {
        let (store, dir, checks, _, alerts) = try rig()
        let group = LaneGroup(section: nil, lanes: [])
        let lanes = store.lanes
        // Explicit .system, and the earlier calls without an origin, which count as .system.
        _ = store.newSessionInMainFolder(focus: false, origin: .system)
        _ = store.openNewLane(in: dir, backendID: "app.claude", focus: false, open: false, separate: true, origin: .system)
        _ = store.duplicate("row", focus: false, origin: .system)
        _ = await store.newLane(in: group, backendID: "app.claude", focus: false, origin: .system)
        _ = await store.newSessionLane(in: group, focus: false, origin: .system)
        _ = store.duplicate("row", focus: false)
        _ = await store.newLane(in: group, backendID: "app.claude", focus: false)
        _ = await store.newSessionLane(in: group, focus: false)
        XCTAssertGreaterThan(checks.value, 0, "the starts really were tried and failed")
        XCTAssertEqual(store.lanes, lanes, "and added nothing")
        XCTAssertTrue(alerts.value.isEmpty, "no alert for anything automatic")
        // The person's own action is told, once per failure.
        _ = store.duplicate("row", focus: false, origin: .person)
        XCTAssertEqual(alerts.value.count, 1)
        _ = await store.newLane(in: group, backendID: "app.claude", focus: false, origin: .person)
        XCTAssertEqual(alerts.value.count, 2)
        store.detachAll()
    }

    /// A wrapper that cannot say its session names could only start a session nothing can check, so nothing
    /// offers it and nothing starts it.
    func testAWrapperWithoutASessionNameIsNeverOfferedOrStarted() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("am-noname-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("depot", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let nameless = CommandLaneBackend.tmuxLane(id: "app.nameless", displayName: "Nameless", command: "wrapper", statusAgent: "claude",
                                                   variantFlag: "-n")
        let checks = Locked(0), alerts = Locked<[String]>([])
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false,
                                                  displayedExportFile: nil, mainFolder: dir)
        config.variantOccupied = { _, _, _ in checks.bump(); return false }
        let suite = "agentsmate-noname-\(UUID().uuidString)"
        let store = AgentLaneStore(configuration: config, backends: [nameless], statusFeed: nil, defaults: UserDefaults(suiteName: suite)!)
        UserDefaults(suiteName: suite)!.set("app.nameless", forKey: store.keys.newLaneBackend)
        store.presentStartFailure = { alerts.append($0) }
        store.sync(lanes: [AgentLane(id: "row", title: "Core", directory: dir, backendID: "app.nameless")])
        let lanes = store.lanes
        XCTAssertFalse(store.canStartSeparately(backendID: "app.nameless"))
        XCTAssertFalse(store.canStartSeparately(backendID: "app.nameless", folder: dir))
        XCTAssertFalse(store.canStartInMainFolder)
        XCTAssertFalse(store.canDuplicate("row"))
        XCTAssertFalse(store.canDuplicate("row", backendID: "app.nameless"))
        XCTAssertFalse(store.newSessionMenuEntries().contains(.agent(.claude, backendID: "app.nameless")), "no entry for it in any menu")
        XCTAssertNil(store.duplicate("row", focus: false, origin: .person), "and Duplicate starts nothing")
        XCTAssertNil(store.newSessionInMainFolder(focus: false, origin: .person))
        XCTAssertEqual(store.lanes, lanes)
        XCTAssertEqual(checks.value, 0, "no outside check is run")
        XCTAssertEqual(alerts.value.count, 0, "a start that was never offered says nothing; the two calls above are refused up front")
        store.detachAll()
    }

    /// A name that depends on the folder: a folder it cannot name is not offered for Duplicate or the main folder.
    func testAFolderTheWrapperCannotNameIsNotOffered() throws {
        let (store, _, checks, _, alerts) = try rig()
        XCTAssertTrue(store.canStartSeparately(backendID: "app.claude", folder: URL(fileURLWithPath: "/tmp/depot")))
        let unnamed = CommandLaneBackend.tmuxLane(id: "app.picky", displayName: "Picky", command: "wrapper", statusAgent: "claude", variantFlag: "-n",
                                                  tmuxSessions: TmuxLaneSessions(prefixes: [], sessionName: { lane in
                                                      lane.path == "/" ? nil : "p-\((lane.path as NSString).lastPathComponent)-\(lane.variant ?? "")" }))
        store.register(unnamed)
        XCTAssertTrue(store.canStartSeparately(backendID: "app.picky", folder: URL(fileURLWithPath: "/tmp/depot")))
        XCTAssertFalse(store.canStartSeparately(backendID: "app.picky", folder: URL(fileURLWithPath: "/")))
        // With no folder chosen yet it stays in the menu; choosing "/" is refused before anything is added, checked or started.
        XCTAssertTrue(store.canStartSeparately(backendID: "app.picky"))
        let lanes = store.lanes
        XCTAssertNil(store.openNewLane(in: URL(fileURLWithPath: "/"), backendID: "app.picky", focus: false, open: false,
                                       followsAgentChoice: false, separate: true, origin: .person))
        XCTAssertEqual(store.lanes, lanes, "no lane is added")
        XCTAssertEqual(checks.value, 0, "no outside check is run")
        XCTAssertEqual(alerts.value.count, 1, "the person is told why")
        store.detachAll()
    }
}
