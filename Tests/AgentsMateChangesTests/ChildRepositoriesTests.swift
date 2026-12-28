import AppKit
import DevMateGit
import DevMateUI
import SwiftUI
import XCTest
@testable import AgentsMateChanges

final class ChildRepositoriesTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("children-\(UUID().uuidString)")
        for folder in ["alpha", "group/beta", "node_modules/skipped", ".hidden", "a/b/c/too-deep", "notes"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for repo in ["alpha", "group/beta", "node_modules/skipped", ".hidden", "a/b/c/too-deep"] {
            try git(repo, "init", "-q", "-b", "main")
            try git(repo, "-c", "user.name=T", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "First")
        }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: root.appendingPathComponent("alpha"))
        try Data("new".utf8).write(to: root.appendingPathComponent("group/beta/new file.txt"))
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func git(_ repo: String, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", root.appendingPathComponent(repo).path] + arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    func testFindsEveryRepositoryUnderAPlainFolder() async throws {
        let read = await AgentChangesColumn.children(of: .thisMac(folder: root.path), folder: root.path)
        let found = ChildRepositories.ordered(try XCTUnwrap(read))
        XCTAssertEqual(found.map { $0.name(under: root.path) }, ["group/beta", "alpha"], "changed first; links, hidden, vendored and deep ones left out")
        XCTAssertEqual(found.map(\.changedFiles), [1, 0])
        XCTAssertEqual(found.map(\.branch), ["main", "main"])
        XCTAssertNotNil(found.first?.headShort)
        XCTAssertEqual(ChildRepositoriesView.summary(found), "2 repositories, 1 with changes")
    }

    func testARepositoryItselfHasNoList() async {
        let folder = root.appendingPathComponent("alpha").path
        let read = await AgentChangesColumn.children(of: .thisMac(folder: folder), folder: folder)
        XCTAssertEqual(read, [])
    }

    func testTheHomeFolderIsNeverSearched() async {
        for folder in [NSHomeDirectory(), (NSHomeDirectory() as NSString).deletingLastPathComponent, "/"] {
            let read = await LocalWorkTreeProbe().repositories(under: folder)
            XCTAssertEqual(read, [], folder)
        }
    }

    func testReadsDistanceAndDetachedHeads() {
        let read = ChildRepositories.parse("/w/one\0topic\0abc1234\0       3\0002\t5\0/w/two\0\0def5678\0       0\0000 0\0")
        XCTAssertEqual(read, [ChildRepository(path: "/w/one", branch: "topic", headShort: "abc1234", changedFiles: 3, ahead: 2, behind: 5),
                              ChildRepository(path: "/w/two", branch: nil, headShort: "def5678")])
    }

    @MainActor
    func testWhatTheColumnShows() {
        typealias Column = AgentChangesColumn
        let removed = SessionWorkFolder.removed(RemovedWorktree(path: "/w/gone"))
        XCTAssertEqual(Column.shown(.launch, choice: nil, hasChildren: true), .children)
        XCTAssertEqual(Column.shown(.launch, choice: nil, hasChildren: false), .folder(.launch))
        XCTAssertEqual(Column.shown(.tree(root: "/w/one"), choice: nil, hasChildren: true), .repository("/w/one", followed: true))
        XCTAssertEqual(Column.shown(.tree(root: "/w/one"), choice: .all, hasChildren: true), .children)
        XCTAssertEqual(Column.shown(.tree(root: "/w/one"), choice: .repository("/w/two"), hasChildren: true), .repository("/w/two", followed: false))
        XCTAssertEqual(Column.shown(.tree(root: "/w/one"), choice: .all, hasChildren: false), .folder(.tree(root: "/w/one")))
        XCTAssertEqual(Column.shown(removed, choice: nil, hasChildren: true), .folder(removed))
    }

    /// Draws the list to a PNG in `CHANGES_COLUMN_PNG_DIR`; the window is never shown.
    @MainActor
    func testRender() throws {
        guard let out = ProcessInfo.processInfo.environment["CHANGES_COLUMN_PNG_DIR"] else { throw XCTSkip("set CHANGES_COLUMN_PNG_DIR to render") }
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let repositories = [
            ChildRepository(path: "/w/shop/api", branch: "import-release", headShort: "a", changedFiles: 12, ahead: 3, behind: 1),
            ChildRepository(path: "/w/shop/clients/web", branch: "main", headShort: "b", changedFiles: 1),
            ChildRepository(path: "/w/shop/docs", branch: "main", headShort: "c", behind: 4),
            ChildRepository(path: "/w/shop/infrastructure", headShort: "1a2b3c4"),
        ]
        for dark in [false, true] {
            let view = ChildRepositoriesView(folder: "/w/shop", place: .thisMac, repositories: repositories, reload: { nil }, refreshToken: nil, open: { _ in })
            let host = NSHostingView(rootView: view.frame(width: 420, height: 420))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            RunLoop.main.run(until: Date().addingTimeInterval(1))
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            try XCTUnwrap(image.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("children-\(dark ? "dark" : "light").png"))
        }
    }
}
