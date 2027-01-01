import AppKit
import SwiftUI
import XCTest
@testable import AgentsMate

/// Docking an agent beside a tab leaves the tabs in the middle of the window. The window is never put on screen.
@MainActor
final class ToolbarCentringTests: XCTestCase {
    private enum Page { case plain, details, detailsOpen, split }

    private struct Root: View {
        let store: AgentLaneStore
        let page: Page

        var body: some View {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .agentChatBesideTabs(store) {}
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        Picker("View", selection: .constant(0)) {
                            ForEach(Array(["Garden", "Beds", "Seeds"].enumerated()), id: \.offset) { Text($0.element).tag($0.offset) }
                        }
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }
                    ToolbarItem { Button("Add", systemImage: "plus") {} }
                }
        }

        @ViewBuilder private var content: some View {
            switch page {
            case .plain: Color.clear
            case .details, .detailsOpen:
                Color.clear.inspector(isPresented: .constant(page == .detailsOpen)) {
                    Text("Details").inspectorColumnWidth(min: 280, ideal: 340, max: 520)
                }
            case .split:
                HSplitView {
                    Color.clear.frame(minWidth: 200, maxWidth: .infinity, maxHeight: .infinity)
                    Color.clear.frame(minWidth: 200, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func settle(_ window: NSWindow) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.9))
        window.contentView?.superview?.layoutSubtreeIfNeeded()
    }

    private func tabs(_ window: NSWindow) throws -> NSRect {
        let toolbar = try XCTUnwrap(window.toolbar)
        let id = try XCTUnwrap(toolbar.centeredItemIdentifiers.first)
        let view = try XCTUnwrap(toolbar.items.first { $0.itemIdentifier == id }?.view)
        return view.convert(view.bounds, to: nil)
    }

    private func check(_ page: Page, _ name: String) throws {
        let suite = "centring-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, notifies: false,
                                                  findsDetachedSessions: false, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "centring."
        let store = AgentLaneStore(configuration: config, backends: [CommandLaneBackend.shell], statusFeed: nil, defaults: defaults)
        store.chatBesideTabs.setShown(false, byPerson: false)
        let host = NSHostingController(rootView: Root(store: store, page: page).frame(width: 1500, height: 700))
        host.sceneBridgingOptions = [.toolbars]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1500, height: 700),
                              styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        window.toolbarStyle = .unified
        window.setContentSize(NSSize(width: 1500, height: 700))
        defer { window.close() }
        settle(window)
        let closed = try tabs(window)
        // The other items in the toolbar move it a few points.
        XCTAssertEqual(closed.midX, 750, accuracy: 4, "\(name), closed")

        store.chatBesideTabs.setShown(true, byPerson: false)
        settle(window)
        XCTAssertTrue(store.chatBesideTabs.isShown(in: "main"))
        XCTAssertEqual(try tabs(window).midX, closed.midX, accuracy: 1, "\(name), docked")

        store.chatBesideTabs.setShown(false, byPerson: false)
        settle(window)
        XCTAssertEqual(try tabs(window).midX, closed.midX, accuracy: 1, "\(name), closed again")
    }

    func testAPlainTab() throws { try check(.plain, "plain") }
    func testATabWithADetailsPanelClosed() throws { try check(.details, "details closed") }
    func testATabWithADetailsPanelOpen() throws { try check(.detailsOpen, "details open") }
    func testATabWithAListAndADetailSideBySide() throws { try check(.split, "split") }

    /// An inspector outside the tab's area, and a split view's other sides, keep their full height.
    func testOnlyAnInspectorInTheAreaChanges() {
        func made(_ x: CGFloat) -> (NSView, sidebar: NSSplitViewItem, inspector: NSSplitViewItem, NSSplitViewController) {
            let controller = NSSplitViewController()
            let sidebar = NSSplitViewItem(sidebarWithViewController: NSViewController())
            let content = NSSplitViewItem(viewController: NSViewController())
            let inspector = NSSplitViewItem(inspectorWithViewController: NSViewController())
            for item in [sidebar, content, inspector] {
                item.viewController.view = NSView()
                controller.addSplitViewItem(item)
            }
            controller.view.frame = NSRect(x: x, y: 0, width: 900, height: 400)
            return (controller.view, sidebar, inspector, controller)
        }
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 2000, height: 400))
        let inside = made(0), outside = made(1000)
        root.addSubview(inside.0)
        root.addSubview(outside.0)
        ToolbarCentring.apply(under: root, in: NSRect(x: 0, y: 0, width: 950, height: 400))
        XCTAssertFalse(inside.inspector.allowsFullHeightLayout)
        XCTAssertTrue(inside.sidebar.allowsFullHeightLayout)
        XCTAssertTrue(outside.inspector.allowsFullHeightLayout)
    }
}
