import AppKit
import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A long New Session menu nests its folders: running ones on top, a submenu per group, one Other Folder. A short one
/// stays flat. Stand-ins only: nothing is attached or started.
@MainActor
final class NestedWorkspaceMenuTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("nested-menu-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root!
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    }

    private func folder(_ name: String) -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func entry(_ name: String, _ section: String?, host: String? = nil, folder: URL? = nil, id: String? = nil)
        -> AgentLaneStore.Configuration.WorkspaceEntry {
        .init(id: id ?? name + (section ?? "") + (host ?? ""), name: name, folder: folder ?? self.folder(name), section: section, host: host)
    }

    private func makeStore(_ entries: @escaping @MainActor () -> [AgentLaneStore.Configuration.WorkspaceEntry],
                           sections: [String] = []) -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, showsSectionHeadings: true, liveSnapshotFile: nil,
                                                  opensActiveOnly: false, displayedExportFile: nil)
        config.workspaces = entries
        let store = AgentLaneStore(configuration: config, backends: [CommandLaneBackend.shell], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-nested-\(UUID().uuidString)")!)
        store.sessionStartProbeForTests = { _, _ in }
        for section in sections { store.layout.addSection(section) }
        return store
    }

    private func run(_ store: AgentLaneStore, _ id: String, in folder: URL) {
        store.add(AgentLane(id: id, title: id, directory: folder, backendID: CommandLaneBackend.shell.id, isClosable: true),
                  focus: false, open: false)
        store.sessions[id]?.liveHint = LiveSessionHint(state: .working, lastActivity: Date(), host: nil, seen: Date())
    }

    private func many(_ count: Int, section: String) -> [AgentLaneStore.Configuration.WorkspaceEntry] {
        (0..<count).map { entry("\(section)-\($0)", section) }
    }

    private func top(_ store: AgentLaneStore) -> [String] {
        store.newSessionMenuNodes().compactMap { node -> String? in
            switch node {
            case .workspace(let row): "folder:" + row.displayName
            case .group(let title, let rows): "group:\(title):\(rows.count)"
            default: nil
            }
        }
    }

    func testALongListNestsOneSubmenuPerGroupInTheSidebarOrder() {
        let store = makeStore({ [self] in many(8, section: "Apps") + many(6, section: "Tools") + many(5, section: "Writing") },
                              sections: ["Apps", "Tools", "Writing"])
        XCTAssertEqual(top(store), ["group:Apps:8", "group:Tools:6", "group:Writing:5"])
        store.detachAll()
    }

    func testRunningFoldersComeFirstFlatAndStayInTheirGroup() {
        let apps = many(10, section: "Apps")
        let store = makeStore({ apps + [self.entry("Solo", "Area")] }, sections: ["Area", "Apps"])
        run(store, "a", in: apps[3].folder)
        XCTAssertEqual(top(store).first, "folder:Apps-3")
        XCTAssertTrue(top(store).contains("group:Apps:10"), "the group still holds the running folder")
        store.detachAll()
    }

    func testRunningOnTopIsCappedAtEight() {
        let apps = many(14, section: "Apps")
        let store = makeStore({ apps + self.many(4, section: "Tools") }, sections: ["Apps", "Tools"])
        for (i, e) in apps.enumerated() { run(store, "r\(i)", in: e.folder) }
        let flat = top(store).filter { $0.hasPrefix("folder:") }
        XCTAssertEqual(flat.count, 8)
        XCTAssertEqual(top(store).filter { $0.hasPrefix("group:") }, ["group:Apps:14", "group:Tools:4"])
        store.detachAll()
    }

    func testAGroupWithOneFolderShowsItDirectlyAndLooseFoldersGatherUnderOther() {
        let store = makeStore({ [self] in
            many(9, section: "Apps") + [entry("Only", "Writing")] + [entry("L1", nil), entry("L2", nil)] + many(4, section: "Tools")
        }, sections: ["Apps", "Writing", "Tools"])
        XCTAssertEqual(top(store), ["group:Other:2", "group:Apps:9", "folder:Only", "group:Tools:4"])
        store.detachAll()
        let single = makeStore({ [self] in many(9, section: "Apps") + [entry("Loose", nil)] + many(6, section: "Tools") },
                               sections: ["Apps", "Tools"])
        XCTAssertEqual(top(single).first, "folder:Loose", "one folder of no group is shown directly")
        single.detachAll()
    }

    func testTheSameFolderOnTheSameMacAppearsOnceButTwoMacsKeepOnHost() {
        let shared = folder("Setup")
        let store = makeStore({ [self] in
            many(10, section: "Apps")
                + [entry("Setup", "Tools", folder: shared, id: "t"), entry("Setup", "Sites", folder: shared, id: "s"),
                   entry("Setup", "Tools", host: "mini", folder: shared, id: "m")]
                + many(2, section: "Tools")
        }, sections: ["Apps", "Tools", "Sites"])
        let rows = store.newSessionMenuNodes().flatMap { node -> [WorkspaceMenuRow] in
            if case .group(_, let rows) = node { rows } else if case .workspace(let row) = node { [row] } else { [] }
        }.filter { $0.entry.name == "Setup" }
        XCTAssertEqual(rows.map(\.displayName).sorted(), ["Setup on mini", "Setup on this Mac"])
        store.detachAll()
    }

    func testASmallListStaysFlatUnderItsHeadings() {
        let store = makeStore({ [self] in [entry("Hive", "Orchard"), entry("Cider", "Orchard"), entry("Press", "Lantern")] },
                              sections: ["Orchard", "Lantern"])
        let nodes = store.newSessionMenuNodes()
        XCTAssertFalse(nodes.contains { if case .group = $0 { true } else { false } })
        XCTAssertTrue(nodes.contains(.header("Orchard")))
        store.detachAll()
    }

    func testASectionsOwnPlusListsJustItsFoldersFlat() {
        let store = makeStore({ [self] in many(10, section: "Apps") + many(10, section: "Tools") }, sections: ["Apps", "Tools"])
        let nodes = store.newSessionMenuNodes(scope: .section("Apps"))
        XCTAssertEqual(nodes.filter { if case .workspace = $0 { true } else { false } }.count, 10)
        XCTAssertFalse(nodes.contains { if case .group = $0 { true } else { false } })
        store.detachAll()
    }

    func testOtherFolderIsOneSubmenuAndTheLongMenuFitsOnScreen() {
        let store = makeStore({ [self] in many(15, section: "Apps") + many(15, section: "Tools") + many(15, section: "Writing") },
                              sections: ["Apps", "Tools", "Writing"])
        let menu = NewSessionMenuBuilder.makeMenu(store: store, scope: .all, group: LaneGroup(section: nil, lanes: []))
        let titles = menu.items.filter { !$0.isAlternate }.map { $0.isSeparatorItem ? "-" : $0.title }
        XCTAssertLessThanOrEqual(titles.count, 20, "\(titles)")
        XCTAssertEqual(titles.filter { $0.hasPrefix("Other Folder") }, ["Other Folder"])
        XCTAssertEqual(menu.items.filter { $0.submenu != nil }.map(\.title), ["Apps", "Tools", "Writing", "Other Folder"])
        store.detachAll()
    }

    func testChoosingAFolderInASubmenuDoesWhatItDidBefore() {
        let store = makeStore({ [self] in many(10, section: "Apps") + many(10, section: "Tools") }, sections: ["Apps", "Tools"])
        let menu = NewSessionMenuBuilder.makeMenu(store: store, scope: .all, group: LaneGroup(section: nil, lanes: []))
        let apps = menu.items.first { $0.title == "Apps" }?.submenu
        let item = apps?.items.first { $0.title == "Apps-2" }
        let box = item?.representedObject as? WorkspaceEntryBox
        XCTAssertEqual(box?.entry.name, "Apps-2")
        XCTAssertNotNil(item?.action)
        XCTAssertTrue(apps?.items.contains { $0.isAlternate && $0.title == "New Session in Apps-2" } == true)
        store.detachAll()
    }
}
