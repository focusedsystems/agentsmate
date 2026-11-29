import XCTest
@testable import AgentsMate

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

final class TmuxSizingTests: XCTestCase {
    private func sit(shown: Bool = true, front: Bool = true, awake: Bool = true, chose: Bool = true) -> TmuxSizing.Situation {
        .init(laneIsShown: shown, appIsFrontmost: front, awake: awake, personChoseIt: chose)
    }

    func testOnlyTheFrontmostAwakeAppShowingALaneThePersonChoseMaySizeIt() {
        XCTAssertTrue(sit().mayControlSize)
        for s in [sit(shown: false), sit(front: false), sit(awake: false), sit(chose: false)] { XCTAssertFalse(s.mayControlSize) }
    }

    func testClearingWaitsForTheSituationToSettleAndSettingBackIsImmediate() {
        var d = TmuxSizingDebouncer()
        XCTAssertNil(d.note(sit(), now: t0))
        XCTAssertNil(d.note(sit(), now: t0.addingTimeInterval(0.5)))
        XCTAssertEqual(d.note(sit(), now: t0.addingTimeInterval(1.1)), true)
        XCTAssertNil(d.note(sit(), now: t0.addingTimeInterval(2)), "once")
        XCTAssertEqual(d.note(sit(front: false), now: t0.addingTimeInterval(3)), false, "ignore-size again at once")
        XCTAssertNil(d.note(sit(front: false), now: t0.addingTimeInterval(4)))
    }

    func testQuickSwitchingNeverClears() {
        var d = TmuxSizingDebouncer()
        var applied: [Bool] = []
        for i in 0..<20 {
            let when = t0.addingTimeInterval(Double(i) * 0.2)
            if let v = d.note(sit(shown: i % 2 == 0), now: when) { applied.append(v) }
        }
        XCTAssertFalse(applied.contains(true), "the situation never held for a second")
    }

    func testTheClientIsFoundByExactPidAndTtyOrNotAtAll() {
        let out = "100\t/dev/ttys001\n200\t/dev/ttys002\n200\t/dev/ttys003\n300\t../../etc\n"
        XCTAssertEqual(TmuxSizing.tty(ofClientPID: 100, in: out), "/dev/ttys001")
        XCTAssertNil(TmuxSizing.tty(ofClientPID: 200, in: out), "two clients with one pid is no answer")
        XCTAssertNil(TmuxSizing.tty(ofClientPID: 300, in: out), "not a tty")
        XCTAssertNil(TmuxSizing.tty(ofClientPID: 999, in: out))
        XCTAssertNil(TmuxSizing.setCommand(tty: "/etc/passwd", ignoreSize: false))
        XCTAssertEqual(TmuxSizing.setCommand(tty: "/dev/ttys001", ignoreSize: false)?.arguments.suffix(4).map { $0 }, ["-t", "/dev/ttys001", "-f", "!ignore-size"])
    }

    /// Against a real tmux: changing one client's flag leaves the other client and the options alone, and the size changes hands and comes back.
    func testOnlyThatClientsFlagChangesAndTheSizeChangesHandsAndComesBack() throws {
        guard let tmux = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"].first(where: FileManager.default.isExecutableFile) else { throw XCTSkip("no tmux") }
        let socket = "agentsmate-sizing-\(getpid())-\(UInt32.random(in: 0..<1_000_000))"
        func run(_ a: [String]) -> String {
            let p = Process(); p.executableURL = URL(fileURLWithPath: tmux); p.arguments = ["-u", "-f", "/dev/null", "-L", socket] + a
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe; try? p.run()
            let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit(); return String(decoding: d, as: UTF8.self)
        }
        addTeardownBlock { _ = run(["kill-server"]) }
        _ = run(["new-session", "-d", "-s", "work", "-x", "120", "-y", "30", "sleep 300"])
        func client(_ extra: [String], rows: Int, cols: Int) -> Process {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/script")
            p.arguments = ["-q", "/dev/null", "/bin/sh", "-c", "stty rows \(rows) cols \(cols); exec '\(tmux)' -f /dev/null -L '\(socket)' attach-session \(extra.joined(separator: " ")) -t '=work'"]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
            try? p.run(); addTeardownBlock { if p.isRunning { p.terminate() } }; return p
        }
        func clients() -> [(pid: Int32, tty: String, flags: String)] {
            run(["list-clients", "-F", "#{client_pid}\t#{client_tty}\t#{client_flags}"]).split(separator: "\n").compactMap {
                let f = $0.split(separator: "\t"); guard f.count == 3, let pid = Int32(f[0]) else { return nil }; return (pid, String(f[1]), String(f[2]))
            }
        }
        func window() -> String { run(["list-windows", "-t", "=work", "-F", "#{window_width}x#{window_height}"]).trimmingCharacters(in: .whitespacesAndNewlines) }
        func waitFor(_ ok: () -> Bool) -> Bool { let end = Date().addingTimeInterval(8); while Date() < end { if ok() { return true }; usleep(100_000) }; return ok() }
        _ = client([], rows: 40, cols: 160)                          // the other Mac's view
        XCTAssertTrue(waitFor { clients().count == 1 })
        _ = client(["-f", "ignore-size"], rows: 25, cols: 90)         // the automatic attach
        XCTAssertTrue(waitFor { clients().count == 2 })
        let sizeBefore = window()
        let optionsBefore = run(["show-options", "-g"]) + run(["show-options", "-s"])
        let mine = try XCTUnwrap(clients().first { $0.flags.contains("ignore-size") })
        let other = try XCTUnwrap(clients().first { !$0.flags.contains("ignore-size") })
        let found = TmuxSizing.tty(ofClientPID: mine.pid, in: run(["list-clients", "-F", "#{client_pid}\t#{client_tty}"]))
        XCTAssertEqual(found, mine.tty)
        let clear = try XCTUnwrap(TmuxSizing.setCommand(tty: mine.tty, ignoreSize: false, tmux: tmux, socket: socket))
        _ = run(Array(clear.arguments.dropFirst(4)))                  // drop the -f /dev/null -L socket the helper adds; run() adds its own
        XCTAssertTrue(waitFor { clients().first { $0.pid == mine.pid }?.flags.contains("ignore-size") == false })
        XCTAssertEqual(clients().first { $0.pid == other.pid }?.flags, other.flags, "the other client's flags are untouched")
        XCTAssertEqual(run(["show-options", "-g"]) + run(["show-options", "-s"]), optionsBefore, "no option changed")
        let set = try XCTUnwrap(TmuxSizing.setCommand(tty: mine.tty, ignoreSize: true, tmux: tmux, socket: socket))
        _ = run(Array(set.arguments.dropFirst(4)))
        XCTAssertTrue(waitFor { clients().first { $0.pid == mine.pid }?.flags.contains("ignore-size") == true })
        XCTAssertEqual(window(), sizeBefore, "back to the other Mac's size")
    }
}
