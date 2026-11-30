import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// A title from another Mac is used only from that Mac's recent answer, for the row's own record by its full
/// session id, and it never queues or sends a rename. Every record, host and answer here is a stand-in value.
@MainActor
final class RemoteTitleRulesTests: XCTestCase {
    private let full = "6db6dcf2-295a-489f-ba55-67beb2d1de68"

    private func store() -> AgentLaneStore {
        let backend = CommandLaneBackend(id: "claude", displayName: "Claude", command: "claude")
        let store = AgentLaneStore(configuration: .init(termProgram: "test", sessionFileDirectory: nil, summaryCacheFile: nil,
                                                        pullRequestLedgerFile: nil, pullRequestSeedFile: nil),
                                   backends: [backend], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "remote-rules-\(UUID().uuidString)")!)
        store.sync(lanes: [AgentLane(id: "a", title: "A", backendID: "claude")])
        return store
    }

    private func record(_ id: String?, agent: String = "claude", updatedAt: Date = Date(timeIntervalSince1970: 1_000)) -> LaneStatus {
        LaneStatus(agent: agent, state: .done, lane: "x", directory: "/work", sessionID: id, event: "Stop", updatedAt: updatedAt)
    }

    /// Two answers a little apart, so the same title is read twice, and the row shown with `shown` as its record.
    private func readTwice(_ store: AgentLaneStore, answered: [LaneStatus], titles: RemoteTitles, shown: LaneStatus?, host: String = "other-mac",
                           statusHost: String = "other-mac") throws -> AgentLaneSession {
        let session = try XCTUnwrap(store.sessions["a"])
        var listing = HostSessionListing()
        listing.records = answered
        listing.titles = titles
        let first = Date()
        for step in 0..<2 {
            let at = first.addingTimeInterval(Double(step) * 30)
            store.receivedStatus(listing, from: host, now: at)
            session.update(record: shown, polled: nil, remote: .init(host: statusHost, at: at, known: true, alive: true))
            store.adoptRemoteTitles(now: at)
        }
        return session
    }

    func testTheRowsOwnRecordInTheAnswerGivesItsTitle() throws {
        let store = store()
        let r = record(full)
        let session = try readTwice(store, answered: [r], titles: RemoteTitles(claude: [full: "Renamed there"]), shown: r)
        XCTAssertEqual(session.customTitle, "Renamed there")
    }

    func testAPrefixANameAFolderOrAnotherAgentIsNotTheSession() throws {
        let titles = RemoteTitles(claude: [full: "Renamed there"], codex: [full: "Codex name"])
        let cases: [(String, LaneStatus)] = [
            ("a prefix of the id", record(String(full.prefix(8)))),
            ("no id, only a name and folder", record(nil)),
            ("the id with something after it", record(full + "-copy")),
            ("another agent's record with the same id", record(full, agent: "codex")),
        ]
        for (what, shown) in cases {
            let store = store()
            let session = try readTwice(store, answered: [shown], titles: titles, shown: shown)
            if what.hasPrefix("another agent") {
                XCTAssertEqual(session.customTitle, "Codex name", "its own agent's name for that exact id")
            } else {
                XCTAssertNil(session.customTitle, what)
            }
        }
    }

    func testAnAnswerFromAnotherMacOrAnOldOneGivesNothing() throws {
        let r = record(full)
        let titles = RemoteTitles(claude: [full: "Renamed there"])
        let store = store()
        let session = try readTwice(store, answered: [r], titles: titles, shown: r, host: "third-mac")
        XCTAssertNil(session.customTitle, "the row's Mac did not say it")
        let old = self.store()
        let oldSession = try XCTUnwrap(old.sessions["a"])
        var listing = HostSessionListing()
        listing.records = [r]
        listing.titles = titles
        for age in [-600.0, -570] {
            let at = Date().addingTimeInterval(age)
            old.receivedStatus(listing, from: "other-mac", now: at)
            oldSession.update(record: r, polled: nil, remote: .init(host: "other-mac", at: at, known: true, alive: true))
            old.adoptRemoteTitles()
        }
        XCTAssertNil(oldSession.customTitle, "an old answer is not believed")
    }

    func testALocalRecordWithTheSameSessionIdDoesNotTakeTheRemoteTitle() throws {
        let store = store()
        let theirs = record(full)
        let local = record(full, updatedAt: Date(timeIntervalSince1970: 2_000))
        let session = try readTwice(store, answered: [theirs], titles: RemoteTitles(claude: [full: "Renamed there"]), shown: local)
        XCTAssertNil(session.customTitle, "the record shown is this Mac's own, not what the other Mac answered")
    }

    func testATitleFromAnotherMacOrASavedNameNeverQueuesOrSendsARename() throws {
        let store = store()
        let sent = Counter()
        store.headlessRun = { _, _, _ in sent.add(); return true }
        let r = LaneStatus(agent: "claude", state: .running, lane: "x", directory: "/work", sessionID: full,
                           event: ClaudeAgentsList.event, agentID: "6db6dcf2", workerRunning: true)
        let session = try readTwice(store, answered: [r], titles: RemoteTitles(claude: [full: "Renamed there"]), shown: r)
        XCTAssertEqual(session.customTitle, "Renamed there")
        XCTAssertFalse(session.titleSync.hasPending, "a title read from another Mac queues nothing")
        store.setName("a", to: "Arrived from another Mac", at: Date())
        XCTAssertFalse(session.titleSync.hasPending, "neither does a name saved or taken from the shared list")
        store.flushPendingRenames()
        XCTAssertEqual(sent.value, 0, "and nothing is sent")
        XCTAssertNil(session.renameNotice)
        // A name waiting here is dropped for the newer one, never sent.
        var sync = LaneTitleSync(acknowledged: "Old")
        sync.rowRenamed(to: "Mine")
        sync.nameSetElsewhere(sessionTitle: "Their title")
        XCTAssertFalse(sync.hasPending)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func add() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }
}
