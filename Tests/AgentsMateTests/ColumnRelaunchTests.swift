import AppKit
import SwiftUI
import XCTest
@testable import AgentsMate

/// A dragged width read back by a new process. Run twice with the same
/// `COLUMN_RELAUNCH_KEY`: `COLUMN_RELAUNCH_STEP=write` drags the divider, then
/// `COLUMN_RELAUNCH_STEP=read` in a second process opens at that width.
/// Skipped otherwise.
@MainActor
final class ColumnRelaunchTests: XCTestCase {
    func testTheWidthComesBackInANewProcess() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let key = environment["COLUMN_RELAUNCH_KEY"], let step = environment["COLUMN_RELAUNCH_STEP"] else {
            throw XCTSkip("set COLUMN_RELAUNCH_KEY and COLUMN_RELAUNCH_STEP to run")
        }
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let host = NSHostingView(rootView: Scene(appKey: key))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1600, height: 800), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        settle(host)
        let handle = try XCTUnwrap(find(in: host))
        let x = handle.convert(NSPoint(x: handle.bounds.midX, y: 0), to: nil).x
        let width = host.bounds.width - x - 0.5
        if step == "write" {
            XCTAssertEqual(width, 640, accuracy: 1, "nothing saved yet")
            handle.mouseDown(with: mouse(.leftMouseDown, x, window))
            handle.mouseDragged(with: mouse(.leftMouseDragged, x + 117, window))
            handle.mouseUp(with: mouse(.leftMouseUp, x + 117, window))
            UserDefaults.standard.synchronize()
        } else {
            UserDefaults.standard.removeObject(forKey: key)
            XCTAssertEqual(width, 523, accuracy: 1, "the width the first process was dragged to")
        }
        print("COLUMN-DRAG relaunch \(step) pid=\(getpid()) opened at \(width)")
    }

    private struct Scene: View {
        let appKey: String
        @SceneStorage("test.relaunch.width") private var width: Double = 0
        var body: some View {
            Color.gray.trailingColumn(isPresented: true, minimum: 320, reserved: 841, label: "Test",
                                      windowWidth: $width, appKey: appKey) { Color.blue }
        }
    }

    private func settle(_ host: NSView) {
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }

    private func find(in view: NSView) -> ColumnResizeHandle.HandleView? {
        if let match = view as? ColumnResizeHandle.HandleView { return match }
        for child in view.subviews { if let match = find(in: child) { return match } }
        return nil
    }

    private func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 400), modifierFlags: [], timestamp: 0,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
}
