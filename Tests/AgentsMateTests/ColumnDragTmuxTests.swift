import AppKit
import SwiftUI
import XCTest
@testable import AgentsMate

/// A live tmux client in the app's own terminal host, beside a trailing
/// column whose divider is dragged. The tmux server runs on a socket of its
/// own, and the window is never shown.
@MainActor
final class ColumnDragTmuxTests: XCTestCase {
    private var socket = ""
    private var tmux = ""

    override func setUp() async throws {
        guard let found = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]
            .first(where: FileManager.default.isExecutableFile) else {
            if ProcessInfo.processInfo.environment["AGENTSMATE_REQUIRE_TMUX"] == "1" { throw TmuxRequiredButMissing() }
            throw XCTSkip("tmux is not installed")
        }
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        tmux = found
        // The person is dragging the divider, so this Mac is the one in use whatever the machine running the test says.
        SizeOwnership.shared.secondsSinceInput = { 0 }
        socket = "agentsmate-drag-\(getpid())-\(UInt32.random(in: 0..<1_000_000))"
    }

    override func tearDown() async throws {
        if !tmux.isEmpty { run(["kill-server"]) }
        SizeOwnership.shared.secondsSinceInput = SizeOwnership().secondsSinceInput
    }

    func testDraggingTheDividerLeavesTmuxAtTheTerminalsSize() throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("\(socket).log")
        defer { try? FileManager.default.removeItem(at: log) }
        run(["new-session", "-d", "-s", "work", "while :; do stty size; sleep 0.1; done"])
        run(["set-hook", "-g", "client-resized", "run-shell \"echo '#{client_width}x#{client_height}' >> '\(log.path)'\""])

        let suite = "column-drag-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "test.columnDrag.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = makeStore(defaults)
        defer { store.detachAll() }
        let session = try XCTUnwrap(store.sessions["a"])
        let host = NSHostingView(rootView: Scene(session: session, store: store, appKey: key))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1600, height: 800), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        settle(host, 0.5)
        let view = session.view
        XCTAssertTrue(view.window === window, "the app's terminal host has the terminal")
        view.startProcess(executable: tmux, args: ["-u", "-f", "/dev/null", "-L", socket, "attach-session", "-t", "=work"])
        XCTAssertTrue(wait(host) { self.clientSize() == self.grid(view) }, "attached at the terminal's size")
        let startColumns = view.getTerminal().cols
        settle(host, 0.5)

        // Narrower column, then wider than it began: 120 moves at about the rate a mouse gives them.
        try? FileManager.default.removeItem(at: log)
        let handle = try XCTUnwrap(find(ColumnResizeHandle.HandleView.self, in: host))
        let x = handle.convert(NSPoint(x: handle.bounds.midX, y: 0), to: nil).x
        handle.mouseDown(with: mouse(.leftMouseDown, x: x, window: window))
        var moves = 0, grids = [grid(view)]
        let dragStart = Date()
        for offset in Array(stride(from: CGFloat(5), through: 300, by: 5)) + Array(stride(from: CGFloat(295), through: -100, by: -5)) {
            handle.mouseDragged(with: mouse(.leftMouseDragged, x: x + offset, window: window))
            moves += 1
            settle(host, 0.012)
            if grids.last != grid(view) { grids.append(grid(view)) }
        }
        let widest = grids.compactMap { Int($0.split(separator: "x")[0]) }.max() ?? 0
        XCTAssertGreaterThan(widest, startColumns + 20, "the terminal followed the drag, not only the release")
        let dragSeconds = Date().timeIntervalSince(dragStart)
        handle.mouseUp(with: mouse(.leftMouseUp, x: x - 100, window: window))
        XCTAssertTrue(wait(host) { self.clientSize() == self.grid(view) },
                      "tmux has \(clientSize()), the terminal \(grid(view))")
        settle(host, 0.6)
        let resizes = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").count
        print("COLUMN-DRAG moves=\(moves) gridChanges=\(grids.count - 1) tmuxResizes=\(resizes) final=\(grid(view)) client=\(clientSize()) frame=\(view.frame.size) optimal=\(view.getOptimalFrameSize().size)")

        XCTAssertEqual(clientSize(), grid(view))
        XCTAssertLessThan(view.getTerminal().cols, startColumns, "the column ended wider, so the terminal is narrower")
        // Neither stuck small nor wider than its view: one more column would not fit.
        let cell = view.getOptimalFrameSize().width / CGFloat(view.getTerminal().cols)
        XCTAssertLessThan(abs(view.frame.width - view.getOptimalFrameSize().width), cell + 40)
        // What the program in the pane sees, less tmux's status line.
        let terminal = view.getTerminal()
        let expected = "\(terminal.rows - 1) \(terminal.cols)"
        XCTAssertTrue(wait(host) { self.run(["capture-pane", "-p", "-t", "=work:"]).contains(expected) }, "the pane's program sees \(expected)")
        XCTAssertGreaterThan(resizes, 1, "tmux follows the drag")
        // At most one size per interval while the drag lasts, plus the last one: a slow machine takes longer
        // over the same moves, so the bound follows the time the drag took.
        let allowed = Int(dragSeconds / AgentProcessTerminalView.resizeInterval) + 2
        XCTAssertLessThanOrEqual(resizes, allowed, "but is not resized for every move (\(dragSeconds) s)")
        XCTAssertLessThan(resizes, moves / 2)
        view.terminate()
    }

    /// The chat column's divider: the same handle, no 900 point cap, and only a drag's end is saved.
    func testTheChatColumnDragsWithTheSameDivider() throws {
        let suite = "chat-drag-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = makeStore(defaults)
        defer { store.detachAll() }
        let chat = store.chatBesideTabs
        chat.setShown(true, byPerson: false)
        let host = NSHostingView(rootView: Color.gray.agentChatBesideTabs(store) {})
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 2200, height: 800), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        settle(host, 0.3)
        func saved() -> Double? { defaults.dictionaryRepresentation().first { $0.key.hasSuffix("main.width") }?.value as? Double }
        func shownWidth() throws -> CGFloat {
            let handle = try XCTUnwrap(find(ColumnResizeHandle.HandleView.self, in: host))
            return host.bounds.width - handle.convert(NSPoint(x: handle.bounds.midX, y: 0), to: host).x - 0.5
        }
        XCTAssertEqual(try shownWidth(), 2200 * ChatBesideTabs.defaultFraction, accuracy: 1)
        XCTAssertNil(saved(), "a layout pass saves nothing")

        let handle = try XCTUnwrap(find(ColumnResizeHandle.HandleView.self, in: host))
        let x = handle.convert(NSPoint(x: handle.bounds.midX, y: 0), to: nil).x
        handle.mouseDown(with: mouse(.leftMouseDown, x: x, window: window))
        handle.mouseDragged(with: mouse(.leftMouseDragged, x: x - 800, window: window))
        settle(host, 0.1)
        XCTAssertEqual(try shownWidth(), 660 + 800, accuracy: 1, "past the old 900 point cap")
        XCTAssertNil(saved(), "nothing is saved mid-drag")
        handle.mouseDragged(with: mouse(.leftMouseDragged, x: x - 60, window: window))
        handle.mouseUp(with: mouse(.leftMouseUp, x: x - 60, window: window))
        settle(host, 0.1)
        XCTAssertEqual(try shownWidth(), 660 + 60, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(saved()), 660 + 60, accuracy: 1)

        let again = try XCTUnwrap(find(ColumnResizeHandle.HandleView.self, in: host))
        again.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: x, y: 400), modifierFlags: [],
                                                 timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 2, pressure: 1)!)
        settle(host, 0.1)
        XCTAssertEqual(try shownWidth(), 2200 * ChatBesideTabs.defaultFraction, accuracy: 1)
        XCTAssertNil(saved())
    }

    private struct Scene: View {
        let session: AgentLaneSession
        let store: AgentLaneStore
        let appKey: String
        @State private var width: Double = 0

        var body: some View {
            HStack(spacing: 0) {
                Color.gray.frame(width: 360)
                Divider()
                TerminalHost(session: session, store: store).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .trailingColumn(isPresented: true, minimum: 320, reserved: 841, label: "Test", windowWidth: $width, appKey: appKey) {
                Color.blue
            }
        }
    }

    private func makeStore(_ defaults: UserDefaults) -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, notifies: false,
                                                  findsDetachedSessions: false, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "columndrag."
        let store = AgentLaneStore(configuration: config, backends: [CommandLaneBackend.shell], statusFeed: nil, defaults: defaults)
        store.sync(lanes: [AgentLane(id: "a", title: "A", backendID: "shell", isClosable: true)])
        return store
    }

    private func grid(_ view: AgentTerminalView) -> String { "\(view.getTerminal().cols)x\(view.getTerminal().rows)" }

    private func clientSize() -> String {
        run(["list-clients", "-F", "#{client_width}x#{client_height}"]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    private func run(_ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tmux)
        p.arguments = ["-u", "-f", "/dev/null", "-L", socket] + args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try? p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func wait(_ host: NSView, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(5)
        while Date() < end { if condition() { return true }; settle(host, 0.05) }
        return condition()
    }

    private func settle(_ host: NSView, _ seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: min(end, Date().addingTimeInterval(0.01)))
        } while Date() < end
        host.layoutSubtreeIfNeeded()
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews { if let match = find(type, in: child) { return match } }
        return nil
    }

    private func mouse(_ type: NSEvent.EventType, x: CGFloat, window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 400), modifierFlags: [], timestamp: 0,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
}
