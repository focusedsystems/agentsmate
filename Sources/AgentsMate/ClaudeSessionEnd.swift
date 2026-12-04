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
    /// Shell text that runs before `exec claude attach <id>`, in the same shell, so the shell's process id becomes
    /// `claude attach`'s. A watcher in the background looks, every fifth of a second, for a child of that process whose
    /// own command line has the word `agents` among its first four words, which is the relaunch, and ends it and its
    /// children. `claude attach` then ends with it, and the pane's process exits.
    ///
    /// It reads process ids, parents and command lines from `ps`, never the terminal's text, and ends when `claude
    /// attach` does. It never runs `claude`, stops nothing and starts nothing. The word is written `ag""ents` so the
    /// watcher's own command line never contains it whole.
    public static let prefix = "set +m 2>/dev/null; __am=$$; ( while kill -0 $__am 2>/dev/null; do "
        + "for __c in $(ps -ax -o pid=,ppid= 2>/dev/null | awk -v p=$__am '$2==p{print $1}'); do "
        + "set -- $(ps -ww -p $__c -o command= 2>/dev/null); "
        + "for __w in \"$1\" \"$2\" \"$3\" \"$4\"; do "
        + "[ \"$__w\" = ag\"\"ents ] && { kill -TERM $(ps -ax -o pid=,ppid= 2>/dev/null | awk -v p=$__c '$2==p{print $1}') $__c 2>/dev/null; break; }; "
        + "done; done; sleep 0.2; done ) </dev/null >/dev/null 2>&1 & "

    /// The one place a `claude attach` line is built, so every attach in the package, on this Mac or on another host, runs
    /// under the guard. `claude` and `id` are shell words, already quoted by the caller (`"$id"` is allowed). Unguarded only
    /// when the caller says so, which is a backend's `keepsToOwnSession` set to false. On another host the line is run by
    /// that host's shell, which needs only `ps`, `awk` and `kill`.
    public static func line(claude: String, id: String, guarded: Bool = true) -> String {
        (guarded ? prefix : "") + "exec " + claude + " attach " + id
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
