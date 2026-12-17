import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// Both directions against a real Codex: run only when `AGENTSMATE_LIVE_CODEX_HOME` names a throwaway Codex home
/// whose Codex runs in a tmux session reached through `AGENTSMATE_LIVE_TMUX` (a program that talks to that tmux
/// server only). `AGENTSMATE_LIVE_FOLDER` and `AGENTSMATE_LIVE_VARIANT` make the row's own session name. The test
/// renames that Codex, so it must never point at a real one.
@MainActor
final class CodexRowNameLiveTests: XCTestCase {
    private func env(_ key: String) -> String? { ProcessInfo.processInfo.environment[key].flatMap { $0.isEmpty ? nil : $0 } }

    private func codexName(_ home: String, _ thread: String) -> String? {
        SessionTitle.codexNames(in: URL(fileURLWithPath: home).appendingPathComponent("session_index.jsonl"))[thread]
    }

    private func pane(_ tmux: String, _ session: String) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tmux)
        process.arguments = ["capture-pane", "-p", "-t", session]
        let pipe = Pipe()
        process.standardOutput = pipe
        try? process.run()
        process.waitUntilExit()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    private func type(_ tmux: String, _ session: String, _ keys: [String]) {
        for key in keys {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tmux)
            process.arguments = ["send-keys", "-t", session, key]
            try? process.run()
            process.waitUntilExit()
            usleep(500_000)
        }
    }

    func testARealCodexAndItsRowKeepOneName() async throws {
        guard let home = env("AGENTSMATE_LIVE_CODEX_HOME"), let tmux = env("AGENTSMATE_LIVE_TMUX"),
              let folder = env("AGENTSMATE_LIVE_FOLDER"), let variant = env("AGENTSMATE_LIVE_VARIANT") else {
            throw XCTSkip("no throwaway Codex named")
        }
        XCTAssertNotEqual(URL(fileURLWithPath: home).standardized.path,
                          FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path, "never the real one")
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "codexlive.\(UUID().uuidString)."
        let backend = CommandLaneBackend.tmuxLane(
            id: "codex", displayName: "Codex", command: "codex-remote", statusAgent: "codex",
            tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-"), tmux: tmux))
        let statusDir = LaneStatusDirectory(url: URL(fileURLWithPath: home).appendingPathComponent("agentsmate-lanes"))
        let store = AgentLaneStore(configuration: config, backends: [backend], statusFeed: LaneStatusFeed(directory: statusDir),
                                   defaults: UserDefaults(suiteName: "agentsmate-codexlive-\(UUID().uuidString)")!)
        store.bringSession.startsTerminals = false
        store.transcripts.environment = ["CODEX_HOME": home]
        var lane = AgentLane(id: "LIVE-ROW", title: "work", directory: URL(fileURLWithPath: folder), backendID: "codex", isClosable: true)
        lane.variant = variant
        store.add(lane, focus: false, open: false, origin: .system)
        let session = try XCTUnwrap(store.sessions["LIVE-ROW"])
        let tmuxName = try XCTUnwrap(backend.sessionName(for: lane))
        store.setAppMadeName("LIVE-ROW", to: "work 2")

        func sweep(until done: () -> Bool, seconds: Double) async -> Double {
            let start = Date()
            while Date().timeIntervalSince(start) < seconds {
                store.statusFeed?.reload()
                store.refreshTranscripts()
                if done() { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            return Date().timeIntervalSince(start)
        }

        // Codex to row: the copy's made-up name gives way to the chat's.
        let took = await sweep(until: { store.codexBindings["LIVE-ROW"] != nil && session.customTitle != "work 2" }, seconds: 20)
        let thread = try XCTUnwrap(store.codexBindings["LIVE-ROW"]?.thread)
        XCTAssertEqual(session.customTitle, codexName(home, thread))
        print("live: matched \(tmuxName) to \(thread) and took \(session.customTitle ?? "-") in \(took) s")

        // Row to Codex, with nothing typed: the open Codex shows it.
        let started = Date()
        store.rename("LIVE-ROW", to: "Live From Row")
        _ = await sweep(until: { self.codexName(home, thread) == "Live From Row" }, seconds: 20)
        let written = Date().timeIntervalSince(started)
        XCTAssertEqual(codexName(home, thread), "Live From Row")
        XCTAssertNil(session.renameNotice)
        _ = await sweep(until: { self.pane(tmux, tmuxName).contains("Live From Row") }, seconds: 5)
        let daemon = CodexThreadRename.controlSocket(environment: ["CODEX_HOME": home]) != nil
        print("live: row rename written after \(written) s; daemon \(daemon); running Codex shows it: \(pane(tmux, tmuxName).contains("Live From Row"))")

        // A rename in Codex, after the hold, reaches the row.
        _ = await sweep(until: { false }, seconds: AgentLaneStore.codexNameHold + 2)
        let typedAt = Date()
        type(tmux, tmuxName, ["/rename Typed In Codex", "Enter"])
        let followed = await sweep(until: { session.customTitle == "Typed In Codex" }, seconds: 30)
        XCTAssertEqual(session.customTitle, "Typed In Codex")
        XCTAssertEqual(codexName(home, thread), "Typed In Codex", "and the row did not send its old name back")
        print("live: Codex rename reached the row after \(Date().timeIntervalSince(typedAt)) s (sweeps \(followed) s)")
    }
}
