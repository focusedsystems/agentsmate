import XCTest
@testable import AgentsMate

/// Every launch the package builds, with both outcomes of every fallback.
final class PasteRouteTableTests: XCTestCase {
    private let lane = AgentLane(id: "a", title: "A", directory: URL(fileURLWithPath: "/work/a"), backendID: "x")
    private var named: AgentLane { var l = lane; l.sessionName = "a-one"; return l }

    func testANewLaunchIsUncertainUntilSomeoneProvesOtherwise() {
        XCTAssertEqual(TerminalLaunch(executable: "/bin/zsh", arguments: [], directory: "/").route, .uncertain)
    }

    func testLocalTmuxAttachWithAWrapperFallbackIsUncertain() {
        var tmux = TmuxLaneSessions(prefixes: ["a-"])
        tmux.tmux = "/opt/bin/tmux"
        let wrapper = CommandLaneBackend.tmuxLane(id: "x", displayName: "X", command: "lane-wrapper", statusAgent: "claude", tmuxSessions: tmux)
        XCTAssertEqual(wrapper.launch(for: named, shell: "/bin/zsh").route, .uncertain, "the fallback may go anywhere")
        let hostWrapper = CommandLaneBackend.tmuxLane(id: "x", displayName: "X", command: "claude-remote", statusAgent: "claude", tmuxSessions: tmux)
        XCTAssertEqual(hostWrapper.launch(for: named, shell: "/bin/zsh").route, .uncertain)
        var plain = CommandLaneBackend(id: "x", displayName: "X", command: "codex")
        plain.tmuxSessions = tmux
        plain.keepsRunningWhenDetached = true
        XCTAssertEqual(plain.launch(for: named, shell: "/bin/zsh").route, .local(.plainProgram), "both paths are plain local programs")
        XCTAssertEqual(wrapper.attachLaunch(for: named, sessionName: "a-one", shell: "/bin/zsh")?.route, .local(.exactAttach), "no fallback at all")
    }

    func testResumeFollowsTheSameRules() {
        let plain = CommandLaneBackend(id: "x", displayName: "X", command: "claude")
        XCTAssertEqual(plain.resumeLaunch(for: lane, shell: "/bin/zsh")?.route, .local(.plainProgram))
        let hostile = CommandLaneBackend(id: "x", displayName: "X", command: "claude; ssh far-mac")
        XCTAssertEqual(hostile.launch(for: lane, shell: "/bin/zsh").route, .uncertain)
    }

    func testRemoteLaunchesNameOnlyTheirOwnAlias() {
        var remote = TmuxLaneSessions(prefixes: ["a-"], host: "desk-hub")
        remote.ssh = "/usr/bin/ssh"
        let wrapper = CommandLaneBackend.tmuxLane(id: "x", displayName: "X", command: "w", statusAgent: nil, tmuxSessions: remote)
        XCTAssertEqual(wrapper.launch(for: lane, shell: "/bin/zsh").route, .uncertain, "the wrapper line over ssh: it picks its own host there")
        XCTAssertEqual(wrapper.launch(for: named, shell: "/bin/zsh").route, .ssh(alias: "desk-hub"), "the attach line over ssh")
        var withUser = remote; withUser.host = "me@desk-hub"
        let user = CommandLaneBackend.tmuxLane(id: "x", displayName: "X", command: "w", statusAgent: nil, tmuxSessions: withUser)
        XCTAssertEqual(user.launch(for: named, shell: "/bin/zsh").route, .ssh(alias: "me@desk-hub"), "kept as given; the target then refuses it")
        XCTAssertEqual(PasteTargets.resolve(route: .ssh(alias: "me@desk-hub"), environment: [:], command: "",
                                            state: .valid(AgentHosts(hosts: [.init(name: "desk-hub", role: .hub, platform: "mac"), .init(name: "alpha", role: .client, platform: "mac")], selfName: "alpha")),
                                            generation: 1).target, .uncertain)
    }

    func testClaudeBackgroundLanesAreLocalOnlyWhenTheyRunHere() {
        let backend = ClaudeBackgroundLaneBackend(id: "bg", claude: "/bin/false")
        XCTAssertEqual(backend.launch(for: lane, shell: "/bin/zsh").route, .local(.claudeBackground), "starts a session here")
        var away = lane; away.host = "far-mac"
        XCTAssertEqual(backend.launch(for: away, shell: "/bin/zsh").route, .uncertain, "a lane on another host attaches nothing")
    }

    func testHostSessionAttachesAreExactAndHostsMustBeUsable() throws {
        let config = HostSessionsConfiguration(hosts: AgentHosts(hosts: [], selfName: "me"))
        for target in [HostAttachTarget.claude(id: "abc12345", host: nil), .tmux(name: "s", host: nil)] {
            XCTAssertEqual(try XCTUnwrap(HostSessions.launch(target, lane: lane, shell: "/bin/zsh", config: config)).route, .local(.exactAttach))
        }
        for target in [HostAttachTarget.claude(id: "abc12345", host: "desk-hub"), .tmux(name: "s", host: "desk-hub")] {
            XCTAssertEqual(try XCTUnwrap(HostSessions.launch(target, lane: lane, shell: "/bin/zsh", config: config)).route, .ssh(alias: "desk-hub"))
        }
        XCTAssertNil(HostSessions.launch(.tmux(name: "s", host: "-bad"), lane: lane, shell: "/bin/zsh", config: config))
    }

    func testEveryImageRefusalSendsNoCtrlVOnARegistryMac() {
        for route in [PasteRoute.uncertain, .ssh(alias: "side-pc"), .hostWrapper(.claude)] {
            let state = RegistryState.valid(AgentHosts(hosts: [.init(name: "desk-hub", role: .hub, platform: "mac"), .init(name: "alpha", role: .client, platform: "mac"),
                                                             .init(name: "side-pc", role: .lane, platform: "windows")], selfName: "alpha"))
            let config = PasteTargets.resolve(route: route, environment: ["CLAUDE_REMOTE_HOST": "side-pc"], command: "", state: state, generation: 1)
            XCTAssertNotEqual(config.target, .thisMac, "\(route)")
        }
    }
}

final class ImageFileReadingTests: XCTestCase {
    private func dir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("am-read-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }

    func testTheChosenRegularFileIsReadFromTheOpenFile() throws {
        let d = try dir(); let url = d.appendingPathComponent("a.png")
        try testPNG().write(to: url)
        let id = RemoteImagePaste.FileIdentity.of(url.path)
        XCTAssertEqual(try RemoteImagePaste.readImageFile(url.path, expected: id).get(), try Data(contentsOf: url))
    }

    func testALinkIsNeverFollowed() throws {
        let d = try dir(); let real = d.appendingPathComponent("real.png"), link = d.appendingPathComponent("link.png")
        try testPNG().write(to: real)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        XCTAssertNil(RemoteImagePaste.FileIdentity.of(link.path), "a link is not a regular file")
        XCTAssertEqual(RemoteImagePaste.readImageFile(link.path, expected: nil), .failure(.unreadable))
        let id = RemoteImagePaste.FileIdentity.of(real.path)
        XCTAssertEqual(RemoteImagePaste.readImageFile(link.path, expected: id), .failure(.unreadable), "opened with no-follow")
    }

    func testAFileSwappedOrChangedAfterItWasChosenIsRefused() throws {
        let d = try dir(); let url = d.appendingPathComponent("a.png")
        try testPNG().write(to: url)
        let id = RemoteImagePaste.FileIdentity.of(url.path)
        try FileManager.default.removeItem(at: url)
        try testPNG(width: 9, height: 9).write(to: url)
        XCTAssertEqual(RemoteImagePaste.readImageFile(url.path, expected: id), .failure(.changed), "another file at the same path")
        let id2 = RemoteImagePaste.FileIdentity.of(url.path)
        let handle = try FileHandle(forWritingTo: url); try handle.seekToEnd(); try handle.write(contentsOf: Data([0])); try handle.close()
        XCTAssertEqual(RemoteImagePaste.readImageFile(url.path, expected: id2), .failure(.changed), "the same file, grown")
        XCTAssertEqual(RemoteImagePaste.readImageFile(url.path + ".missing.png", expected: id2), .failure(.unreadable))
    }

    func testOnlyImageFilesOfASensibleSizeAreRead() throws {
        let d = try dir(); let text = d.appendingPathComponent("a.txt")
        try "x".write(to: text, atomically: true, encoding: .utf8)
        XCTAssertEqual(RemoteImagePaste.readImageFile(text.path, expected: RemoteImagePaste.FileIdentity.of(text.path)), .failure(.notAnImage))
        let big = d.appendingPathComponent("big.png")
        XCTAssertTrue(FileManager.default.createFile(atPath: big.path, contents: nil))
        let h = try FileHandle(forWritingTo: big); try h.truncate(atOffset: UInt64(RemoteImagePaste.maximumSourceBytes + 1)); try h.close()
        XCTAssertEqual(RemoteImagePaste.readImageFile(big.path, expected: RemoteImagePaste.FileIdentity.of(big.path)), .failure(.tooLarge))
    }

    func testAMessageForEveryFailure() {
        for failure in [RemoteImagePaste.Failure.tooLarge, .unreadable, .notAnImage, .changed] {
            XCTAssertFalse(RemoteImagePaste.message(for: failure).isEmpty)
        }
    }
}
