import AppKit
import DevMateUI
import SwiftUI
import XCTest
@testable import AgentsMate
@testable import AgentsMateChanges
import AgentsMateStatus

/// Renders the Changes column in a window like Agents mode's, at its default
/// width and after a drag, to PNG files. Runs only when `CHANGES_COLUMN_PNG_DIR`
/// names a folder; the window is never shown.
@MainActor
final class ChangesColumnRenderTests: XCTestCase {
    func testRenderDefaultAndDragged() throws {
        guard let out = ProcessInfo.processInfo.environment["CHANGES_COLUMN_PNG_DIR"] else {
            throw XCTSkip("set CHANGES_COLUMN_PNG_DIR to render")
        }
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let repo = try makeRepository()
        let key = "test.changesColumn.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let model = ChangesInspectorModel(source: GitChangesSource(folder: repo.path))
        let state = Box()
        let host = NSHostingView(rootView: Scene(model: model, state: state, appKey: key))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1600, height: 900), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.contentView = host
        model.start()
        settle(host, seconds: 5)
        try png(host).write(to: URL(fileURLWithPath: out).appendingPathComponent("changes-1600-default.png"))

        let handle = try XCTUnwrap(find(ColumnResizeHandle.HandleView.self, in: host))
        let x = handle.convert(NSPoint(x: handle.bounds.midX, y: 0), to: nil).x
        handle.mouseDown(with: mouse(.leftMouseDown, x: x, window: window))
        handle.mouseDragged(with: mouse(.leftMouseDragged, x: x - 60, window: window))
        handle.mouseDragged(with: mouse(.leftMouseDragged, x: x + 140, window: window))
        handle.mouseUp(with: mouse(.leftMouseUp, x: x + 140, window: window))
        settle(host, seconds: 1)
        XCTAssertEqual(state.windowWidth, 500, accuracy: 1)
        try png(host).write(to: URL(fileURLWithPath: out).appendingPathComponent("changes-1600-dragged-500.png"))

        // The split between the file list and the detail under it. A window that is never shown delivers no events of
        // its own, so the press goes to the view the hit test finds, and the drag to that same view.
        let list = try XCTUnwrap(scrollViews(in: host).max { $0.convert($0.bounds, to: nil).maxY < $1.convert($1.bounds, to: nil).maxY })
        func listHeight() -> CGFloat { list.convert(list.bounds, to: nil).height }
        let before = listHeight()
        let start = NSPoint(x: host.bounds.width - 250, y: list.convert(list.bounds, to: nil).minY - 4)
        let pressed = try XCTUnwrap(host.hitTest(try XCTUnwrap(host.superview).convert(start, from: nil)))
        func at(_ y: CGFloat, _ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: start.x, y: y), modifierFlags: [], timestamp: 0,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        pressed.mouseDown(with: at(start.y, .leftMouseDown))
        for step in 1...15 {
            pressed.mouseDragged(with: at(start.y - CGFloat(step) * 10, .leftMouseDragged))
            settle(host, seconds: 0.03)
            XCTAssertEqual(listHeight(), before + CGFloat(step) * 10, accuracy: 2, "the split stays under the pointer")
        }
        pressed.mouseUp(with: at(start.y - 150, .leftMouseUp))
        settle(host, seconds: 0.5)
        XCTAssertEqual(listHeight(), before + 150, accuracy: 2, "and stays there after the release")
        try png(host).write(to: URL(fileURLWithPath: out).appendingPathComponent("changes-1600-split-dragged.png"))
        model.stop()
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews(in:))
    }

    final class Box: ObservableObject { @Published var windowWidth: Double = 0 }

    struct Scene: View {
        let model: ChangesInspectorModel
        @ObservedObject var state: Box
        let appKey: String

        var body: some View {
            HStack(spacing: 0) {
                Color(nsColor: .controlBackgroundColor).frame(width: 360)
                Divider()
                Text("% example terminal").font(.system(.body, design: .monospaced))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(8)
                    .background(Color(nsColor: .textBackgroundColor))
            }
            .trailingColumn(isPresented: true, minimum: 320, reserved: 841, label: "Changes",
                            windowWidth: $state.windowWidth, appKey: appKey) {
                ChangesInspectorView(model: model) { _ in }
            }
        }
    }

    private func makeRepository() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("example-service-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        func git(_ args: String...) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", dir.path, "-c", "user.name=Example", "-c", "user.email=dev@example.com"] + args
            try p.run(); p.waitUntilExit()
        }
        func write(_ path: String, _ text: String) throws {
            try text.write(to: dir.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        try git("init", "-q", "-b", "main")
        try write("README.md", "# example-service\n")
        try write("Sources/Greeting.swift", "func greet() -> String {\n    \"hello\"\n}\n")
        try git("add", "-A"); try git("commit", "-qm", "Start the example")
        try git("update-ref", "refs/remotes/origin/main", "HEAD")
        try git("checkout", "-qb", "feature/greeting")
        try write("Sources/Greeting.swift", "func greet(name: String) -> String {\n    \"hello, \\(name)\"\n}\n")
        try git("commit", "-qam", "Greet by name")
        try write("Sources/Version.swift", "let version = \"1.0\"\n")
        return dir
    }

    private func settle(_ host: NSView, seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    private func png(_ host: NSView) throws -> Data {
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews { if let match = find(type, in: child) { return match } }
        return nil
    }

    private func mouse(_ type: NSEvent.EventType, x: CGFloat, window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 450), modifierFlags: [], timestamp: 0,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
}

/// Renders the real Changes column for a session that works in a worktree,
/// and for one whose worktree was removed, light and dark, to PNG files in
/// `CHANGES_FOLLOW_PNG_DIR`. The window is never shown.
@MainActor
final class ChangesFollowRenderTests: XCTestCase {
    func testRenderWorktreeAndRemovedWorktree() throws {
        guard let out = ProcessInfo.processInfo.environment["CHANGES_FOLLOW_PNG_DIR"] else {
            throw XCTSkip("set CHANGES_FOLLOW_PNG_DIR to render")
        }
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let repo = try ExampleRepository()
        defer { repo.remove() }
        // Clutter in the main checkout the column must not show.
        try repo.write("notes/scratch.txt", "scratch\n")
        let commit = try repo.commitInWorktree()
        try repo.write("Profiles/three.plist", "<plist>three</plist>\n", in: repo.worktree)

        let suite = "agentsmate-render-\(UUID().uuidString)"
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, workspaceFile: nil,
                                                  findsDetachedSessions: false, sharedLanes: nil)
        let store = AgentLaneStore(configuration: config, backends: [], statusFeed: nil, defaults: UserDefaults(suiteName: suite)!)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        func context(_ trail: SessionWorkTrail) -> LaneInspectorContext {
            LaneInspectorContext(laneID: "lane-\(UUID().uuidString)", title: "Fix profiles", folder: repo.path, host: .thisMac,
                                 hostPlatform: nil, branch: nil, pullRequest: nil, turnEndedAt: nil, workTrail: trail)
        }
        func render(_ trail: SessionWorkTrail, _ name: String) throws {
            for (look, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let host = NSHostingView(rootView: AgentChangesColumn(store: store, context: context(trail), options: AgentChangesOptions())
                    // A window that is never shown is never in front; the column reads only for one that is.
                    .environment(\.appearsActive, true)
                    .frame(width: 520, height: 640))
                host.appearance = NSAppearance(named: appearance)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 640), styleMask: [.titled],
                                      backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: appearance)
                window.contentView = host
                settle(host, seconds: 5)
                try png(host).write(to: URL(fileURLWithPath: out).appendingPathComponent("changes-follow-\(name)-\(look).png"))
            }
        }

        try render(repo.trail(commit: commit), "worktree")

        var touches = repo.trail(commit: commit).touches
        touches.append(.init(path: repo.worktree, base: repo.path, removesWorktree: true))
        try repo.git("worktree", "remove", "--force", ".worktrees/fix-profiles")
        try render(SessionWorkTrail(touches: touches, commits: repo.trail(commit: commit).commits), "removed")

        try repo.git("branch", "-D", "fix-profiles")
        try render(SessionWorkTrail(touches: touches), "removed-unknown")
    }

    private func settle(_ host: NSView, seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    private func png(_ host: NSView) throws -> Data {
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }
}
