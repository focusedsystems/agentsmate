import XCTest
@testable import AgentsMateStatus

/// Made-up sessions that make a worktree, work and commit in it, and remove
/// it, in the record shapes Claude Code and Codex write.
final class SessionWorkTrailTests: XCTestCase {
    private let repo = "/Users/example/src/example-app"
    private var worktree: String { repo + "/.worktrees/fix-profiles" }

    private func read(_ lines: [String]) -> LaneTranscript {
        var transcript = LaneTranscript(path: "/dev/null", window: nil)
        transcript.consume(Data((lines.joined(separator: "\n") + "\n").utf8))
        return transcript
    }

    // MARK: Claude

    private func claude(_ object: [String: Any], cwd: String) -> String {
        var object = object
        object["cwd"] = cwd
        return Fixture.line(object)
    }

    private func claudeTool(_ id: String, _ name: String, _ input: [String: Any], cwd: String) -> String {
        claude(["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "id": id, "name": name, "input": input]]]],
               cwd: cwd)
    }

    private func claudeResult(_ id: String, _ text: String, cwd: String) -> String {
        claude(["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": id, "content": text]]],
                "toolUseResult": ["stdout": text, "stderr": ""]], cwd: cwd)
    }

    func testAClaudeSessionThatWorksInAWorktreeFollowsIt() {
        let t = read([
            claude(["type": "user", "message": ["role": "user", "content": "Fix the profiles"]], cwd: repo),
            claudeTool("1", "Bash", ["command": "git fetch -q && git worktree add .worktrees/fix-profiles -b fix-profiles origin/main"], cwd: repo),
            claudeResult("1", "Preparing worktree", cwd: repo),
            claudeTool("2", "Edit", ["file_path": worktree + "/Profiles/one.plist", "old_string": "a", "new_string": "b"], cwd: repo),
            claudeTool("3", "Bash", ["command": "git -C \(worktree) commit -qam 'Fix the profiles'"], cwd: repo),
            claudeResult("3", "[fix-profiles 1a2b3c4] Fix the profiles\n 2 files changed", cwd: repo),
            claudeTool("4", "Bash", ["command": "ls"], cwd: repo),
        ])
        XCTAssertEqual(t.workTrail.latest?.path, worktree)
        XCTAssertEqual(t.workTrail.touches.map(\.path), [repo, worktree + "/Profiles/one.plist", worktree])
        XCTAssertEqual(t.workTrail.touches.last?.branch, "fix-profiles", "the branch `worktree add -b` made is kept")
        XCTAssertEqual(t.workTrail.commits, [.init(hash: "1a2b3c4", branch: "fix-profiles", folder: worktree)])
    }

    func testAClaudeSessionThatCdsIntoAWorktreeFollowsItsFolder() {
        let t = read([
            claude(["type": "user", "message": ["role": "user", "content": "Go"]], cwd: repo),
            claudeTool("1", "Bash", ["command": "cd .worktrees/fix-profiles && swift build"], cwd: repo),
            claude(["type": "user", "message": ["role": "user", "content": "And test"]], cwd: worktree),
        ])
        XCTAssertEqual(t.workTrail.latest?.path, worktree)
    }

    func testRemovingTheWorktreeIsTheLastPlace() {
        let t = read([
            claude(["type": "user", "message": ["role": "user", "content": "Go"]], cwd: repo),
            claudeTool("1", "Write", ["file_path": worktree + "/a.txt", "content": "x"], cwd: repo),
            claudeTool("2", "Bash", ["command": "cd \(repo) && git worktree remove --force .worktrees/fix-profiles"], cwd: repo),
        ])
        XCTAssertEqual(t.workTrail.latest, .init(path: worktree, base: repo, removesWorktree: true))
    }

    func testASessionThatTouchedNothingHasOnlyItsStartingFolder() {
        let t = read([
            claude(["type": "user", "message": ["role": "user", "content": "What is this repo?"]], cwd: repo),
            claudeTool("1", "Bash", ["command": "ls && git status"], cwd: repo),
            claude(["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": "A sample app."]]]], cwd: repo),
        ])
        XCTAssertEqual(t.workTrail.touches.map(\.path), [repo])
        XCTAssertTrue(read([Fixture.prompt("hello")]).workTrail.isEmpty)
    }

    func testSidechainRecordsAreNotTheSessionsPlace() {
        var object: [String: Any] = ["type": "user", "isSidechain": true, "message": ["role": "user", "content": "x"]]
        object["cwd"] = "/tmp/elsewhere"
        XCTAssertTrue(read([Fixture.line(object)]).workTrail.isEmpty)
    }

    // MARK: Codex

    private func codex(_ type: String, _ payload: [String: Any]) -> String {
        Fixture.line(["type": type, "timestamp": "2026-01-01T00:00:00Z", "payload": payload])
    }

    private func codexCall(_ arguments: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])
        return codex("response_item", ["type": "function_call", "name": "exec_command", "call_id": "c",
                                       "arguments": String(decoding: data, as: UTF8.self)])
    }

    func testACodexRolloutThatWorksInAWorktreeFollowsIt() {
        let patch = "*** Begin Patch\n*** Update File: Profiles/two.plist\n@@\n-a\n+b\n*** End Patch\n"
        let t = read([
            codex("session_meta", ["id": "thread", "cwd": repo]),
            codex("turn_context", ["cwd": repo, "model": "example"]),
            codexCall(["cmd": "git worktree add .worktrees/fix-profiles -b fix-profiles origin/main", "workdir": repo]),
            codex("response_item", ["type": "custom_tool_call", "name": "apply_patch", "call_id": "p",
                                    "input": patch.replacingOccurrences(of: "Profiles/", with: worktree + "/Profiles/")]),
            codexCall(["cmd": "git commit -qam 'Fix the profiles'", "workdir": worktree]),
            codex("response_item", ["type": "function_call_output", "call_id": "c",
                                    "output": "Process exited with code 0\nOutput:\n[fix-profiles 9f8e7d6] Fix the profiles\n"]),
            codex("turn_context", ["cwd": repo, "model": "example"]),
        ])
        XCTAssertEqual(t.workTrail.latest?.path, worktree)
        XCTAssertTrue(t.workTrail.touches.contains { $0.path == worktree + "/Profiles/two.plist" })
        XCTAssertEqual(t.workTrail.commits.map(\.hash), ["9f8e7d6"])
        XCTAssertEqual(t.workTrail.commits.first?.folder, worktree)
    }

    func testACodexShellArrayAndAPatchRelativeToItsWorkdir() {
        let t = read([
            codex("turn_context", ["cwd": repo]),
            codexCall(["command": ["bash", "-lc", "git -C .worktrees/fix-profiles status"]]),
            codexCall(["command": ["apply_patch", "*** Begin Patch\n*** Add File: notes.txt\n+x\n*** End Patch"], "workdir": worktree]),
        ])
        XCTAssertEqual(t.workTrail.latest?.path, worktree + "/notes.txt")
    }

    // MARK: Parsing

    func testCommandsNameTheirPlaces() {
        let touches = SessionWorkTrail.touches(
            inCommand: "FOO=1 git -c a=b -C '/x/y z' worktree add -b side ../side-tree; echo '&& cd /nowhere' | cat", base: "/start")
        XCTAssertEqual(touches, [.init(path: "/x/y z"), .init(path: "/x/side-tree", base: "/x/y z", branch: "side")])
        XCTAssertEqual(SessionWorkTrail.touches(inCommand: "cd ~/src && cd $HOME", base: "/start"), [])
        XCTAssertEqual(SessionWorkTrail.touches(inCommand: "cat <<'EOF'\ncd /nowhere\nEOF", base: "/start"), [])
    }

    func testPathsAreTidiedByTextAlone() {
        XCTAssertEqual(SessionWorkTrail.resolve("../b/./c/", base: "/x/a"), "/x/b/c")
        XCTAssertEqual(SessionWorkTrail.resolve("/private/var/x", base: nil), "/private/var/x", "no disk lookup rewrites it")
        XCTAssertEqual(SessionWorkTrail.resolve("/..", base: nil), "/")
    }

    func testCommitLines() {
        let text = "[main (root-commit) abcdef0] Start\n[detached HEAD 1234567] Try\nnot [a b] line\n"
        let found = SessionWorkTrail.commitLines(in: text)
        XCTAssertEqual(found.map(\.hash), ["abcdef0", "1234567"])
        XCTAssertEqual(found.map(\.branch), ["main", nil])
    }
}
