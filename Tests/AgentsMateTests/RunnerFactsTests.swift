import CryptoKit
import Darwin
import XCTest
@testable import AgentsMate

/// Records, from inside the process that runs the real tmux tests, what that process and its tmux are, and checks the
/// parts the other tests depend on. It runs in the same `swift test` as the attach tests, so the tmux it describes is the
/// binary the app and those tests use (`TmuxBinary.local`), not one an earlier setup step looked at.
///
/// The `FACTS` line it prints is for the log. Nothing in it names a machine.
final class RunnerFactsTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        print(ProcessIdentity.line("RunnerFactsTests"))
    }

    /// The value `AgentLaneSession.startProcess` sets TERM to. The tests use this same value and the CI workflow sets it for the
    /// test run so the real clients start. This does not test the app's final launch environment: a launch's own or a lane's own
    /// environment is applied after that value and can replace it. If the app's value changes, this constant and the workflow
    /// change with it.
    private let appTERM = "xterm-256color"

    private var socket = ""
    private var tmuxPath = ""
    private var client: Process?

    override func tearDown() {
        if let client, client.isRunning { client.terminate() }
        if !socket.isEmpty, !tmuxPath.isEmpty { _ = Self.run(tmuxPath, ["-f", "/dev/null", "-L", socket, "kill-server"]) }
        super.tearDown()
    }

    private static func run(_ executable: String, _ arguments: [String]) -> (status: Int32, text: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    func testTheRunnerFactsAreRecordedAndMatchWhatTheTestsAndTheAppUse() throws {
        let environment = ProcessInfo.processInfo.environment
        let required = environment["AGENTSMATE_REQUIRE_TMUX"] == "1"
        let tmux = TmuxBinary.local
        guard FileManager.default.isExecutableFile(atPath: tmux) else {
            if required { throw TmuxRequiredButMissing() }
            throw XCTSkip("no tmux")
        }
        let resolved = URL(fileURLWithPath: tmux).resolvingSymlinksInPath().path
        let hash = SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: resolved))).map { String(format: "%02x", $0) }.joined()
        let version = Self.run(tmux, ["-V"]).text.trimmingCharacters(in: .whitespacesAndNewlines)

        var uts = utsname()
        uname(&uts)
        let machine = withUnsafePointer(to: &uts.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) } }
        let ttyFD = open("/dev/tty", O_RDWR)
        let ttyErrno = errno
        if ttyFD >= 0 { close(ttyFD) }
        let processTERM = environment["TERM"] ?? "<unset>"

        // The pty `script` gives a client, which is where the real clients in the other tests run.
        let pty = Self.run("/usr/bin/script", ["-q", "/dev/null", "/bin/sh", "-c",
            "a=0; b=0; [ -t 0 ] && a=1; [ -t 1 ] && b=1; printf 'PTY isatty0=%s isatty1=%s TERM=%s\\n' \"$a\" \"$b\" \"$TERM\""])
        let ptyLine = pty.text.components(separatedBy: .newlines).first { $0.contains("PTY isatty0=") }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "<no answer>"

        // The TERM tmux itself reports for a client attached through that kind of pty, on a private socket.
        tmuxPath = tmux
        socket = "agentsmate-facts-\(getpid())-\(UInt32.random(in: 0..<1_000_000))"
        let socket = self.socket
        func tmuxRun(_ args: [String]) -> String { Self.run(tmux, ["-f", "/dev/null", "-L", socket] + args).text }
        _ = tmuxRun(["new-session", "-d", "-s", "facts", "-x", "120", "-y", "30", "sleep 120"])
        let attached = Process()
        attached.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        attached.arguments = ["-q", "/dev/null", "/bin/sh", "-c", "exec '\(tmux)' -f /dev/null -L '\(socket)' attach-session -t '=facts'"]
        attached.standardInput = FileHandle.nullDevice
        attached.standardOutput = FileHandle.nullDevice
        attached.standardError = FileHandle.nullDevice
        try attached.run()
        client = attached
        var clientTERM = "<no client attached>"
        let end = Date().addingTimeInterval(8)
        while Date() < end {
            let reported = tmuxRun(["list-clients", "-F", "#{client_termname}"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !reported.isEmpty { clientTERM = reported; break }
            usleep(100_000)
        }

        // The tmux server and the client's own program, as the kernel reports them, against the pinned file.
        let serverPID = Int32(tmuxRun(["display-message", "-p", "-t", "=facts:", "#{pid}"]).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let serverVersion = tmuxRun(["display-message", "-p", "-t", "=facts:", "#{version}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let clientPID = Int32(tmuxRun(["list-clients", "-F", "#{client_pid}"]).trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines).first ?? "") ?? 0
        func fileHash(ofProcess pid: Int32) -> (path: String, sha256: String) {
            var buffer = [CChar](repeating: 0, count: 4096)
            guard pid > 0, proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return ("<unknown>", "<unknown>") }
            let path = URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath().path
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return (path, "<unreadable>") }
            return (path, SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        }
        let server = fileHash(ofProcess: serverPID)
        let clientProgram = fileHash(ofProcess: clientPID)

        print(ProcessIdentity.line("RunnerFactsTests"))
        print("FACTS runner: os=\(ProcessInfo.processInfo.operatingSystemVersionString) arch=\(machine) pid=\(getpid())"
              + " TERM=\(processTERM) isatty0=\(isatty(0)) isatty1=\(isatty(1)) isatty2=\(isatty(2)) devtty_opens=\(ttyFD >= 0) devtty_errno=\(ttyFD >= 0 ? 0 : ttyErrno)"
              + " tmux_path=\(tmux) tmux_file=\(resolved) tmux_version=\(version) tmux_sha256=\(hash)"
              + " script_pty=[\(ptyLine)] client_TERM=\(clientTERM)"
              + " server_version=\(serverVersion) server_file=\(server.path) server_sha256=\(server.sha256)"
              + " client_file=\(clientProgram.path) client_sha256=\(clientProgram.sha256)")

        XCTAssertTrue(version.hasPrefix("tmux "), "tmux -V answered: \(version)")
        XCTAssertTrue(ptyLine.contains("isatty0=1"), "the pty from script gives its child a terminal: \(ptyLine)")
        if required {
            if let expected = environment["TMUX_VERSION"], !expected.isEmpty {
                XCTAssertEqual(version, "tmux \(expected)", "the installed tmux is not the pinned version")
            } else { XCTFail("TMUX_VERSION is not set, so the version cannot be checked") }
            if let expected = environment["TMUX_SHA256"], !expected.isEmpty {
                XCTAssertEqual(hash, expected, "the tmux file the tests and the app use is not the pinned one")
            } else { XCTFail("TMUX_SHA256 is not set, so the file cannot be checked") }
            XCTAssertEqual(processTERM, appTERM, "the test process must carry the TERM the app gives its terminals")
            XCTAssertTrue(ptyLine.hasSuffix("TERM=\(appTERM)"), "inside the client's pty: \(ptyLine)")
            XCTAssertEqual(clientTERM, appTERM, "the TERM tmux reports for the attached client (one client; not every client's environment)")
            XCTAssertEqual(serverVersion, String(version.dropFirst("tmux ".count)), "the private server reports the version of the binary the app uses")
            XCTAssertEqual(server.path, resolved, "the private server runs the file the app and the tests use")
            XCTAssertEqual(server.sha256, hash, "the private server's file has the hash of the one the app and the tests use")
            XCTAssertEqual(clientProgram.path, resolved, "the attached client runs the same file")
            XCTAssertEqual(clientProgram.sha256, hash)
        }
    }
}

/// The process the tests run in, for the log: its id and when it started. The checker requires the lines printed by the
/// facts test and by the real tmux tests to be identical, so the facts are known to come from the process that ran them.
enum ProcessIdentity {
    static func line(_ label: String) -> String {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        let started = sysctl(&mib, 4, &info, &size, nil, 0) == 0 ? Int(info.kp_proc.p_starttime.tv_sec) : -1
        return "PROCESS-ID label=\(label) pid=\(getpid()) start=\(started)"
    }
}
