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

    /// What the window's split views are like, printed so a failure on another macOS build can be read from its log.
    private func describe(_ window: NSWindow, _ name: String) {
        let splits = window.contentView.map { ToolbarCentring.splitViews(under: $0) } ?? []
        let all = splits.map { controller, split in
            "\(split.convert(split.bounds, to: nil)) \(controller.splitViewItems.map { "\($0.behavior.rawValue) full height \($0.allowsFullHeightLayout)" })"
        }
        print("centring: \(name), macOS \(ProcessInfo.processInfo.operatingSystemVersionString), window \(window.frame), splits \(all)")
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
        describe(window, "\(name), closed")
        let closed = try tabs(window)
        // The other items in the toolbar move it a few points.
        XCTAssertEqual(closed.midX, 750, accuracy: 4, "\(name), closed")

        store.chatBesideTabs.setShown(true, byPerson: false)
        settle(window)
        describe(window, "\(name), docked")
        XCTAssertTrue(store.chatBesideTabs.isShown(in: "main"))
        XCTAssertEqual(try tabs(window).midX, closed.midX, accuracy: 1, "\(name), docked")

        store.chatBesideTabs.setShown(false, byPerson: false)
        settle(window)
        XCTAssertEqual(try tabs(window).midX, closed.midX, accuracy: 1, "\(name), closed again")
    }

    /// macOS 27.0.1 centres the toolbar over the tab even when its inspector starts under the toolbar, so the tabs
    /// still move there. 27.3.1 does not.
    private func needsCentringThatFollowsTheInspector() throws {
        let fixed = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
        try XCTSkipUnless(ProcessInfo.processInfo.isOperatingSystemAtLeast(fixed), "this macOS ignores the inspector's height")
    }

    func testAPlainTab() throws { try check(.plain, "plain") }
    func testATabWithADetailsPanelClosed() throws {
        try needsCentringThatFollowsTheInspector()
        try check(.details, "details closed")
    }
    func testATabWithADetailsPanelOpen() throws {
        try needsCentringThatFollowsTheInspector()
        try check(.detailsOpen, "details open")
    }
    func testATabWithAListAndADetailSideBySide() throws { try check(.split, "split") }

    /// An inspector beside the tab or around it, and a split view's other sides, keep their full height.
    func testOnlyTheTabsOwnInspectorChanges() {
        func made(_ x: CGFloat, _ width: CGFloat) -> (controller: NSSplitViewController, content: NSView) {
            let controller = NSSplitViewController()
            let content = NSView()
            for (item, view) in [(NSSplitViewItem(sidebarWithViewController: NSViewController()), NSView()),
                                 (NSSplitViewItem(viewController: NSViewController()), content),
                                 (NSSplitViewItem(inspectorWithViewController: NSViewController()), NSView())] {
                item.viewController.view = view
                controller.addSplitViewItem(item)
            }
            controller.view.frame = NSRect(x: x, y: 0, width: width, height: 400)
            return (controller, content)
        }
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 3000, height: 400))
        let around = made(0, 2000), tab = made(0, 900), beside = made(2000, 900)
        root.addSubview(around.controller.view)
        root.addSubview(beside.controller.view)
        let marker = NSView(frame: NSRect(x: 0, y: 0, width: 950, height: 400))
        around.content.addSubview(marker)
        around.content.addSubview(tab.controller.view)
        ToolbarCentring.apply(under: root, behind: marker)
        XCTAssertFalse(tab.controller.splitViewItems[2].allowsFullHeightLayout)
        XCTAssertTrue(tab.controller.splitViewItems[0].allowsFullHeightLayout)
        XCTAssertTrue(around.controller.splitViewItems[2].allowsFullHeightLayout)
        XCTAssertTrue(beside.controller.splitViewItems[2].allowsFullHeightLayout)
    }
}
