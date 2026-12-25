@testable import AgentsMate
@testable import AgentsMateChanges
import AgentsMateStatus
import DevMateGit
import DevMateUI
import Foundation
import XCTest

/// A made-up repository on disk with a linked worktree a session works in.
struct ExampleRepository {
    let root: URL
    var path: String { root.path }
    var worktree: String { path + "/.worktrees/fix-profiles" }

    init() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("example-app-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made.appendingPathComponent("Profiles"), withIntermediateDirectories: true)
        // The path git reports, with /var spelled as /private/var.
        root = URL(fileURLWithPath: String(cString: realpath(made.path, nil)))
        try git("init", "-q", "-b", "main")
        try write("README.md", "# example-app\n")
        try write("Profiles/one.plist", "<plist>one</plist>\n")
        try write("Profiles/two.plist", "<plist>two</plist>\n")
        try write(".gitignore", "/.worktrees/\n")
        try git("add", "-A")
        try git("commit", "-qm", "Start the example")
        try git("update-ref", "refs/remotes/origin/main", "HEAD")
        try git("worktree", "add", "-q", ".worktrees/fix-profiles", "-b", "fix-profiles")
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func write(_ relative: String, _ text: String, in folder: String? = nil) throws {
        let url = URL(fileURLWithPath: (folder ?? path) + "/" + relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Git with a deadline, never waiting on a helper it leaves running
    /// (a maintenance or fsmonitor process) that still holds its output open.
    @discardableResult
    func git(_ args: String..., in folder: String? = nil) throws -> String {
        let arguments = ["-C", folder ?? path, "-c", "user.name=Example", "-c", "user.email=dev@example.com",
                         "-c", "commit.gpgsign=false", "-c", "core.fsmonitor=false", "-c", "maintenance.auto=false",
                         "-c", "gc.auto=0"] + args
        guard let out = BoundedCommand.run("/usr/bin/git", arguments, timeout: 30, limit: 1 << 20), out.status == 0, !out.timedOut else {
            throw NSError(domain: "git", code: 1, userInfo: [NSLocalizedDescriptionKey: args.joined(separator: " ")])
        }
        return String(decoding: out.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Edit both profiles in the worktree and commit them, as the session did.
    func commitInWorktree() throws -> String {
        try write("Profiles/one.plist", "<plist>one, fixed</plist>\n", in: worktree)
        try write("Profiles/two.plist", "<plist>two, fixed</plist>\n", in: worktree)
        try git("commit", "-qam", "Fix the profiles", in: worktree)
        return try git("rev-parse", "HEAD", in: worktree)
    }

    /// The session's trail: it made the worktree, edited there and committed.
    func trail(commit: String?) -> SessionWorkTrail {
        SessionWorkTrail(
            touches: [.init(path: path), .init(path: worktree, base: path, branch: "fix-profiles"),
                      .init(path: worktree + "/Profiles/one.plist"), .init(path: worktree + "/Profiles/two.plist")],
            commits: commit.map { [.init(hash: String($0.prefix(7)), branch: "fix-profiles", folder: worktree + "/Profiles/two.plist")] } ?? [])
    }
}

/// On the main actor so the fixture's git calls, which block, stay off Swift's own threads.
@MainActor
final class SessionWorkFolderTests: XCTestCase {
    private var repo: ExampleRepository!

    override func setUp() async throws { repo = try ExampleRepository() }
    override func tearDown() async throws { repo.remove() }

    /// A probe waiting on a slow program must leave Swift's threads free for other work.
    func testWaitingForGitDoesNotHoldSwiftsThreads() async throws {
        let slow = repo.path + "/slow-git"
        try repo.write("slow-git", "#!/bin/sh\nsleep 4\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slow)
        let probe = LocalWorkTreeProbe(gitPath: slow)
        let path = repo.path
        let reads = (0 ..< ProcessInfo.processInfo.activeProcessorCount * 2).map { _ in
            Task.detached(priority: .utility) { _ = await probe.git(path, []) }
        }
        try await Task.sleep(for: .milliseconds(500))
        let asked = ContinuousClock.now
        await Task.detached(priority: .utility) {}.value
        let waited = ContinuousClock.now - asked
        for read in reads { await read.value }
        XCTAssertLessThan(waited, .seconds(2))
    }

    func testASessionWorkingInAWorktreeIsShownThere() async throws {
        let folder = await SessionWorkFolder.resolve(repo.trail(commit: nil), launch: repo.path, probe: LocalWorkTreeProbe())
        XCTAssertEqual(folder, .tree(root: repo.worktree))
    }

    func testASessionThatTouchedNothingShowsItsLaunchFolder() async throws {
        let probe = LocalWorkTreeProbe()
        let none = await SessionWorkFolder.resolve(SessionWorkTrail(), launch: repo.path, probe: probe)
        XCTAssertEqual(none, .launch)
        let onlyLaunch = await SessionWorkFolder.resolve(SessionWorkTrail(touches: [.init(path: repo.path + "/Profiles")]),
                                                         launch: repo.path, probe: probe)
        XCTAssertEqual(onlyLaunch, .launch, "a folder inside the launch work tree is the launch folder")
    }

    func testAPlaceOutsideAnyWorkTreeIsPassedOver() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("scratch-\(UUID().uuidString).txt").path
        FileManager.default.createFile(atPath: scratch, contents: Data())
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        var touches = repo.trail(commit: nil).touches
        touches.append(.init(path: scratch))
        let folder = await SessionWorkFolder.resolve(SessionWorkTrail(touches: touches), launch: repo.path, probe: LocalWorkTreeProbe())
        XCTAssertEqual(folder, .tree(root: repo.worktree))
    }

    func testARemovedWorktreeShowsTheSessionsLastCommitFromIt() async throws {
        let commit = try repo.commitInWorktree()
        var touches = repo.trail(commit: commit).touches
        touches.append(.init(path: repo.path))
        touches.append(.init(path: repo.worktree, base: repo.path, removesWorktree: true))
        try repo.git("worktree", "remove", "--force", ".worktrees/fix-profiles")
        let trail = SessionWorkTrail(touches: touches, commits: repo.trail(commit: commit).commits)

        let folder = await SessionWorkFolder.resolve(trail, launch: repo.path, probe: LocalWorkTreeProbe())
        XCTAssertEqual(folder, .removed(RemovedWorktree(path: repo.worktree, repo: repo.path, branch: "fix-profiles", commit: commit)),
                       "never the main checkout")

        let source = RemovedWorktreeCommitSource(removed: RemovedWorktree(path: repo.worktree, repo: repo.path, branch: "fix-profiles", commit: commit),
                                                 repo: repo.path, commit: commit, probe: LocalWorkTreeProbe(), place: .thisMac)
        let changes = try await source.changes(scope: .allChanges)
        XCTAssertEqual(changes.files.map(\.path), ["Profiles/one.plist", "Profiles/two.plist"])
        XCTAssertEqual(changes.files.map(\.insertions), [1, 1])
        XCTAssertEqual(changes.worktreeName, "fix-profiles")
        XCTAssertEqual(changes.branch, "fix-profiles")
        XCTAssertEqual(changes.commits.map(\.subject), ["Fix the profiles"])
        let diff = try await source.diff(of: changes.files[0], in: changes)
        XCTAssertTrue(diff.contains("+<plist>one, fixed</plist>"), diff)
    }

    func testARemovedWorktreeFindsItsCommitByBranchWhenNoHashWasPrinted() async throws {
        let commit = try repo.commitInWorktree()
        try repo.git("worktree", "remove", "--force", ".worktrees/fix-profiles")
        let folder = await SessionWorkFolder.resolve(repo.trail(commit: nil), launch: repo.path, probe: LocalWorkTreeProbe())
        XCTAssertEqual(folder, .removed(RemovedWorktree(path: repo.worktree, repo: repo.path, branch: "fix-profiles", commit: commit)))
    }

    func testARemovedWorktreeWhoseCommitIsGoneSaysOnlyThatItWasRemoved() async throws {
        try repo.git("worktree", "remove", "--force", ".worktrees/fix-profiles")
        try repo.git("branch", "-D", "fix-profiles")
        let folder = await SessionWorkFolder.resolve(repo.trail(commit: nil), launch: repo.path, probe: LocalWorkTreeProbe())
        XCTAssertEqual(folder, .removed(RemovedWorktree(path: repo.worktree, repo: repo.path, branch: "fix-profiles", commit: nil)))
    }

    func testNestedWorkTreesInTheCheckoutAreNotListedAsFiles() async throws {
        try repo.write("notes.txt", "notes\n")
        try repo.write("inside.txt", "x\n", in: repo.path + "/vendor/tool")
        try repo.git("init", "-q", in: repo.path + "/vendor/tool")
        try repo.git("worktree", "add", "-q", ".claude/worktrees/other", "-b", "other")
        let changes = try await ChangesCheckout.thisMac(folder: repo.path).source().changes(scope: .uncommitted)
        XCTAssertEqual(changes.files.map(\.path), ["notes.txt"],
                       "a nested repository and a worktree inside the checkout are not files")
    }

    func testRemoteAnswersParse() {
        let text = "/r/a\u{0}1\u{0}/r/a\u{0}/r\n\u{0}/r/.worktrees/x/f\u{0}0\u{0}/r/.worktrees\u{0}/r\u{0}/tmp/s\u{0}1\u{0}/tmp/s\u{0}\u{0}"
        let places = RemoteWorkTreeProbe.parsePlaces(text)
        XCTAssertEqual(places["/r/a"], WorkPlace(exists: true, ancestor: "/r/a", top: "/r"))
        XCTAssertEqual(places["/r/.worktrees/x/f"], WorkPlace(exists: false, ancestor: "/r/.worktrees", top: "/r"))
        XCTAssertEqual(places["/tmp/s"], WorkPlace(exists: true, ancestor: "/tmp/s", top: nil))
        XCTAssertEqual(SessionWorkFolder.firstMissing("/r/.worktrees/x/f", below: "/r/.worktrees"), "/r/.worktrees/x")
        XCTAssertFalse(RemoteWorkTreeProbe.isID("-oProxyCommand"))
        XCTAssertFalse(RemoteWorkTreeProbe.isID("../x"))
    }

    func testTheColumnMovesToTheWorkingFolderOnTheSameMac() {
        let launch = ChangesCheckout.remote(RemoteCheckout(alias: "laptop", folder: "/r", connectionOptions: []))
        XCTAssertEqual(AgentChangesColumn.checkout(launch, at: "/r/.worktrees/x"),
                       .remote(RemoteCheckout(alias: "laptop", folder: "/r/.worktrees/x", connectionOptions: [])))
        XCTAssertEqual(AgentChangesColumn.checkout(.thisMac(folder: "/r"), at: "/r/.worktrees/x"), .thisMac(folder: "/r/.worktrees/x"))
    }
}
