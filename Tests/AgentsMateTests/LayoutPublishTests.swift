import XCTest
import SwiftUI
import Combine
import AppKit
@testable import AgentsMate

/// A window's size, appearance and column layout are measured by the views, and a view that writes
/// what it measures into the store makes every other view update, which can measure again. These
/// tests host the real views in a window that is never shown, change the layout many times, and
/// count what reaches the store: layout alone must publish nothing.
@MainActor
final class LayoutPublishTests: XCTestCase {
    private struct Host: View {
        @ObservedObject var store: AgentLaneStore
        var body: some View {
            NavigationSplitView {
                AgentLaneSidebar(store: store, labels: AgentsModeLabels(listTitle: "Areas", laneNoun: "area"))
                    .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 360)
            } detail: {
                AgentLaneDetail(store: store) { Text("No lanes") }
            }
        }
    }

    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("layout-publish-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func makeStore(home: Bool) -> AgentLaneStore {
        let config = AgentLaneStore.Configuration(
            termProgram: "T", defaultsPrefix: "layout-publish.\(UUID().uuidString).", sessionFileDirectory: nil,
            usageSources: [], summaryCacheFile: nil, pullRequestLedgerFile: nil, pullRequestSeedFile: nil,
            findsDetachedSessions: false, sharedLanes: nil, showsHome: true, liveSnapshotFile: nil, opensActiveOnly: false,
            displayedExportFile: nil, sessionOwnerFile: nil)
        let backend = CommandLaneBackend.tmuxLane(id: "area", displayName: "Area", command: "true", statusAgent: "claude")
        let store = AgentLaneStore(configuration: config, backends: [backend], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "layout-publish-\(UUID().uuidString)")!)
        store.sync(lanes: (0..<6).map { i in
            AgentLane(id: "area-\(i)", title: "Area \(i)", symbol: "folder", directory: root.appendingPathComponent("area-\(i)"),
                      backendID: "area", section: "Section \(i % 2)")
        })
        if home { store.showHome() } else { store.showingHome = false }
        return store
    }

    private func turn(_ times: Int, _ step: () -> Void = {}) {
        for _ in 0..<times {
            autoreleasepool {
                step()
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
        }
    }

    /// Store publishes while the layout changes, after the window has settled.
    private func publishesDuringLayoutChanges(home: Bool) -> Int {
        let store = makeStore(home: home)
        let hosting = NSHostingView(rootView: Host(store: store))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.contentView = nil }

        var publishes = 0
        let subscription = store.objectWillChange.sink { publishes += 1 }
        defer { subscription.cancel() }

        // Let the first layout finish, and the store's own start-up work with it.
        turn(60) { hosting.layoutSubtreeIfNeeded() }
        publishes = 0

        var width = 1000.0
        var dark = false
        turn(60) {
            width = width >= 1300 ? 900 : width + 20
            dark.toggle()
            window.setContentSize(NSSize(width: width, height: 700))
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            hosting.layoutSubtreeIfNeeded()
        }
        turn(20) { hosting.layoutSubtreeIfNeeded() }
        return publishes
    }

    func testResizingAndRethemingTheWindowNeverPublishesTheStore() {
        XCTAssertEqual(publishesDuringLayoutChanges(home: false), 0, "the sidebar and terminal area measure layout only")
    }

    func testResizingAndRethemingAllAgentsNeverPublishesTheStore() {
        XCTAssertEqual(publishesDuringLayoutChanges(home: true), 0, "All Agents measures the sidebar's header, never through the store")
    }
}
