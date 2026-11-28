import Foundation
import Darwin
import SystemConfiguration

/// Which Mac a terminal's program runs on, as far as it can be proven.
///
/// The answer is unknown unless every fact needed is positively there. A
/// lane that cannot be placed is `unknown`, never "this Mac". Anything that
/// sends data to a Mac, or lets one Mac's clipboard be read, acts on
/// `thisMac` or `otherMac` only, and gets them from
/// ``RunLocationResolver/decide(_:hint:hosts:)`` and nowhere else.
public enum RunLocation: Equatable, Sendable {
    case thisMac
    /// A known other Mac, by its name in the hosts registry.
    case otherMac(String)
    case unknown
}

/// What the code that built a launch says about the program it starts. The
/// resolver only ever checks this against the live processes; it never
/// takes it on trust. `inspect` stands for everything the app cannot vouch
/// for, wrapper scripts included, and is always unknown.
public enum LaunchLocation: Equatable, Sendable {
    case inspect
    /// The app's own `ssh` replaced the shell. `arguments` is exactly argv
    /// after argv[0]; `destination` must be a bare alias of one registry entry.
    case ownSSH(executable: String, arguments: [String], destination: String)
    /// A program that runs on this Mac: the foreground job's leader is one of
    /// `programs` (by the file it really runs), or with none, `shell` itself.
    case local(programs: [String], shell: String)
    /// A local tmux client attached to `session` as exactly
    /// `[tmux, attach-session, -t, =session]`, whose active pane's root is a
    /// shell or one of `programs`.
    case localTmux(session: String, tmux: String, programs: [String])
}

/// One process, with what was read about it.
public struct ProcessFact: Equatable, Sendable {
    public var pid: pid_t
    public var parent: pid_t
    public var group: pid_t
    /// Microseconds since the epoch; 0 when it could not be read.
    public var start: Int64
    /// Whether it has a controlling terminal.
    public var hasTerminal: Bool
    /// The file it really runs, from the kernel.
    public var path: String
    /// argv, with argv[0] non-empty and consistent with the executable.
    public var arguments: [String]

    public init(pid: pid_t, parent: pid_t, group: pid_t, start: Int64 = 1, hasTerminal: Bool = true, path: String,
                arguments: [String]) {
        self.pid = pid
        self.parent = parent
        self.group = group
        self.start = start
        self.hasTerminal = hasTerminal
        self.path = path
        self.arguments = arguments
    }

    var name: String { (path as NSString).lastPathComponent }
    var argv0Name: String { ((arguments.first ?? "") as NSString).lastPathComponent }
}

/// What was captured about one terminal, all of it from one consistent look.
public struct TerminalFacts: Equatable, Sendable {
    public var app: pid_t
    public var shell: pid_t
    /// The shell's start time when the lane was launched.
    public var shellStart: Int64?
    public var foreground: pid_t
    /// The shell and everything under it.
    public var processes: [ProcessFact]
    /// The active pane of the tmux session a tmux client is attached to.
    public var pane: PaneFacts?

    public init(app: pid_t, shell: pid_t, shellStart: Int64?, foreground: pid_t, processes: [ProcessFact], pane: PaneFacts? = nil) {
        self.app = app
        self.shell = shell
        self.shellStart = shellStart
        self.foreground = foreground
        self.processes = processes
        self.pane = pane
    }
}

public struct PaneFacts: Equatable, Sendable {
    public var session: String
    /// The pane's own process and everything under it.
    public var processes: [ProcessFact]
    public var root: pid_t

    public init(session: String, root: pid_t, processes: [ProcessFact]) {
        self.session = session
        self.root = root
        self.processes = processes
    }
}

/// This Mac's identity and the registry, and nothing else: no DNS names, no
/// shortened names. Any name two entries share is not trusted.
public struct HostIdentity: Equatable, Sendable {
    /// This Mac's names: the registry's `self` and the locally set LocalHostName.
    public var thisMac: Set<String>
    /// The registry's hosts, by exact name.
    public var registry: [String]

    public init(thisMac: [String], registry: [String]) {
        self.thisMac = Set(thisMac.filter { !$0.isEmpty }.map { $0.lowercased() })
        self.registry = registry
    }

    /// Reads the registry files and the system's LocalHostName; call off the main thread.
    public static func current() -> HostIdentity {
        let registry = AgentHosts.load()
        let local = SCDynamicStoreCopyLocalHostName(nil) as String?
        return HostIdentity(thisMac: [registry?.selfName, local].compactMap { $0 }, registry: registry?.hosts.map(\.name) ?? [])
    }

    /// The other Mac a bare alias names: exactly one registry entry matches,
    /// no other entry matches it ignoring case, and it is not one of this
    /// Mac's names. Nil otherwise.
    func otherMac(alias: String) -> String? {
        guard AgentHosts.isValidName(alias), !thisMac.contains(alias.lowercased()) else { return nil }
        let same = registry.filter { $0.lowercased() == alias.lowercased() }
        guard same.count == 1, same[0] == alias else { return nil }
        return alias
    }
}

/// The one function that places a terminal's program. Everything defaults to
/// unknown.
public enum RunLocationResolver {
    /// Programs that carry a terminal to another machine.
    static let transports: Set<String> = [
        "ssh", "mosh", "mosh-client", "mosh-server", "et", "etclient", "autossh", "telnet", "rlogin", "rsh",
        "nc", "ncat", "socat", "tailscale", "sshpass", "scp", "sftp",
    ]
    static let shells: Set<String> = ["zsh", "bash", "sh", "dash", "fish"]

    public static func decide(_ facts: TerminalFacts, hint: LaunchLocation, hosts: HostIdentity) -> RunLocation {
        guard facts.shell > 0, facts.foreground > 0, facts.app > 0, let shell = facts.processes.first(where: { $0.pid == facts.shell }),
              let start = facts.shellStart, start != 0, shell.start == start,
              shell.parent == facts.app, shell.arguments.first?.isEmpty == false,
              facts.processes.allSatisfy({ !$0.path.isEmpty && $0.arguments.first?.isEmpty == false }) else { return .unknown }
        switch hint {
        case .inspect:
            return .unknown
        case .ownSSH(let executable, let arguments, let destination):
            guard facts.processes.count == 1, shell.group == facts.foreground, shell.name == "ssh",
                  shell.arguments == [executable] + arguments,
                  let name = hosts.otherMac(alias: destination) else { return .unknown }
            return .otherMac(name)
        case .local(let programs, let shellName):
            guard noTransport(facts.processes), let leader = facts.processes.first(where: { $0.pid == facts.foreground }),
                  leader.group == facts.foreground else { return .unknown }
            if programs.isEmpty {
                guard leader.pid == facts.shell, leader.name == shellName, shells.contains(leader.name) else { return .unknown }
            } else {
                guard programs.contains(leader.name), leader.pid == facts.shell || leader.parent == facts.shell else { return .unknown }
            }
            return .thisMac
        case .localTmux(let session, let tmux, let programs):
            guard noTransport(facts.processes), let leader = facts.processes.first(where: { $0.pid == facts.foreground }),
                  leader.group == facts.foreground, leader.name == (tmux as NSString).lastPathComponent,
                  leader.arguments == [tmux, "attach-session", "-t", "=" + session],
                  leader.pid == facts.shell || leader.parent == facts.shell,
                  let pane = facts.pane, pane.session == session, noTransport(pane.processes),
                  let root = pane.processes.first(where: { $0.pid == pane.root }),
                  shells.contains(root.name) || programs.contains(root.name) else { return .unknown }
            return .thisMac
        }
    }

    /// No process with a terminal, anywhere in the tree, is ssh or another
    /// transport, by the file it runs or by its argv[0].
    static func noTransport(_ processes: [ProcessFact]) -> Bool {
        !processes.contains { $0.hasTerminal && (transports.contains($0.name) || transports.contains($0.argv0Name)) }
    }
}

/// Native reading of the process table, strict about every step. Anything
/// that cannot be read, or changes while it is read, gives nil.
public enum ProcessProbe {
    struct Row: Equatable {
        var pid: pid_t, parent: pid_t, group: pid_t, start: Int64, tty: Int32
    }

    /// Every process, from the kernel, in a buffer sized to the table and
    /// retried if the table grew. Nil when the listing could not be completed.
    static func listAll() -> [Row]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        for _ in 0..<6 {
            var size = 0
            guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return nil }
            size += size / 4 + MemoryLayout<kinfo_proc>.stride * 16
            var buffer = [UInt8](repeating: 0, count: size)
            let status = buffer.withUnsafeMutableBytes { sysctl(&mib, 4, $0.baseAddress, &size, nil, 0) }
            if status != 0 {
                if errno == ENOMEM { continue }
                return nil
            }
            let stride = MemoryLayout<kinfo_proc>.stride
            guard size % stride == 0 else { return nil }
            var rows: [Row] = []
            buffer.withUnsafeBytes { raw in
                for i in 0..<(size / stride) {
                    let info = raw.load(fromByteOffset: i * stride, as: kinfo_proc.self)
                    let start = Int64(info.kp_proc.p_starttime.tv_sec) * 1_000_000 + Int64(info.kp_proc.p_starttime.tv_usec)
                    rows.append(Row(pid: info.kp_proc.p_pid, parent: info.kp_eproc.e_ppid, group: info.kp_eproc.e_pgid,
                                    start: start, tty: Int32(bitPattern: UInt32(bitPattern: info.kp_eproc.e_tdev))))
                }
            }
            return rows
        }
        return nil
    }

    static func tree(of root: pid_t, in rows: [Row]) -> [Row] {
        var wanted: Set<pid_t> = [root]
        var grew = true
        while grew {
            grew = false
            for row in rows where wanted.contains(row.parent) && row.pid != row.parent && wanted.insert(row.pid).inserted { grew = true }
        }
        return rows.filter { wanted.contains($0.pid) }
    }

    static func realPath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    /// Reads one process's facts. Nil unless the path and every argv string
    /// could be read completely.
    static func fact(_ row: Row) -> ProcessFact? {
        guard let path = realPath(row.pid), !path.isEmpty, let arguments = arguments(of: row.pid, executableName: (path as NSString).lastPathComponent) else {
            return nil
        }
        return ProcessFact(pid: row.pid, parent: row.parent, group: row.group, start: row.start,
                           hasTerminal: row.tty != -1 && row.tty != 0, path: path, arguments: arguments)
    }

    static func arguments(of pid: pid_t, executableName: String) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size < 4 << 20 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size <= buffer.count else { return nil }
        return parseArguments(Array(buffer.prefix(size)), executableName: executableName)
    }

    /// The kernel's layout: argc (a native Int32), the executable path and
    /// NUL padding, argc NUL-terminated strings, then the environment. An
    /// empty argv[0] cannot be told from the padding, so it is refused, as is
    /// an argv[0] that does not name the executable (a leading `-` marks a
    /// login shell), a count that does not fit, or an environment that is not
    /// all `NAME=value` strings.
    static func parseArguments(_ buffer: [UInt8], executableName: String) -> [String]? {
        guard buffer.count > 8 else { return nil }
        let argc = Int(buffer.withUnsafeBytes { $0.load(as: Int32.self) })
        guard argc > 0, argc <= 4096 else { return nil }
        var i = 4
        func string() -> String? {
            guard i < buffer.count else { return nil }
            var end = i
            while end < buffer.count, buffer[end] != 0 { end += 1 }
            guard end < buffer.count else { return nil }
            defer { i = end + 1 }
            return String(validatingUTF8: Array(buffer[i..<end]).map { CChar(bitPattern: $0) } + [0])
        }
        guard let exec = string(), !exec.isEmpty else { return nil }
        while i < buffer.count, buffer[i] == 0 { i += 1 }
        var arguments: [String] = []
        while arguments.count < argc {
            guard let next = string() else { return nil }
            arguments.append(next)
        }
        guard let first = arguments.first, !first.isEmpty else { return nil }
        let name = (first as NSString).lastPathComponent
        let wanted = executableName
        guard name == wanted || name.hasPrefix("-") && String(name.dropFirst()) == wanted || name == (exec as NSString).lastPathComponent else { return nil }
        while i < buffer.count {
            guard let variable = string() else { return nil }
            if variable.isEmpty { continue }
            guard let equals = variable.firstIndex(of: "="), equals != variable.startIndex else { return nil }
        }
        return arguments
    }

    /// One consistent capture of a terminal: the foreground group read
    /// before and after, the process table listed twice, every process's
    /// pid, parent, group and start time the same across both and around
    /// each argv read. Nil if anything differs, cannot be read, or the
    /// processes' count changes. Not cached.
    static func capture(shell: pid_t, shellStart: Int64?, foreground: () -> pid_t?, hint: LaunchLocation,
                        paneRoot: (String) -> pid_t? = { _ in nil }) -> TerminalFacts? {
        guard shell > 0, let before = foreground(), before > 0, let first = listAll() else { return nil }
        let mine = tree(of: shell, in: first)
        guard mine.contains(where: { $0.pid == shell }), mine.count <= 512 else { return nil }
        var facts: [ProcessFact] = []
        for row in mine {
            guard let fact = fact(row) else { return nil }
            facts.append(fact)
        }
        var pane: PaneFacts?
        var paneRows: [Row] = []
        if case .localTmux(let session, _, _) = hint, let root = paneRoot(session), root > 0 {
            paneRows = tree(of: root, in: first)
            guard paneRows.contains(where: { $0.pid == root }), paneRows.count <= 512 else { return nil }
            var paneFacts: [ProcessFact] = []
            for row in paneRows {
                guard let fact = fact(row) else { return nil }
                paneFacts.append(fact)
            }
            pane = PaneFacts(session: session, root: root, processes: paneFacts)
        }
        guard let second = listAll(), foreground() == before else { return nil }
        for row in mine + paneRows {
            guard let again = second.first(where: { $0.pid == row.pid }), again == row else { return nil }
        }
        guard tree(of: shell, in: second) == mine else { return nil }
        if let pane, tree(of: pane.root, in: second) != paneRows { return nil }
        return TerminalFacts(app: getpid(), shell: shell, shellStart: shellStart, foreground: before, processes: facts, pane: pane)
    }

    /// The start time of a process, for tying a terminal to its launch.
    static func startTime(of pid: pid_t) -> Int64? {
        listAll()?.first { $0.pid == pid }?.start
    }
}
