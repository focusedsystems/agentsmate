import AgentsMateStatus
import XCTest
@testable import AgentsMate

final class SessionNameKeysTests: XCTestCase {
    func testNamesCompareTheWayTheWrappersWriteThem() {
        let taken = SessionNameKeys(["Foo.Bar 2", "Depot"])
        XCTAssertTrue(taken.contains("foo-bar-2"))
        XCTAssertTrue(taken.contains("FOO BAR 2"))
        XCTAssertTrue(taken.contains("depot"))
        XCTAssertFalse(taken.contains("depot 2"))
    }

    func testTheFirstFreeNameIsNeverTheBase() {
        XCTAssertEqual(SessionNameKeys([]).firstFree(base: "depot"), "depot 2")
        XCTAssertEqual(SessionNameKeys(["depot"]).firstFree(base: "depot"), "depot 2")
        XCTAssertEqual(SessionNameKeys(["Depot 2", "depot-3"]).firstFree(base: "depot"), "depot 4")
        XCTAssertEqual(SessionNameKeys(["Foo.Bar 2"]).firstFree(base: "foo-bar"), "foo-bar 3")
        XCTAssertEqual(SessionNameKeys([]).firstFree(base: "Depot 2"), "Depot 3")
    }
}

final class SessionNameSafetyTests: XCTestCase {
    func testATrailingNumberThatCouldOverflowIsPartOfTheStem() {
        let none = SessionNameKeys([])
        XCTAssertEqual(none.firstFree(base: "Docs \(Int.max)"), "Docs \(Int.max) 2")
        XCTAssertEqual(none.firstFree(base: "Docs 1000001"), "Docs 1000001 2")
        XCTAssertEqual(none.firstFree(base: "Docs 99999999999999999999999"), "Docs 99999999999999999999999 2")
        XCTAssertEqual(none.firstFree(base: "Docs 1000000"), "Docs 1000001")
        XCTAssertEqual(none.firstFree(base: "Docs 5"), "Docs 6")
    }

    func testLeadingDashesGoByScalarWithTheirMarksAndLengthIsBounded() {
        let clean = SessionNameKeys.cleanBase
        for marks in ["", "\u{301}", "\u{338}", "\u{FE0F}"] {
            XCTAssertEqual(clean("-\(marks)x", "f"), "x", marks.debugDescription)
            XCTAssertEqual(clean("--\(marks)x", "f"), "x", marks.debugDescription)
            XCTAssertEqual(clean(" -\(marks)x", "f"), "x", marks.debugDescription)
            XCTAssertEqual(clean("- \(marks)-x", "f"), "x", marks.debugDescription)
            XCTAssertEqual(clean("-\(marks)", "f"), "f", "nothing left: the fallback")
            XCTAssertEqual(clean("-\(marks)", "-\(marks)g"), "g", "the fallback is cleaned the same way")
            XCTAssertEqual(clean("-\(marks)", "-\(marks)"), "session")
        }
        XCTAssertEqual(clean("\u{301}\u{338}", "f"), "\u{301}\u{338}", "marks alone, with no dash, are not removed")
        let heavy = "a" + String(repeating: "\u{301}", count: 500)
        XCTAssertEqual(clean(heavy, "folder"), "folder", "one character of 501 scalars is too long, and is not cut through")
        let many = String(repeating: "e\u{301}", count: 80)
        XCTAssertLessThanOrEqual(clean(many, "f").unicodeScalars.count, SessionNameKeys.longestBaseScalars)
        XCTAssertEqual(clean(many, "f"), String(repeating: "e\u{301}", count: 50), "cut on a character boundary")
        XCTAssertEqual(clean("it's é", "f"), "it's é")
    }

    func testSlugsReplaceASpaceOrDotBeforeAMarkTheWayTheWrappersDo() {
        // tr works on bytes: the dot is replaced whatever follows it.
        let taken = SessionNameKeys(["foo-\u{301}bar 2", "Foo.\u{338}Bar 3"])
        XCTAssertTrue(taken.contains("Foo.\u{301}Bar 2"))
        XCTAssertTrue(taken.contains("foo-\u{338}bar 3"))
        XCTAssertTrue(taken.contains("foo \u{338}bar 3"))
        XCTAssertFalse(taken.contains("foo.bar 2"))
        XCTAssertEqual(SessionNameKeys(["Foo.\u{301}Bar 2"]).firstFree(base: "foo-\u{301}bar"), "foo-\u{301}bar 3")
    }

    func testANameIsMadeOnePlainLineWithoutLeadingDashesOrLength() {
        let clean = SessionNameKeys.cleanBase
        XCTAssertEqual(clean("-rf --help", "folder"), "rf --help")
        XCTAssertEqual(clean("one\ntwo\u{7}three", "folder"), "one two three")
        XCTAssertEqual(clean("   ", "folder"), "folder")
        XCTAssertEqual(clean("--", "-x"), "x")
        XCTAssertEqual(clean("", ""), "session")
        XCTAssertEqual(clean("it's café", "folder"), "it's café", "apostrophes and accents stay")
        XCTAssertEqual(clean(String(repeating: "a", count: 500), "folder").count, 100)
    }

    /// The arguments a shell really passes `claude` when a new session is started with `-n`: the new-session and
    /// Duplicate paths, which still name their session. Run against a stub that records them and starts nothing.
    @MainActor
    func testTheShellReceivesEveryNewSessionNameAsOneArgument() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("am-quote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stub = try ArgumentStub.make(in: dir)
        var backend = ClaudeBackgroundLaneBackend(id: "bg", claude: stub.path)
        backend.startedIDDirectory = dir.appendingPathComponent("started")
        backend.agentsListCache = dir.appendingPathComponent("claude-agents.json")
        try Data("[]".utf8).write(to: backend.agentsListCache)
        for original in ["it's", "it'\u{301}s", "it'\u{FE0F}s", "it'\u{338}s", "$(touch pwned)", "`touch pwned`",
                         "a\nb", "-rf", "semi; touch pwned", "q\"uote",
                         "-\u{301}rf", "--\u{338}x", " -\u{FE0F}y", "- -\u{301}z", "-", "--"] {
            // The new-session path: the name comes from the rule.
            let name = SessionNameKeys([]).firstFree(base: SessionNameKeys.cleanBase(original, fallback: "folder"))
            var lane = AgentLane(id: "L", title: name, directory: dir, backendID: "bg")
            lane.sessionName = name
            lane.startsNewSession = true
            let line = backend.launch(for: lane, shell: "/bin/zsh").arguments.last ?? ""
            XCTAssertEqual(try stub.run(line, in: dir), ["--bg", "-n", name], "new session for \(original.debugDescription)")
            XCTAssertNotEqual(name.utf8.first, 0x2D, "the argument after -n never starts with a dash")
            // The Duplicate path: the name comes from the source row's title.
            let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                      sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
            let store = AgentLaneStore(configuration: config, backends: [backend], statusFeed: nil,
                                       defaults: UserDefaults(suiteName: "agentsmate-quote-\(UUID().uuidString)")!)
            store.sync(lanes: [AgentLane(id: "row", title: original, directory: dir, backendID: "bg")])
            let copy = try XCTUnwrap(store.duplicate("row", backendID: "bg", focus: false, origin: .person), original).lane
            let copyLine = backend.launch(for: copy, shell: "/bin/zsh").arguments.last ?? ""
            XCTAssertEqual(try stub.run(copyLine, in: dir), ["--bg", "-n", try XCTUnwrap(copy.sessionName)], "duplicate of \(original.debugDescription)")
            store.detachAll()
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("pwned").path), original)
        }
    }
}

/// A program that records the arguments it is given, one per line, and starts nothing.
struct ArgumentStub {
    let path: String
    let record: URL

    static func make(in dir: URL) throws -> ArgumentStub {
        let record = dir.appendingPathComponent("args")
        let stub = dir.appendingPathComponent("stub")
        try "#!/bin/sh\nfor a in \"$@\"; do printf '%s\\n' \"$a\" >> \"$AM_ARGS\"; done\n".write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        return ArgumentStub(path: stub.path, record: record)
    }

    /// Runs `script` in a shell with the script on standard input (Process rewrites accented text in arguments) and
    /// returns the arguments the stub received.
    func run(_ script: String, in dir: URL) throws -> [String] {
        try? FileManager.default.removeItem(at: record)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-s"]
        process.environment = ["AM_ARGS": record.path, "PATH": "/usr/bin:/bin"]
        process.currentDirectoryURL = dir
        let input = Pipe()
        process.standardInput = input
        try process.run()
        input.fileHandleForWriting.write(Data(script.utf8))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        return (try? String(contentsOf: record, encoding: .utf8))?.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init) ?? []
    }
}

/// Every path that starts a separate new session takes a name nothing else has;
/// an automatic open of a folder's own lane keeps the folder's name.
@MainActor
final class SeparateSessionPathsTests: XCTestCase {
    private func folder(_ name: String = "depot") throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("am-names-\(UUID().uuidString)")
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func tmux() -> CommandLaneBackend {
        .tmuxLane(id: "app.claude", displayName: "Claude", command: "claude-wrapper", statusAgent: "claude", variantFlag: "-n",
                  tmuxSessions: TmuxLaneSessions(prefixes: [], sessionName: TmuxLaneSessions.folderSessionName()))
    }

    private func background(_ dir: URL, listing: String? = nil) throws -> ClaudeBackgroundLaneBackend {
        var backend = ClaudeBackgroundLaneBackend(id: "bg", claude: "claude-stub")
        backend.agentsListCache = dir.deletingLastPathComponent().appendingPathComponent("claude-agents.json")
        backend.startedIDDirectory = dir.deletingLastPathComponent().appendingPathComponent("started")
        try Data((listing ?? "[]").utf8).write(to: backend.agentsListCache)
        return backend
    }

    private func store(_ dir: URL, backends: [any LaneBackend], defaults: UserDefaults? = nil,
                       rows: [AgentLane] = []) -> AgentLaneStore {
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, chooseFolder: { _ in dir }, liveSnapshotFile: nil,
                                                  opensActiveOnly: false, displayedExportFile: nil)
        let defaults = defaults ?? UserDefaults(suiteName: "agentsmate-names-\(UUID().uuidString)")!
        let store = AgentLaneStore(configuration: config, backends: backends, statusFeed: nil, defaults: defaults)
        defaults.set(backends[0].id, forKey: store.keys.newLaneBackend)
        store.sync(lanes: rows)
        return store
    }

    private let group = LaneGroup(section: nil, lanes: [])

    func testNewSessionInAFolderWithNoRowStillGetsAVariantAndAFreshStart() async throws {
        let dir = try folder()
        let backend = tmux()
        let store = store(dir, backends: [backend])
        store.variantNumberSource = countingVariants()
        let sessionStarted = await store.newSessionLane(in: group, focus: false, origin: .person)
        let session = try XCTUnwrap(sessionStarted)
        let lane = session.lane
        XCTAssertEqual(lane.variant, "1000002", "never the plain folder name")
        XCTAssertTrue(lane.startsNewSession)
        XCTAssertEqual(AgentLaneSession.laneEnvironment(for: lane)["AGENTSMATE_LANE_FRESH"], "1")
        XCTAssertEqual(AgentLaneSession.laneEnvironment(for: lane)["AGENTSMATE_LANE"], lane.id)
        let line = backend.launch(for: lane, shell: "/bin/zsh").arguments.joined(separator: " ")
        XCTAssertTrue(line.contains("claude-wrapper -n '1000002'"), line)
        XCTAssertEqual(lane.title, "depot 2", "a short readable title")
        store.detachAll()
    }

    func testANameAClosedRowHadIsNotTakenAgain() async throws {
        let dir = try folder()
        let backend = try background(dir)
        let store = store(dir, backends: [backend])
        let firstStarted = await store.newLane(in: group, backendID: "bg", focus: false, origin: .person)
        let first = try XCTUnwrap(firstStarted)
        XCTAssertEqual(first.lane.sessionName, "depot 2")
        store.close(first.lane.id)
        XCTAssertTrue(store.retiredSessionNames.contains("depot 2"))
        let secondStarted = await store.newLane(in: group, backendID: "bg", focus: false, origin: .person)
        let second = try XCTUnwrap(secondStarted)
        XCTAssertEqual(second.lane.sessionName, "depot 3", "the closed row's name is not reused")
        XCTAssertNil(second.lane.agentSessionID)
        store.detachAll()
    }

    func testAListedSessionsNameIsNotTakenWhateverItsCaseOrDots() async throws {
        let dir = try folder("foo.bar")
        let listing = #"[{"id":"7c4cc4bb","name":"Foo.Bar 2","cwd":"/elsewhere","kind":"background","state":"stopped"}]"#
        let backend = try background(dir, listing: listing)
        let store = store(dir, backends: [backend])
        let sessionStarted = await store.newLane(in: group, backendID: "bg", focus: false, origin: .person)
        let session = try XCTUnwrap(sessionStarted)
        XCTAssertEqual(session.lane.sessionName, "foo-bar 3")
        let line = backend.launch(for: session.lane, shell: "/bin/zsh").arguments.last ?? ""
        XCTAssertTrue(line.contains("claude-stub --bg -n 'foo-bar 3'"), line)
        store.detachAll()
    }

    func testARowOnAnotherBackendAndAClosedWrapperVariantAreSkipped() async throws {
        let dir = try folder()
        let other = CommandLaneBackend.tmuxLane(id: "app.codex", displayName: "Codex", command: "codex-wrapper",
                                                statusAgent: "codex", variantFlag: "-n",
                                                tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-")))
        var row = AgentLane(id: "row", title: "Depot 2", directory: dir, backendID: "app.codex")
        row.variant = "2"
        let store = store(dir, backends: [tmux(), other], rows: [row])
        store.variantNumberSource = countingVariants()
        let sessionStarted = await store.newLane(in: group, backendID: "app.claude", focus: false, origin: .person)
        let session = try XCTUnwrap(sessionStarted)
        XCTAssertEqual(session.lane.variant, "1000002")
        XCTAssertEqual(session.lane.title, "depot 3", "a short readable row title: the other backend's row has depot 2")
        XCTAssertNotEqual(session.lane.id, "row")
        store.detachAll()
    }

    func testAnAutomaticOpenInAFolderWithARunningSessionKeepsItsNameAndStartsNothing() throws {
        let dir = try folder()
        let listing = #"[{"id":"7c4cc4bb","name":"depot","cwd":"DIR","kind":"background","state":"working","status":"busy"}]"#
            .replacingOccurrences(of: "DIR", with: dir.path)
        let backend = try background(dir, listing: listing)
        let suite = "agentsmate-names-\(UUID().uuidString)"
        // Twice, and across a relaunch: a new store on the same defaults.
        for launch in 1...3 {
            let store = store(dir, backends: [backend], defaults: UserDefaults(suiteName: suite))
            let session = try XCTUnwrap(store.openNewLane(in: dir, backendID: "bg", focus: false, open: false, origin: .system), "launch \(launch)")
            XCTAssertNil(session.lane.sessionName, "the folder's own name")
            XCTAssertNil(session.lane.variant)
            XCTAssertFalse(session.lane.startsNewSession)
            XCTAssertEqual(backend.resolution(for: session.lane), .one("7c4cc4bb"), "it reaches its own session")
            XCTAssertNil(AgentLaneSession.laneEnvironment(for: session.lane)["AGENTSMATE_LANE_FRESH"])
            XCTAssertTrue(store.retiredSessionNames.isEmpty, "nothing is retired by opening")
            store.detachAll()
        }
    }

    func testALaneAPersonStartsInThatFolderIsSeparate() throws {
        let dir = try folder()
        let listing = #"[{"id":"7c4cc4bb","name":"depot","cwd":"DIR","kind":"background","state":"working","status":"busy"}]"#
            .replacingOccurrences(of: "DIR", with: dir.path)
        let backend = try background(dir, listing: listing)
        let store = store(dir, backends: [backend])
        let session = try XCTUnwrap(store.openNewLane(in: dir, backendID: "bg", focus: false, open: false, separate: true, origin: .person))
        XCTAssertEqual(session.lane.sessionName, "depot 2")
        XCTAssertTrue(session.lane.startsNewSession)
        XCTAssertEqual(backend.resolution(for: session.lane), .none, "never the running session")
        store.detachAll()
    }

    // MARK: Wrapper sessions take a large random number

    private func occupiedStore(_ dir: URL, source: @escaping () -> Int) -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, chooseFolder: { _ in dir }, liveSnapshotFile: nil,
                                                  opensActiveOnly: false, displayedExportFile: nil, mainFolder: dir)
        // The lists show nothing, yet the wrapper already has <folder>-2 to <folder>-500.
        let occupied = Set((2...500).map { "depot-\($0)" })
        config.variantOccupied = { _, name, _ in occupied.contains(name) }
        let defaults = UserDefaults(suiteName: "agentsmate-names-\(UUID().uuidString)")!
        let store = AgentLaneStore(configuration: config, backends: [tmux()], statusFeed: nil, defaults: defaults)
        defaults.set("app.claude", forKey: store.keys.newLaneBackend)
        store.variantNumberSource = source
        store.sync(lanes: [AgentLane(id: "row", title: "Core", directory: dir, backendID: "app.claude")])
        return store
    }

    func testNoPathPassesASmallNumberEvenWhenTheListsAreEmpty() async throws {
        let dir = try folder()
        let store = occupiedStore(dir, source: { Int.random(in: 1_000_000...999_999_999) })
        let backend = try XCTUnwrap(store.backend(id: "app.claude") as? CommandLaneBackend)
        var lanes: [AgentLane] = []
        for _ in 1...5 {
            let viaDefault = await store.newSessionLane(in: group, focus: false, origin: .person)
            lanes.append(try XCTUnwrap(viaDefault).lane)
            let viaAgent = await store.newLane(in: group, backendID: "app.claude", focus: false, origin: .person)
            lanes.append(try XCTUnwrap(viaAgent).lane)
            lanes.append(try XCTUnwrap(store.duplicate("row", focus: false, origin: .person)).lane)
            lanes.append(try XCTUnwrap(store.newSessionInMainFolder(focus: false, origin: .person)).lane)
            lanes.append(try XCTUnwrap(store.openNewLane(in: dir, backendID: "app.claude", focus: false, open: false,
                                                         separate: true, origin: .person)).lane)
        }
        for lane in lanes {
            let variant = try XCTUnwrap(lane.variant)
            XCTAssertGreaterThanOrEqual(Int(variant) ?? 0, 1_000_000, variant)
            XCTAssertNotNil(Int(variant), "numeric")
            let line = backend.launch(for: lane, shell: "/bin/zsh").arguments.joined(separator: " ")
            XCTAssertTrue(line.contains("claude-wrapper -n '\(variant)'"), line)
            XCTAssertTrue(lane.startsNewSession)
        }
        XCTAssertEqual(Set(lanes.map(\.variant)).count, lanes.count, "no two share a number")
        store.detachAll()
    }

    func testANumberAlreadyInUseIsSkipped() async throws {
        let dir = try folder()
        // The source offers two the wrapper has, a number a row has (skipped without
        // asking anyone), then a free one: three questions to the check at most.
        var offers = [2, 3, 7_000_000, 7_000_000, 7_000_001]
        let store = occupiedStore(dir, source: { offers.isEmpty ? 8_000_000 : offers.removeFirst() })
        var row = AgentLane(id: "has", title: "Has", directory: dir, backendID: "app.claude")
        row.variant = "7000000"
        store.sync(lanes: [row])
        let started = await store.newLane(in: group, backendID: "app.claude", focus: false, origin: .person)
        let session = try XCTUnwrap(started)
        XCTAssertEqual(session.lane.variant, "7000001")
        store.detachAll()
    }

    func testAPersistentWrapperWithNoVariantFlagIsNotOfferedAndStartsNothing() async throws {
        let dir = try folder()
        let flagless = CommandLaneBackend.tmuxLane(id: "app.flagless", displayName: "Flagless", command: "flagless-wrapper",
                                                   statusAgent: "claude",
                                                   tmuxSessions: TmuxLaneSessions(prefixes: [], sessionName: TmuxLaneSessions.folderSessionName()))
        let row = AgentLane(id: "row", title: "Core", directory: dir, backendID: "app.flagless")
        let store = store(dir, backends: [flagless], rows: [row])
        XCTAssertFalse(store.canStartSeparately(backendID: "app.flagless"))
        XCTAssertFalse(store.newSessionMenuEntries().contains { (entry: NewSessionMenuEntry) in if case .agent(_, "app.flagless") = entry { true } else { false } })
        XCTAssertFalse(store.newSessionMenuEntries().contains { (entry: NewSessionMenuEntry) in if case .mainFolder = entry { true } else { false } })
        let refused = await store.newLane(in: group, backendID: "app.flagless", focus: false, origin: .person)
        XCTAssertNil(refused)
        XCTAssertNil(store.openNewLane(in: dir, backendID: "app.flagless", focus: false, open: false, separate: true, origin: .person))
        XCTAssertFalse(store.canDuplicate("row"))
        XCTAssertNil(store.duplicate("row", focus: false, origin: .person))
        XCTAssertEqual(store.lanes, [row], "nothing was added or changed")
        // Opening the folder's own lane is as it was.
        XCTAssertNotNil(store.openNewLane(in: dir, backendID: "app.flagless", focus: false, open: false, origin: .system))
        store.detachAll()
    }

    // MARK: Names on the Mac the session will run on, and across backends

    private func listed(_ name: String, in dir: URL) -> LaneStatus {
        LaneStatus(agent: "claude", state: .running, lane: name, directory: dir.path, sessionID: "0e249dbf-0000-4000-8000-000000000001",
                   message: ClaudeAgentsList.backgroundMessage, event: ClaudeAgentsList.event, updatedAt: Date(), agentID: "abcd1234")
    }

    func testACopyOfAWrapperRowOnAnotherMacChecksThatMacsSessions() async throws {
        let dir = try folder()
        for hostHasIt in [true, false] {
            var row = AgentLane(id: "row", title: "Core", directory: dir, backendID: "app.claude")
            row.host = "other-mac"
            let store = store(dir, backends: [tmux()], rows: [row])
            var offers = [5_000_001, 5_000_002]
            store.variantNumberSource = { offers.isEmpty ? 9_000_000 : offers.removeFirst() }
            store.received(hostHasIt ? HostSessionListing(tmux: ["depot-5000001"]) : nil, from: "other-mac")
            let copy = try XCTUnwrap(store.duplicate("row", focus: false, origin: .person)).lane
            XCTAssertEqual(copy.host, "other-mac")
            XCTAssertEqual(copy.variant, hostHasIt ? "5000002" : "5000001")
            store.detachAll()
        }
    }

    func testNumbersUsedOrRetiredOnAnotherBackendAreSkipped() async throws {
        let dir = try folder()
        let codex = CommandLaneBackend.tmuxLane(id: "app.codex", displayName: "Codex", command: "codex-wrapper", statusAgent: "codex",
                                                variantFlag: "-n",
                                                tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-")))
        var other = AgentLane(id: "other", title: "Other", directory: dir, backendID: "app.codex", isClosable: true)
        other.variant = "5000001"
        var closed = AgentLane(id: "closed", title: "Closed", directory: dir, backendID: "app.codex", isClosable: true)
        closed.variant = "5000002"
        let store = store(dir, backends: [tmux(), codex], rows: [other, closed])
        store.close("closed", origin: .system)
        var offers = [5_000_001, 5_000_002, 5_000_003]
        store.variantNumberSource = { offers.isEmpty ? 9_000_000 : offers.removeFirst() }
        let started = await store.newLane(in: group, backendID: "app.claude", focus: false, origin: .person)
        XCTAssertEqual(try XCTUnwrap(started).lane.variant, "5000003", "a row and a closed row on another backend are both skipped")
        store.detachAll()
    }

    func testASessionNameThatCannotBeWorkedOutStartsNothing() throws {
        let dir = try folder()
        let store = store(dir, backends: [tmux()])
        var lane = AgentLane(id: "root", title: "Root", directory: URL(fileURLWithPath: "/"), backendID: "app.claude")
        lane.variant = nil
        XCTAssertNil(store.separateVariant(for: lane, taken: SessionNameKeys([])), "the folder has no name, so nothing can be checked")
    }

    // MARK: Hosts, the occupancy check and add

    private func hostStore(_ dir: URL, record: @escaping @Sendable (String?) -> Void, occupied: Bool = false) -> AgentLaneStore {
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, chooseFolder: { _ in dir }, liveSnapshotFile: nil,
                                                  opensActiveOnly: false, displayedExportFile: nil)
        config.variantOccupied = { _, _, host in record(host); return occupied }
        let defaults = UserDefaults(suiteName: "agentsmate-names-\(UUID().uuidString)")!
        let background = ClaudeBackgroundLaneBackend(id: "bg", claude: "claude-stub")
        let store = AgentLaneStore(configuration: config, backends: [tmux(), background, CommandLaneBackend.shell],
                                   statusFeed: nil, defaults: defaults)
        store.liveSelfNameOverride = "this-mac"
        return store
    }

    func testACopyOfAWrapperRowKeepsItsHostAndChecksThatHost() throws {
        let dir = try folder()
        for host in [nil, "this-mac", "other-mac"] as [String?] {
            let seen = Locked<[String?]>([])
            let store = hostStore(dir, record: { host in seen.append(host) })
            store.variantNumberSource = countingVariants()
            var row = AgentLane(id: "row", title: "Core", directory: dir, backendID: "app.claude")
            row.host = host
            store.sync(lanes: [row])
            let copy = try XCTUnwrap(store.duplicate("row", focus: false, origin: .person), "host \(host ?? "nil")").lane
            XCTAssertEqual(copy.host, host, "a wrapper copy stays where its source runs")
            XCTAssertEqual(seen.value.last ?? nil, host, "the occupancy check is asked about that host")
            let backend = try XCTUnwrap(store.backend(id: "app.claude") as? CommandLaneBackend)
            let line = backend.launch(for: copy, shell: "/bin/zsh").arguments.joined(separator: " ")
            XCTAssertTrue(line.contains("claude-wrapper -n '1000002'"), line)
            let env = AgentLaneSession.hostEnvironment(for: copy)
            XCTAssertEqual(env["CLAUDE_REMOTE_HOST"], host, "the wrapper is told the host")
            XCTAssertEqual(AgentLaneSession.laneEnvironment(for: copy)["AGENTSMATE_LANE_FRESH"], "1")
            store.detachAll()
        }
    }

    func testABackgroundCopyStartsHereAndIsRefusedForARowOnAnotherMac() throws {
        let dir = try folder()
        let store = hostStore(dir, record: { _ in })
        var here = AgentLane(id: "here", title: "Here", directory: dir, backendID: "bg")
        here.host = "this-mac"
        var away = AgentLane(id: "away", title: "Away", directory: dir, backendID: "bg")
        away.host = "other-mac"
        store.sync(lanes: [here, away])
        XCTAssertTrue(store.canDuplicate("here", backendID: "bg"))
        XCTAssertFalse(store.canDuplicate("away", backendID: "bg"), "a background session is started by claude on this Mac")
        XCTAssertNil(store.duplicate("away", backendID: "bg", focus: false, origin: .person))
        let copy = try XCTUnwrap(store.duplicate("here", backendID: "bg", focus: false, origin: .person)).lane
        XCTAssertNil(copy.host, "a background copy starts here")
        XCTAssertNil(copy.variant, "its name is explicit, not a number")
        XCTAssertNotNil(copy.sessionName)
    }

    func testAShellCopyKeepsItsHostAsOnMain() throws {
        let dir = try folder()
        let store = hostStore(dir, record: { _ in })
        var row = AgentLane(id: "sh", title: "Shell", directory: dir, backendID: "shell")
        row.host = "other-mac"
        store.sync(lanes: [row])
        XCTAssertEqual(try XCTUnwrap(store.duplicate("sh", backendID: "shell", focus: false, origin: .person)).lane.host, "other-mac")
    }

    func testAnOccupancyCheckThatAlwaysSaysInUseIsAskedAFewTimesAndStartsNothing() async throws {
        let dir = try folder()
        let calls = Locked<[String?]>([])
        let alerts = Locked<[String]>([])
        let store = hostStore(dir, record: { host in calls.append(host) }, occupied: true)
        store.presentStartFailure = { alerts.append($0) }
        let row = AgentLane(id: "row", title: "Core", directory: dir, backendID: "app.claude")
        store.sync(lanes: [row])
        let started = await store.newLane(in: group, backendID: "app.claude", focus: false, origin: .person)
        XCTAssertNil(started)
        XCTAssertLessThanOrEqual(calls.value.count, AgentLaneStore.separateOutsideChecks)
        XCTAssertGreaterThan(calls.value.count, 0)
        XCTAssertEqual(store.lanes, [row], "no lane was added")
        XCTAssertEqual(alerts.value.count, 1, "the person is told, once")
        XCTAssertNil(store.duplicate("row", focus: false, origin: .person))
        XCTAssertEqual(alerts.value.count, 2)
        XCTAssertNil(store.newSessionInMainFolder(focus: false, origin: .person), "no main folder is set")
        XCTAssertEqual(alerts.value.count, 2, "and nothing is said when nothing was tried")
    }

    func testAddKeepsTheNumberTheNamingRuleChoseEvenWithRowsInTheFolder() async throws {
        let dir = try folder()
        let rows = (1...3).map { AgentLane(id: "r\($0)", title: "R\($0)", directory: dir, backendID: "app.claude") }
        let store = store(dir, backends: [tmux()], rows: rows)
        store.variantNumberSource = countingVariants(from: 4_000_000)
        let started = await store.newLane(in: group, backendID: "app.claude", focus: false, origin: .person)
        let session = try XCTUnwrap(started)
        XCTAssertEqual(session.lane.variant, "4000000")
        XCTAssertEqual(store.lanes.last?.variant, "4000000", "add did not choose another")
        let copy = try XCTUnwrap(store.duplicate("r1", focus: false, origin: .person))
        XCTAssertEqual(copy.lane.variant, "4000001")
        XCTAssertEqual(store.lanes.first { $0.id == copy.lane.id }?.variant, "4000001")
        store.detachAll()
    }
}

/// A value shared with a `@Sendable` closure, for a test to read afterwards.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func append<Element>(_ element: Element) where Value == [Element] { lock.withLock { stored.append(element) } }
    func bump() where Value == Int { lock.withLock { stored += 1 } }
}
