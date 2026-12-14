import XCTest
@testable import AgentsMate

/// Claude is a Node program: it makes the pipe it writes to non-blocking, even after it has returned, through a helper it
/// left running, and the setting is shared by every command that writes to the same pipe. The listing's later parts used
/// to fail with "Resource temporarily unavailable" and arrive cut whenever the reader was a moment behind.
final class ListingNonBlockingPipeTests: XCTestCase {
    func testALaterPartArrivesWholeWhenClaudeMakesThePipeNonBlocking() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fake = folder.appendingPathComponent("claude")
        try """
        #!/usr/bin/python3
        import fcntl, os, sys, time
        sys.stdout.write("[]\\n")
        sys.stdout.flush()
        if os.fork() == 0:
            for _ in range(40):
                time.sleep(0.1)
                fcntl.fcntl(1, fcntl.F_SETFL, fcntl.fcntl(1, fcntl.F_GETFL) | os.O_NONBLOCK)
            os._exit(0)
        """.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)

        var config = HostSessionsConfiguration(hosts: AgentHosts(hosts: [.init(name: "hub", role: .hub, platform: "mac")], selfName: "hub"))
        config.claude = fake.path
        config.shell = "/bin/sh"
        config.bindingsCommand = "sleep 1; head -c 600000 /dev/zero | tr '\\0' 'a'; echo"
        let marks = HostSessions.Marks()
        let command = try XCTUnwrap(HostSessions.command(host: nil, config: config, marks: marks))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        Thread.sleep(forTimeInterval: 2.5)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertGreaterThan(data.count, 600_000, "the bindings arrive whole")
        XCTAssertTrue(text.contains(marks.end), "the answer reaches its end mark")
    }

    func testClaudesListIsNeverWrittenStraightToTheAnswersPipe() {
        let config = HostSessionsConfiguration(hosts: AgentHosts(hosts: [.init(name: "hub", role: .hub, platform: "mac")], selfName: "hub"))
        let script = HostSessions.script(config, marks: HostSessions.Marks())
        let line = script.components(separatedBy: "; ").first { $0.contains("agents --json") } ?? ""
        XCTAssertTrue(line.contains("agents --json >\"$t\""), "the list goes to a file first: \(line)")
    }
}
