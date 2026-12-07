import XCTest
@testable import AgentsMate
import AgentsMateStatus

final class TerminalColorSchemeRequestsTests: XCTestCase {
    func testFindsRequestsSplitAcrossReads() {
        var scanner = TerminalColorSchemeRequests()
        XCTAssertEqual(scanner.scan(Array("abc\u{1b}[?20".utf8)), [])
        XCTAssertEqual(scanner.scan(Array("31h\u{1b}[?996n\u{1b}[?2031l".utf8)), [.subscribe, .query, .unsubscribe])
    }
}

final class CommandLaneBackendTests: XCTestCase {
    private let lane = AgentLane(id: "a", title: "A", directory: URL(fileURLWithPath: "/w/it's"), backendID: "x")

    func testTmuxLanePassesTheQuotedFolder() {
        let backend = CommandLaneBackend.tmuxLane(id: "x", displayName: "X", command: "lane-wrapper", statusAgent: "claude")
        let launch = backend.launch(for: lane, shell: "/bin/zsh")
        XCTAssertEqual(launch.executable, "/bin/zsh")
        XCTAssertEqual(launch.arguments, ["-l", "-i", "-c", "lane-wrapper '/w/it'\\''s'"])
        XCTAssertEqual(launch.directory, "/w/it's")
        XCTAssertTrue(backend.keepsRunningWhenDetached)
        XCTAssertEqual(backend.statusMatch(for: lane), .directory("/w/it's", agent: "claude"))
    }

    func testCommandCanReturnToShell() {
        let backend = CommandLaneBackend(id: "c", displayName: "C", command: "codex", returnsToShell: true)
        XCTAssertEqual(backend.launch(for: lane, shell: "/bin/zsh").arguments.last, "codex; exec '/bin/zsh' -l")
        XCTAssertEqual(backend.statusMatch(for: lane), LaneStatusMatch.none)
    }

    func testEmptyCommandIsTheLoginShell() {
        XCTAssertEqual(CommandLaneBackend.shell.launch(for: lane, shell: "/bin/bash").arguments, ["-l"])
    }

    func testEnvironmentDropsAnotherTerminalsIdentity() {
        let env = AgentLaneSession.scrubbed(["TMUX": "x", "CMUX_WORKSPACE_ID": "1", "CLAUDECODE": "1", "HOME": "/h"])
        XCTAssertEqual(env, ["HOME": "/h"])
    }

    /// An app opened from inside a lane wrapper's detached run must not pass
    /// that mode on: every lane would print its id and exit instead of attaching.
    func testEnvironmentDropsTheLaneWrappersSwitches() {
        let env = AgentLaneSession.scrubbed(["CLAUDE_BG_LANE_MODE": "detached", "CLAUDE_BG_LANE_KEEP_ID": "1",
                                             "CLAUDE_BG_LANE_NO_ATTACH": "1", "CLAUDE_BG_LANE_MODEL": "sonnet",
                                             "AGENTSMATE_LANE": "Personal", "AGENTSMATE_LANE_FRESH": "1",
                                             "CLAUDE_JOB_DIR": "/j", "CLAUDE_REMOTE_HOST": "hub", "HOME": "/h"])
        XCTAssertEqual(env, ["CLAUDE_REMOTE_HOST": "hub", "HOME": "/h"])
    }
}

@MainActor
final class AgentLaneStoreTests: XCTestCase {
    private func makeStore() -> AgentLaneStore {
        let defaults = UserDefaults(suiteName: "agentsmate-tests-\(UUID().uuidString)")!
        return AgentLaneStore(configuration: .init(termProgram: "Test"),
                              backends: [CommandLaneBackend.shell], statusFeed: nil, defaults: defaults)
    }

    private func lane(_ id: String, closable: Bool = false) -> AgentLane {
        AgentLane(id: id, title: id.uppercased(), backendID: "shell", isClosable: closable)
    }

    func testSyncKeepsOpenedLanesAndSelectsFirst() {
        let store = makeStore()
        store.sync(lanes: [lane("a"), lane("b")])
        XCTAssertEqual(store.selectedID, "a")
        XCTAssertEqual(store.lanes.map(\.id), ["a", "b"])
        store.sync(lanes: [lane("b")])
        XCTAssertEqual(store.lanes.map(\.id), ["b"])
        XCTAssertEqual(store.selectedID, "b")
        XCTAssertNil(store.sessions["a"])
    }

    func testShortcutsOutsideTheSetPassThrough() {
        let store = makeStore()
        store.sync(lanes: [lane("a"), lane("b")])
        XCTAssertFalse(store.handle(.newLane, from: "a"))
        XCTAssertFalse(store.handle(.closeLane, from: "a"))
        XCTAssertTrue(store.handle(.clear, from: "a"))
    }

    func testFixedLanesCannotBeClosed() {
        let store = makeStore()
        store.sync(lanes: [lane("a")])
        store.close("a")
        XCTAssertEqual(store.lanes.map(\.id), ["a"])
    }

    func testRecordsWantingAttentionFlagLanesOutOfSight() {
        let store = makeStore()
        store.sync(lanes: [lane("a")])
        let session = store.sessions["a"]!
        session.update(record: LaneStatus(agent: "claude", state: .running, lane: "a", event: "UserPromptSubmit"))
        XCTAssertFalse(session.needsAttention)
        session.update(record: LaneStatus(agent: "claude", state: .permissionRequested, lane: "a", event: "Notification"))
        XCTAssertEqual(session.status, .permissionRequested)
        XCTAssertTrue(session.needsAttention)
        session.isShown = true
        XCTAssertFalse(session.needsAttention)
        session.update(record: LaneStatus(agent: "claude", state: .ended, lane: "a", event: "SessionEnd", updatedAt: Date(timeIntervalSinceNow: 1)))
        XCTAssertEqual(session.status, .notOpened)
    }
}

final class ClaudeBackgroundLaneBackendTests: XCTestCase {
    func testAttachesOrStartsTheFolderNamedSession() {
        let lane = AgentLane(id: "x", title: "X", directory: URL(fileURLWithPath: "/w/My Repo.app"), backendID: "claude-bg")
        let backend = ClaudeBackgroundLaneBackend()
        XCTAssertEqual(ClaudeBackgroundLaneBackend.folderName(lane), "my-repo-app")
        let line = backend.launch(for: lane, shell: "/bin/zsh").arguments.last ?? ""
        XCTAssertTrue(line.hasPrefix("out=$(claude --bg -n 'my-repo-app')"), line)
        XCTAssertTrue(line.hasSuffix("exec claude attach \"$id\""), "a new session is attached by the id it printed")
        XCTAssertFalse(line.contains("attach 'my-repo-app'"), "never attached by name")
        XCTAssertEqual(backend.statusMatch(for: lane), .lane("my-repo-app"))
    }

    func testTheStartLineReadsTheIDClaudePrints() throws {
        let line = ClaudeBackgroundLaneBackend.startLine(claude: "fake-claude", name: "Thimble 2", arguments: [])
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("am-fake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = dir.appendingPathComponent("fake-claude")
        try """
        #!/bin/sh
        if [ "$1" = "--bg" ]; then
          printf 'backgrounded \\302\\267 b7c18466 \\302\\267 %s (idle)\\n  claude agents             list sessions\\n  claude attach b7c18466    open in this terminal\\n' "$3"
        else
          echo "$@"
        fi
        """.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", line]
        process.environment = ["PATH": dir.path + ":/usr/bin:/bin"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(output, "attach b7c18466\n")
    }

    func testANameResolvesToAnIDExactlyThenIgnoringCaseNeverByPart() {
        let rec = { (id: String, name: String, dir: String) in
            LaneStatus(agent: "claude", state: .running, lane: name, directory: dir, sessionID: id,
                       message: ClaudeAgentsList.backgroundMessage, event: "claude agents", updatedAt: Date(), agentID: id)
        }
        let records = [rec("7344ef63", "Personal - Thimble", "/w/thimble"), rec("7c4cc4bb", "thimble", "/w/thimble"),
                       rec("5fe18022", "Port the thimble sidebar", "/w/thimble"),
                       rec("bbbb0002", "Notes", "/w/thimble"), rec("cccc0003", "notes", "/w/thimble"),
                       rec("eeee0005", "Twin", "/w/thimble"), rec("ffff0006", "Twin", "/w/thimble/"),
                       rec("dddd0004", "Other", "/w/elsewhere")]
        typealias B = ClaudeBackgroundLaneBackend
        XCTAssertEqual(B.resolve(name: "thimble", in: "/w/thimble", records: records), .one("7c4cc4bb"),
                       "the one session with exactly that name, not the two that contain it")
        XCTAssertEqual(B.resolve(name: "THIMBLE", in: "/w/thimble/", records: records), .one("7c4cc4bb"), "case aside")
        XCTAssertEqual(B.resolve(name: "personal - thimble", in: "/w/thimble", records: records), .one("7344ef63"))
        XCTAssertEqual(B.resolve(name: "Twin", in: "/w/thimble", records: records), .several(["eeee0005", "ffff0006"]),
                       "two live sessions with the same name in one folder: attach neither")
        XCTAssertEqual(B.resolve(name: "Notes", in: "/w/thimble", records: records), .several(["bbbb0002", "cccc0003"]),
                       "names that differ only in case are both candidates")
        XCTAssertEqual(B.resolve(name: "Port", in: "/w/thimble", records: records), .none, "never part of a name")
        XCTAssertEqual(B.resolve(name: "Other", in: "/w/thimble", records: records), .none, "only in the lane's folder")
        let line = B.ambiguousLine(name: "NOTES", ids: ["bbbb0002", "cccc0003"])
        XCTAssertFalse(line.contains("claude"), "attaches nothing")
        XCTAssertTrue(line.contains("bbbb0002, cccc0003"))
    }

    private func backend(listing json: String) throws -> (ClaudeBackgroundLaneBackend, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("am-bg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var backend = ClaudeBackgroundLaneBackend(id: "bg")
        backend.agentsListCache = dir.appendingPathComponent("claude-agents.json")
        backend.startedIDDirectory = dir.appendingPathComponent("started")
        try Data(json.utf8).write(to: backend.agentsListCache)
        return (backend, dir)
    }

    private let listing = #"""
    [{"id":"7c4cc4bb","name":"thimble","cwd":"/w/thimble","kind":"background","state":"done"},
     {"id":"1a2b3c4d","name":"Thimble 2","cwd":"/w/thimble","kind":"interactive","status":"idle"}]
    """#

    func testADuplicateNeverTakesARunningSessionByName() throws {
        let (backend, dir) = try backend(listing: listing)
        defer { try? FileManager.default.removeItem(at: dir) }
        var lane = AgentLane(id: "copy", title: "Thimble 2", directory: URL(fileURLWithPath: "/w/thimble"), backendID: "bg")
        lane.sessionName = "thimble"
        XCTAssertEqual(backend.resolution(for: lane), .one("7c4cc4bb"))
        lane.startsNewSession = true
        XCTAssertEqual(backend.resolution(for: lane), .none, "must start new: the name is never looked up")
        let line = backend.launch(for: lane, shell: "/bin/zsh").arguments.last ?? ""
        XCTAssertTrue(line.contains(backend.startedIDFile(for: lane).path), "the printed id is recorded for the row")
        try FileManager.default.createDirectory(at: backend.startedIDDirectory, withIntermediateDirectories: true)
        try "b7c18466\n".write(to: backend.startedIDFile(for: lane), atomically: true, encoding: .utf8)
        XCTAssertEqual(backend.resolution(for: lane), .one("b7c18466"), "then it attaches the id its start printed")
    }

    func testAnInteractiveSessionOrAnotherRowsSessionIsNeverBound() throws {
        let (backend, dir) = try backend(listing: listing)
        defer { try? FileManager.default.removeItem(at: dir) }
        var lane = AgentLane(id: "a", title: "A", directory: URL(fileURLWithPath: "/w/thimble"), backendID: "bg")
        lane.sessionName = "Thimble 2"
        XCTAssertEqual(backend.resolution(for: lane), .none, "the interactive session of that name is not a candidate")
        lane.sessionName = "thimble"
        backend.holders.set(["7c4cc4bb": "other-row"])
        XCTAssertEqual(backend.resolution(for: lane), .held("7c4cc4bb"))
        XCTAssertNil(backend.attachID(for: lane), "so stop leaves it alone too")
        XCTAssertFalse(backend.launch(for: lane, shell: "/bin/zsh").arguments.last?.contains("claude") == true)
        backend.holders.set(["7c4cc4bb": "a"])
        XCTAssertEqual(backend.resolution(for: lane), .one("7c4cc4bb"), "its own row may")
    }

    private let full = "97a86545-1111-4222-8333-444455556666"

    private var runningListing: String {
        #"[{"id":"7c4cc4bb","sessionId":"97a86545-1111-4222-8333-444455556666","name":"thimble","cwd":"/w/thimble","kind":"background","state":"working"}]"#
    }

    func testARowAttachesOnlyItsOwnLiveID() throws {
        let (backend, dir) = try backend(listing: runningListing)
        defer { try? FileManager.default.removeItem(at: dir) }
        var lane = AgentLane(id: "x", title: "X", directory: URL(fileURLWithPath: "/w/thimble"), backendID: "bg")
        lane.agentSessionID = "7c4cc4bb"
        lane.sessionName = "thimble"
        XCTAssertEqual(backend.launch(for: lane, shell: "/bin/zsh").arguments.last, ClaudeAttachGuard.watchMarker + "exec claude attach '7c4cc4bb'")
        XCTAssertEqual(backend.statusMatch(for: lane), .session("7c4cc4bb"), "never by folder or name once it has an id")
        let other = LaneStatus(agent: "claude", state: .running, lane: "bg-lane", directory: "/w/thimble",
                               sessionID: "51cbdd11-0000-4000-8000-000000000000", event: "PreToolUse")
        XCTAssertNil(backend.statusMatch(for: lane).find(in: [other]), "a different session is never reported under the row")
    }

    func testAStoppedSessionIsNotWokenByItsRow() throws {
        let (backend, dir) = try backend(listing: "[]")
        defer { try? FileManager.default.removeItem(at: dir) }
        var lane = AgentLane(id: "x", title: "X", directory: URL(fileURLWithPath: "/w/thimble"), backendID: "bg")
        lane.agentSessionID = "7c4cc4bb"
        XCTAssertEqual(backend.liveness(of: "7c4cc4bb"), .stopped)
        let line = backend.launch(for: lane, shell: "/bin/zsh").arguments.last ?? ""
        XCTAssertFalse(line.contains("claude attach"), line)
        XCTAssertFalse(line.contains("--bg"), "and no new session either: \(line)")
        XCTAssertTrue(line.contains("is stopped"))
    }

    func testStoppingForgetsTheSessionInTheSharedList() throws {
        let (backend, dir) = try backend(listing: runningListing)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(backend.liveness(of: "7c4cc4bb"), .live)
        backend.forgetInList("7c4cc4bb")
        XCTAssertEqual(backend.liveness(of: "7c4cc4bb"), .stopped)
        try FileManager.default.removeItem(at: backend.agentsListCache)
        XCTAssertEqual(backend.liveness(of: "7c4cc4bb"), .unknown)
    }

    func testResumeRunsTheFullSessionIDInTheRowsOwnFolder() throws {
        let (backend, dir) = try backend(listing: runningListing)
        defer { try? FileManager.default.removeItem(at: dir) }
        var lane = AgentLane(id: "x", title: "X", directory: URL(fileURLWithPath: "/w/thimble"), backendID: "bg")
        lane.agentSessionID = "7c4cc4bb"
        let plain = backend.resumeLaunch(for: lane, shell: "/bin/zsh", stoppingBackground: false)
        XCTAssertTrue(plain.arguments.last?.contains("claude --bg '--resume' '\(full)')") == true, "a background resume: \(plain.arguments.last ?? "")")
        XCTAssertTrue(plain.arguments.last?.hasSuffix("exec claude attach \"$id\"") == true)
        XCTAssertFalse(plain.arguments.last?.contains("exec claude --resume") == true, "never a foreground resume that dies with the pane")
        XCTAssertEqual(plain.directory, "/w/thimble")
        let here = backend.resumeLaunch(for: lane, shell: "/bin/zsh", stoppingBackground: true)
        let hereLine = here.arguments.last ?? ""
        XCTAssertTrue(hereLine.hasPrefix("claude stop '7c4cc4bb' || { printf '%s\\n' "), hereLine)
        XCTAssertTrue(hereLine.contains("exit 1; }; out=$(claude --bg '--resume' '\(full)')"),
                      "the resume follows only a successful stop: \(hereLine)")
        lane.agentConversationID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        XCTAssertTrue(backend.resumeLaunch(for: lane, shell: "/bin/zsh", stoppingBackground: false).arguments.last?
            .contains("'--resume' 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee'") == true, "the row's own record wins")
        XCTAssertEqual(backend.statusMatch(for: lane), .firstOf([.session("7c4cc4bb"), .session("aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")]))
    }

    func testResumeWithoutAFullIDShowsAnErrorAndStartsNothing() throws {
        let (backend, dir) = try backend(listing: "[]")
        defer { try? FileManager.default.removeItem(at: dir) }
        var lane = AgentLane(id: "x", title: "X", directory: URL(fileURLWithPath: "/w/thimble"), backendID: "bg")
        lane.agentSessionID = "7c4cc4bb"
        for stopping in [false, true] {
            let line = backend.resumeLaunch(for: lane, shell: "/bin/zsh", stoppingBackground: stopping).arguments.last ?? ""
            XCTAssertFalse(line.contains("claude"), line)
            XCTAssertTrue(line.contains("not known"))
        }
        lane.agentSessionID = nil
        XCTAssertFalse((backend.resumeLaunch(for: lane, shell: "/bin/zsh", stoppingBackground: true).arguments.last ?? "").contains("claude"))
    }

    func testAKnownIDIsAttachedAndAnotherHostsLaneIsNotGuessedHere() throws {
        let (backend, dir) = try backend(listing: runningListing)
        defer { try? FileManager.default.removeItem(at: dir) }
        var lane = AgentLane(id: "x", title: "X", directory: URL(fileURLWithPath: "/w/thimble"), backendID: "claude-bg")
        lane.agentSessionID = "7c4cc4bb"
        XCTAssertEqual(backend.launch(for: lane, shell: "/bin/zsh").arguments.last,
                       ClaudeAttachGuard.watchMarker + "exec claude attach '7c4cc4bb'")
        lane.agentSessionID = nil
        lane.host = "desk"
        let line = backend.launch(for: lane, shell: "/bin/zsh").arguments.last ?? ""
        XCTAssertFalse(line.contains("claude"), "neither this Mac's list nor a new session here: \(line)")
    }
}

final class SessionIDFileTests: XCTestCase {
    func testSessionIDFileWinsOverTheFolder() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("agentsmate-id-\(UUID().uuidString)")
        let lane = AgentLane(id: "a", title: "A", directory: URL(fileURLWithPath: "/w"), backendID: "x")
        let backend = CommandLaneBackend.tmuxLane(id: "x", displayName: "X", command: "w", statusAgent: "claude",
                                                  sessionIDFile: { _ in file })
        XCTAssertEqual(backend.statusMatch(for: lane), .directory("/w", agent: "claude"))
        try "73f6db7c\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(backend.statusMatch(for: lane), .session("73f6db7c"))
    }
}

final class TmuxPresenceTests: XCTestCase {
    func testParsesSessionList() {
        let list = TmuxPresenceSource.parse("a\t0\t/w/a\nb\t2\t\nbad line\n")
        XCTAssertEqual(list, [LanePresence(name: "a", directory: "/w/a", attachedClients: 0),
                              LanePresence(name: "b", directory: nil, attachedClients: 2)])
        let lane = AgentLane(id: "x", title: "X", directory: URL(fileURLWithPath: "/w/a"), backendID: "s")
        XCTAssertEqual(list.find(for: lane, match: .directory("/w/a", agent: nil))?.name, "a")
        XCTAssertEqual(list.find(for: lane, match: .lane("b"))?.attachedClients, 2)
    }
}

@MainActor
final class ReopenAsTests: XCTestCase {
    func testReopenSwitchesAFixedLaneAndRemembersIt() {
        let defaults = UserDefaults(suiteName: "agentsmate-reopen-\(UUID().uuidString)")!
        let claude = CommandLaneBackend(id: "claude", displayName: "Claude", command: "true")
        let codex = CommandLaneBackend(id: "codex", displayName: "Codex", command: "true")
        func makeStore() -> AgentLaneStore {
            AgentLaneStore(configuration: .init(termProgram: "Test", reopenChoices: [
                LaneReopenChoice("Claude", backendID: "claude"), LaneReopenChoice("Codex", backendID: "codex"),
            ]), backends: [claude, codex], statusFeed: nil, defaults: defaults)
        }
        let store = makeStore()
        store.sync(lanes: [AgentLane(id: "a", title: "A", backendID: "claude")])
        store.reopen("a", as: "codex")
        XCTAssertEqual(store.lanes.first?.backendID, "codex")
        XCTAssertEqual(store.sessions["a"]?.backend.id, "codex")
        store.detachAll()

        let again = makeStore()
        again.sync(lanes: [AgentLane(id: "a", title: "A", backendID: "claude")])
        XCTAssertEqual(again.lanes.first?.backendID, "codex")
        XCTAssertEqual(LaneShortcutBindings().binding(for: .reopenCodexRemote)?.display, "⇧⌘X")
    }
}

final class ClipboardRequestTests: XCTestCase {
    private let payload = Data("copied text".utf8).base64EncodedString()

    func testFindsEverySelectionAcrossReads() {
        var scanner = ClipboardRequests()
        let sequence = Array("before\u{1b}]52;;\(payload)\u{07}after".utf8)
        XCTAssertEqual(scanner.scan(sequence[0..<12]), [])
        XCTAssertEqual(scanner.scan(sequence[12...]), ["copied text"], "tmux's empty selection, split across reads")
        XCTAssertEqual(scanner.scan(Array("\u{1b}]52;c;\(payload)\u{07}".utf8)), ["copied text"], "Claude Code and Codex send c")
        XCTAssertEqual(scanner.scan(Array("\u{1b}]52;p;\(payload)\u{1b}\\".utf8)), ["copied text"], "ST terminator")
        XCTAssertEqual(scanner.scan(Array("\u{1b}]52;cs0;\(payload)\u{07}".utf8)), ["copied text"])
        XCTAssertEqual(scanner.scan(Array("\u{1b}]11;?\u{07}plain".utf8)), [])
    }

    func testSplitsAnywhere() {
        let sequence = Array("x\u{1b}]52;c;\(payload)\u{1b}\\y".utf8)
        for cut in 1..<sequence.count {
            var scanner = ClipboardRequests()
            let found = scanner.scan(sequence[0..<cut]) + scanner.scan(sequence[cut...])
            XCTAssertEqual(found, ["copied text"], "cut at \(cut)")
        }
    }

    func testNeverAnswersAReadAndSkipsBadWrites() {
        var scanner = ClipboardRequests()
        XCTAssertEqual(scanner.scan(Array("\u{1b}]52;c;?\u{07}".utf8)), [], "a query is not a write")
        XCTAssertEqual(scanner.scan(Array("\u{1b}]52;;?\u{1b}\\".utf8)), [])
        XCTAssertEqual(scanner.scan(Array("\u{1b}]52;c;\u{07}".utf8)), [], "an empty write would only wipe the clipboard")
        XCTAssertEqual(scanner.scan(Array("\u{1b}]52;x;\(payload)\u{07}".utf8)), [], "unknown selection")
        XCTAssertEqual(scanner.scan(Array("\u{1b}]52;c;\(payload)\u{1b}[0m\u{07}".utf8)), [], "cut short by another escape")
    }

    func testUnwrapsTmuxPassthrough() {
        let inner = "\u{1b}]52;c;\(payload)\u{07}".replacingOccurrences(of: "\u{1b}", with: "\u{1b}\u{1b}")
        let wrapped = Array("\u{1b}Ptmux;\(inner)\u{1b}\\".utf8)
        var scanner = ClipboardRequests()
        XCTAssertEqual(scanner.scan(wrapped), ["copied text"])
        for cut in 1..<wrapped.count {
            var split = ClipboardRequests()
            XCTAssertEqual(split.scan(wrapped[0..<cut]) + split.scan(wrapped[cut...]), ["copied text"], "cut at \(cut)")
        }
        let st = "\u{1b}]52;;\(payload)\u{1b}\\".replacingOccurrences(of: "\u{1b}", with: "\u{1b}\u{1b}")
        XCTAssertEqual(scanner.scan(Array("\u{1b}Ptmux;\(st)\u{1b}\\".utf8)), ["copied text"], "inner ST terminator")
    }
}
