import XCTest
@testable import AgentsMate

final class RunLocationTests: XCTestCase {
    private let hosts = HostIdentity(thisMac: ["Alpha-Laptop", "alpha-laptop.local"], registry: ["desk-hub", "alpha-laptop", "side-pc"])

    private func entry(_ pid: pid_t, parent: pid_t, group: pid_t, _ argv: [String], exe: String? = nil) -> ProcessEntry {
        ProcessEntry(pid: pid, parent: parent, group: group, executable: exe ?? argv[0], arguments: argv)
    }

    private func resolve(_ processes: [ProcessEntry], foreground: pid_t? = 20, hint: LaunchLocation = .inspect) -> RunLocation {
        RunLocationResolver.resolve(hint: hint, shell: 10, foreground: foreground, processes: processes, hosts: hosts)
    }

    // MARK: Resolver

    func testAWrapperThatSshesToAnotherMacIsThatMac() {
        let tree = [entry(10, parent: 1, group: 10, ["/bin/zsh", "-l"]),
                    entry(20, parent: 10, group: 20, ["/bin/bash", "/tmp/lane-wrapper", "/work/a"]),
                    entry(21, parent: 20, group: 20, ["ssh", "desk-hub", "-t", "B=/tmp/bg; exec lane '=name'"], exe: "/usr/bin/ssh")]
        XCTAssertEqual(resolve(tree), .otherMac("desk-hub"))
    }

    func testTheSecondWrapperKindIsTheSame() {
        let tree = [entry(10, parent: 1, group: 10, ["/bin/zsh"]),
                    entry(20, parent: 10, group: 20, ["/bin/bash", "/tmp/other-wrapper"]),
                    entry(21, parent: 20, group: 20, ["/usr/bin/ssh", "-t", "-o", "ConnectTimeout=5", "--", "desk-hub", "/bin/zsh", "-lc", "exec agent attach abc"], exe: "/usr/bin/ssh")]
        XCTAssertEqual(resolve(tree), .otherMac("desk-hub"))
    }

    func testAProgramWithNoSshIsThisMac() {
        let tree = [entry(10, parent: 1, group: 10, ["/bin/zsh"]),
                    entry(20, parent: 10, group: 20, ["/opt/bin/agent"])]
        XCTAssertEqual(resolve(tree), .thisMac)
    }

    func testASshToThisMacsOwnNameIsThisMac() {
        let tree = [entry(10, parent: 1, group: 10, ["/bin/zsh"]),
                    entry(20, parent: 10, group: 20, ["ssh", "Alpha-Laptop"], exe: "/usr/bin/ssh")]
        XCTAssertEqual(resolve(tree), .thisMac)
    }

    func testUnknownStaysUnknown() {
        XCTAssertEqual(resolve([], foreground: 20), .unknown)
        XCTAssertEqual(resolve([entry(10, parent: 1, group: 10, ["/bin/zsh"])], foreground: nil), .unknown)
        XCTAssertEqual(resolve([entry(10, parent: 1, group: 10, ["/bin/zsh"])], foreground: 99), .unknown)
        let stranger = [entry(10, parent: 1, group: 10, ["/bin/zsh"]),
                        entry(20, parent: 10, group: 20, ["ssh", "not-in-registry"], exe: "/usr/bin/ssh")]
        XCTAssertEqual(resolve(stranger), .unknown)
    }

    func testNestedMultipleAndHelperSshAreUnknown() {
        let nested = [entry(10, parent: 1, group: 10, ["/bin/zsh"]),
                      entry(20, parent: 10, group: 20, ["ssh", "desk-hub"], exe: "/usr/bin/ssh"),
                      entry(21, parent: 20, group: 20, ["ssh", "side-pc"], exe: "/usr/bin/ssh")]
        XCTAssertEqual(resolve(nested), .unknown)
        let two = [entry(10, parent: 1, group: 10, ["/bin/zsh"]),
                   entry(20, parent: 10, group: 20, ["ssh", "desk-hub"], exe: "/usr/bin/ssh"),
                   entry(22, parent: 10, group: 20, ["ssh", "side-pc"], exe: "/usr/bin/ssh")]
        XCTAssertEqual(resolve(two), .unknown)
        let proxy = [entry(10, parent: 1, group: 10, ["/bin/zsh"]),
                     entry(20, parent: 10, group: 20, ["ssh", "desk-hub"], exe: "/usr/bin/ssh"),
                     entry(23, parent: 20, group: 20, ["/usr/bin/nc", "x", "22"])]
        XCTAssertEqual(resolve(proxy), .unknown, "a child of the ssh is a proxy helper")
    }

    func testAnSshInTheBackgroundIsNotTheProgram() {
        let tree = [entry(10, parent: 1, group: 10, ["/bin/zsh"]),
                    entry(20, parent: 10, group: 20, ["/opt/bin/agent"]),
                    entry(30, parent: 10, group: 30, ["ssh", "desk-hub", "-N"], exe: "/usr/bin/ssh")]
        XCTAssertEqual(resolve(tree), .thisMac)
    }

    func testOtherTransportsAreUnknown() {
        let tree = [entry(10, parent: 1, group: 10, ["/bin/zsh"]),
                    entry(20, parent: 10, group: 20, ["mosh-client", "desk-hub"])]
        XCTAssertEqual(resolve(tree), .unknown)
    }

    func testANonInteractiveSshAndAHopInTheCommandAreUnknown() {
        let quiet = [entry(10, parent: 1, group: 10, ["/bin/zsh"]),
                     entry(20, parent: 10, group: 20, ["ssh", "desk-hub", "uptime"], exe: "/usr/bin/ssh")]
        XCTAssertEqual(resolve(quiet), .unknown)
        let hop = [entry(10, parent: 1, group: 10, ["/bin/zsh"]),
                   entry(20, parent: 10, group: 20, ["ssh", "-t", "desk-hub", "ssh side-pc"], exe: "/usr/bin/ssh")]
        XCTAssertEqual(resolve(hop), .unknown)
    }

    func testAProcessOutsideTheTerminalIsIgnored() {
        let tree = [entry(10, parent: 1, group: 10, ["/bin/zsh"]),
                    entry(20, parent: 10, group: 20, ["/opt/bin/agent"]),
                    entry(70, parent: 1, group: 20, ["ssh", "desk-hub", "-t"], exe: "/usr/bin/ssh")]
        XCTAssertEqual(resolve(tree), .thisMac, "a process that is not under the terminal's shell does not count")
    }

    // MARK: Launch hints

    func testALaunchSshNamesItsDestination() {
        let live = [entry(10, parent: 1, group: 10, ["ssh", "-t", "--", "desk-hub", "x"], exe: "/usr/bin/ssh")]
        XCTAssertEqual(resolve(live, foreground: 10, hint: .otherMac("desk-hub")), .otherMac("desk-hub"))
        XCTAssertEqual(resolve(live, foreground: 10, hint: .otherMac("me@desk-hub")), .otherMac("me@desk-hub"))
    }

    func testALaunchSshThatHasEndedIsNotTrusted() {
        let back = [entry(10, parent: 1, group: 10, ["/bin/zsh", "-l"])]
        XCTAssertEqual(resolve(back, foreground: 10, hint: .otherMac("desk-hub")), .unknown)
    }

    func testALaunchSshToThisMacIsThisMac() {
        XCTAssertEqual(resolve([], foreground: 10, hint: .otherMac("alpha-laptop.local")), .thisMac)
        XCTAssertEqual(resolve([], foreground: 10, hint: .otherMac("me@Alpha-Laptop")), .thisMac)
    }

    // MARK: ssh arguments

    func testParsesTheShapesTheAppsUse() throws {
        let a = try XCTUnwrap(SSHInvocation.parse(["ssh", "-t", "-o", "ConnectTimeout=5", "--", "desk-hub", "/bin/zsh", "-lc", "x"]))
        XCTAssertEqual(a.destination, "desk-hub")
        XCTAssertTrue(a.interactive)
        let b = try XCTUnwrap(SSHInvocation.parse(["ssh", "desk-hub", "-tt", "cmd"]))
        XCTAssertEqual(b.destination, "desk-hub")
        XCTAssertEqual(b.remoteCommand, ["cmd"])
        let c = try XCTUnwrap(SSHInvocation.parse(["ssh", "-oBatchMode=yes", "-l", "me", "desk-hub"]))
        XCTAssertTrue(c.interactive)
        XCTAssertFalse(try XCTUnwrap(SSHInvocation.parse(["ssh", "-T", "desk-hub"])).interactive)
        XCTAssertFalse(try XCTUnwrap(SSHInvocation.parse(["ssh", "desk-hub", "ls"])).interactive)
    }

    func testRejectsAnythingAmbiguous() {
        let hostile: [[String]] = [
            ["ssh"], ["ssh", "-t"], ["ssh", "me@desk-hub"], ["ssh", "-J", "x", "desk-hub"], ["ssh", "-W", "a:1", "desk-hub"],
            ["ssh", "-F", "/tmp/conf", "desk-hub"], ["ssh", "-p", "2222", "desk-hub"], ["ssh", "-L", "1:a:2", "desk-hub"],
            ["ssh", "-o", "ProxyCommand=evil", "desk-hub"], ["ssh", "-oProxyJump=x", "desk-hub"], ["ssh", "-o", "HostName=other", "desk-hub"],
            ["ssh", "-o"], ["ssh", "-o", "NoEquals", "desk-hub"], ["ssh", "-Z", "desk-hub"], ["ssh", "--", "-oProxyCommand=x"],
            ["ssh", "--", "desk hub"], ["ssh", "desk-hub;rm"], ["ssh", "$(x)"], ["ssh", "\n"], ["ssh", "-i"],
        ]
        for argv in hostile { XCTAssertNil(SSHInvocation.parse(argv), "\(argv)") }
    }

    func testAnOptionAfterTheCommandStartsIsPartOfTheCommand() throws {
        let parsed = try XCTUnwrap(SSHInvocation.parse(["ssh", "desk-hub", "echo", "-J", "x"]))
        XCTAssertEqual(parsed.remoteCommand, ["echo", "-J", "x"])
    }

    func testRegistryMatchIsExactAndUsesTheEntrysName() {
        XCTAssertEqual(hosts.place(alias: "desk-hub"), .otherMac("desk-hub"))
        XCTAssertNil(hosts.place(alias: "Desk-Hub"))
        XCTAssertNil(hosts.place(alias: "desk"))
        XCTAssertNil(HostIdentity(thisMac: [], registry: []).place(alias: "desk-hub"))
    }

    // MARK: Native table

    func testArgumentsParseFromAProcessBuffer() {
        var buffer: [UInt8] = [2, 0, 0, 0]
        buffer += Array("/usr/bin/ssh".utf8) + [0, 0, 0]
        buffer += Array("ssh".utf8) + [0] + Array("desk-hub".utf8) + [0] + Array("HOME=/x".utf8) + [0]
        let parsed = ProcessTable.parseProcessArguments(buffer)
        XCTAssertEqual(parsed?.0, "/usr/bin/ssh")
        XCTAssertEqual(parsed?.1, ["ssh", "desk-hub"])
    }

    func testTheLiveTableSeesThisProcess() {
        let mine = ProcessTable.shared.tree(of: getpid())
        XCTAssertTrue(mine.contains { $0.pid == getpid() })
    }
}
