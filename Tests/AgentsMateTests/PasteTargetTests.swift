import XCTest
import AppKit
@testable import AgentsMate

/// Where an image paste is configured to go, for every kind of launch.
final class PasteTargetTests: XCTestCase {
    private func registry(selfName: String) -> AgentHosts {
        AgentHosts(hosts: [.init(name: "desk-hub", role: .hub, platform: "mac"), .init(name: "alpha-book", role: .client, platform: "mac"),
                           .init(name: "side-pc", role: .lane, platform: "windows"), .init(name: "far-mac", role: .lane, platform: "mac")],
                   selfName: selfName)
    }

    private func resolve(_ route: PasteRoute, env: [String: String] = [:], command: String = "", me: String = "alpha-book") -> PasteConfiguration {
        PasteTargets.resolve(route: route, environment: env, command: command, state: .valid(registry(selfName: me)), generation: 4)
    }

    func testTheModeFollowsTheRegistry() {
        XCTAssertEqual(PasteTargets.resolve(route: .local(.shell), environment: [:], command: "", state: .none, generation: 1).mode, .legacy)
        XCTAssertEqual(PasteTargets.resolve(route: .local(.shell), environment: [:], command: "", state: .broken, generation: 1).mode, .broken)
        XCTAssertEqual(resolve(.local(.shell)).mode, .client)
        XCTAssertEqual(resolve(.local(.shell), me: "desk-hub").mode, .hub)
        XCTAssertEqual(resolve(.local(.shell)).generation, 4, "saved with the launch's generation")
    }

    func testAHubWithItselfAsTheWrapperTargetStaysLocal() {
        XCTAssertEqual(resolve(.hostWrapper(.claude), me: "desk-hub").target, .thisMac)
    }

    func testLocalLanesAreThisMacWhateverElseIsTrue() {
        XCTAssertEqual(resolve(.local(.shell)).target, .thisMac)
        XCTAssertEqual(resolve(.local(.shell), env: ["CLAUDE_REMOTE_HOST": "far-mac"]).target, .thisMac)
    }

    func testTheLaptopToClaudeRemoteToDesktopLane() {
        let config = resolve(.hostWrapper(.claude), command: "claude-remote '/work/a'")
        XCTAssertEqual(config.mode, .client)
        XCTAssertEqual(config.target, .registryMac("desk-hub"), "no host passed: the registry's hub")
    }

    func testCodexRemoteFollowsTheSameRules() {
        XCTAssertEqual(resolve(.hostWrapper(.codex)).target, .registryMac("desk-hub"))
        XCTAssertEqual(resolve(.hostWrapper(.codex), env: ["CODEX_REMOTE_HOST": "far-mac"]).target, .registryMac("far-mac"))
        XCTAssertEqual(resolve(.hostWrapper(.codex), env: ["CLAUDE_REMOTE_HOST": "far-mac"]).target, .registryMac("far-mac"), "codex falls back to the other variable")
        XCTAssertEqual(resolve(.hostWrapper(.codex), env: ["CODEX_REMOTE_HOST": "far-mac", "CLAUDE_REMOTE_HOST": "desk-hub"]).target, .registryMac("far-mac"))
        XCTAssertEqual(resolve(.hostWrapper(.claude), env: ["CODEX_REMOTE_HOST": "far-mac"]).target, .registryMac("desk-hub"), "claude ignores the codex variable")
    }

    func testAnExplicitHostWinsAndMustBeAMacInTheRegistry() {
        XCTAssertEqual(resolve(.hostWrapper(.claude), env: ["CLAUDE_REMOTE_HOST": "far-mac"]).target, .registryMac("far-mac"))
        XCTAssertEqual(resolve(.hostWrapper(.claude), env: ["CLAUDE_REMOTE_HOST": "side-pc"]).target, .uncertain, "Windows")
        XCTAssertEqual(resolve(.hostWrapper(.claude), env: ["CLAUDE_REMOTE_HOST": "not-listed"]).target, .uncertain)
        XCTAssertEqual(resolve(.hostWrapper(.claude), env: ["CLAUDE_REMOTE_HOST": "me@far-mac"]).target, .uncertain, "no user@host")
        XCTAssertEqual(resolve(.hostWrapper(.claude), env: ["CLAUDE_REMOTE_HOST": "Far-Mac"]).target, .uncertain)
        XCTAssertEqual(resolve(.hostWrapper(.claude), env: ["CLAUDE_REMOTE_HOST": "alpha-book"]).target, .thisMac, "this Mac by its own name")
        XCTAssertEqual(resolve(.hostWrapper(.claude), env: ["CLAUDE_REMOTE_HOST": ""]).target, .registryMac("desk-hub"), "empty counts as unset")
        XCTAssertEqual(resolve(.hostWrapper(.claude), env: ["CLAUDE_REMOTE_HOST": "-oProxyCommand=x"]).target, .uncertain)
    }

    func testWorkspaceMarkers() {
        for name in ["Build (win)", "x (WINDOWS)", "(Win) y"] {
            XCTAssertEqual(resolve(.hostWrapper(.claude), env: ["CMUX_WORKSPACE_NAME": name]).target, .uncertain, name)
        }
        for name in ["Docs (mac)", "Docs (local)", "plain"] {
            XCTAssertEqual(resolve(.hostWrapper(.claude), env: ["CMUX_WORKSPACE_NAME": name]).target, .registryMac("desk-hub"), name)
        }
        XCTAssertEqual(resolve(.hostWrapper(.claude), env: ["CMUX_WORKSPACE_NAME": "x (win)", "CLAUDE_REMOTE_HOST": "far-mac"]).target,
                       .registryMac("far-mac"), "an explicit host beats a marker")
    }

    func testAResumeIsUncertain() {
        for command in ["claude-remote --resume abc", "claude-remote -r abc", "claude-remote --resume=abc"] {
            XCTAssertEqual(resolve(.hostWrapper(.claude), command: command).target, .uncertain, command)
        }
    }

    func testTheAppsOwnSshNeedsAnExactMacAlias() {
        XCTAssertEqual(resolve(.ssh(alias: "desk-hub")).target, .registryMac("desk-hub"))
        XCTAssertEqual(resolve(.ssh(alias: "side-pc")).target, .uncertain)
        XCTAssertEqual(resolve(.ssh(alias: "me@desk-hub")).target, .uncertain)
        XCTAssertEqual(resolve(.ssh(alias: "unlisted")).target, .uncertain)
        XCTAssertEqual(resolve(.ssh(alias: "alpha-book")).target, .thisMac)
        XCTAssertEqual(resolve(.ssh(alias: "-bad")).target, .uncertain)
    }

    func testAnythingElseIsUncertainAndABrokenRegistryTrustsOnlyLocal() {
        XCTAssertEqual(resolve(.uncertain).target, .uncertain)
        XCTAssertEqual(PasteTargets.resolve(route: .hostWrapper(.claude), environment: [:], command: "", state: .broken, generation: 1).target, .uncertain)
        XCTAssertEqual(PasteTargets.resolve(route: .ssh(alias: "desk-hub"), environment: [:], command: "", state: .broken, generation: 1).target, .uncertain)
        XCTAssertEqual(PasteTargets.resolve(route: .local(.shell), environment: [:], command: "", state: .broken, generation: 1).target, .thisMac)
    }

    func testTheRegistryStateReadsFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("am-reg-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(AgentHosts.state(in: dir), .none)
        try "desk-hub hub mac\nalpha-book client mac\n".write(to: dir.appendingPathComponent("hosts.conf"), atomically: true, encoding: .utf8)
        XCTAssertEqual(AgentHosts.state(in: dir), .broken, "no self")
        try "alpha-book\n".write(to: dir.appendingPathComponent("self"), atomically: true, encoding: .utf8)
        if case .valid(let r) = AgentHosts.state(in: dir) { XCTAssertEqual(r.selfName, "alpha-book") } else { XCTFail("valid") }
        try "ghost\n".write(to: dir.appendingPathComponent("self"), atomically: true, encoding: .utf8)
        XCTAssertEqual(AgentHosts.state(in: dir), .broken, "this Mac is not listed")
        try "alpha-book\n".write(to: dir.appendingPathComponent("self"), atomically: true, encoding: .utf8)
        try "desk-hub hub mac\r\nalpha-book client mac\r\n".write(to: dir.appendingPathComponent("hosts.conf"), atomically: true, encoding: .utf8)
        XCTAssertEqual(AgentHosts.state(in: dir), .broken, "a wrapper reads the carriage return into the field")
        try "desk-hub hub mac\nalpha-book hub mac\n".write(to: dir.appendingPathComponent("hosts.conf"), atomically: true, encoding: .utf8)
        XCTAssertEqual(AgentHosts.state(in: dir), .broken, "two hubs")
    }

    func testOnlyControlWithOrWithoutShiftIsCtrlV() {
        for flags: NSEvent.ModifierFlags in [[.control], [.control, .shift]] {
            XCTAssertTrue(AgentTerminalView.isCtrlV(flags: flags, characters: "v"), "\(flags)")
            XCTAssertTrue(AgentTerminalView.isCtrlV(flags: flags, characters: "V"))
        }
        // With Option the terminal sends ESC then v (option as Meta is its default), never 0x16.
        let view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        XCTAssertTrue(view.optionAsMetaKey, "SwiftTerm 1.11's default, which this app leaves alone")
        XCTAssertFalse(AgentTerminalView.isCtrlV(flags: [.control, .option], characters: "v"))
        XCTAssertFalse(AgentTerminalView.isCtrlV(flags: [.command], characters: "v"))
        XCTAssertFalse(AgentTerminalView.isCtrlV(flags: [.control, .command], characters: "v"))
        XCTAssertFalse(AgentTerminalView.isCtrlV(flags: [.control], characters: "c"))
        XCTAssertFalse(AgentTerminalView.isCtrlV(flags: [], characters: "v"))
    }

    func testAHostsDirectoryOverrideInTheAppMakesTheRegistryBroken() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("am-reg2-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        try "desk-hub hub mac\nalpha-book client mac\n".write(to: dir.appendingPathComponent("hosts.conf"), atomically: true, encoding: .utf8)
        try "alpha-book\n".write(to: dir.appendingPathComponent("self"), atomically: true, encoding: .utf8)
        XCTAssertEqual(AgentHosts.state(in: dir, environment: ["AGENT_HOSTS_DIR": "/elsewhere"]), .broken)
        if case .valid = AgentHosts.state(in: dir, environment: [:]) {} else { XCTFail("valid without the override") }
        XCTAssertEqual(AgentHosts.state(in: dir, environment: ["AGENT_HOSTS_DIR": ""]).isBroken, false)
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("am-none-" + UUID().uuidString)
        XCTAssertEqual(AgentHosts.state(in: empty, environment: ["AGENT_HOSTS_DIR": "/elsewhere"]), .none, "no registry files: legacy whatever the environment says")
    }

    func testLaunchesSayWhereTheyWereConfiguredToGo() throws {
        let lane = AgentLane(id: "a", title: "A", directory: URL(fileURLWithPath: "/work/a"), backendID: "x")
        XCTAssertEqual(CommandLaneBackend.shell.launch(for: lane, shell: "/bin/zsh").route, .local(.shell))
        XCTAssertEqual(CommandLaneBackend(id: "x", displayName: "X", command: "codex").launch(for: lane, shell: "/bin/zsh").route, .local(.plainProgram))
        for (command, wrapper) in [("claude-remote", HostWrapper.claude), ("/home/me/bin/codex-remote", .codex)] {
            let backend = CommandLaneBackend.tmuxLane(id: "x", displayName: "X", command: command, statusAgent: "claude")
            XCTAssertEqual(backend.launch(for: lane, shell: "/bin/zsh").route, .hostWrapper(wrapper), command)
        }
        let other = CommandLaneBackend.tmuxLane(id: "x", displayName: "X", command: "some-wrapper", statusAgent: "claude")
        XCTAssertEqual(other.launch(for: lane, shell: "/bin/zsh").route, .uncertain)
        let remote = CommandLaneBackend.tmuxLane(id: "x", displayName: "X", command: "w", statusAgent: nil,
                                                 tmuxSessions: TmuxLaneSessions(prefixes: ["a-"], host: "desk-hub"))
        XCTAssertEqual(remote.launch(for: lane, shell: "/bin/zsh").route, .uncertain, "a wrapper run there picks its own host")
        var named = lane; named.sessionName = "a-one"
        XCTAssertEqual(remote.launch(for: named, shell: "/bin/zsh").route, .ssh(alias: "desk-hub"), "an attach by name there")
        let bad = CommandLaneBackend.tmuxLane(id: "x", displayName: "X", command: "w", statusAgent: nil,
                                              tmuxSessions: TmuxLaneSessions(prefixes: ["a-"], host: "-bad"))
        XCTAssertEqual(bad.launch(for: lane, shell: "/bin/zsh").route, .uncertain)
        let config = HostSessionsConfiguration(hosts: AgentHosts(hosts: [], selfName: "me"))
        XCTAssertEqual(try XCTUnwrap(HostSessions.launch(.claude(id: "abc12345", host: nil), lane: lane, shell: "/bin/zsh", config: config)).route, .local(.exactAttach))
        XCTAssertEqual(try XCTUnwrap(HostSessions.launch(.claude(id: "abc12345", host: "desk-hub"), lane: lane, shell: "/bin/zsh", config: config)).route,
                       .ssh(alias: "desk-hub"))
    }

    func testOnlyAPlainProgramNameIsAProgram() {
        XCTAssertEqual(CommandLaneBackend.plainProgram("/opt/bin/claude --x"), "claude")
        XCTAssertEqual(CommandLaneBackend.plainProgram("codex"), "codex")
        for other in ["agent", "lima", "orb", "docker exec x", "gh codespace ssh"] { XCTAssertNil(CommandLaneBackend.plainProgram(other), other) }
        for hostile in ["", "A=b agent", "$(x) y", "-x agent", "a;b", "a|b", "`x`", "a&b", "\"q\" z", "a>b", "env X=1 claude",
                        "cd d && claude", "claude; ssh x", "bash -c x", "ssh hub", "sudo claude", "exec ssh x", "claude 'a b'", "claude\nssh x", "python3 x"] {
            XCTAssertNil(CommandLaneBackend.plainProgram(hostile), hostile)
        }
    }
}
