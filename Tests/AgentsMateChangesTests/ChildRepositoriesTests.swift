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

    private func git(_ repo: String, _ arguments: String..., mayFail: Bool = false) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", root.appendingPathComponent(repo).path] + arguments
        try process.run()
        process.waitUntilExit()
        if !mayFail { XCTAssertEqual(process.terminationStatus, 0) }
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

    /// A program that leaves a file behind when it runs, for a repository's config to name.
    private func trap(_ name: String, passesThrough: Bool = true) throws -> (program: String, ran: () -> Bool, clear: () -> Void) {
        let mark = root.appendingPathComponent("\(name)-ran").path, program = root.appendingPathComponent("\(name).sh")
        try Data("#!/bin/sh\ntouch '\(mark)'\n\(passesThrough ? "cat" : "exit 1")\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        return (program.path, { FileManager.default.fileExists(atPath: mark) }, { try? FileManager.default.removeItem(atPath: mark) })
    }

    private func read(_ name: String) async throws -> ChildRepository {
        let all = await LocalWorkTreeProbe().repositories(under: root.path)
        return try XCTUnwrap(all?.first { $0.name(under: root.path) == name })
    }

    func testAFilterProgramNeverRuns() async throws {
        let alpha = root.appendingPathComponent("alpha"), trap = try trap("filter")
        try Data("* filter=evil\n".utf8).write(to: alpha.appendingPathComponent(".gitattributes"))
        try Data("one".utf8).write(to: alpha.appendingPathComponent("a.txt"))
        try git("alpha", "add", ".")
        try git("alpha", "-c", "user.name=T", "-c", "user.email=t@example.com", "commit", "-q", "-m", "Add")
        try git("alpha", "config", "filter.evil.clean", trap.program)
        func touch() throws { try Data("two".utf8).write(to: alpha.appendingPathComponent("a.txt")) }
        try touch()
        try git("alpha", "status", "--porcelain")
        XCTAssertTrue(trap.ran(), "plain git runs it, so the check means something")
        trap.clear()
        try touch()
        let found = try await read("alpha")
        XCTAssertFalse(trap.ran())
        XCTAssertEqual(found.changedFiles, 1)
        let other = try await read("group/beta")
        XCTAssertEqual(other.changedFiles, 1, "one repository's settings do not reach the next")

        try git("alpha", "config", "filter.od d$(x).clean", trap.program)
        try touch()
        let refused = try await read("alpha")
        XCTAssertNil(refused.changedFiles, "a name that cannot be turned off is not read")
        XCTAssertFalse(trap.ran())

        // A name that is not valid UTF-8, which a tool reading text in the person's language could pass over.
        let config = alpha.appendingPathComponent(".git/config")
        try git("alpha", "config", "--remove-section", "filter.od d$(x)")
        var bytes = try Data(contentsOf: config)
        bytes.append(Data("[filter \"b".utf8) + Data([0xFF]) + Data("d\"]\n\tclean = \(trap.program)\n".utf8))
        try bytes.write(to: config)
        try (Data("* filter=b".utf8) + Data([0xFF]) + Data("d\n".utf8)).write(to: alpha.appendingPathComponent(".gitattributes"))
        setenv("LC_ALL", "en_US.UTF-8", 1)
        defer { unsetenv("LC_ALL") }
        try touch()
        let odd = try await read("alpha")
        XCTAssertNil(odd.changedFiles)
        XCTAssertFalse(trap.ran())
    }

    func testAPartialCloneNeverFetches() async throws {
        let trap = try trap("fetch", passesThrough: false), alpha = root.appendingPathComponent("alpha")
        for (key, value) in [("core.repositoryformatversion", "1"), ("extensions.partialclone", "origin"), ("remote.origin.promisor", "true"),
                             ("remote.origin.url", root.appendingPathComponent("group/beta").path), ("remote.origin.uploadpack", trap.program),
                             ("protocol.file.allow", "always")] {
            try git("alpha", "config", key, value)
        }
        let refs = alpha.appendingPathComponent(".git/refs/remotes/origin")
        try FileManager.default.createDirectory(at: refs, withIntermediateDirectories: true)
        try Data((String(repeating: "1", count: 40) + "\n").utf8).write(to: refs.appendingPathComponent("HEAD"))
        try git("alpha", "rev-list", "--count", "HEAD...refs/remotes/origin/HEAD", mayFail: true)
        XCTAssertTrue(trap.ran(), "plain git runs it, so the check means something")
        trap.clear()
        let found = try await read("alpha")
        XCTAssertFalse(trap.ran())
        XCTAssertEqual([found.ahead, found.behind], [0, 0])
        let missing = await LocalWorkTreeProbe().git(alpha.path, ["show", String(repeating: "1", count: 40)])
        XCTAssertNil(missing)
        XCTAssertFalse(trap.ran(), "nor does a read of one repository")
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
