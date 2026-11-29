import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// Every test runs a stub in place of `claude`; no real session is listed, attached, started or typed into.
final class HeadlessRenameLiveCheckTests: XCTestCase {
    private let id = "6db6dcf2"

    private func stub(_ body: String) throws -> HostSessionsConfiguration {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("claude-stub-\(UUID().uuidString)")
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return HostSessionsConfiguration(claude: url.path, shell: "/bin/sh", timeout: 1)
    }

    private func prints(_ json: String, exit code: Int = 0) throws -> HostSessionsConfiguration {
        try stub("cat <<'EOF'\n\(json)\nEOF\nexit \(code)")
    }

    private func live(_ config: HostSessionsConfiguration, id: String? = nil) async -> Bool {
        await HeadlessRenameLiveCheck.isLive(agentID: id ?? self.id, host: nil, config: config)
    }

    func testASessionListedWithALiveProcessIsLive() async throws {
        let background = try prints(#"[{"id":"6db6dcf2","pid":4242,"kind":"background","state":"working"}]"#)
        let interactive = try prints(#"[{"id":"6db6dcf2","kind":"interactive","status":"idle"}]"#)
        let isBackgroundLive = await live(background)
        let isInteractiveLive = await live(interactive)
        XCTAssertTrue(isBackgroundLive)
        XCTAssertTrue(isInteractiveLive)
    }

    func testAStoppedMissingOrDifferentSessionIsNotLive() async throws {
        let stopped = try prints(#"[{"id":"6db6dcf2","kind":"background","state":"blocked"}]"#)
        let missing = try prints("[]")
        let other = try prints(#"[{"id":"6db6dcf20","pid":1},{"id":"aaaaaaaa","pid":4242}]"#)
        let isStoppedLive = await live(stopped)
        let isMissingLive = await live(missing)
        let isOtherLive = await live(other)
        XCTAssertFalse(isStoppedLive, "listed with no process: attaching could start it")
        XCTAssertFalse(isMissingLive)
        XCTAssertFalse(isOtherLive, "exactly the id, never a prefix or another session")
    }

    func testAFailedUnreadableOrSlowReadIsNotLive() async throws {
        let failed = try prints(#"[{"id":"6db6dcf2","pid":1}]"#, exit: 1)
        let garbage = try prints("not json")
        let slow = try stub("sleep 5; echo '[{\"id\":\"6db6dcf2\",\"pid\":1}]'")
        let isFailedLive = await live(failed)
        let isGarbageLive = await live(garbage)
        let started = Date()
        let isSlowLive = await live(slow)
        XCTAssertFalse(isFailedLive)
        XCTAssertFalse(isGarbageLive)
        XCTAssertFalse(isSlowLive)
        XCTAssertLessThan(Date().timeIntervalSince(started), 4, "it gives up at the timeout")
        let invalid = await live(try prints(#"[{"id":"-x","pid":1}]"#), id: "-x")
        XCTAssertFalse(invalid, "an id that is not a plain id is never asked about")
    }

    func testTheRemoteAskIsQuotedAndRefusesAnUnsafeHostName() throws {
        var config = HostSessionsConfiguration(claude: "/opt/it's/claude")
        config.shell = "/bin/zsh"
        XCTAssertNil(HeadlessRenameLiveCheck.command(host: "-oProxyCommand=x", config: config))
        let command = try XCTUnwrap(HeadlessRenameLiveCheck.command(host: "other-mac", config: config))
        XCTAssertEqual(command.executable, config.ssh)
        XCTAssertTrue(command.arguments.contains("BatchMode=yes"))
        XCTAssertTrue(command.arguments.contains("--"))
    }

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _checks = 0, _runs = 0
        func check() { lock.lock(); _checks += 1; lock.unlock() }
        func run() { lock.lock(); _runs += 1; lock.unlock() }
        var checks: Int { lock.lock(); defer { lock.unlock() }; return _checks }
        var runs: Int { lock.lock(); defer { lock.unlock() }; return _runs }
    }

    @MainActor
    private func queued(_ calls: Calls, stillLive: Bool) throws -> AgentLaneStore {
        let backend = ClaudeBackgroundLaneBackend()
        let store = AgentLaneStore(configuration: .init(termProgram: "test", sessionFileDirectory: nil, summaryCacheFile: nil,
                                                        pullRequestLedgerFile: nil, pullRequestSeedFile: nil),
                                   backends: [backend], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "live-check-\(UUID().uuidString)")!)
        store.sync(lanes: [AgentLane(id: "b", title: "B", backendID: backend.id)])
        store.headlessLiveCheck = { _, _, _ in calls.check(); return stillLive }
        store.headlessRun = { _, _, _ in calls.run(); return true }
        let listed = LaneStatus(agent: "claude", state: .running, lane: "Old", directory: "/work",
                                sessionID: "6db6dcf2-295a-489f-ba55-67beb2d1de68",
                                event: ClaudeAgentsList.event, agentID: "6db6dcf2", workerRunning: true)
        try XCTUnwrap(store.sessions["b"]).update(record: listed, polled: listed)
        return store
    }

    @MainActor
    func testASessionThatStoppedSinceTheCachedListIsNeverAttached() async throws {
        let calls = Calls()
        let store = try queued(calls, stillLive: false)
        store.rename("b", to: "Mine")
        let deadline = Date().addingTimeInterval(3)
        while calls.checks == 0, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(calls.checks, 1, "it asked again before attaching")
        XCTAssertEqual(calls.runs, 0, "and attached nothing")
        XCTAssertTrue(store.sessions["b"]?.titleSync.hasPending ?? false, "the rename stays queued")
    }

    @MainActor
    func testASessionStillListedIsAttachedForTheRename() async throws {
        let calls = Calls()
        let store = try queued(calls, stillLive: true)
        store.rename("b", to: "Mine")
        let deadline = Date().addingTimeInterval(3)
        while calls.runs == 0, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(calls.runs, 1)
    }
}
