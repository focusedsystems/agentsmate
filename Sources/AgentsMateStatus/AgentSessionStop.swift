import Foundation

/// Ending an agent's session for good, on this Mac or another, and knowing
/// whether it ended.
///
/// - A Claude Code background session: `claude stop <id>` on the Mac it
///   runs on, sent only if a valid `claude agents --json` list read first
///   includes the id, then the list is read until a valid one no longer
///   includes it. That is all it shows: Claude no longer lists the id. Its
///   conversation is kept.
/// - A tmux lane: when Claude Code or Codex is in front in its pane, `/exit`
///   is typed so the agent ends its turn and saves; the session is ended
///   with `kill-session` once the agent has gone, or after a few seconds.
///
/// Callers confirm with the person first. Every command is read-only except
/// the stop itself, and nothing is matched by part of a name.
public enum AgentSessionStop {
    public enum Target: Equatable, Sendable {
        case claudeBackground(id: String)
        case tmux(name: String)
    }

    public struct Outcome: Equatable, Sendable {
        /// True when the script exited 0. For a Claude background session that means a valid list, read after the
        /// stop was sent, no longer includes the id: Claude no longer lists it. That is all it shows. A retired job
        /// also leaves the list, and an outside process that restarts a job can bring the same id back after the
        /// last read, or start a replacement under another id.
        public var stopped: Bool
        public var message: String?
        /// What is known, apart from `stopped`: separate answers for an id that is still listed, one that was
        /// never listed, one listed twice, and everything that leaves it unknown.
        public var result: Result = .unknown

        public init(stopped: Bool, message: String?, result: Result? = nil) {
            self.stopped = stopped
            self.message = message
            self.result = result ?? (stopped ? .confirmed : .unknown)
        }
    }

    /// What a Claude background stop proved. Only ``confirmed`` means the id is gone from a valid list.
    public enum Result: Equatable, Sendable {
        /// The id was in a valid list before the stop was sent, and a valid list read after no longer has it.
        case confirmed
        /// The stop was sent, and valid lists kept showing the id until the wait ended.
        case stillListed
        /// A valid list read first did not have the id, so no stop was sent.
        case notListedBefore
        /// A valid list read first had the id more than once, so no stop was sent.
        case ambiguous
        /// An error, a non-zero exit, a timeout, an unreadable or invalid list, or an unreachable host.
        case unknown
    }

    /// The exit statuses and last lines the Claude script uses to say which of those it was.
    static let goneMessage = "Claude no longer lists that session."

    /// A Claude short id: letters, digits and dashes, not starting with a dash.
    public static func isValidClaudeID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && !id.hasPrefix("-")
            && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    /// A tmux session name that is safe to hand to tmux as `=name`.
    public static func isValidTmuxName(_ name: String) -> Bool {
        // By scalar, so a combining mark cannot hide any of them.
        !name.isEmpty && name.count <= 128 && name.unicodeScalars.first != "-"
            && !name.unicodeScalars.contains {
                $0 == ":" || $0 == "." || $0 == "'" || CharacterSet.newlines.contains($0)
            }
    }

    /// The script that stops `target`. For a Claude background session it exits 0 only when a valid list read
    /// after the stop no longer includes the id; for tmux, when the session is gone.
    /// With `requiresUnique` (strict mode, for Stop and Close), a list that has the id more than once sends no stop, the
    /// exit status of `claude stop` is saved at once and only 0 can be confirmed (any other is unknown, even when the id
    /// has left the list), and each failure has an exit status of its own so the caller can tell them apart. Plain Stop
    /// keeps every status and message it had.
    public static func script(for target: Target, claude: String = "claude", tmux: String = "tmux",
                              wait: Int = 10, requiresUnique: Bool = false) -> String? {
        let q = ShellWords.quote
        switch target {
        case .claudeBackground(let id):
            guard isValidClaudeID(id) else { return nil }
            let c: String = q(claude)
            let qid: String = q(id)
            // A list counts only if `claude agents --json` exits 0 and prints, within the limit, a first character
            // `[` (plutil also accepts an old-style `()` and XML plists) and then one whole valid array of
            // objects. plutil (part of macOS) parses all of it and rewrites it one key per line, with
            // keys in order and every string escaped, so a name or folder cannot look like an `id` line; an entry's
            // own `id` is the line indented exactly four spaces. The check is exact: no part of an id matches.
            let awkProgram = #"""
            NR == 1 { if ($0 != "[") bad = 1; next }
            /^\]$/ { closed = 1; next }
            closed { if ($0 != "") bad = 1; next }
            /^$/ { next }
            /^  [{]$/ { next }
            /^  [}],?$/ { next }
            /^    "id" : "/ { v = $0; sub(/^    "id" : "/, "", v); sub(/",?$/, "", v); if (v == ENVIRON["AM_ID"]) found++; next }
            /^  [^ ]/ { bad = 1 }
            END { if (bad || !closed) exit 2; if (found > 1 && ENVIRON["AM_UNIQUE"] == "1") exit 3; exit found ? 0 : 1 }
            """#
            let awk: String = q(awkProgram)
            let unreadable: String = q("Claude's list of sessions could not be read there, so no stop was sent.")
            let notListed: String = q("Claude does not list session \(id) there, so no stop was sent.")
            let gone: String = q(goneMessage)
            let twice: String = q("Claude lists session \(id) more than once there, so no stop was sent.")
            let unique = requiresUnique ? "1" : "0"
            let exitNotListed = requiresUnique ? 4 : 1
            let exitTwice = requiresUnique ? 5 : 1
            let exitStill = requiresUnique ? 3 : 1
            let stopFailed = "Claude's stop command did not report success (exit status $sc), so it is not known that it stopped the session."
            let stillListed: String = q("Claude still lists session \(id), so the stop could not be confirmed.")
            let lostList: String = q("Claude's list of sessions could not be read after the stop was sent, so it is not known whether it took effect.")
            let noFolder: String = q("A temporary folder could not be made, so no stop was sent.")
            let lines: [String] = [
                "d=$(/usr/bin/mktemp -d \"${TMPDIR:-/tmp}/amstop.XXXXXX\") || { echo \(noFolder); exit 1; }",
                "trap '/bin/rm -rf \"$d\"' EXIT",
                "list() {",
                "  /bin/rm -f \"$d/raw\" \"$d/rc\" \"$d/pretty\"",
                "  ( \(c) agents --json 2>/dev/null; echo $? > \"$d/rc\" ) | /usr/bin/head -c 2097153 > \"$d/raw\"",
                "  [ \"$(/bin/cat \"$d/rc\" 2>/dev/null)\" = 0 ] || return 2",
                "  [ \"$(/usr/bin/wc -c < \"$d/raw\" | /usr/bin/tr -d ' ')\" -le 2097152 ] || return 2",
                "  [ \"$(/usr/bin/tr -d ' \\t\\r\\n' < \"$d/raw\" | /usr/bin/head -c 1)\" = '[' ] || return 2",
                "  /usr/bin/plutil -convert json -r -o \"$d/pretty\" -- \"$d/raw\" >/dev/null 2>&1 || return 2",
                "  AM_UNIQUE=\(unique) AM_ID=\(qid) /usr/bin/awk \(awk) \"$d/pretty\"",
                "  r=$?",
                "  [ \"$r\" -le 1 ] || [ \"$r\" -eq 3 ] || return 2",
                "  return \"$r\"",
                "}",
                "list; r=$?",
                "if [ \"$r\" -eq 2 ]; then echo \(unreadable); exit 1; fi",
                "if [ \"$r\" -eq 1 ]; then echo \(notListed); exit \(exitNotListed); fi",
                "if [ \"$r\" -eq 3 ]; then echo \(twice); exit \(exitTwice); fi",
                "\(c) stop \(qid) >/dev/null 2>&1",
                "sc=$?",
                "i=0",
                "r=2",
                "while [ $i -lt \(wait) ]; do",
                "  list; r=$?",
                "  if [ \"$r\" -eq 1 ]; then",
                "    if [ \(unique) = 1 ] && [ \"$sc\" -ne 0 ]; then echo \"\(stopFailed)\"; exit 6; fi",
                "    echo \(gone); exit 0",
                "  fi",
                "  sleep 1; i=$((i+1))",
                "done",
                "if [ \"$r\" -eq 0 ] || [ \"$r\" -eq 3 ]; then echo \(stillListed); exit \(exitStill); fi",
                "echo \(lostList)",
                "exit 1",
            ]
            return lines.joined(separator: "\n")
        case .tmux(let name):
            guard isValidTmuxName(name) else { return nil }
            let t: String = q(tmux)
            let session: String = q("=" + name)
            let pane: String = q("=" + name + ":")
            let failed: String = q("tmux still has \(name).")
            let lines: [String] = [
                "\(t) has-session -t \(session) 2>/dev/null || exit 0",
                "c=$(\(t) display-message -p -t \(pane) '#{pane_current_command}' 2>/dev/null)",
                "case \"$c\" in claude|codex|node)",
                "  \(t) send-keys -t \(pane) C-u",
                "  \(t) send-keys -t \(pane) -l /exit",
                "  \(t) send-keys -t \(pane) Enter",
                "  i=0",
                "  while [ $i -lt \(wait * 2) ]; do",
                "    n=$(\(t) display-message -p -t \(pane) '#{pane_current_command}' 2>/dev/null) || break",
                "    [ \"$n\" = \"$c\" ] || break",
                "    sleep 0.5; i=$((i+1))",
                "  done ;;",
                "esac",
                "\(t) kill-session -t \(session) 2>/dev/null",
                "if \(t) has-session -t \(session) 2>/dev/null; then echo \(failed); exit 1; fi",
                "exit 0",
            ]
            return lines.joined(separator: "\n")
        }
    }

    /// What a failing Claude script's exit status and last line say. A status alone is not trusted: the line the
    /// script prints with it must be there too.
    static func classify(status: Int32, lastLine: String?) -> Result? {
        guard let lastLine else { return nil }
        switch status {
        case 3 where lastLine.hasPrefix("Claude still lists session "): return .stillListed
        case 4 where lastLine.hasPrefix("Claude does not list session "): return .notListedBefore
        case 5 where lastLine.hasPrefix("Claude lists session "): return .ambiguous
        default: return nil
        }
    }

    /// The process that runs `script`: in a login shell here when `host` is
    /// nil, else the same over `ssh` in batch mode.
    public static func command(script: String, host: String?, shell: String = "/bin/zsh",
                               ssh: String = "/usr/bin/ssh", connectTimeout: Int = 5) -> (executable: String, arguments: [String])? {
        guard let host else { return (shell, ["-lc", script]) }
        guard isValidHost(host) else { return nil }
        let remote = ShellWords.quote(shell) + " -lc " + ShellWords.quote(script)
        return (ssh, ["-o", "BatchMode=yes", "-o", "ConnectTimeout=\(connectTimeout)", "-T", "--", host, remote])
    }

    /// An ssh host alias: no leading dash, no spaces or shell characters.
    public static func isValidHost(_ host: String) -> Bool {
        !host.isEmpty && host.count <= 255 && !host.hasPrefix("-")
            && host.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-._".contains($0)) }
    }

    /// Stop `target` on `host` (nil for this Mac) and report the result. `shell`, `ssh` and `wait` are for tests.
    public static func run(_ target: Target, host: String?, claude: String = "claude", tmux: String = "tmux",
                           timeout: TimeInterval = 40, shell: String = "/bin/zsh", ssh: String = "/usr/bin/ssh",
                           wait: Int = 10, requiresUnique: Bool = false) async -> Outcome {
        guard let script = script(for: target, claude: claude, tmux: tmux, wait: wait, requiresUnique: requiresUnique),
              let command = command(script: script, host: host, shell: shell, ssh: ssh) else {
            return Outcome(stopped: false, message: "That session cannot be named safely, so it was not stopped.")
        }
        return await Task.detached(priority: .userInitiated) { () -> Outcome in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: command.executable)
            process.arguments = command.arguments
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            do { try process.run() } catch {
                return Outcome(stopped: false, message: "Could not run the stop: \(error.localizedDescription)")
            }
            let data = BoundedProcessOutput.read(process, from: out, limit: 1 << 20, timeout: timeout) ?? Data()
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            // Only a script that ran to its end and exited 0 counts: one killed by a signal, such as after the
            // timeout, never does.
            if process.terminationReason == .exit, process.terminationStatus == 0 {
                // A Claude stop is confirmed only by the script's own last line, so a login shell's noise cannot
                // stand in for it.
                if case .claudeBackground = target, text.split(separator: "\n").last.map(String.init) != goneMessage {
                    return Outcome(stopped: true, message: text.isEmpty ? nil : text, result: .unknown)
                }
                return Outcome(stopped: true, message: text.isEmpty ? nil : text)
            }
            if case .claudeBackground = target, process.terminationReason == .exit,
               let result = classify(status: process.terminationStatus, lastLine: text.split(separator: "\n").last.map(String.init)) {
                return Outcome(stopped: false, message: text, result: result)
            }
            if host != nil, process.terminationStatus == 255 {
                return Outcome(stopped: false, message: "\(host!) did not answer over ssh.")
            }
            if process.terminationReason == .uncaughtSignal {
                return Outcome(stopped: false, message: "It did not finish in time, so it is not known whether it took effect.")
            }
            return Outcome(stopped: false, message: text.isEmpty ? "The stop could not be confirmed." : text)
        }.value
    }
}
