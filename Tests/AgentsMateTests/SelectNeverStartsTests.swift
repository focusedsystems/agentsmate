import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// Selecting a row never starts a session, whatever runs the row and whatever did the selecting; a running one still
/// attaches by itself. A started terminal is a closure that records the launch, so nothing here runs an agent.
@MainActor
final class SelectNeverStartsTests: XCTestCase {
    private var folder: URL!
    private var starts: [(id: String, line: String)] = []
    private let full = "11111111-2222-4333-8444-555555555555"
    private let hosts = AgentHosts(hosts: [.init(name: "hub-mac", role: .hub, platform: "mac"),
                                           .init(name: "laptop", role: .client, platform: "mac")], selfName: "laptop")

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("select-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder!
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    }

    private var cache: URL { folder.appendingPathComponent("agents.json") }

    private func writeList(_ ids: [String]) throws {
        let entries = ids.map { ["id": $0, "kind": "background", "state": "working", "pid": 4242, "name": "other",
                                 "cwd": "/w/docs", "sessionId": full] as [String: Any] }
        try JSONSerialization.data(withJSONObject: entries).write(to: cache)
    }

    private func makeStore(statusFeed: LaneStatusFeed? = nil, hostSessions: Bool = false, workspaceFile: URL? = nil) -> AgentLaneStore {
        var claude = ClaudeBackgroundLaneBackend(id: "bg", claude: "/usr/bin/false")
        claude.agentsListCache = cache
        claude.startedIDDirectory = folder.appendingPathComponent("started", isDirectory: true)
        let wrapper = CommandLaneBackend.tmuxLane(id: "wrap", displayName: "Claude Remote", command: "claude-remote", statusAgent: "claude",
                                                  tmuxSessions: TmuxLaneSessions(sessionName: { @Sendable lane in lane.sessionName ?? "docs" }))
        let codex = CommandLaneBackend.tmuxLane(id: "cx", displayName: "Codex Remote", command: "codex-remote", statusAgent: "codex",
                                                tmuxSessions: TmuxLaneSessions(sessionName: { @Sendable lane in lane.sessionName ?? "cx-docs" }))
        let plain = CommandLaneBackend(id: "plain", displayName: "Plain", command: "codex", statusAgent: "codex")
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  hostSessions: hostSessions ? HostSessionsConfiguration(claude: "/usr/bin/false", tmux: "/usr/bin/false", ssh: "/usr/bin/false") : nil)
        config.findsDetachedSessions = false
        config.notifies = false
        config.workspaceFile = workspaceFile
        let store = AgentLaneStore(configuration: config, backends: [claude, wrapper, codex, plain], statusFeed: statusFeed,
                                   defaults: UserDefaults(suiteName: "agentsmate-select-\(UUID().uuidString)")!)
        store.sessionStartProbeForTests = { [unowned self] id, launch in
            self.starts.append((id, launch?.arguments.last ?? "<backend's own>"))
        }
        store.claudeListForTests = { _ in nil }
        return store
    }

    private func add(_ store: AgentLaneStore, _ id: String, _ backend: String, short: String? = nil, closable: Bool = true,
                     host: String? = nil) {
        var lane = AgentLane(id: id, title: id, directory: URL(fileURLWithPath: "/w/docs"), backendID: backend, isClosable: closable)
        lane.agentSessionID = short
        lane.agentConversationID = short == nil ? nil : full
        lane.host = host
        lane.sessionName = backend == "bg" ? nil : "s-\(id)"
        store.add(lane, open: false, origin: .system)
    }

    private func present(_ names: [String], in store: AgentLaneStore) {
        store.presenceAnswered = true
        store.apply(presence: names.map { LanePresence(name: $0, directory: "/w/docs", attachedClients: 0, hasAgent: true) })
        store.reattachOpenLanes()
    }

    /// One stopped row of every kind.
    private func everyKind(_ store: AgentLaneStore) throws -> [String] {
        try writeList(["ffff9999"])
        add(store, "claude", "bg", short: "aaaa1111")
        add(store, "claude-new", "bg")
        add(store, "wrapper", "wrap")
        add(store, "fixed", "wrap", closable: false)
        add(store, "codex", "cx")
        add(store, "plain", "plain")
        return ["claude", "claude-new", "wrapper", "fixed", "codex", "plain"]
    }

    // MARK: Every kind of row, every way of selecting

    func testNoKindOfStoppedRowStartsWhenItIsSelected() throws {
        let store = makeStore()
        let ids = try everyKind(store)
        present([], in: store)
        for id in ids {
            store.open(id, origin: .person)
            XCTAssertEqual(store.selectedID, id, "the row is shown")
            XCTAssertFalse(store.sessions[id]?.isStarted ?? true, id)
        }
        XCTAssertTrue(starts.isEmpty, "\(starts)")
    }

    func testNoKindOfRowStartsWhileNothingHasAnswered() {
        let store = makeStore()
        for (id, backend) in [("claude", "bg"), ("wrapper", "wrap"), ("codex", "cx")] {
            add(store, id, backend, short: backend == "bg" ? "aaaa1111" : nil)
            store.open(id, origin: .person)
        }
        XCTAssertTrue(starts.isEmpty, "\(starts)")
    }

    func testEveryWayOfSelectingStartsNothing() throws {
        let store = makeStore()
        let ids = try everyKind(store)
        present([], in: store)
        store.openSelectedOnShow()
        store.openSelectedOnShow()
        store.showDock()
        store.hideDock()
        store.showDock()
        store.openSelected(origin: .system)
        store.open(index: 1)
        store.cycle(by: 1)
        store.cycle(by: -1)
        store.goBack()
        store.goForward()
        store.showFromNotification(ids[0], origin: .person)
        store.toggleSplit()
        for id in ids {
            store.attachInBackground(id)
            store.reattach(id, origin: .system)
        }
        XCTAssertTrue(starts.isEmpty, "\(starts)")
    }

    func testARunningSessionOfEveryKindAttachesWhenSelected() throws {
        let store = makeStore()
        try writeList(["aaaa1111"])
        add(store, "claude", "bg", short: "aaaa1111")
        add(store, "wrapper", "wrap")
        add(store, "codex", "cx")
        store.presenceAnswered = true
        store.apply(presence: ["s-wrapper", "s-codex"].map { LanePresence(name: $0, directory: "/w/docs", attachedClients: 0, hasAgent: true) })
        for id in ["claude", "wrapper", "codex"] { store.open(id, origin: .person) }
        XCTAssertEqual(starts.map(\.id), ["claude", "wrapper", "codex"])
        XCTAssertTrue(starts.first?.line.contains("attach 'aaaa1111'") ?? false, "\(starts)")
        for start in starts {
            for word in ["--bg", "--resume", "new-session", "claude-remote", "codex-remote", "backend's own"] {
                XCTAssertFalse(start.line.contains(word), "\(start)")
            }
        }
    }

    func testARowSelectedBeforeItsSessionIsKnownAttachesOnceItIsSeenRunning() {
        let store = makeStore()
        add(store, "codex", "cx")
        store.open("codex", origin: .person)
        XCTAssertTrue(starts.isEmpty)
        present(["another"], in: store)
        XCTAssertTrue(starts.isEmpty)
        present(["s-codex"], in: store)
        XCTAssertEqual(starts.map(\.id), ["codex"], "with no click")
        present(["s-codex"], in: store)
        XCTAssertEqual(starts.count, 1)
    }

    func testARowThePersonDetachedIsNotAttachedAgainByItself() {
        let store = makeStore()
        add(store, "codex", "cx")
        present(["s-codex"], in: store)
        store.open("codex", origin: .person)
        let count = starts.count
        XCTAssertEqual(count, 1)
        store.sessions["codex"]?.detach()
        store.detach("codex", origin: .person)
        present(["s-codex"], in: store)
        XCTAssertEqual(starts.count, count)
    }

    func testARowOnAnotherMacAttachesOnlyWhatThatMacLists() {
        let store = makeStore(hostSessions: true)
        add(store, "codex", "cx", host: "hub-mac")
        store.open("codex", origin: .person)
        XCTAssertTrue(starts.isEmpty, "the hub has not answered")
        store.received(nil, from: "hub-mac", hosts: hosts)
        store.open("codex", origin: .person)
        XCTAssertTrue(starts.isEmpty, "the hub did not answer")
        store.received(.init(tmux: ["other"]), from: "hub-mac", hosts: hosts)
        store.open("codex", origin: .person)
        XCTAssertTrue(starts.isEmpty, "the hub does not list it")
        XCTAssertEqual(store.sessions["codex"]?.runState, .stopped)
        store.received(.init(tmux: ["s-codex"]), from: "hub-mac", hosts: hosts)
        XCTAssertEqual(starts.map(\.id), ["codex"])
        XCTAssertTrue(starts[0].line.contains("attach-session"), starts[0].line)
    }

    // MARK: What is automatic

    func testRestoreAndTheLaunchWorkspaceStartNothing() throws {
        try writeList([])
        let file = folder.appendingPathComponent("restore.json")
        var content = LaneWorkspaceFile()
        content.restore = LaneWorkspace(name: "Last Session", lanes: [
            .init(directory: "/w/a", backendID: "cx", sessionName: "cx-a", selected: true, id: "a"),
            .init(directory: "/w/b", backendID: "plain", id: "b"),
        ])
        try content.save(file)
        let store = makeStore(workspaceFile: file)
        XCTAssertTrue(store.restoreAtLaunch())
        present([], in: store)
        store.openSelectedOnShow()
        store.openSelectedOnShow()
        XCTAssertTrue(starts.isEmpty, "\(starts)")
        store.open(workspace: LaneWorkspace(name: "W", lanes: [.init(directory: "/w/c", backendID: "cx", sessionName: "cx-c", id: "c")]),
                   origin: .system)
        XCTAssertTrue(starts.isEmpty, "\(starts)")
    }

    func testALaneTheAppAddsByItselfIsShownAndNotStarted() {
        let store = makeStore()
        store.add(AgentLane(id: "n", title: "n", backendID: "plain", isClosable: true), origin: .system)
        XCTAssertEqual(store.selectedID, "n")
        XCTAssertTrue(starts.isEmpty)
        store.showDock()
        XCTAssertTrue(starts.isEmpty)
    }

    func testSettlingTheSelectionOnAnotherRowStartsNothing() throws {
        let store = makeStore()
        _ = try everyKind(store)
        present([], in: store)
        store.open("wrapper", origin: .person)
        store.close("wrapper", origin: .person)
        store.openSelectedOnShow()
        XCTAssertTrue(starts.isEmpty, "\(starts)")
    }

    // MARK: What the person asks for

    func testResumeStillStartsEveryKind() throws {
        let store = makeStore()
        _ = try everyKind(store)
        present([], in: store)
        for id in ["wrapper", "fixed", "codex", "plain"] { store.openAction(id) }
        XCTAssertEqual(starts.map(\.id), ["wrapper", "fixed", "codex", "plain"])
    }

    func testResumeContinuesAStoppedClaudeSessionByItsExactID() async throws {
        let store = makeStore()
        _ = try everyKind(store)
        store.openAction("claude")
        for _ in 0..<250 where starts.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(starts.first?.line.contains("'--resume' '\(full)'") ?? false, "\(starts)")
    }

    func testAMessageContinuesAStoppedClaudeSession() async throws {
        let store = makeStore()
        _ = try everyKind(store)
        store.open("codex", origin: .person)
        await store.resumeInBackground("claude")
        XCTAssertEqual(starts.map(\.id), ["claude"])
        XCTAssertTrue(starts.first?.line.contains("'--resume' '\(full)'") ?? false, "\(starts)")
        XCTAssertEqual(store.selectedID, "codex", "without showing it")
    }

    func testANewLaneStillStarts() {
        let store = makeStore()
        store.add(AgentLane(id: "n", title: "n", backendID: "plain", isClosable: true), origin: .person)
        XCTAssertEqual(starts.map(\.id), ["n"])
    }

    func testOpeningAWorkspaceFromTheMenuStartsTheLaneItShows() {
        let store = makeStore()
        store.open(workspace: LaneWorkspace(name: "W", lanes: [.init(directory: "/w/c", backendID: "cx", sessionName: "cx-c", id: "c")]),
                   origin: .person)
        XCTAssertEqual(starts.map(\.id), ["c"])
    }

    // MARK: The moment between the list and the attach

    /// Runs the real attach line with a stand-in `claude` that records what it is asked.
    private func runAttach(list: String) throws -> String {
        let log = folder.appendingPathComponent("log"), claude = folder.appendingPathComponent("claude")
        try? FileManager.default.removeItem(at: log)
        try "#!/bin/sh\necho \"$*\" >> '\(log.path)'\n[ \"$1\" = agents ] && cat <<'LIST'\n\(list)\nLIST\nexit 0\n"
            .write(to: claude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        let lane = AgentLane(id: "r", title: "r", backendID: "bg")
        let launch = try XCTUnwrap(HostSessions.launch(.claude(id: "aaaa1111", host: nil), lane: lane, shell: "/bin/zsh",
                                                       config: HostSessionsConfiguration(claude: claude.path, tmux: "/usr/bin/false", ssh: "/usr/bin/false")))
        XCTAssertTrue(launch.watchesClaudeAttach)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", "-c", try XCTUnwrap(launch.arguments.last)]
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return (try? String(contentsOf: log, encoding: .utf8)) ?? ""
    }

    func testTheAttachLineLooksAgainAndNeverWakesASessionThatStoppedInBetween() throws {
        let other = #"{"id": "bbbb2222", "state": "working", "pid": 9}"#
        for running in [#"{"id": "aaaa1111", "state": "working", "name": "a } { b"}"#, #"{"id": "aaaa1111", "state": "done", "pid": 7}"#,
                        #"{"id": "aaaa1111", "state": "blocked", "status": "waiting for permission"}"#] {
            XCTAssertEqual(try runAttach(list: "[\(other),\n \(running)]"), "agents --json\nattach aaaa1111\n", running)
        }
        for over in ["[\(other)]", "[]", "", "not a list", #"[{"id": "aaaa1111", "state": "stopped"}]"#, #"[{"id": "aaaa1111", "state": "done"}]"#,
                     #"[{"id": "aaaa1111", "state": "blocked"}]"#] {
            XCTAssertEqual(try runAttach(list: over), "agents --json\n", over)
        }
    }

    func testARefusedAttachLeavesAStoppedRowAndIsNotTriedAgain() throws {
        let store = makeStore()
        add(store, "codex", "cx")
        let session = try XCTUnwrap(store.sessions["codex"])
        store.openAction("codex")
        starts = []
        session.launchChecksRunning = true
        session.lastExit = .exited(75)
        session.processEnded(ofView: ObjectIdentifier(session.view))
        XCTAssertFalse(session.isStarted)
        XCTAssertNil(session.endedSession)
        XCTAssertEqual(session.runState, .stopped)
        XCTAssertEqual(store.lanes.map(\.id), ["codex"], "the row stays")
        present(["s-codex"], in: store)
        XCTAssertTrue(starts.isEmpty, "\(starts)")
    }

    func testAResumeWhoseSessionEndedMeanwhileStartsTheLanesOwnLaunch() throws {
        let store = makeStore()
        add(store, "codex", "cx")
        let session = try XCTUnwrap(store.sessions["codex"])
        store.openAction("codex")
        starts = []
        session.launchChecksRunning = true
        session.startsIfNotRunning = true
        session.lastExit = .exited(75)
        session.processEnded(ofView: ObjectIdentifier(session.view))
        XCTAssertEqual(starts.map(\.line), ["<backend's own>"])
    }

    func testAFinishedSessionWhoseWorkerWasRetiredIsNotAttached() throws {
        let store = makeStore()
        try JSONSerialization.data(withJSONObject: [["id": "aaaa1111", "kind": "background", "state": "done", "name": "x",
                                                     "cwd": "/w/docs", "sessionId": full]]).write(to: cache)
        add(store, "claude", "bg", short: "aaaa1111")
        store.open("claude", origin: .person)
        XCTAssertTrue(starts.isEmpty, "\(starts)")
        XCTAssertEqual(store.sessions["claude"]?.runState, .stopped)
    }

    func testABlockedSessionAttachesOnlyWhileItsWorkerRuns() throws {
        for (worker, attaches) in [(false, false), (true, true)] {
            starts = []
            let store = makeStore()
            var entry: [String: Any] = ["id": "aaaa1111", "kind": "background", "state": "blocked", "name": "x", "cwd": "/w/docs", "sessionId": full]
            if worker { entry["status"] = "waiting for permission"; entry["pid"] = 4242 }
            try JSONSerialization.data(withJSONObject: [entry]).write(to: cache)
            add(store, "claude", "bg", short: "aaaa1111")
            store.open("claude", origin: .person)
            XCTAssertEqual(starts.map(\.id), attaches ? ["claude"] : [], "worker \(worker)")
            XCTAssertEqual(store.sessions["claude"]?.runState, attaches ? .running : .stopped, "worker \(worker)")
            if attaches { XCTAssertTrue(starts.first?.line.contains("attach 'aaaa1111'") ?? false, "\(starts)") }
            store.detachAll()
        }
    }

    func testTheShellCheckCallsABlockedSessionWithNoWorkerStopped() throws {
        func check(_ entry: [String: Any]) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            process.arguments = ["-MJSON::PP", "-e", ClaudeAttachGuard.checkProgram, "aaaa1111"]
            let input = Pipe()
            process.standardInput = input
            try process.run()
            input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: [entry]))
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            return process.terminationStatus
        }
        let base: [String: Any] = ["id": "aaaa1111", "kind": "background", "state": "blocked"]
        XCTAssertEqual(try check(base), 1, "no worker: stopped, nothing is attached")
        XCTAssertEqual(try check(base.merging(["status": "waiting for permission"]) { $1 }), 0, "a worker waits on a prompt: running")
        XCTAssertEqual(try check(base.merging(["pid": 4242]) { $1 }), 0)
        XCTAssertEqual(try check(["id": "aaaa1111", "kind": "background", "state": "working"]), 0)
        XCTAssertEqual(try check(["id": "aaaa1111", "kind": "background", "state": "done"]), 1)
    }

    func testTheWatcherLeavesTheListQuestionAlone() {
        XCTAssertFalse(ClaudeAttachWatcher.isSessionsScreen(["claude", "agents", "--json"]))
        XCTAssertTrue(ClaudeAttachWatcher.isSessionsScreen(["claude", "agents"]))
    }

    // MARK: The pane

    func testWhatThePaneSays() {
        typealias Phase = LaneStoppedPane.Phase
        XCTAssertEqual(Phase(state: nil, attaching: false, gaveUp: false, hadSession: true), .checking)
        XCTAssertEqual(Phase(state: .unknown, attaching: false, gaveUp: true, hadSession: true), .notKnown)
        XCTAssertEqual(Phase(state: .stopped, attaching: false, gaveUp: false, hadSession: false).buttonTitle, "Start Session")
        let stopped = Phase(state: .stopped, attaching: false, gaveUp: false, hadSession: true)
        XCTAssertEqual(stopped.buttonTitle, "Resume")
        let now = Date()
        XCTAssertTrue(stopped.text(lastActive: now.addingTimeInterval(-7200), now: now).contains("2 hours ago"))
    }

    func testOnlyTheEndOfAConversationIsRead() async throws {
        let file = folder.appendingPathComponent("\(full).jsonl")
        func line(_ type: String, _ text: String) -> String {
            let content: Any = type == "user" ? text : [["type": "text", "text": text]]
            let data = try! JSONSerialization.data(withJSONObject: ["type": type, "message": ["content": content]])
            return String(decoding: data, as: UTF8.self) + "\n"
        }
        var text = line("user", "the very first prompt")
        let filler = String(repeating: "x", count: 4000)
        for index in 0..<400 { text += line("assistant", "\(index) \(filler)") }
        text += line("user", "last question") + line("assistant", "last **answer**")
        try text.write(to: file, atomically: true, encoding: .utf8)
        let source = StoppedConversation.Source(transcript: .path(file.path), lane: AgentLane(id: "r", title: "r", backendID: "bg"), environment: [:])
        let read = await StoppedConversation.read(source)
        XCTAssertEqual(read.lines.suffix(2).map { String($0.text.characters) }, ["last question", "last answer"])
        XCTAssertLessThanOrEqual(read.lines.count, 60)
        XCTAssertFalse(read.lines.contains { String($0.text.characters) == "the very first prompt" })
        XCTAssertNotNil(read.modified)
    }
}
