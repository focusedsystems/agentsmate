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
    /// The TERM the app gives every terminal it starts: `AgentLaneSession.startProcess` sets TERM to this value before the
    /// launch's own and the lane's own environment are applied. The CI workflow sets the same value for the test run so the
    /// real clients start; if the app's value ever changes, this constant and the workflow change with it.
    private let appTERM = "xterm-256color"

    private func run(_ executable: String, _ arguments: [String]) -> (status: Int32, text: String) {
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
        let version = run(tmux, ["-V"]).text.trimmingCharacters(in: .whitespacesAndNewlines)

        var uts = utsname()
        uname(&uts)
        let machine = withUnsafePointer(to: &uts.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) } }
        let ttyFD = open("/dev/tty", O_RDWR)
        let ttyErrno = errno
        if ttyFD >= 0 { close(ttyFD) }
        let processTERM = environment["TERM"] ?? "<unset>"

        // The pty `script` gives a client, which is where the real clients in the other tests run.
        let pty = run("/usr/bin/script", ["-q", "/dev/null", "/bin/sh", "-c",
            "a=0; b=0; [ -t 0 ] && a=1; [ -t 1 ] && b=1; printf 'PTY isatty0=%s isatty1=%s TERM=%s\\n' \"$a\" \"$b\" \"$TERM\""])
        let ptyLine = pty.text.components(separatedBy: .newlines).first { $0.contains("PTY isatty0=") }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "<no answer>"

        // The TERM tmux itself reports for a client attached through that kind of pty, on a private socket.
        let socket = "agentsmate-facts-\(getpid())-\(UInt32.random(in: 0..<1_000_000))"
        func tmuxRun(_ args: [String]) -> String { run(tmux, ["-f", "/dev/null", "-L", socket] + args).text }
        addTeardownBlock { _ = tmuxRun(["kill-server"]) }
        _ = tmuxRun(["new-session", "-d", "-s", "facts", "-x", "120", "-y", "30", "sleep 120"])
        let client = Process()
        client.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        client.arguments = ["-q", "/dev/null", "/bin/sh", "-c", "exec '\(tmux)' -f /dev/null -L '\(socket)' attach-session -t '=facts'"]
        client.standardInput = FileHandle.nullDevice
        client.standardOutput = FileHandle.nullDevice
        client.standardError = FileHandle.nullDevice
        try client.run()
        addTeardownBlock { if client.isRunning { client.terminate() } }
        var clientTERM = "<no client attached>"
        let end = Date().addingTimeInterval(8)
        while Date() < end {
            let reported = tmuxRun(["list-clients", "-F", "#{client_termname}"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !reported.isEmpty { clientTERM = reported; break }
            usleep(100_000)
        }

        print("FACTS runner: os=\(ProcessInfo.processInfo.operatingSystemVersionString) arch=\(machine) pid=\(getpid())"
              + " TERM=\(processTERM) isatty0=\(isatty(0)) isatty1=\(isatty(1)) isatty2=\(isatty(2)) devtty_opens=\(ttyFD >= 0) devtty_errno=\(ttyFD >= 0 ? 0 : ttyErrno)"
              + " tmux_path=\(tmux) tmux_file=\(resolved) tmux_version=\(version) tmux_sha256=\(hash)"
              + " script_pty=[\(ptyLine)] client_TERM=\(clientTERM)")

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
            XCTAssertEqual(clientTERM, appTERM, "the TERM tmux reports for the attached client")
        }
    }
}
