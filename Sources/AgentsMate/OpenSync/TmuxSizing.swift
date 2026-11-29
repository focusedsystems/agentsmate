import Foundation

/// Following the Mac the person is using, for a tmux lane an automatic attach opened.
///
/// A background attach is an `ignore-size` client, so it does not resize the window another Mac is using. When the
/// person opens or selects that lane in the frontmost app on this Mac, that one client is allowed to size the
/// window (`!ignore-size`), and it is set back to `ignore-size` when the lane is hidden, the app stops being
/// frontmost, or the Mac sleeps or locks. Only that client's flags are changed, found by its exact pid and tty,
/// never the session's, the server's, a `window-size` option or another client's flags; if the client cannot be
/// found the lane stays `ignore-size`. Changes are combined so quick switching does not make the size jump.
public enum TmuxSizing {
    /// What should hold now.
    public struct Situation: Equatable, Sendable {
        public var laneIsShown: Bool
        public var appIsFrontmost: Bool
        public var awake: Bool
        public var personChoseIt: Bool
        public init(laneIsShown: Bool, appIsFrontmost: Bool, awake: Bool, personChoseIt: Bool) {
            self.laneIsShown = laneIsShown; self.appIsFrontmost = appIsFrontmost; self.awake = awake; self.personChoseIt = personChoseIt
        }
        /// Only the person's own open or selection of a lane that is on screen in the frontmost, awake app.
        /// A synced selection, a notification or a redraw never counts.
        public var mayControlSize: Bool { laneIsShown && appIsFrontmost && awake && personChoseIt }
    }

    public static let settleDelay: TimeInterval = 1

    /// `tmux list-clients` for the exact pid of the process this app started, to get its tty. Only for a lane
    /// whose terminal runs tmux on this Mac, where that pid is known.
    public static func findClientCommand(tmux: String = "tmux", socket: String? = nil) -> (executable: String, arguments: [String]) {
        (tmux, ["-f", "/dev/null"] + (socket.map { ["-L", $0] } ?? []) + ["list-clients", "-F", "#{client_pid}\t#{client_tty}"])
    }

    /// The tty of the client with exactly this pid, nil unless there is exactly one.
    public static func tty(ofClientPID pid: Int32, in output: String) -> String? {
        let found = output.split(separator: "\n").compactMap { line -> String? in
            let f = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard f.count == 2, Int32(f[0]) == pid, f[1].hasPrefix("/dev/tty") else { return nil }
            let name = String(f[1])
            return name.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2F } ? name : nil
        }
        return found.count == 1 ? found[0] : nil
    }

    /// Change one client's `ignore-size` flag, addressed by its exact tty.
    public static func setCommand(tty: String, ignoreSize: Bool, tmux: String = "tmux", socket: String? = nil) -> (executable: String, arguments: [String])? {
        guard tty.hasPrefix("/dev/tty"), tty.utf8.count < 40 else { return nil }
        return (tmux, ["-f", "/dev/null"] + (socket.map { ["-L", $0] } ?? []) + ["refresh-client", "-t", tty, "-f", ignoreSize ? "ignore-size" : "!ignore-size"])
    }
}

/// Combines changes: a flag change is applied only once the situation has held for ``TmuxSizing/settleDelay``.
public struct TmuxSizingDebouncer: Sendable {
    public private(set) var wanted: Bool = false          // true: this client may size the window
    public private(set) var applied: Bool = false
    private var since: Date?

    public init() {}

    /// Note the situation. Returns the value to apply now, or nil for nothing to do yet. Going to `ignore-size`
    /// is immediate (it can only reduce disturbance); clearing it waits for the situation to settle.
    public mutating func note(_ situation: TmuxSizing.Situation, now: Date) -> Bool? {
        let want = situation.mayControlSize
        if want != wanted { wanted = want; since = now }
        if !want { if applied { applied = false; return false }; return nil }
        guard !applied, let since, now.timeIntervalSince(since) >= TmuxSizing.settleDelay else { return nil }
        applied = true
        return true
    }
}
