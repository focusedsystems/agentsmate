import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// Several rows selected at once, and what the sidebar's commands do to them: Close and Stop on every selected row, Stop
/// at once with Undo instead of a dialog, and one write of the lists other Macs read per batch. Nothing here runs a
/// shell, tmux or an agent: the backend records its stops, and each store has its own preferences suite. All names
/// are made up.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

private struct RecordingBackend: LaneBackend {
    var id = "rec"
    var displayName = "Rec"
    var keepsRunningWhenDetached = true
    var stops = Counter()
    var canStop: Bool { true }
    func stop(_ lane: AgentLane) { stops.bump() }
    func launch(for lane: AgentLane, shell: String) -> TerminalLaunch {
        TerminalLaunch(executable: "/usr/bin/true", arguments: [], directory: lane.path)
    }
    func statusMatch(for lane: AgentLane) -> LaneStatusMatch { .none }
}

@MainActor
final class LaneMultiSelectTests: XCTestCase {
    private func makeStore(_ backend: RecordingBackend, ids: [String] = ["a", "b", "c", "d"]) -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, notifies: false,
                                                  findsDetachedSessions: false, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "multi.\(UUID().uuidString)."
        let store = AgentLaneStore(configuration: config, backends: [backend], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-multi-\(UUID().uuidString)")!)
        store.sync(lanes: ids.map { AgentLane(id: $0, title: $0.uppercased(), backendID: "rec", isClosable: true) })
        return store
    }

    // MARK: The selection

    func testOneRowIsOpenedAndSeveralAreOnlySelected() {
        let store = makeStore(RecordingBackend())
        store.open("a", focus: false, origin: .system)
        XCTAssertEqual(store.selectRows(["b"]), .single("b"), "one row: the caller opens it, as a click always has")
        XCTAssertTrue(store.multiSelection.isEmpty)

        store.open("b", focus: false, origin: .system)
        XCTAssertEqual(store.selectRows(["b", "c", "d"]), .multiple)
        XCTAssertEqual(store.selectedLaneIDs, ["b", "c", "d"])
        XCTAssertEqual(store.selectedID, "b", "the row that was open stays the primary one; nothing else is opened")
        XCTAssertFalse(store.sessions["b"]?.isShown ?? true, "the detail pane shows how many, not b's terminal")

        XCTAssertEqual(store.selectRows(["x-gone", "c"]), .single("c"), "a row the list no longer has is ignored")
        XCTAssertEqual(store.selectRows([]), .unchanged)
        store.detachAll()
    }

    func testGoingToOneRowEndsAMultipleSelection() {
        let store = makeStore(RecordingBackend())
        store.open("a", focus: false, origin: .system)
        store.selectRows(["a", "b"])
        store.open("c", focus: false, origin: .person)       // ⌘3, a click, the palette
        XCTAssertTrue(store.multiSelection.isEmpty)
        XCTAssertEqual(store.selectedLaneIDs, ["c"])
        store.detachAll()
    }

    func testCommandsActOnTheRowsInTheOrderTheListShowsThem() {
        let store = makeStore(RecordingBackend())
        store.open("a", focus: false, origin: .system)
        XCTAssertEqual(store.commandTargets, ["a"])
        store.selectRows(["d", "b", "a"])
        XCTAssertEqual(store.commandTargets, store.displayOrder.map(\.id).filter { ["a", "b", "d"].contains($0) })
        store.detachAll()
    }

    // MARK: Stop

    func testStopOnSeveralRowsStopsEachAtOnceAndSaysSo() {
        let backend = RecordingBackend()
        let store = makeStore(backend)
        let undo = UndoManager()
        store.undoManager = undo
        store.stopLanes(["a", "b", "c"])
        XCTAssertEqual(backend.stops.count, 3, "no dialog: every selected row is stopped")
        XCTAssertEqual(store.sidebarNote?.text, "Stopped 3 agents")
        XCTAssertEqual(store.sidebarNote?.isWarning, false)
        XCTAssertTrue(undo.canUndo)
        XCTAssertEqual(undo.undoActionName, "Stop 3 Agents")
        store.detachAll()
    }

    func testOneStopIsNamedForItsRow() {
        let backend = RecordingBackend()
        let store = makeStore(backend)
        let undo = UndoManager()
        store.undoManager = undo
        store.stopLanes(["b"])
        XCTAssertEqual(store.sidebarNote?.text, "Stopped B")
        XCTAssertEqual(undo.undoActionName, "Stop B")
        store.detachAll()
    }

    func testUndoReopensWhatWasStoppedAndKeepsItSelected() async {
        let backend = RecordingBackend()
        let store = makeStore(backend)
        let undo = UndoManager()
        store.undoManager = undo
        store.open("d", focus: false, origin: .system)
        store.stopLanes(["a", "b", "c"])
        XCTAssertNotNil(store.sidebarNote?.undo)
        undo.undo()
        await waitFor { store.selectedLaneIDs == ["a", "b", "c"] }
        XCTAssertEqual(store.selectedLaneIDs, ["a", "b", "c"], "opened again, and selected together as they were")
        XCTAssertNil(store.sidebarNote, "the note goes once its stop is undone")
        XCTAssertTrue(undo.canRedo, "Redo stops them again")
        undo.redo()
        XCTAssertEqual(backend.stops.count, 6)
        store.detachAll()
    }

    func testTheNotesUndoIsTheSameAsCommandZAndTakesItOffTheList() async {
        let backend = RecordingBackend()
        let store = makeStore(backend)
        let undo = UndoManager()
        store.undoManager = undo
        // As one menu command is one event in the app, whose undo group closes when the event ends.
        undo.groupsByEvent = false
        store.open("d", focus: false, origin: .system)
        undo.beginUndoGrouping()
        store.stopLanes(["b"])
        undo.endUndoGrouping()
        XCTAssertTrue(undo.canUndo)
        store.undoNote()
        await waitFor { store.selectedID == "b" }
        XCTAssertEqual(store.selectedID, "b", "a single stopped row is opened, which resumes it")
        XCTAssertFalse(undo.canUndo, "⌘Z cannot undo it a second time")
        store.detachAll()
    }

    func testUndoWaitsForTheStopItUndoes() async {
        let store = makeStore(RecordingBackend())
        store.open("d", focus: false, origin: .system)
        let gate = Gate()
        store.stopsInFlight["a"] = Task { await gate.wait() }
        let task = store.reopenStopped(StoppedLanes(rows: ["a"], conversations: [], actionName: "Stop A"))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(store.selectedID, "d", "nothing is resumed while claude stop has not answered")
        await gate.open()
        await task.value
        XCTAssertEqual(store.selectedID, "a")
        store.detachAll()
    }

    func testAStopClaudeDoesNotConfirmIsANoteNotADialog() async throws {
        let store = makeStore(RecordingBackend())
        store.reportStopNotConfirmed("A", "claude stop timed out")
        let note = try XCTUnwrap(store.sidebarNote)
        XCTAssertTrue(note.isWarning)
        XCTAssertFalse(note.canUndo)
        XCTAssertTrue(note.text.contains("claude stop timed out"))
        store.detachAll()
    }

    // MARK: Close, pin and move

    func testCloseOnSeveralRowsClosesEachAndStopsNothing() {
        let backend = RecordingBackend()
        let store = makeStore(backend)
        store.open("a", focus: false, origin: .system)
        store.selectRows(["a", "b", "c"])
        store.closeLanes(store.commandTargets, origin: .person)
        XCTAssertEqual(store.lanes.map(\.id), ["d"])
        XCTAssertEqual(backend.stops.count, 0, "Close never stops a session")
        XCTAssertTrue(store.multiSelection.isEmpty)
        XCTAssertEqual(store.selectedID, "d")
        store.detachAll()
    }

    func testPinAndMoveAreOneLayoutChange() {
        let store = makeStore(RecordingBackend())
        store.addSection("Work")
        var changes = 0
        let watch = store.$layout.dropFirst().sink { _ in changes += 1 }
        store.setPinned(["a", "b", "c"], true)
        store.move(["a", "b", "c"], to: "Work")
        XCTAssertEqual(changes, 2, "one change for the pin and one for the move, not one per row")
        XCTAssertEqual(store.layout.pinned, ["a", "b", "c"])
        XCTAssertTrue(["a", "b", "c"].allSatisfy { store.layout.assignments[$0] == "Work" })
        watch.cancel()
        store.detachAll()
    }

    // MARK: Helpers

    private func waitFor(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }
}

private actor Gate {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    func wait() async { if !isOpen { await withCheckedContinuation { waiting.append($0) } } }
    func open() { isOpen = true; waiting.forEach { $0.resume() }; waiting = [] }
}

/// One sync of the open-lane set for a batch of closes, not one per row.
@MainActor
final class OpenLaneBatchTests: XCTestCase {
    override func setUp() { OpenLaneSync.recordingEnabled = true }
    override func tearDown() { OpenLaneSync.recordingEnabled = false }

    func testABatchOfClosesIsOneSyncRound() async {
        let hub = SharedHub(), host = FakeHost(), clock = TestClock(), rounds = Counter()
        host.rows = ["a", "b", "c"].map { OpenLaneRow(key: laneKey($0), laneID: "L-" + $0, isAttached: true) }
        let io = hub.io(cache: MemoryCache())
        let coordinator = OpenLaneCoordinator(
            host: host, replica: OpenLaneReplica(actor: "desk")!, probe: FakeProbe(answers: [:]), thisMac: ["hub-mac"],
            now: { clock.now }, readIO: { await hub.read() },
            syncIO: { replica, now, seed, canWrite, cache in rounds.bump(); return await io(replica, now, seed, canWrite, cache) })
        for id in ["a", "b", "c"] { coordinator.personOpened("L-" + id); await coordinator.waitUntilIdle() }
        let before = rounds.count

        coordinator.batch {
            for id in ["a", "b", "c"] { coordinator.personClosed("L-" + id) }
        }
        await coordinator.waitUntilIdle()
        XCTAssertEqual(rounds.count - before, 1, "three closes, one round")
        XCTAssertTrue(coordinator.replica.openedByPerson.isEmpty, "and all three are recorded closed")
    }
}
