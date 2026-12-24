import AppKit
import XCTest
@testable import AgentsMate

/// Two terminals showing one session, as two Macs would: each has its own
/// ``SizeOwnership`` whose idea of recent input the test sets. tmux runs on a
/// socket of its own; the attach and ssh are stubs in a temporary directory,
/// with HOME pointed there too. No window is ever shown.
@MainActor
final class SizeOwnershipTests: XCTestCase {
    private var socket = ""
    private var tmux = ""
    private var dir: URL!

    final class Clock {
        var idle: TimeInterval = 0
        var now: TimeInterval = 1000
    }

    override func setUp() async throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("size-owner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        socket = "agentsmate-owner-\(getpid())-\(UInt32.random(in: 0..<1_000_000))"
        tmux = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"].first(where: FileManager.default.isExecutableFile) ?? ""
    }

    override func tearDown() async throws {
        if !tmux.isEmpty { run(["kill-server"]) }
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: tmux

    func testOnlyTheMacInUseResizesATmuxSessionAndAHandOverHappensOnce() throws {
        guard !tmux.isEmpty else {
            if ProcessInfo.processInfo.environment["AGENTSMATE_REQUIRE_TMUX"] == "1" { throw TmuxRequiredButMissing() }
            throw XCTSkip("tmux is not installed")
        }
        let log = dir.appendingPathComponent("resized.log")
        run(["new-session", "-d", "-x", "80", "-y", "24", "-s", "work", "while :; do sleep 1; done"])
        run(["set-option", "-g", "window-size", "latest"])
        run(["set-hook", "-g", "window-resized", "run-shell \"echo '#{window_width}x#{window_height}' >> '\(log.path)'\""])

        let (here, hereClock) = viewer(width: 1100, height: 640)
        let (there, thereClock) = viewer(width: 560, height: 300)
        thereClock.idle = 600
        let attach = ["-u", "-f", "/dev/null", "-L", socket, "attach-session", "-t", "=work"]
        here.view.startProcess(executable: tmux, args: attach, environment: environment())
        XCTAssertTrue(wait { self.windowSize() == self.grid(here.view, statusLine: true) }, "attached at this terminal's size")
        there.view.startProcess(executable: tmux, args: attach, environment: environment())
        settle(1)
        // Attaching sends the terminal's size once; that is the session's business, and this one is in use.
        here.ownership.noteInput()
        XCTAssertTrue(wait { self.windowSize() == self.grid(here.view, statusLine: true) })
        settle(0.5)
        try? FileManager.default.removeItem(at: log)

        // A minute of layout passes on the Mac nobody is using sends nothing.
        let thereSent = there.view.sizesSent
        for pass in 0..<60 { there.view.setFrameSize(NSSize(width: pass.isMultiple(of: 2) ? 500 : 620, height: 280)); settle(0.02) }
        there.view.setFrameSize(NSSize(width: 560, height: 300))
        settle(1)
        XCTAssertEqual(there.view.sizesSent, thereSent, "the idle Mac sent nothing")
        XCTAssertEqual(lines(log), [], "the session was not resized")
        XCTAssertEqual(windowSize(), grid(here.view, statusLine: true))

        // The person moves to the other Mac: it takes the size once.
        hereClock.idle = 600
        thereClock.idle = 0
        there.ownership.noteInput()
        XCTAssertTrue(wait { self.windowSize() == self.grid(there.view, statusLine: true) }, "tmux has \(windowSize())")
        settle(1)
        XCTAssertEqual(lines(log).count, 1, "one resize, to the Mac now in use: \(lines(log))")
        print("SIZE-OWNER tmux handover resizes=\(lines(log))")

        // Further input there sends nothing; layout passes on the first Mac, now idle, send nothing either.
        try? FileManager.default.removeItem(at: log)
        there.ownership.noteInput()
        for pass in 0..<60 { here.view.setFrameSize(NSSize(width: pass.isMultiple(of: 2) ? 1000 : 1200, height: 600)); settle(0.02) }
        settle(1)
        XCTAssertEqual(lines(log), [], "nothing changed, so nothing was resized")
        here.view.terminate(); there.view.terminate()
    }

    // MARK: claude attach

    /// The attach client sends its size to the session on each SIGWINCH; the stub writes down what it would send.
    func testAClaudeAttachOnAnIdleMacSendsNothingAndTakesTheSizeOnceWhenUsed() throws {
        let (here, _) = viewer(width: 1100, height: 640)
        let (there, thereClock) = viewer(width: 560, height: 300)
        thereClock.idle = 600
        let hereLog = dir.appendingPathComponent("here.log"), thereLog = dir.appendingPathComponent("there.log")
        here.view.startProcess(executable: "/bin/sh", args: ["-c", try attachStub(), "claude", "attach", "session"],
                               environment: environment(["SIZE_LOG=\(hereLog.path)"]))
        there.view.startProcess(executable: "/bin/sh", args: ["-c", try attachStub(), "claude", "attach", "session"],
                                environment: environment(["SIZE_LOG=\(thereLog.path)"]))
        XCTAssertTrue(wait { self.lines(hereLog).first == "start" && self.lines(thereLog).first == "start" })

        for pass in 0..<60 {
            there.view.setFrameSize(NSSize(width: pass.isMultiple(of: 2) ? 500 : 620, height: 280))
            here.view.setFrameSize(NSSize(width: pass.isMultiple(of: 2) ? 1000 : 1100, height: 640))
            settle(0.02)
        }
        settle(0.5)
        XCTAssertEqual(lines(thereLog), ["start"], "the idle Mac's attach was never told a size")
        XCTAssertGreaterThan(lines(hereLog).count, 1, "the Mac in use resizes")
        XCTAssertLessThan(lines(hereLog).count, 40, "but sizes are coalesced")

        // Back to the idle Mac: one size, its current one.
        thereClock.idle = 0
        // What is sent is counted here, not from the stub: on a busy machine it reads its size late.
        var sent: [Int] = []
        there.view.onSizeSent = { sent.append($0) }
        let terminal = there.view.getTerminal(), cols = terminal.cols
        let taken = "winch \(terminal.rows) \(cols)"
        there.ownership.noteInput()
        XCTAssertTrue(wait { self.lines(thereLog).last == taken }, "\(lines(thereLog))")
        settle(0.5)
        XCTAssertEqual(sent, [cols], "taken once")

        // A key soon after does nothing more; after a quiet spell the same size is taken again, so a session
        // another Mac resized meanwhile comes back.
        there.ownership.noteInput()
        settle(0.5)
        XCTAssertEqual(sent, [cols])
        there.clock.now += SizeOwnership.quietBeforeHandOver + 1
        there.ownership.noteInput()
        // `claude attach` drops a signal that brings no new size, so it gets one column less and then the size.
        XCTAssertTrue(wait { sent.count == 3 && self.lines(thereLog).last == taken }, "\(sent) \(lines(thereLog))")
        XCTAssertEqual(sent, [cols, cols - 1, cols])
        here.view.terminate(); there.view.terminate()
    }

    /// Another terminal attaches and the session is drawn here at its width: the Mac in use takes the size back, once
    /// for each time it is touched, and a Mac nobody has used for long leaves it.
    func testASessionDrawnAtAnotherWidthIsTakenBackOncePerTouch() throws {
        let (here, clock) = viewer(width: 1100, height: 640)
        let log = dir.appendingPathComponent("lost.log")
        here.view.startProcess(executable: "/bin/sh", args: ["-c", try attachStub(), "claude", "attach", "session"],
                               environment: environment(["SIZE_LOG=\(log.path)"]))
        XCTAssertTrue(wait { self.lines(log).first == "start" })
        let cols = here.view.getTerminal().cols
        func redraw(_ width: Int) {
            let rule = String(repeating: "\u{2500}", count: width)
            let text = "\u{1b}[2J\u{1b}[H\(rule)\r\n> \r\n\(rule)\r\n"
            here.view.dataReceived(slice: ArraySlice(Array(text.utf8)))
        }
        redraw(cols)
        XCTAssertFalse(here.view.drawnAtAnotherWidth)
        settle(0.8)
        XCTAssertEqual(lines(log), ["start"], "drawn at this width: nothing to take back")

        clock.idle = SizeOwnership.recentUse + 1
        redraw(cols / 2)
        XCTAssertTrue(here.view.drawnAtAnotherWidth)
        settle(0.8)
        XCTAssertEqual(lines(log), ["start"], "nobody is using this Mac")

        clock.idle = 90
        redraw(cols / 2)
        XCTAssertTrue(wait { here.view.sizesSent == 2 && self.lines(log).last == "winch \(here.view.getTerminal().rows) \(cols)" }, "\(lines(log))")

        redraw(cols)
        settle(1.5)
        XCTAssertEqual(here.view.sizesSent, 2, "the session took it, so it is not asked again")

        // The other Mac takes it again and this one has not been touched since: it stays there.
        clock.now += 5; clock.idle += 5
        redraw(cols / 2)
        settle(0.8)
        XCTAssertEqual(here.view.sizesSent, 2, "\(lines(log))")
        // Touched again, it takes it back.
        clock.now += 5; clock.idle = 1
        redraw(cols + 30)
        XCTAssertTrue(here.view.drawnAtAnotherWidth, "a wider session runs on into the next row")
        XCTAssertTrue(wait { here.view.sizesSent == 4 }, "\(lines(log))")
        here.view.terminate()
    }

    /// A session that missed the change, as on a busy Mac, is asked again with longer between the sizes, and not for ever.
    func testASessionThatMissedItsSizeIsAskedAgainAFewTimes() throws {
        let (here, clock) = viewer(width: 1100, height: 640)
        let log = dir.appendingPathComponent("missed.log")
        here.view.startProcess(executable: "/bin/sh", args: ["-c", try attachStub(), "claude", "attach", "session"],
                               environment: environment(["SIZE_LOG=\(log.path)"]))
        XCTAssertTrue(wait { self.lines(log).first == "start" })
        let cols = here.view.getTerminal().cols
        var sent: [Int] = []
        here.view.onSizeSent = { sent.append($0) }
        clock.idle = 1
        let rule = String(repeating: "\u{2500}", count: cols / 2)
        here.view.dataReceived(slice: ArraySlice(Array("\u{1b}[2J\u{1b}[H\(rule)\r\n".utf8)))
        XCTAssertTrue(wait { sent.count == 4 }, "\(sent)")
        XCTAssertTrue(wait { sent.count == 6 }, "\(sent)")
        settle(1.5)
        XCTAssertEqual(sent, [cols - 1, cols, cols - 1, cols, cols - 1, cols])
        here.view.terminate()
    }

    /// No size goes out on a timer: an attached terminal left alone for a while sends nothing.
    func testNothingIsSentWhileNothingChanges() throws {
        let (here, _) = viewer(width: 900, height: 500)
        let log = dir.appendingPathComponent("quiet.log")
        here.view.startProcess(executable: "/bin/sh", args: ["-c", try attachStub(), "claude", "attach", "session"],
                               environment: environment(["SIZE_LOG=\(log.path)"]))
        XCTAssertTrue(wait { self.lines(log).first == "start" })
        for _ in 0..<20 { here.view.setFrameSize(NSSize(width: 900, height: 500)); here.window.contentView?.layoutSubtreeIfNeeded(); settle(0.1) }
        XCTAssertEqual(lines(log), ["start"])
        here.view.terminate()
    }

    // MARK: Over ssh

    /// The client Mac's attach goes through ssh, which passes on its own terminal's size changes. The rule is
    /// applied to that terminal, so the remote attach sees what a local one would.
    func testARemoteViewerFollowsTheSameRule() throws {
        let (there, thereClock) = viewer(width: 560, height: 300)
        thereClock.idle = 600
        let log = dir.appendingPathComponent("remote.log")
        let ssh = dir.appendingPathComponent("ssh")
        try "#!/bin/sh\nwhile [ \"$1\" != \"--\" ]; do shift; done; shift; shift; exec /bin/sh -c \"$*\"\n"
            .write(to: ssh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ssh.path)
        let stub = dir.appendingPathComponent("attach.sh")
        try attachStub().write(to: stub, atomically: true, encoding: .utf8)
        there.view.startProcess(executable: ssh.path, args: ["-o", "BatchMode=yes", "--", "hub", "SIZE_LOG='\(log.path)' /bin/sh '\(stub.path)'"],
                                environment: environment())
        XCTAssertTrue(wait { self.lines(log).first == "start" })
        for pass in 0..<60 { there.view.setFrameSize(NSSize(width: pass.isMultiple(of: 2) ? 500 : 620, height: 280)); settle(0.02) }
        settle(0.5)
        XCTAssertEqual(lines(log), ["start"], "the idle Mac sent nothing over ssh")
        thereClock.idle = 0
        there.ownership.noteInput()
        XCTAssertTrue(wait { self.lines(log).count == 2 })
        settle(0.5)
        XCTAssertEqual(lines(log).count, 2)
        there.view.terminate()
    }

    // MARK: Helpers

    struct Viewer {
        let view: AgentProcessTerminalView
        let window: NSWindow
        let ownership: SizeOwnership
        let clock: Clock
    }

    private var keep: [NSWindow] = []

    private func viewer(width: CGFloat, height: CGFloat) -> (Viewer, Clock) {
        let clock = Clock()
        let ownership = SizeOwnership()
        ownership.secondsSinceInput = { clock.idle }
        ownership.now = { clock.now }
        let view = AgentProcessTerminalView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        view.sizeOwnership = ownership
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: window.contentRect(forFrameRect: window.frame))
        window.contentView?.addSubview(view)
        keep.append(window)
        settle(0.2)
        return (Viewer(view: view, window: window, ownership: ownership, clock: clock), clock)
    }

    /// What a `claude attach` client does with sizes, written down: one line at start, one per SIGWINCH with
    /// the size its terminal then has.
    private func attachStub() throws -> String {
        "trap 'echo \"winch $(stty size)\" >> \"$SIZE_LOG\"' WINCH; echo start >> \"$SIZE_LOG\"; while :; do sleep 0.05; done"
    }

    private func environment(_ extra: [String] = []) -> [String] {
        ["TERM=xterm-256color", "HOME=\(dir.path)", "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=en_US.UTF-8"] + extra
    }

    private func lines(_ url: URL) -> [String] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func grid(_ view: AgentProcessTerminalView, statusLine: Bool) -> String {
        "\(view.getTerminal().cols)x\(view.getTerminal().rows - (statusLine ? 1 : 0))"
    }

    private func windowSize() -> String {
        run(["display-message", "-p", "-t", "=work:", "#{window_width}x#{window_height}"]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    private func run(_ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tmux)
        p.arguments = ["-u", "-f", "/dev/null", "-L", socket] + args
        p.environment = ["TERM": "xterm-256color", "HOME": dir.path, "PATH": "/usr/bin:/bin"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try? p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func wait(_ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(5)
        while Date() < end { if condition() { return true }; settle(0.05) }
        return condition()
    }

    private func settle(_ seconds: Double) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
