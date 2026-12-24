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

        // Row to Codex, open here, with nothing typed by the person: an idle Codex shows it at once; one that is
        // working, has text typed or shows an approval waits, and gets it when that is over. `AGENTSMATE_LIVE_MODE` is a file the throwaway
        // model server reads: how long a turn takes, or that it asks to run a command.
        session.markStartedForTests()
        store.codexPaneTmux = { _, arguments in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tmux)
            process.arguments = arguments
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
        }
        let mode = env("AGENTSMATE_LIVE_MODE")
        func setMode(_ json: String) { if let mode { try? json.write(toFile: mode, atomically: true, encoding: .utf8) } }
        func footerShows(_ name: String) -> Bool {
            pane(tmux, tmuxName).components(separatedBy: "\n").suffix(3).contains { $0.contains("· " + name) }
        }
        func renameShown(_ name: String, while label: String) async -> Double {
            let started = Date()
            store.rename("LIVE-ROW", to: name)
            _ = await sweep(until: { footerShows(name) && self.codexName(home, thread) == name && store.codexPaneWants["LIVE-ROW"] == nil },
                            seconds: 20)
            let took = Date().timeIntervalSince(started)
            XCTAssertTrue(footerShows(name), label)
            XCTAssertEqual(codexName(home, thread), name, label)
            XCTAssertNil(session.renameNotice, label)
            print("live: \(label): the open Codex showed the row's name after \(took) s")
            return took
        }

        _ = await renameShown("Live Idle", while: "idle")

        setMode(#"{"kind":"text","delay":25}"#)
        type(tmux, tmuxName, ["say hi", "Enter"])
        _ = await sweep(until: { self.pane(tmux, tmuxName).contains("esc to interrupt") }, seconds: 10)
        XCTAssertTrue(pane(tmux, tmuxName).contains("esc to interrupt"), "a turn is running")
        let whileWorking = Date()
        store.rename("LIVE-ROW", to: "Live Working")
        _ = await sweep(until: { self.codexName(home, thread) == "Live Working" && session.renameNotice != nil }, seconds: 10)
        XCTAssertEqual(codexName(home, thread), "Live Working", "written at once")
        XCTAssertEqual(session.renameNotice, CodexPaneRename.Wait.busy.notice)
        XCTAssertTrue(pane(tmux, tmuxName).contains("esc to interrupt"), "the turn goes on")
        XCTAssertFalse(footerShows("Live Working"), "nothing typed into a running turn")
        print("live: working: written after \(Date().timeIntervalSince(whileWorking)) s, waits, says \(session.renameNotice ?? "-")")
        _ = await sweep(until: { !self.pane(tmux, tmuxName).contains("esc to interrupt") }, seconds: 40)
        let turnEnded = Date()
        _ = await sweep(until: { footerShows("Live Working") }, seconds: 20)
        XCTAssertTrue(footerShows("Live Working"), "shown once the turn ended; \(session.renameNotice ?? "-")\n\(pane(tmux, tmuxName).suffix(700))")
        print("live: turn ended: shown \(Date().timeIntervalSince(turnEnded)) s later")
        setMode(#"{"kind":"text","delay":0}"#)

        type(tmux, tmuxName, ["draft text"])
        _ = await sweep(until: { self.pane(tmux, tmuxName).contains("› draft text") }, seconds: 5)
        store.rename("LIVE-ROW", to: "Live Typed")
        _ = await sweep(until: { session.renameNotice == CodexPaneRename.Wait.typed.notice }, seconds: 20)
        XCTAssertEqual(session.renameNotice, CodexPaneRename.Wait.typed.notice)
        XCTAssertTrue(pane(tmux, tmuxName).contains("› draft text"), "the person's text is left as it was")
        XCTAssertFalse(footerShows("Live Typed"))
        print("live: text typed: waits, says \(session.renameNotice ?? "-")")
        type(tmux, tmuxName, ["End", "C-u"])
        let cleared = Date()
        _ = await sweep(until: { footerShows("Live Typed") }, seconds: 20)
        XCTAssertTrue(footerShows("Live Typed"), "goes once the box is empty; \(session.renameNotice ?? "-")\n\(pane(tmux, tmuxName).suffix(700))")
        print("live: text cleared: shown \(Date().timeIntervalSince(cleared)) s later")

        if let mode, let folder = env("AGENTSMATE_LIVE_FOLDER") {
            setMode(#"{"kind":"tool","tool":"exec_command","args":{"cmd":"touch live-made","workdir":"\#(folder)","sandbox_permissions":"require_escalated","justification":"live"}}"#)
            type(tmux, tmuxName, ["make a file", "Enter"])
            _ = await sweep(until: { self.pane(tmux, tmuxName).contains("Would you like to run") }, seconds: 15)
            XCTAssertTrue(pane(tmux, tmuxName).contains("Would you like to run"), "an approval is showing")
            store.rename("LIVE-ROW", to: "Live Approval")
            _ = await sweep(until: { session.renameNotice == CodexPaneRename.Wait.dialog.notice }, seconds: 20)
            XCTAssertEqual(session.renameNotice, CodexPaneRename.Wait.dialog.notice)
            XCTAssertTrue(pane(tmux, tmuxName).contains("Would you like to run"), "the approval was not answered")
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder + "/live-made"))
            // Had the approval come up after the check, tmux itself would hold a Tab meant for the input box:
            // wherever the box was, the pane's cursor is not there now.
            if let shot = await store.codexPaneTmux(tmux, CodexPaneRename.describeArguments(tmuxName)).flatMap(CodexPaneRename.parseScreen) {
                for row in 0..<shot.lines.count {
                    let held = await store.codexPaneTmux(tmux, CodexPaneRename.guarded(shot.paneID, panePID: shot.panePID, x: 2 + "/rename Live Approval".count,
                                                                                        y: row, "send-keys -t \(shot.paneID) Tab"))
                    XCTAssertEqual(held?.trimmingCharacters(in: .whitespacesAndNewlines), "held")
                }
            }
            // And one that got through all the same, in the moment before Codex drew it, answers nothing.
            for _ in 0..<3 {
                _ = await store.codexPaneTmux(tmux, ["send-keys", "-t", tmuxName, "Tab"])
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder + "/live-made"))
            XCTAssertTrue(pane(tmux, tmuxName).contains("Would you like to run"), "still not answered")
            print("live: approval showing: waits, says \(session.renameNotice ?? "-"); every guarded Tab was held")
            setMode(#"{"kind":"text","delay":0}"#)
            type(tmux, tmuxName, ["Escape"])
            let answered = Date()
            _ = await sweep(until: { footerShows("Live Approval") }, seconds: 20)
            XCTAssertTrue(footerShows("Live Approval"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder + "/live-made"))
            print("live: approval answered: shown \(Date().timeIntervalSince(answered)) s later")
        }
        let usage = (try? String(contentsOfFile: home + "/slash_command_usage.json", encoding: .utf8)) ?? ""
        print("live: Codex counts each typed command: \(usage.prefix(120))")

        // A rename the person types in Codex reaches the row at once: this chat had a name, so nothing is held.
        let typedAt = Date()
        type(tmux, tmuxName, ["/rename Typed In Codex", "Enter"])
        let followed = await sweep(until: { session.customTitle == "Typed In Codex" }, seconds: 30)
        XCTAssertEqual(session.customTitle, "Typed In Codex")
        XCTAssertEqual(codexName(home, thread), "Typed In Codex", "and the row did not send its old name back")
        print("live: Codex rename reached the row after \(Date().timeIntervalSince(typedAt)) s (sweeps \(followed) s)")
    }

    /// A Codex that is a client of Codex's daemon holds no thread itself: run only with `AGENTSMATE_LIVE_DAEMON` set,
    /// against such a throwaway Codex. Its row is renamed by typing into its pane, and Codex saves the name itself.
    func testADaemonBackedCodexIsRenamedInItsPane() async throws {
        guard env("AGENTSMATE_LIVE_DAEMON") != nil, let home = env("AGENTSMATE_LIVE_CODEX_HOME"), let tmux = env("AGENTSMATE_LIVE_TMUX"),
              let folder = env("AGENTSMATE_LIVE_FOLDER"), let variant = env("AGENTSMATE_LIVE_VARIANT") else {
            throw XCTSkip("no throwaway daemon-backed Codex named")
        }
        var config = AgentLaneStore.Configuration(termProgram: "T", sessionFileDirectory: nil, sharedLanes: nil,
                                                  liveSnapshotFile: nil, opensActiveOnly: false, displayedExportFile: nil)
        config.defaultsPrefix = "codexlive.\(UUID().uuidString)."
        let backend = CommandLaneBackend.tmuxLane(
            id: "codex", displayName: "Codex", command: "codex-remote", statusAgent: "codex",
            tmuxSessions: TmuxLaneSessions(prefixes: ["cx-"], sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-"), tmux: tmux))
        let store = AgentLaneStore(configuration: config, backends: [backend], statusFeed: nil,
                                   defaults: UserDefaults(suiteName: "agentsmate-codexlive-\(UUID().uuidString)")!)
        store.bringSession.startsTerminals = false
        store.transcripts.environment = ["CODEX_HOME": home]
        store.codexPaneTmux = CodexPaneRename.runTmux
        var lane = AgentLane(id: "LIVE-DAEMON", title: "work", directory: URL(fileURLWithPath: folder), backendID: "codex", isClosable: true)
        lane.variant = variant
        store.add(lane, focus: false, open: false, origin: .system)
        let session = try XCTUnwrap(store.sessions["LIVE-DAEMON"])
        session.markStartedForTests()
        let tmuxName = try XCTUnwrap(backend.sessionName(for: lane))
        func sweep(until done: () -> Bool, seconds: Double) async {
            let start = Date()
            while Date().timeIntervalSince(start) < seconds, !done() {
                store.refreshTranscripts()
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        await sweep(until: { store.codexDaemonPanes["LIVE-DAEMON"] != nil }, seconds: 20)
        XCTAssertNotNil(store.codexDaemonPanes["LIVE-DAEMON"], "seen as a client of the daemon")
        XCTAssertNotEqual(store.codexBindings["LIVE-DAEMON"]?.fromScreen, false, "its thread is known from its screen or not at all")
        let started = Date()
        store.rename("LIVE-DAEMON", to: "Daemon Pane Name")
        await sweep(until: { self.pane(tmux, tmuxName).contains("· Daemon Pane Name") }, seconds: 20)
        XCTAssertTrue(pane(tmux, tmuxName).contains("· Daemon Pane Name"))
        let index = SessionTitle.codexIndex(environment: ["CODEX_HOME": home])
        XCTAssertTrue(SessionTitle.codexNames(in: index).values.contains("Daemon Pane Name"), "Codex saved it itself")
        print("live: daemon-backed Codex showed the row's name after \(Date().timeIntervalSince(started)) s")
    }
}
