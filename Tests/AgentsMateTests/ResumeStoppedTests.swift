import AgentsMateStatus
import XCTest
@testable import AgentsMate

/// Resuming a stopped session works as it always has: `claude --bg --resume <id>` and nothing else. `--bg --resume`
/// may continue the session under the same id or start a new one, so the command never carries a name (`-n`, `--name`)
/// and never `--fork-session`: a name passed to it could rename the session the picker listed, which may be one
/// somebody depends on. The row keeps the values it has always had.
@MainActor
final class ResumeStoppedTests: XCTestCase {
    private let conversation = "0e249dbf-1234-4abc-9def-0123456789ab"

    private func rig() throws -> (store: AgentLaneStore, dir: URL, stub: ArgumentStub, backend: ClaudeBackgroundLaneBackend) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("am-resume-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("sample", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stub = try ArgumentStub.make(in: root)
        var backend = ClaudeBackgroundLaneBackend(id: "bg", claude: stub.path)
        backend.localHostNames = ["this-mac"]
        backend.startedIDDirectory = root.appendingPathComponent("started")
        backend.agentsListCache = root.appendingPathComponent("claude-agents.json")
        try Data("[]".utf8).write(to: backend.agentsListCache)
        let config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, findsDetachedSessions: false,
                                                  sharedLanes: nil, liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        let store = AgentLaneStore(configuration: config, backends: [backend], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-resume-\(UUID().uuidString)")!)
        return (store, dir, stub, backend)
    }

    private let names = ["Core - Sample", "Core - Sample 2", "it's", "it'\u{301}s", "$(touch pwned)", "`touch pwned`", "a\nb",
                         "-rf", "semi; touch pwned", "q\"uote"]

    func testNoNameReachesTheCommandOnThisMacOrAnother() throws {
        let (store, dir, stub, backend) = try rig()
        var away = AgentLane(id: "away", title: "Away", directory: dir, backendID: "bg")
        away.host = "other-mac"
        store.sync(lanes: [AgentLane(id: "row", title: "Row", directory: dir, backendID: "bg"), away])
        let fakeSSH = dir.deletingLastPathComponent().appendingPathComponent("fake-ssh")
        try "#!/bin/sh\neval \"last=\\${$#}\"\nexec /bin/sh -c \"$last\"\n".write(to: fakeSSH, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSSH.path)
        for original in names {
            let choice = ResumableSession(id: conversation, shortID: nil, name: original, directory: dir.path, isRunning: false, startedAt: nil)
            // This Mac.
            let hereID = try XCTUnwrap(store.resume(choice, from: "row"), original)
            let here = try XCTUnwrap(store.lanes.first { $0.id == hereID })
            let line = AgentLaneStore.resumeLaunch(for: choice, lane: here, host: nil, backend: backend,
                                                   config: HostSessionsConfiguration()).arguments.last ?? ""
            XCTAssertEqual(try stub.run(line, in: dir), ["--bg", "--resume", conversation], "this Mac, \(original.debugDescription)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("pwned").path))
            // Another Mac: the ssh command carries the same start line. A stand-in for ssh runs its last argument
            // in a shell here, with the stub as `claude`, so the arguments really passed are recorded.
            let awayID = try XCTUnwrap(store.resume(choice, from: "away"), original)
            let there = try XCTUnwrap(store.lanes.first { $0.id == awayID })
            XCTAssertEqual(there.host, "other-mac")
            var config = HostSessionsConfiguration(claude: stub.path, shell: "/bin/sh")
            config.ssh = fakeSSH.path
            let remote = AgentLaneStore.resumeLaunch(for: choice, lane: there, host: "other-mac", backend: backend, config: config).arguments.last ?? ""
            let received = try stub.run(remote, in: dir)
            XCTAssertEqual(Array(received.prefix(3)), ["--bg", "--resume", conversation], "another Mac, \(original.debugDescription)")
            for flag in ["-n", "--name", "--fork-session"] { XCTAssertFalse(received.contains(flag), "\(flag) in \(received)") }
            XCTAssertFalse(received.contains { $0.contains("Sample") }, "nothing from the original's name reaches the command")
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("pwned").path))
        }
        store.detachAll()
    }

    func testTheRowKeepsTheValuesItHasAlwaysHad() throws {
        let (store, dir, _, _) = try rig()
        var away = AgentLane(id: "away", title: "Away", directory: dir, backendID: "bg")
        away.host = "other-mac"
        store.sync(lanes: [AgentLane(id: "row", title: "Row", directory: dir, backendID: "bg"), away])
        let choice = ResumableSession(id: conversation, shortID: nil, name: "Core - Sample", directory: dir.path, isRunning: false, startedAt: nil)
        for (origin, host) in [("row", nil), ("away", "other-mac")] as [(String, String?)] {
            let id = try XCTUnwrap(store.resume(choice, from: origin))
            let lane = try XCTUnwrap(store.lanes.first { $0.id == id })
            XCTAssertEqual(lane.sessionName, "Core - Sample", "the conversation's own name, as on main")
            XCTAssertEqual(lane.title, "Core - Sample")
            XCTAssertEqual(lane.host, host)
            XCTAssertTrue(lane.startsNewSession)
            XCTAssertNil(lane.agentSessionID, "no id until its own start reports one")
            XCTAssertNil(lane.variant)
            XCTAssertEqual(store.sessions[id]?.titleSync.hasPending, false, "no rename is queued for it")
        }
        store.detachAll()
    }

    func testNoOtherResumeOrAttachCommandHasANameEither() throws {
        let (store, dir, _, backend) = try rig()
        var lane = AgentLane(id: "bound", title: "Bound", directory: dir, backendID: "bg", isClosable: true)
        lane.sessionName = "Core - Sample"
        lane.agentSessionID = "7c4cc4bb"
        store.sync(lanes: [lane])
        for line in [backend.launch(for: lane, shell: "/bin/zsh").arguments.last ?? "",
                     backend.resumeLaunch(for: lane, shell: "/bin/zsh", stoppingBackground: false).arguments.last ?? "",
                     backend.resumeLaunch(for: lane, shell: "/bin/zsh", stoppingBackground: true).arguments.last ?? ""] {
            for flag in [" -n ", "--name", "--fork-session"] { XCTAssertFalse(line.contains(flag), "\(flag) in \(line)") }
        }
        store.detachAll()
    }
}
