import XCTest
import AppKit
import SwiftUI
@testable import AgentsMate

/// A look at the chat beside the tabs with a real terminal, run by hand: set `AGENTSMATE_CHATCOLUMN_DIR` to a folder
/// and it draws the column beside a stand-in tab in light and dark at 360 and 520 points, then moves the terminal to
/// Agents mode and back, checking that the tmux window takes each width and keeps its history and typed text.
///
/// It runs its own tmux server on a socket of its own, with one session of a made-up name, and ends that session
/// when done. It touches no other tmux server or session. Skipped unless the variable is set.
@MainActor
final class ChatBesideTabsHarnessTests: XCTestCase {
    private var tmux = ""
    private var socket = ""
    private var tmuxSession = ""

    @discardableResult
    private func tmuxRun(_ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tmux)
        p.arguments = ["-f", "/dev/null", "-L", socket] + args
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        try? p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func windowColumns() -> Int {
        Int(tmuxRun(["display-message", "-p", "-t", "=\(tmuxSession):", "#{window_width}"])) ?? -1
    }

    /// Draw `view` into a PNG. A view's own bitmap of a window leaves a layer-backed terminal as its layer last held
    /// it, and the window is off screen, so the terminal is drawn by itself and laid over its place, clipped to its
    /// pane, as the screen would show it.
    private func save(_ view: NSView, _ file: String, in dir: String, terminal: NSView? = nil) throws {
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        if let terminal, terminal.window === view.window, let pane = terminal.superview {
            let own = try XCTUnwrap(terminal.bitmapImageRepForCachingDisplay(in: terminal.bounds))
            terminal.cacheDisplay(in: terminal.bounds, to: own)
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            // The bitmap's origin is at the bottom left; a flipped view's rects are measured from the top.
            func place(_ rect: NSRect) -> NSRect {
                view.isFlipped ? NSRect(x: rect.minX, y: view.bounds.height - rect.maxY, width: rect.width, height: rect.height) : rect
            }
            NSBezierPath(rect: place(pane.convert(pane.bounds, to: view))).setClip()
            own.draw(in: place(terminal.convert(terminal.bounds, to: view)))
            NSGraphicsContext.restoreGraphicsState()
        }
        // A window draws its background under everything; cacheDisplay does not, so a translucent pixel (the separator is
        // `separatorColor`, about 10% white or black) would stay transparent and a viewer would show it as a hard line.
        let flat = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: rep.pixelsWide, pixelsHigh: rep.pixelsHigh,
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        flat.size = rep.size
        let flatContext = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: flat))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = flatContext
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            NSRect(origin: .zero, size: rep.size).fill()
        }
        rep.draw(in: NSRect(origin: .zero, size: rep.size), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
        let data = try XCTUnwrap(flat.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(file))
    }

    func testDrawsTheColumnAndMovesARealTerminalToAgentsAndBack() throws {
        guard let dir = ProcessInfo.processInfo.environment["AGENTSMATE_CHATCOLUMN_DIR"] else {
            throw XCTSkip("set AGENTSMATE_CHATCOLUMN_DIR to draw the chat column")
        }
        // `AGENTSMATE_TEST_TMUX` names a tmux to try before it is installed, as AttachOnlyTmuxTests does.
        if let named = ProcessInfo.processInfo.environment["AGENTSMATE_TEST_TMUX"], !named.isEmpty {
            tmux = try XCTUnwrap(FileManager.default.isExecutableFile(atPath: named) ? named : nil, "no tmux at \(named)")
        } else {
            tmux = try XCTUnwrap(TmuxBinary.candidates.first(where: FileManager.default.isExecutableFile))
        }
        socket = "agentsmate-beside-\(getpid())"
        tmuxSession = "beside-harness-\(UInt32.random(in: 0..<1_000_000))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let resizeLog = URL(fileURLWithPath: dir).appendingPathComponent("tmux-resizes.log")
        try? FileManager.default.removeItem(at: resizeLog)

        let script = "for i in $(seq 1 60); do echo \"history line $i: the agent reported progress on the audit\"; done; "
            + "BASH_SILENCE_DEPRECATION_WARNING=1 PS1='harness$ ' exec /bin/bash --norc --noprofile -i"
        tmuxRun(["new-session", "-d", "-s", tmuxSession, "-x", "160", "-y", "40", "/bin/sh", "-c", script])
        defer { tmuxRun(["kill-session", "-t", "=\(tmuxSession)"]) }
        tmuxRun(["set-option", "-g", "status", "off"])   // this test's own server only
        tmuxRun(["set-hook", "-g", "client-resized",
                 "run-shell \"echo #{client_width}x#{client_height} >> '\(resizeLog.path)'\""])

        let backend = CommandLaneBackend(id: "cmd", displayName: "Harness",
                                         command: "exec '\(tmux)' -f /dev/null -L '\(socket)' attach-session -t '=\(tmuxSession)'",
                                         keepsRunningWhenDetached: true)
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, notifies: false,
                                                  findsDetachedSessions: false, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "harness."
        let suite = "agentsmate-beside-harness-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let store = AgentLaneStore(configuration: config, backends: [backend], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: suite)!)
        store.sync(lanes: [AgentLane(id: "harness", title: "Inventory audit", directory: FileManager.default.temporaryDirectory, backendID: "cmd"),
                           AgentLane(id: "other", title: "Release notes", backendID: "cmd")])
        defer { store.detachAll() }
        store.open("harness", focus: false, origin: .system, intent: .resume)
        let lane = try XCTUnwrap(store.sessions["harness"])
        let terminal = lane.view

        let model = HarnessModel()
        let root = HarnessRoot(store: store, model: model).environment(\.controlActiveState, .key)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 640),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: root)
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        let chat = store.chatBesideTabs
        chat.setShown(true, in: "main", byPerson: false)
        for (look, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            for width: CGFloat in [360, 520] {
                chat.setWidth(width, in: "main")
                pump(2.5)
                try save(hosting, "column-\(look)-\(Int(width)).png", in: dir, terminal: terminal)
                print("HARNESS \(look) \(width): terminal \(terminal.frame) in \(terminal.superview?.frame ?? .zero) "
                      + "grid \(terminal.getTerminal().cols)x\(terminal.getTerminal().rows) tmux \(windowColumns())")
            }
        }

        // The width it opens at, and the toolbar's button.
        window.appearance = NSAppearance(named: .aqua)
        chat.resetWidth(in: "main")
        pump(2)
        try save(hosting, "column-opening.png", in: dir, terminal: terminal)
        for (look, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let bar = NSHostingView(rootView: HStack(spacing: 16) {
                AgentChatBesideTabsToggle(store: store, isInAgents: false) {}
                Image(systemName: AgentsToolbar.agentSymbol)
            }.font(.title2).labelStyle(.iconOnly).toggleStyle(.button).padding(20))
            bar.appearance = NSAppearance(named: appearance)
            bar.frame = NSRect(origin: .zero, size: bar.fittingSize)
            try save(bar, "dock-button-\(look).png", in: dir)
        }

        // Re-hosting: type without Enter, go to Agents and back.
        window.appearance = NSAppearance(named: .aqua)
        chat.setWidth(360, in: "main")
        pump(1.5)
        terminal.send(txt: "echo typed-before-moving")
        pump(1)
        let pid = lane.view.process?.shellPid
        let columnWidth = windowColumns()
        XCTAssertTrue(terminal.superview is TerminalContainer)
        XCTAssertTrue(terminal.window === window)

        model.agents = true
        pump(2)
        try save(hosting, "rehost-agents.png", in: dir, terminal: terminal)
        let agentsWidth = windowColumns()
        XCTAssertGreaterThan(agentsWidth, columnWidth, "the tmux window takes the full width in Agents")
        XCTAssertTrue(terminal === lane.view && terminal.window === window, "the same terminal, moved")
        XCTAssertEqual(lane.view.process?.shellPid, pid, "not restarted")
        XCTAssertFalse(lane.hasExited)

        model.agents = false
        pump(2)
        try save(hosting, "rehost-back.png", in: dir, terminal: terminal)
        XCTAssertEqual(windowColumns(), columnWidth, "back to the column's width")
        XCTAssertEqual(lane.view.process?.shellPid, pid)
        XCTAssertFalse(lane.hasExited)
        let screen = tmuxRun(["capture-pane", "-p", "-J", "-S", "-200", "-t", "=\(tmuxSession):"])
        XCTAssertTrue(screen.contains("typed-before-moving"), "typed text kept")
        XCTAssertTrue(screen.contains("history line 1:"), "scrollback kept")
        let sizes = (try? String(contentsOf: resizeLog, encoding: .utf8)) ?? ""
        let widths = sizes.split(separator: "\n").compactMap { Int($0.split(separator: "x").first ?? "") }
        XCTAssertFalse(widths.contains { $0 < 30 }, "no tiny size on the way: \(sizes)")
        let version = tmuxRun(["display-message", "-p", "-t", "=\(tmuxSession):", "#{version}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        try "tmux \(tmux), server version \(version)\ncolumn \(columnWidth) cols, agents \(agentsWidth) cols\nresizes:\n\(sizes)"
            .write(to: URL(fileURLWithPath: dir).appendingPathComponent("rehost.txt"), atomically: true, encoding: .utf8)
    }
}

@MainActor
private final class HarnessModel: ObservableObject {
    @Published var agents = false
}

/// A window that switches between a tab and Agents mode as the apps do: Agents replaces the tab content.
private struct HarnessRoot: View {
    let store: AgentLaneStore
    @ObservedObject var model: HarnessModel

    var body: some View {
        if model.agents {
            NavigationSplitView {
                AgentLaneSidebar(store: store)
            } detail: {
                AgentLaneDetail(store: store) { Text("No lanes") }
            }
        } else {
            InventoryStandIn()
                .agentChatBesideTabs(store) { model.agents = true }
        }
    }
}

/// A plain native table, standing in for an app's tab.
private struct InventoryStandIn: View {
    struct Item: Identifiable {
        let id: Int
        let name: String
        let serial: String
        let status: String
    }

    private let items = (1...24).map {
        Item(id: $0, name: ["Laptop 14-inch", "Desktop 24-inch", "Display 27-inch", "Tablet 11-inch"][$0 % 4],
             serial: String(format: "SN%06d", $0 * 7919 % 1_000_000),
             status: ["In use", "In stock", "Repair", "Retired"][$0 % 4])
    }

    var body: some View {
        Table(items) {
            TableColumn("Name", value: \.name)
            TableColumn("Serial", value: \.serial)
            TableColumn("Status", value: \.status)
        }
    }
}
