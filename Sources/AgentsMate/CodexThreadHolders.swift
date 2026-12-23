import Foundation
import AgentsMateStatus

/// Who has a Codex conversation open, read from the Mac it runs on.
///
/// Codex keeps `thread-writer-locks/<thread id>.lock` open for as long as a
/// process has the thread, so the holder is the process with the file open,
/// never the file's existence. Everything here reads: `lsof`, `ps`, `tmux
/// list-panes` and read-only SQLite. Nothing signals, attaches or types.
enum CodexThreadID {
    /// A thread id: a UUID in its 8-4-4-4-12 form, nothing else. Everything
    /// that reaches a command line or an SQL string passes this first.
    static func isValid(_ id: String) -> Bool {
        id.count == 36 && UUID(uuidString: id) != nil
            && id.allSatisfy { $0 == "-" || ($0.isASCII && $0.isHexDigit) }
    }

    static func normalized(_ id: String) -> String? { isValid(id) ? id.lowercased() : nil }
}

/// A process told apart from any later process that reuses its id: the id,
/// when it started, and its command line.
struct CodexProcessIdentity: Hashable, Sendable {
    var pid: Int32
    var started: String
    var command: String
}

struct CodexHostProcess: Equatable, Sendable {
    var pid: Int32
    var parent: Int32
    var tty: String?
    var started: String
    var command: String

    var identity: CodexProcessIdentity { .init(pid: pid, started: started, command: command) }
}

struct CodexTmuxPane: Equatable, Sendable {
    var session: String
    var pid: Int32
    var command: String
}

struct CodexThreadInfo: Equatable, Sendable {
    var folder: String
    var title: String
}

/// What one Mac showed when asked, at one moment.
struct CodexHostSnapshot: Equatable, Sendable {
    /// Thread id to the processes holding its lock file open.
    var holders: [String: [Int32]] = [:]
    var processes: [Int32: CodexHostProcess] = [:]
    var panes: [CodexTmuxPane] = []
    var threads: [String: CodexThreadInfo] = [:]
    /// By tmux session, the thread its screen shows where the locks alone cannot say
    /// (``CodexHolders/screenCandidates(in:)``).
    var shownThreads: [String: String] = [:]
    /// Process id to when it last wrote a log row, for the last quarter hour.
    var lastLogAt: [Int32: Date] = [:]
    /// False when the log database could not be read, so quiet is unknown.
    var logsKnown = false
    var takenAt = Date()
}

/// The kind of process that holds a thread, and so what may be done about it.
enum CodexHolder: Equatable, Sendable {
    /// A tmux pane: attach it, never stop it.
    case tmux(session: String)
    /// ChatGPT.app, an app server or the daemon: never ended from here.
    case app(name: String)
    /// A Codex in a terminal that is not a tmux pane.
    case terminal(CodexProcessIdentity, tty: String, threadsHeld: Int)
    /// Not identified, with the reason.
    case unknown(String)
}

struct CodexThreadHolder: Equatable, Sendable {
    var threadID: String
    var pids: [Int32]
    var holder: CodexHolder
    /// Whether anything shows it working: nil when that cannot be told.
    var activity: Activity

    enum Activity: Equatable, Sendable {
        case quiet
        case busy(String)
        case unknown(String)
    }
}

enum CodexHolders {
    /// Seconds without a log row that count as quiet.
    static let quietSeconds: TimeInterval = 120
    /// Helper processes a Codex keeps for its whole life; anything else
    /// below it is a running tool.
    static let helperMarks = ["mcp", "codex-code-mode-host", "app-server"]

    // MARK: Asking

    struct Marks: Equatable, Sendable {
        let nonce: String
        init(nonce: String = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()) { self.nonce = nonce }
        func mark(_ name: String) -> String { "<<agentsmate:\(nonce):\(name)>>" }
    }

    static let separator = "\u{1F}"

    /// The read-only script a Mac runs to describe its Codex locks. `tmux` is
    /// quoted by the caller's choice of binary.
    static func script(tmux: String, marks: Marks) -> String {
        let q = ShellQuote.quote
        let lockDir = "\"${CODEX_HOME:-$HOME/.codex}/thread-writer-locks\""
        let state = "\"${CODEX_HOME:-$HOME/.codex}/state_5.sqlite\""
        let logs = "\"${CODEX_HOME:-$HOME/.codex}/logs_2.sqlite\""
        let sep = "\"$(printf '\\037')\""
        let lines: [String] = [
            "echo \(q(marks.mark("locks")))",
            "/usr/sbin/lsof -F pn +D \(lockDir) 2>/dev/null",
            "echo; echo \(q(marks.mark("ps")))",
            "/bin/ps -axww -o pid=,ppid=,tty=,lstart=,command= 2>/dev/null | cut -c1-600",
            "echo; echo \(q(marks.mark("tmux")))",
            "\(q(tmux)) list-panes -a -F \"$(printf '#{session_name}\\037#{pane_pid}\\037#{pane_current_command}')\" 2>/dev/null",
            "echo; echo \(q(marks.mark("threads")))",
            "ids=$(/usr/sbin/lsof -F n +D \(lockDir) 2>/dev/null | sed -n 's|^n.*/\\([0-9a-fA-F-]\\{36\\}\\)\\.lock$|\\1|p' | sort -u | sed \"s/.*/'&'/\" | paste -sd, -)",
            "[ -n \"$ids\" ] && /usr/bin/sqlite3 -readonly -separator \(sep) \(state) \"select id, replace(replace(cwd,char(10),' '),char(31),' '), replace(replace(replace(title,char(10),' '),char(13),' '),char(31),' ') from threads where id in ($ids)\" 2>/dev/null",
            "echo; echo \(q(marks.mark("logs")))",
            "/usr/bin/sqlite3 -readonly \(logs) \"select process_uuid, max(ts) from logs where ts > strftime('%s','now') - 900 group by process_uuid\" 2>/dev/null; l=$?",
            "echo; echo \(q(marks.mark("now"))) $(date +%s) $l",
            "echo \(q(marks.mark("end")))",
        ]
        return lines.joined(separator: "\n")
    }

    /// Parse a host's answer. Nil unless the end mark is there once, so a
    /// host that did not finish is unknown, never empty.
    static func parse(_ output: String, marks: Marks) -> CodexHostSnapshot? {
        let lines = output.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        func at(_ name: String) -> Int? {
            let found = lines.indices.filter { lines[$0] == marks.mark(name) }
            return found.count == 1 ? found[0] : nil
        }
        let nowIndices = lines.indices.filter { lines[$0].hasPrefix(marks.mark("now")) }
        guard let locks = at("locks"), let ps = at("ps"), let tmux = at("tmux"), let threads = at("threads"),
              let logs = at("logs"), let end = at("end"), nowIndices.count == 1, case let now = nowIndices[0],
              locks < ps, ps < tmux, tmux < threads, threads < logs, logs < now, now < end else { return nil }
        var snapshot = CodexHostSnapshot()
        let nowFields = lines[now].dropFirst(marks.mark("now").count).split(separator: " ").map(String.init)
        guard nowFields.count >= 2, let epoch = TimeInterval(nowFields[0]) else { return nil }
        snapshot.takenAt = Date(timeIntervalSince1970: epoch)
        snapshot.logsKnown = nowFields[1] == "0"

        // lsof -F: a `p<pid>` line, then that process's `n<path>` lines.
        var pid: Int32?
        for line in lines[(locks + 1)..<ps] {
            if line.hasPrefix("p"), let value = Int32(line.dropFirst()) { pid = value }
            else if line.hasPrefix("n"), let pid, let id = lockThread(inPath: String(line.dropFirst())) {
                var list = snapshot.holders[id, default: []]
                if !list.contains(pid) { list.append(pid) }
                snapshot.holders[id] = list
            }
        }
        for line in lines[(ps + 1)..<tmux] {
            if let process = parseProcess(line) { snapshot.processes[process.pid] = process }
        }
        for line in lines[(tmux + 1)..<threads] {
            let fields = line.components(separatedBy: separator)
            guard fields.count == 3, let pid = Int32(fields[1]), !fields[0].isEmpty else { continue }
            snapshot.panes.append(.init(session: fields[0], pid: pid, command: fields[2]))
        }
        for line in lines[(threads + 1)..<logs] {
            let fields = line.components(separatedBy: separator)
            guard fields.count == 3, let id = CodexThreadID.normalized(fields[0]) else { continue }
            snapshot.threads[id] = .init(folder: fields[1], title: fields[2])
        }
        if snapshot.logsKnown {
            for line in lines[(logs + 1)..<now] {
                let fields = line.split(separator: "|", maxSplits: 1).map(String.init)
                guard fields.count == 2, fields[0].hasPrefix("pid:"), let ts = TimeInterval(fields[1]) else { continue }
                let parts = fields[0].split(separator: ":")
                guard parts.count >= 2, let pid = Int32(parts[1]) else { continue }
                let when = Date(timeIntervalSince1970: ts)
                if snapshot.lastLogAt[pid].map({ $0 < when }) ?? true { snapshot.lastLogAt[pid] = when }
            }
        }
        return snapshot
    }

    /// The thread id of a lock file path, or nil for any other path.
    static func lockThread(inPath path: String) -> String? {
        let name = (path as NSString).lastPathComponent
        guard name.hasSuffix(".lock") else { return nil }
        return CodexThreadID.normalized(String(name.dropLast(5)))
    }

    /// One `ps -o pid=,ppid=,tty=,lstart=,command=` line.
    static func parseProcess(_ line: String) -> CodexHostProcess? {
        let words = line.split(separator: " ", omittingEmptySubsequences: true)
        guard words.count >= 9, let pid = Int32(words[0]), let parent = Int32(words[1]) else { return nil }
        let tty = String(words[2])
        let started = words[3...7].joined(separator: " ")
        // The command is whatever follows the eight fields, spaces kept as
        // they were except that runs collapse to one.
        let command = words[8...].joined(separator: " ")
        return .init(pid: pid, parent: parent, tty: tty == "??" || tty == "-" ? nil : tty, started: started, command: command)
    }

    /// Ask a Mac, here when `host` is nil, else over ssh in batch mode. Runs
    /// off the main thread; nil means the Mac did not answer.
    static func fetch(host: String?, tmux: String, timeout: TimeInterval = 20) async -> CodexHostSnapshot? {
        let marks = Marks()
        guard let command = AgentSessionStop.command(script: script(tmux: tmux, marks: marks), host: host) else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> CodexHostSnapshot? in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: command.executable)
            process.arguments = command.arguments
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            guard let data = BoundedProcessOutput.read(process, from: out, limit: 4 << 20, timeout: timeout) else { return nil }
            return parse(String(decoding: data, as: UTF8.self), marks: marks)
        }.value
    }

    // MARK: Telling holders apart

    /// The processes below `pid`, not counting it.
    static func descendants(of pid: Int32, in snapshot: CodexHostSnapshot) -> [CodexHostProcess] {
        var result: [CodexHostProcess] = []
        var frontier: Set<Int32> = [pid]
        var seen: Set<Int32> = [pid]
        for _ in 0..<8 {
            let next = snapshot.processes.values.filter { frontier.contains($0.parent) && !seen.contains($0.pid) }
            if next.isEmpty { break }
            result += next
            frontier = Set(next.map(\.pid))
            seen.formUnion(frontier)
        }
        return result
    }

    /// The process and its parents, nearest first, at most `limit` of them.
    static func ancestry(of pid: Int32, in snapshot: CodexHostSnapshot, limit: Int = 16) -> [Int32] {
        var chain: [Int32] = []
        var current: Int32? = pid
        while let id = current, chain.count < limit, !chain.contains(id), id > 1 {
            chain.append(id)
            current = snapshot.processes[id]?.parent
        }
        return chain
    }

    static func pane(containing pid: Int32, in snapshot: CodexHostSnapshot) -> CodexTmuxPane? {
        let chain = ancestry(of: pid, in: snapshot)
        for candidate in chain { if let pane = snapshot.panes.first(where: { $0.pid == candidate }) { return pane } }
        return nil
    }

    static func appName(for command: String) -> String? {
        let lower = command.lowercased()
        if lower.contains("chatgpt.app") { return "ChatGPT" }
        if lower.contains("codex.app") { return "Codex" }
        if lower.contains("app-server") { return "the Codex app server" }
        return nil
    }

    /// Whether a command is a Codex in a terminal that has the thread open:
    /// the `codex` program itself and not a subcommand that serves or runs.
    static func isInteractiveCodex(_ command: String) -> Bool {
        let words = command.split(separator: " ").map(String.init)
        guard let program = words.first, (program as NSString).lastPathComponent == "codex" else { return false }
        let serving: Set<String> = ["app-server", "exec", "e", "mcp", "mcp-server", "exec-server", "remote-control", "review"]
        return !words.dropFirst().contains(where: serving.contains)
    }

    /// The one conversation each named tmux session has open, from what the kernel shows: a thread
    /// counts for a session when its lock is held by exactly one process, a Codex of its own (not an
    /// app or a server), below a pane of exactly that session. A pane that more than one session lists
    /// (grouped sessions share their panes) is never used. A session whose panes hold no thread, or more
    /// than one, or a thread that two sessions would both take, gets nothing.
    static func threads(ofSessions names: Set<String>, in snapshot: CodexHostSnapshot) -> [String: String] {
        var sessionsOfPane: [Int32: Set<String>] = [:]
        for pane in snapshot.panes { sessionsOfPane[pane.pid, default: []].insert(pane.session) }
        let shared = Set(sessionsOfPane.filter { $0.value.count > 1 }.keys)
        var found: [String: String] = [:]
        for name in names where isPlainSessionName(name) {
            var held: Set<String> = []
            for (thread, pids) in snapshot.holders {
                guard pids.count == 1, let process = snapshot.processes[pids[0]], isInteractiveCodex(process.command),
                      appName(for: process.command) == nil else { continue }
                // The nearest pane above the process, and no other, decides which session holds it.
                let chain = ancestry(of: process.pid, in: snapshot)
                guard let pane = chain.lazy.compactMap({ pid in snapshot.panes.first { $0.pid == pid } }).first,
                      !shared.contains(pane.pid), pane.session == name else { continue }
                held.insert(thread)
            }
            if held.count == 1, let thread = held.first { found[name] = thread }
        }
        var claims: [String: Int] = [:]
        for thread in found.values { claims[thread, default: 0] += 1 }
        return found.filter { claims[$0.value] == 1 }
    }

    /// The process of the pane of `session` that holds `thread` open (the nearest pane above its holder), or nil.
    static func panePID(holding thread: String, session: String, in snapshot: CodexHostSnapshot) -> Int32? {
        guard let pids = snapshot.holders[thread] ?? snapshot.holders[thread.lowercased()], pids.count == 1 else { return nil }
        let chain = ancestry(of: pids[0], in: snapshot)
        guard let pane = chain.lazy.compactMap({ pid in snapshot.panes.first { $0.pid == pid } }).first,
              pane.session == session else { return nil }
        return pane.pid
    }

    /// The one pane of `session` whose interactive Codex holds no thread itself: a client of Codex's daemon,
    /// which holds the thread for it, so the pane cannot say which one it shows. Nil when there is not exactly one.
    static func daemonClientPane(session: String, in snapshot: CodexHostSnapshot) -> Int32? {
        let holding = Set(snapshot.holders.values.flatMap { $0 })
        let panes = snapshot.panes.filter { $0.session == session }.filter { pane in
            let below = [snapshot.processes[pane.pid]].compactMap { $0 } + descendants(of: pane.pid, in: snapshot)
            let codex = below.filter { isInteractiveCodex($0.command) && appName(for: $0.command) == nil }
            return !codex.isEmpty && codex.allSatisfy { !holding.contains($0.pid) }
        }
        return panes.count == 1 ? panes[0].pid : nil
    }

    /// When a thread began, from its id: a version 7 UUID starts with the time in milliseconds. Nil for any other id.
    static func began(_ thread: String) -> Date? {
        guard UUID(uuidString: thread) != nil else { return nil }
        let digits = thread.filter { $0 != "-" }
        guard digits.dropFirst(12).first == "7", let ms = UInt64(digits.prefix(12), radix: 16) else { return nil }
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }

    /// The threads Codex's own background daemon holds, and nothing else: not ChatGPT's app server's.
    static func daemonThreads(in snapshot: CodexHostSnapshot) -> Set<String> {
        Set(snapshot.holders.filter { _, pids in
            guard pids.count == 1, let command = snapshot.processes[pids[0]]?.command else { return false }
            let words = command.split(separator: " ").map(String.init)
            return (words.first.map { ($0 as NSString).lastPathComponent }) == "codex" && words.contains("app-server")
                && !command.lowercased().contains("chatgpt.app") && !command.lowercased().contains("codex.app")
        }.keys)
    }

    /// The sessions the locks alone cannot match, each with the threads its screen may be showing: a client of
    /// Codex's daemon (any thread the daemon holds), or a Codex that holds several itself (its chat and the helpers
    /// that chat started). Only a session with one pane in all, which no other session lists.
    static func screenCandidates(in snapshot: CodexHostSnapshot) -> [String: Set<String>] {
        let bySession = Dictionary(grouping: snapshot.panes, by: \.session)
        let byPane = Dictionary(grouping: snapshot.panes, by: \.pid)
        let daemon = daemonThreads(in: snapshot)
        var candidates: [String: Set<String>] = [:]
        for (name, panes) in bySession where panes.count == 1 && byPane[panes[0].pid]?.count == 1 {
            let own = Set(snapshot.holders.keys.filter { panePID(holding: $0, session: name, in: snapshot) != nil })
            if own.count > 1 {
                candidates[name] = own
            } else if own.isEmpty, !daemon.isEmpty, daemonClientPane(session: name, in: snapshot) != nil {
                candidates[name] = daemon
            }
        }
        return candidates
    }

    /// The one thread of `names` (thread id to its current name) that the Codex on this screen shows, read from
    /// Codex's own footer, "model · folder · name". The footer counts only right below Codex's input box with the
    /// cursor in it, where a chat's own words never stand, and only with the whole name there. Nil when no name fits
    /// or two threads have the name.
    static func shownThread(on screen: CodexPaneRename.Screen, names: [String: String]) -> String? {
        guard !screen.inMode, (screen.command as NSString).lastPathComponent == "codex",
              let box = CodexPaneRename.composer(in: screen), let row = CodexPaneRename.footerRow(in: screen.lines),
              row >= box.rows.upperBound, var parts = CodexPaneRename.footerParts(screen.lines[row])?.dropFirst(2), !parts.isEmpty else { return nil }
        func thread(_ name: String) -> [String] { names.filter { LaneTitleSync.same($0.value, name) }.map(\.key) }
        var fits = thread(parts.joined(separator: " · "))
        // Codex names the agent after the chat when there are several: "name · Main [default]".
        if fits.isEmpty, parts.count > 1, parts.last?.hasSuffix("]") == true {
            parts.removeLast()
            fits = thread(parts.joined(separator: " · "))
        }
        return fits.count == 1 ? fits[0] : nil
    }

    /// A session name compared only by its exact characters: not empty, no control characters, so
    /// nothing in a listing can run two names together or be read as another.
    static func isPlainSessionName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 200
            && !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0.value == 0x1F }
    }

    // MARK: A light look

    struct LightCommand: Equatable, Sendable {
        var executable: String
        var arguments: [String]
    }

    /// A command's whole output and how it ended.
    struct LightResult: Equatable, Sendable {
        var data: Data
        var status: Int32
        var stderr: Data = Data()
    }

    /// The tmux pane list the light look asks for: tab-separated, and with `-u`, because an app started
    /// from the Dock has no UTF-8 locale and tmux then prints separators as underscores.
    static let lightPaneFormat = "#{session_name}\t#{pane_pid}\t#{pane_current_command}"

    /// What the light look runs, with no shell: the lock files Codex holds open, the processes, and
    /// the tmux panes (`tmux list-panes`, which only reads a server that already runs).
    static func lightCommands(tmux: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> [LightCommand] {
        let locks = lockFolder(environment: environment)
        let list = ["-u", "list-panes", "-a", "-F", lightPaneFormat]
        let panes = tmux.hasPrefix("/") ? LightCommand(executable: tmux, arguments: list)
            : LightCommand(executable: "/usr/bin/env", arguments: [tmux] + list)
        return [LightCommand(executable: "/usr/sbin/lsof", arguments: ["-F", "pn", "+D", locks]),
                LightCommand(executable: "/bin/ps", arguments: ["-axww", "-o", "pid=,ppid=,tty=,lstart=,command="]),
                panes]
    }

    /// The most a light look may take in all, the most each command may print, and the most of what
    /// it may print as errors.
    static let lightTimeout: TimeInterval = 15
    static let lightOutputLimit = 2 << 20
    static let lightErrorLimit = 64 * 1024

    /// The folder Codex keeps its thread locks in.
    static func lockFolder(environment: [String: String]) -> String {
        let home = environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
            ?? (FileManager.default.homeDirectoryForCurrentUser.path as NSString).appendingPathComponent(".codex")
        return (home as NSString).appendingPathComponent("thread-writer-locks")
    }

    /// Whether the folder is a real folder (not a link), that can be listed. `lsof` is not asked about anything else.
    static func lockFolderIsUsable(_ path: String) -> Bool {
        let fm = FileManager.default
        guard let type = (try? fm.attributesOfItem(atPath: path))?[.type] as? FileAttributeType, type == .typeDirectory else { return false }
        return access(path, R_OK | X_OK) == 0
    }

    /// What `lsof -F pn +D <folder>` prints, read strictly: process sets `p<pid>`, each with one or
    /// more files, each file an `f<descriptor>` line then its `n<path>` line (`lsof` always adds the
    /// descriptor). Any other line, a file with no process, a descriptor with no path, a process with no
    /// file, or a bad pid makes it unreadable (nil). Only a file directly in `folder` named by a thread
    /// id counts as a lock; any other path is read and ignored.
    static func parseLsof(_ output: String, folder: String) -> [String: [Int32]]? {
        var holders: [String: [Int32]] = [:]
        var lines = output.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        enum Expect { case process, fileOrProcess, path }
        var expect = Expect.process
        var pid: Int32?
        var openedFiles = 0
        let resolved = realPath(folder)
        for line in lines {
            guard let kind = line.first else { return nil }
            let value = String(line.dropFirst())
            switch kind {
            case "p":
                guard expect == .process || (expect == .fileOrProcess && openedFiles > 0), let id = Int32(value), id > 0 else { return nil }
                pid = id
                openedFiles = 0
                expect = .fileOrProcess
            case "f":
                guard expect == .fileOrProcess, !value.isEmpty, value.count <= 20,
                      !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
                expect = .path
            case "n":
                guard expect == .path, let pid, !value.isEmpty else { return nil }
                openedFiles += 1
                expect = .fileOrProcess
                if (value as NSString).deletingLastPathComponent == resolved, let thread = lockThread(inPath: value) {
                    var list = holders[thread, default: []]
                    if !list.contains(pid) { list.append(pid) }
                    holders[thread] = list
                }
            default:
                return nil
            }
        }
        guard expect != .path, pid == nil || openedFiles > 0 else { return nil }
        return holders
    }

    /// The folder as the kernel names it (`/private/var/...` for `/var/...`), which is how `lsof` prints a path.
    /// `URL.resolvingSymlinksInPath` turns `/private/var` back into `/var`, so it is not used.
    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The one rule for `lsof`: its exit status is 1 whenever it cannot list everything it was asked
    /// to check, which includes a normal run that lists every lock but is also what an error looks
    /// like, so 0 and 1 both count, and only with nothing on stderr and a strictly readable answer.
    /// A clean answer still does not show `lsof` saw every holder: a lock it could not list is simply absent.
    static func lsofHolders(_ result: LightResult, folder: String) -> [String: [Int32]]? {
        guard result.status == 0 || result.status == 1, result.stderr.isEmpty else { return nil }
        return parseLsof(String(decoding: result.data, as: UTF8.self), folder: folder)
    }

    /// Run the light commands one after another within ``lightTimeout`` in all, never through a
    /// shell, and read them as a snapshot. Nil, a failed look, unless the lock folder is a usable
    /// folder, `lsof` follows ``lsofHolders(_:folder:)``, `ps` and tmux exit 0 after running to the
    /// end (tmux exits 1 both for no server and for an error, so either is a failure and a match
    /// then simply expires), the process list is not empty, and every non-blank pane line reads as
    /// exactly three fields. `run` returns nil for a command that could not be run, printed too much
    /// (on either stream), was ended by a signal, or ran out of time. Off the main thread.
    static func lightSnapshot(tmux: String, environment: [String: String] = ProcessInfo.processInfo.environment,
                              run: (LightCommand, TimeInterval) -> LightResult?) -> CodexHostSnapshot? {
        let folder = lockFolder(environment: environment)
        guard lockFolderIsUsable(folder) else { return nil }
        let deadline = Date().addingTimeInterval(lightTimeout)
        var results: [LightResult] = []
        for command in lightCommands(tmux: tmux, environment: environment) {
            let left = deadline.timeIntervalSinceNow
            guard left > 0, let result = run(command, left) else { return nil }
            results.append(result)
        }
        guard let holders = lsofHolders(results[0], folder: folder),
              results[1].status == 0, results[2].status == 0 else { return nil }
        var snapshot = CodexHostSnapshot()
        snapshot.logsKnown = false
        snapshot.holders = holders
        for line in String(decoding: results[1].data, as: UTF8.self).components(separatedBy: "\n") {
            if let process = parseProcess(String(line.prefix(600))) { snapshot.processes[process.pid] = process }
        }
        guard !snapshot.processes.isEmpty else { return nil }
        for line in String(decoding: results[2].data, as: UTF8.self).components(separatedBy: "\n")
        where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            let fields = line.components(separatedBy: "\t")
            guard fields.count == 3, isPlainSessionName(fields[0]), let pid = Int32(fields[1]), pid > 0 else { return nil }
            snapshot.panes.append(CodexTmuxPane(session: fields[0], pid: pid, command: fields[2]))
        }
        // Where the locks cannot say which thread a session shows, Codex's own footer does. A screen that cannot
        // be read leaves that session with none; the look itself still counts.
        let candidates = screenCandidates(in: snapshot)
        guard !candidates.isEmpty else { return snapshot }
        let names = SessionTitle.codexNames(in: SessionTitle.codexIndex(environment: environment))
        for (session, threads) in candidates.sorted(by: { $0.key < $1.key }) {
            let named = names.filter { threads.contains($0.key.lowercased()) }
            let left = deadline.timeIntervalSinceNow
            guard !named.isEmpty, left > 0 else { continue }
            guard let result = run(screenCommand(tmux: tmux, session: session), left), result.status == 0 else { continue }
            guard let screen = CodexPaneRename.parseScreen(String(decoding: result.data, as: UTF8.self)),
                  snapshot.panes.contains(where: { $0.session == session && $0.pid == screen.panePID }) else { continue }
            snapshot.shownThreads[session] = shownThread(on: screen, names: named)?.lowercased()
        }
        return snapshot
    }

    /// Reads what the session's pane shows (`tmux capture-pane`), named exactly.
    static func screenCommand(tmux: String, session: String) -> LightCommand {
        let show = CodexPaneRename.describeArguments("=" + session + ":")
        return tmux.hasPrefix("/") ? LightCommand(executable: tmux, arguments: show)
            : LightCommand(executable: "/usr/bin/env", arguments: [tmux] + show)
    }

    private final class ErrorText: @unchecked Sendable {
        var data = Data()
        var exceeded = false
    }

    /// Run one light command with its output and its errors both read at once and both bounded, so
    /// neither can fill its pipe and stop it. Nil when it could not be started, printed too much on
    /// either stream, ended by a signal (the time limit included), or did not finish.
    static func runLight(_ command: LightCommand, timeout: TimeInterval, outputLimit: Int = lightOutputLimit,
                         errorLimit: Int = lightErrorLimit) -> LightResult? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let text = ErrorText()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            text.data = BoundedProcessOutput.drain(err.fileHandleForReading, limit: errorLimit) { text.exceeded = true }
            group.leave()
        }
        let data = BoundedProcessOutput.read(process, from: out, limit: outputLimit, timeout: timeout)
        guard group.wait(timeout: .now() + 2) == .success else { return nil }
        guard let data, !text.exceeded, process.terminationReason == .exit else { return nil }
        return LightResult(data: data, status: process.terminationStatus, stderr: text.data)
    }

    /// The light look on this Mac.
    static func fetchLight(tmux: String) async -> CodexHostSnapshot? {
        await Task.detached(priority: .utility) {
            lightSnapshot(tmux: tmux) { command, timeout in runLight(command, timeout: timeout) }
        }.value
    }

    /// Who holds `thread` in `snapshot`, or nil when nothing does.
    static func holder(of thread: String, in snapshot: CodexHostSnapshot) -> CodexThreadHolder? {
        guard let pids = snapshot.holders[thread], !pids.isEmpty else { return nil }
        let kind: CodexHolder
        let sorted = pids.sorted()
        if sorted.count > 1 {
            kind = .unknown("Several processes have it open.")
        } else if let process = snapshot.processes[sorted[0]] {
            if let app = appName(for: process.command) {
                kind = .app(name: app)
            } else if let pane = pane(containing: process.pid, in: snapshot) {
                kind = .tmux(session: pane.session)
            } else if isInteractiveCodex(process.command), let tty = process.tty {
                let held = snapshot.holders.values.filter { $0.contains(process.pid) }.count
                kind = .terminal(process.identity, tty: tty, threadsHeld: held)
            } else {
                kind = .unknown("It is not a Codex in a terminal or a tmux pane.")
            }
        } else {
            kind = .unknown("The process that has it open could not be read.")
        }
        return CodexThreadHolder(threadID: thread, pids: sorted, holder: kind,
                                 activity: activity(of: sorted, in: snapshot))
    }

    static func activity(of pids: [Int32], in snapshot: CodexHostSnapshot) -> CodexThreadHolder.Activity {
        guard snapshot.logsKnown else { return .unknown("Codex's log could not be read.") }
        for pid in pids {
            if let last = snapshot.lastLogAt[pid], snapshot.takenAt.timeIntervalSince(last) < quietSeconds {
                return .busy("It wrote to its log \(Int(max(0, snapshot.takenAt.timeIntervalSince(last)))) seconds ago.")
            }
            for child in descendants(of: pid, in: snapshot) {
                let command = child.command.lowercased()
                if !helperMarks.contains(where: command.contains) {
                    return .busy("It is running another process.")
                }
            }
        }
        return .quiet
    }

    // MARK: Candidates

    struct Candidate: Equatable, Identifiable, Sendable {
        var id: String { threadID }
        var threadID: String
        var title: String
        var holder: CodexThreadHolder
        /// Why this one is likelier than the rest: what the lane itself
        /// last reported, or what its process started with. Hints only.
        var hints: [String]
        /// The thread's folder is the lane's own.
        var inLaneFolder: Bool
    }

    /// The threads something has open, for a pane that shows the lock screen.
    /// The screen does not say which thread it means, a pane can switch
    /// conversations after it starts, and `/resume` can reach a thread from
    /// another folder, so every held thread is listed and the person chooses.
    /// Ones in the lane's folder, or that the lane itself reported or started
    /// with, come first. Threads the pane's own tmux session holds are left
    /// out: they are not what locked it.
    static func candidates(inFolder folder: String, snapshot: CodexHostSnapshot, ownSession: String?,
                           reported: String?) -> [Candidate] {
        let root = LaneStatusMatch.normalizedPath(folder)
        let ownPane = ownSession.flatMap { name in snapshot.panes.first { $0.session == name } }
        let startedWith = ownPane.flatMap { startedThread(under: $0.pid, in: snapshot) }
        var found: [Candidate] = []
        for id in snapshot.holders.keys {
            guard let holder = holder(of: id, in: snapshot) else { continue }
            if let ownPane, holder.pids.contains(where: { ancestry(of: $0, in: snapshot).contains(ownPane.pid) }) { continue }
            let info = snapshot.threads[id]
            var hints: [String] = []
            if reported == id { hints.append("Last reported by this lane") }
            if startedWith == id { hints.append("This lane's Codex started with it") }
            let here = info.map { LaneStatusMatch.normalizedPath($0.folder) == root } ?? false
            found.append(.init(threadID: id, title: info?.title ?? "Untitled conversation", holder: holder,
                               hints: hints, inLaneFolder: here))
        }
        return found.sorted {
            if $0.hints.count != $1.hints.count { return $0.hints.count > $1.hints.count }
            if $0.inLaneFolder != $1.inLaneFolder { return $0.inLaneFolder }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }

    /// The thread named by a `resume <id>` argument of the Codex at or under `pid`.
    static func startedThread(under pid: Int32, in snapshot: CodexHostSnapshot) -> String? {
        let all = [snapshot.processes[pid]].compactMap { $0 } + descendants(of: pid, in: snapshot)
        for process in all where isInteractiveCodex(process.command) {
            let words = process.command.split(separator: " ").map(String.init)
            if let index = words.firstIndex(of: "resume"), index + 1 < words.count,
               let id = CodexThreadID.normalized(words[index + 1]) { return id }
        }
        return nil
    }

    // MARK: Plans

    /// What bringing a thread here comes to, decided from a fresh look.
    enum Plan: Equatable, Sendable {
        /// Nothing has it open now: continue it here.
        case resumeHere
        /// A tmux session holds it: attach this row to that session.
        case attach(session: String)
        /// An app holds it: say which, and what to close.
        case closeApp(name: String, canOpenThere: Bool)
        /// A single-thread terminal process that shows no activity may be
        /// asked to end, after confirmation.
        case endProcess(CodexProcessIdentity, tty: String)
        /// A terminal process that is busy or cannot be shown idle.
        case wait(String)
        /// Nothing is changed, with the plain reason.
        case refuse(String)
    }

    /// `locallyEndable`: the holder is on this Mac, where a process may be
    /// ended. `idleEvidence`: the agent's own record says its turn is over.
    static func plan(thread: String, snapshot: CodexHostSnapshot, locallyEndable: Bool, idleEvidence: Bool) -> Plan {
        guard let holder = holder(of: thread, in: snapshot) else { return .resumeHere }
        switch holder.holder {
        case .tmux(let session):
            return .attach(session: session)
        case .app(let name):
            return .closeApp(name: name, canOpenThere: name == "ChatGPT" && locallyEndable)
        case .unknown(let reason):
            return .refuse("The holder could not be identified. " + reason + " Nothing was changed.")
        case .terminal(let identity, let tty, let held):
            if held > 1 { return .refuse("That Codex has \(held) conversations open, so ending it would hit others. Close it yourself.") }
            guard locallyEndable else {
                return .refuse("That Codex runs on another Mac (\(tty)). Close it there, then retry.")
            }
            switch holder.activity {
            case .busy(let why): return .wait(why)
            case .unknown(let why): return .wait("It cannot be shown to be idle. " + why)
            case .quiet:
                guard idleEvidence else {
                    return .wait("Its agent has not reported the turn finished, so it cannot be shown to be idle.")
                }
                return .endProcess(identity, tty: tty)
            }
        }
    }

    // MARK: Ending a process

    /// The script that ends `identity` with SIGTERM, only while that process
    /// still has the same start time and command line, so a reused process
    /// id is never signalled. Exits 0 when it signalled, 3 when the process
    /// is not the same one.
    static func terminateScript(_ identity: CodexProcessIdentity) -> String {
        let expected = identity.started + " " + identity.command
        let pid = String(identity.pid)
        return [
            "now=$(/bin/ps -o lstart=,command= -p \(pid) 2>/dev/null | tr -s ' ' | sed 's/^ //;s/ $//')",
            "[ \"$now\" = \(ShellQuote.quote(expected)) ] || exit 3",
            "/bin/kill -TERM \(pid)",
        ].joined(separator: "\n")
    }
}
