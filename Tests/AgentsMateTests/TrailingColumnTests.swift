import AppKit
import SwiftUI
import XCTest
@testable import AgentsMate

@MainActor
final class TrailingColumnTests: XCTestCase {
    override func setUp() {
        super.setUp()
        // Never on screen: the window below is never ordered in, and the process never activates.
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
    }

    func testItOpensAtFortyPercentWithNoFixedCap() {
        let reserved: CGFloat = 841
        XCTAssertEqual(TrailingColumnWidth.defaultWidth(container: 1600, minimum: 320, reserved: reserved), 640)
        XCTAssertEqual(TrailingColumnWidth.defaultWidth(container: 2560, minimum: 320, reserved: reserved), 1024,
                       "a large display is not held to a fixed cap")
        XCTAssertEqual(TrailingColumnWidth.defaultWidth(container: 1200, minimum: 320, reserved: reserved), 358,
                       "the terminal keeps its minimum")
        XCTAssertEqual(TrailingColumnWidth.defaultWidth(container: 1000, minimum: 320, reserved: reserved), 320,
                       "and the column never goes under its own")
        XCTAssertEqual(TrailingColumnWidth.maximum(container: 2560, minimum: 320, reserved: reserved), 1718)
    }

    func testADraggedWidthWinsAndAnOldOrEmptyOneDoesNot() {
        let shown = { (window: Double?, app: Double?) in
            TrailingColumnWidth.shown(window: window, app: app, container: 1600, minimum: 320, reserved: 841)
        }
        XCTAssertEqual(shown(0, nil), 640)
        XCTAssertEqual(shown(0, 500), 500, "a new window starts from the app's last drag")
        XCTAssertEqual(shown(700, 500), 700, "the window's own drag wins")
        XCTAssertEqual(shown(2000, nil), 758, "a width too wide for this window gives way")
        XCTAssertEqual(shown(100, nil), 320)
    }

    /// The divider, hosted in a window that is never shown, given mouse events directly.
    func testDraggingTheDividerResizesBothWaysAndSavesOnlyAtTheEnd() throws {
        let key = "test.trailingColumn.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let state = Box()
        let host = NSHostingView(rootView: Harness(state: state, appKey: key))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1600, height: 800), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.contentView = host
        settle(host)
        XCTAssertEqual(columnWidth(in: host), 640, accuracy: 1, "opens at 40 percent")
        XCTAssertEqual(state.windowWidth, 0, "a layout pass saves nothing")
        XCTAssertNil(UserDefaults.standard.object(forKey: key))

        let handle = try XCTUnwrap(find(ColumnResizeHandle.HandleView.self, in: host))
        let x = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil).x
        handle.mouseDown(with: mouse(.leftMouseDown, x: x, window: window))
        handle.mouseDragged(with: mouse(.leftMouseDragged, x: x - 100, window: window))
        settle(host)
        XCTAssertEqual(columnWidth(in: host), 740, accuracy: 1, "dragging left widens")
        XCTAssertEqual(state.windowWidth, 0, "nothing is saved mid-drag")
        handle.mouseDragged(with: mouse(.leftMouseDragged, x: x + 200, window: window))
        settle(host)
        XCTAssertEqual(columnWidth(in: host), 440, accuracy: 1, "and right narrows, in the same drag")
        handle.mouseUp(with: mouse(.leftMouseUp, x: x + 200, window: window))
        settle(host)
        XCTAssertEqual(state.windowWidth, 440, accuracy: 1)
        XCTAssertEqual(UserDefaults.standard.double(forKey: key), 440, accuracy: 1)

        // A narrower window shows it narrower but keeps the person's choice.
        window.setContentSize(NSSize(width: 1200, height: 800))
        settle(host)
        XCTAssertEqual(columnWidth(in: host), 358, accuracy: 1)
        XCTAssertEqual(state.windowWidth, 440, accuracy: 1, "a layout pass never rewrites the saved width")
        window.setContentSize(NSSize(width: 1600, height: 800))
        settle(host)
        XCTAssertEqual(columnWidth(in: host), 440, accuracy: 1)

        // Hidden and shown again, it comes back at the same width.
        state.shown = false
        settle(host)
        XCTAssertNil(find(ColumnResizeHandle.HandleView.self, in: host))
        state.shown = true
        settle(host)
        XCTAssertEqual(columnWidth(in: host), 440, accuracy: 1)

        // Double-click: the default again, and nothing remembered.
        let again = try XCTUnwrap(find(ColumnResizeHandle.HandleView.self, in: host))
        again.mouseDown(with: mouse(.leftMouseDown, x: x, window: window, clicks: 2))
        settle(host)
        XCTAssertEqual(columnWidth(in: host), 640, accuracy: 1)
        XCTAssertEqual(state.windowWidth, 0)
        XCTAssertNil(UserDefaults.standard.object(forKey: key))
    }

    func testTheHandleShowsTheResizePointerAndTakesTheFirstClick() {
        let handle = ColumnResizeHandle.HandleView(frame: NSRect(x: 0, y: 0, width: 9, height: 400))
        XCTAssertTrue(handle.acceptsFirstMouse(for: nil))
        XCTAssertFalse(handle.mouseDownCanMoveWindow)
    }

    // MARK: Harness

    final class Box: ObservableObject {
        @Published var windowWidth: Double = 0
        @Published var shown = true
    }

    struct Harness: View {
        @ObservedObject var state: Box
        let appKey: String

        var body: some View {
            Swallower()
                .trailingColumn(isPresented: state.shown, minimum: 320, reserved: 841, label: "Test",
                                windowWidth: $state.windowWidth, appKey: appKey) {
                    Color.blue.accessibilityIdentifier("column")
                }
        }
    }

    /// Stands in for a live terminal: an AppKit view that takes every mouse event it is offered.
    struct Swallower: NSViewRepresentable {
        final class View: NSView {
            override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
            override func mouseDown(with event: NSEvent) {}
            override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        }
        func makeNSView(context: Context) -> View { View() }
        func updateNSView(_ view: View, context: Context) {}
    }

    func testTheDividerIsHitAboveALiveTerminal() throws {
        let host = NSHostingView(rootView: Harness(state: Box(), appKey: "test.trailingColumn.hit"))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1600, height: 800), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.contentView = host
        settle(host)
        let handle = try XCTUnwrap(find(ColumnResizeHandle.HandleView.self, in: host))
        // Across the whole grab area, including the part over the terminal, the divider gets the click.
        for dx in stride(from: CGFloat(0.5), to: TrailingColumnWidth.handleWidth, by: 2) {
            let point = handle.convert(NSPoint(x: dx, y: handle.bounds.midY), to: host)
            let hit = host.hitTest(host.convert(point, to: host.superview))
            XCTAssertTrue(hit === handle, "at \(dx) the click went to \(String(describing: hit))")
        }
    }

    private func settle(_ host: NSView) {
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
    }

    /// Where the handle sits tells the column's width: it is centred on the divider.
    private func columnWidth(in host: NSView) -> CGFloat {
        guard let handle = find(ColumnResizeHandle.HandleView.self, in: host) else { return 0 }
        let centre = handle.convert(NSPoint(x: handle.bounds.midX, y: 0), to: host).x
        return host.bounds.width - centre - 0.5
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews { if let match = find(type, in: child) { return match } }
        return nil
    }

    private func mouse(_ type: NSEvent.EventType, x: CGFloat, window: NSWindow, clicks: Int = 1) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 400), modifierFlags: [], timestamp: 0,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks,
                           pressure: 1)!
    }
}
