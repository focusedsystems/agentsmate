import Foundation
import AgentsMateStatus

/// Keeping Claude Code's own sessions screen out of a Claude background lane, and reading from Claude's own list whether
/// the lane's exact session has ended.
///
/// Claude Code 2.1.336 has no flag or setting that makes `claude attach` exit instead. When an attached session detaches
/// through its own channel (`/exit`, or the left arrow, which `claude attach --help` documents as returning to agent
/// view), `claude attach` starts `claude agents` as a child process, with `CLAUDE_AGENTS_SELECT` set to the session, and
/// waits for it. That screen lists every session on the Mac. `CLAUDE_CODE_DISABLE_AGENT_VIEW` would stop it, but also
/// disables `claude attach` and `--bg` themselves.
public enum ClaudeAttachGuard {
    /// How an attach is kept from showing the sessions screen.
    public enum Mode: Equatable, Sendable {
        /// Not at all.
        case none
        /// A shell watcher in the line itself, for a line another host's shell runs, where this app cannot watch the process.
        case shell
        /// The app's terminal watches the process through kernel events (see `ClaudeAttachWatcher`), so the line carries
        /// only ``watchMarker`` for the launch to recognise. For a line run by a terminal this app owns, on this Mac.
        case app
    }

    /// Text in a local line that makes its launch ask the terminal to watch the attach. It is a shell no-op.
    public static let watchMarker = ": agentsmate-watches-attach; "

    /// Whether `line` is one the app's terminal must watch.
    static func isWatched(_ line: String) -> Bool { line.contains(watchMarker) }

    /// Shell text that runs before `exec claude attach <id>` on another host, in the same shell, so the shell's process id
    /// becomes `claude attach`'s. A background loop looks every three seconds at the children of that process, and ends any
    /// whose command line has the word `agents` among its first four words, which is the relaunch, and its children.
    /// `claude attach` then ends with it, and the pane's process exits. The loop ends with `claude attach`.
    ///
    /// The look is cheap on a busy Mac: the relaunch keeps the attach's terminal, so one `ps -t` asks the kernel for just
    /// the few processes on that terminal, and `awk` keeps the attach's own children. `pgrep` is not used in the loop, even
    /// as `pgrep -P`: every call makes `sysmond` read the whole process table, and with dozens of guards at once on a Mac
    /// with thousands of processes that kept it busy all day. An attach with no terminal falls back to `ps -ax`.
    ///
    /// The word is written `"ag" "ents"` so the loop's own command line never matches it, and only the first four words
    /// are compared, so a session whose name or path says `agents` is left alone. It never runs `claude`, and starts only
    /// `ps`, `awk` and `sleep` every three seconds. On this Mac the app's own watcher does this with none.
    public static let prefix = "set +m 2>/dev/null; __am=$$; __at=$(ps -o tty= -p $__am 2>/dev/null | tr -d ' '); "
        + "case $__at in *[0-9]*) __at=-t$__at;; *) __at=-ax;; esac; ( while kill -0 $__am 2>/dev/null; do "
        + "ps $__at -o pid=,ppid=,command= 2>/dev/null "
        + "| awk -v p=$__am '$2 == p { for (i = 3; i < 7; i++) if ($i == \"ag\" \"ents\") { print $1; next } }' "
        + "| while read -r __c; do kill -TERM $(pgrep -P $__c 2>/dev/null) $__c 2>/dev/null; done; sleep 3; done ) </dev/null >/dev/null 2>&1 & "

    /// The one place a `claude attach` line is built, so every attach in the package, on this Mac or on another host, runs
    /// under a guard. `claude` and `id` are shell words, already quoted by the caller (`"$id"` is allowed).
    public static func line(claude: String, id: String, mode: Mode) -> String {
        let head: String
        switch mode {
        case .none: head = ""
        case .shell: head = prefix
        case .app: head = watchMarker
        }
        return head + "exec " + claude + " attach " + id
    }

    /// Shell text that goes before an attach nobody asked to start anything: `claude attach` opens a stopped session again,
    /// so the line asks the agent's own list, in the same shell and immediately before, and ends without attaching unless
    /// that list shows this exact id with a worker, working or blocked (what ``ClaudeSessionEnd/judge(_:id:)`` calls
    /// running). It goes before the guard, whose loop ends any child named `agents`. A host with no `perl` to read the list
    /// attaches nothing. What is left is the moment between the answer and the attach.
    public static func runningCheck(claude: String, id: String) -> String {
        claude + " agents --json 2>/dev/null | /usr/bin/perl -MJSON::PP -e " + ShellQuote.quote(checkProgram) + " " + id
            + " || { printf '%s\\n' 'This session is not running, so nothing was started.'; exit \(notRunningStatus); }; "
    }

    /// How that line exits when it attached nothing.
    static let notRunningStatus: Int32 = 75

    static let checkProgram = "local $/; my $l = eval { decode_json(<STDIN>) }; exit 1 unless ref $l eq \"ARRAY\"; "
        + "my @m = grep { ref $_ eq \"HASH\" && ($_->{id} // \"\") eq $ARGV[0] } @$l; "
        + "exit(@m == 1 && ($m[0]{pid} || defined $m[0]{status} || ($m[0]{state} // \"\") eq \"working\") ? 0 : 1);"

    /// A line for another host's shell, guarded there unless the caller says so, which is a backend's `keepsToOwnSession`
    /// set to false.
    public static func line(claude: String, id: String, guarded: Bool = true) -> String {
        line(claude: claude, id: id, mode: guarded ? .shell : .none)
    }
}

/// What Claude's own list says about one background session after its terminal ended.
enum ClaudeSessionEnd {
    enum Verdict: Equatable, Sendable {
        /// The list shows this exact id as over: stopped or failed, or done with no worker process.
        case ended
        /// The list shows this exact id with a worker process or still working or blocked.
        case running
        /// The list could not be read, or does not show this id.
        case unconfirmed
    }

    /// The verdict for `id` in the output of `claude agents --json --all`, which lists completed and stopped sessions too.
    /// Only an entry with exactly this id counts; a missing entry is not proof.
    static func judge(_ data: Data?, id: String) -> Verdict {
        guard let data, let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return .unconfirmed }
        let matches = list.filter { ($0["id"] as? String) == id }
        guard matches.count == 1, let entry = matches.first else { return .unconfirmed }
        let state = entry["state"] as? String
        let hasWorker = entry["pid"] != nil
        switch state {
        case "stopped", "failed": return hasWorker ? .running : .ended
        case "done": return hasWorker ? .running : .ended
        case "working", "blocked": return .running
        default: return .unconfirmed
        }
    }

    /// Run `claude agents --json --all` once, with a time limit. Nil when it cannot be run or does not succeed.
    static func fetch(claude: String, timeout: TimeInterval = 15) -> Data? {
        let binary: URL? = claude.contains("/") ? URL(fileURLWithPath: claude) : ClaudeBinary.locate()
        guard let binary else { return nil }
        let process = Process()
        process.qualityOfService = .utility
        process.executableURL = binary
        process.arguments = ["agents", "--json", "--all"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { if process.isRunning { process.terminate() } }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }
}
