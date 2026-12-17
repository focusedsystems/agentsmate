import AppKit
import AgentsMateStatus
import SwiftUI
import XCTest
@testable import AgentsMate

/// Renders the pane of a row that is not attached to PNG files. Runs only when `STOPPED_PANE_PNG_DIR` names a folder; the
/// window is never shown.
@MainActor
final class StoppedPaneRenderTests: XCTestCase {
    func testRender() throws {
        guard let out = ProcessInfo.processInfo.environment["STOPPED_PANE_PNG_DIR"] else {
            throw XCTSkip("set STOPPED_PANE_PNG_DIR to render")
        }
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let store = AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil),
                                   backends: [ClaudeBackgroundLaneBackend(id: "bg", claude: "/usr/bin/false")], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-render-\(UUID().uuidString)")!)
        store.add(AgentLane(id: "r", title: "Garden planner", backendID: "bg"), open: false, origin: .system)
        let session = try XCTUnwrap(store.sessions["r"])
        let said: [(LaneTranscript.Entry.Speaker, String)] = [
            (.person, "Which beds need water this week?"),
            (.agent, "The two beds by the fence. The rain on Tuesday covered the rest, so I left those out of the plan."),
            (.person, "Add the tomatoes and print the list."),
            (.agent, "Done. The list is in **plan.md**:\n\n1. Fence bed, left\n2. Fence bed, right\n3. Tomatoes, twice\n\nI did not change the schedule for next week, because the forecast is not out yet."),
        ]
        let full = StoppedConversation(lines: said.enumerated().map {
            .init(id: $0.offset, speaker: $0.element.0, text: (try? AttributedString(markdown: $0.element.1, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString($0.element.1))
        }, modified: Date(timeIntervalSinceNow: -3 * 3600))
        for (state, name) in [(LaneRunState.stopped, "stopped"), (.unknown, "checking")] {
            for (conversation, kind) in [(full, "transcript"), (nil, "empty")] {
                for (width, size) in [(CGFloat(360), "minimum"), (1400, "wide")] {
                    for (appearance, mode) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                        session.runState = state
                        let host = NSHostingView(rootView: LaneStoppedPane(session: session, store: store, conversation: conversation)
                            .background(Color(nsColor: .textBackgroundColor)))
                        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 520), styleMask: [.titled, .resizable],
                                              backing: .buffered, defer: false)
                        window.isReleasedWhenClosed = false
                        window.appearance = NSAppearance(named: appearance)
                        window.contentView = host
                        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
                        // A store with no status feed forgets a record at its next pass, so it is given just before the picture.
                        session.update(record: LaneStatus(agent: "claude", state: .ended, lane: "r", directory: "/w", event: "x",
                                                          updatedAt: Date(timeIntervalSinceNow: -3 * 3600)))
                        host.layoutSubtreeIfNeeded()
                        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
                        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        host.cacheDisplay(in: host.bounds, to: image)
                        try XCTUnwrap(image.representation(using: .png, properties: [:]))
                            .write(to: URL(fileURLWithPath: out).appendingPathComponent("\(name)-\(kind)-\(size)-\(mode).png"))
                        XCTAssertEqual(host.frame.width, width, accuracy: 1, "the pane fits the width it is given")
                    }
                }
            }
        }
    }
}
