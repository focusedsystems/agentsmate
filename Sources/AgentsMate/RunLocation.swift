import Foundation
import Darwin

/// Which Mac a terminal's program runs on.
///
/// There are three answers, and the third is never the first: a lane that
/// cannot be placed is `unknown`, not "this Mac". Anything that sends data to
/// a Mac, or lets one Mac's clipboard be read, acts on `thisMac` or
/// `otherMac` only.
public enum RunLocation: Equatable, Sendable {
    case thisMac
    /// A known other Mac, by its name in the hosts registry, or by the ssh
    /// destination the app itself launched.
    case otherMac(String)
    case unknown
}

/// What a launch says about where its program runs, set by the code that
/// builds the command. `inspect` means the command may start something else
/// (a wrapper script), so the running processes decide.
public enum LaunchLocation: Equatable, Sendable {
    /// The app's own `ssh` to this destination replaces the shell.
    case otherMac(String)
    case inspect
}

/// One process, as the resolver needs it.
public struct ProcessEntry: Equatable, Sendable {
    public var pid: pid_t
    public var parent: pid_t
    public var group: pid_t
    /// The path the process was started from.
    public var executable: String
    /// argv, including argv[0].
    public var arguments: [String]

    public init(pid: pid_t, parent: pid_t, group: pid_t, executable: String, arguments: [String]) {
        self.pid = pid
        self.parent = parent
        self.group = group
        self.executable = executable
        self.arguments = arguments
    }

    var name: String { (executable as NSString).lastPathComponent }
}

/// The names this Mac answers to and the other Macs the registry lists.
public struct HostIdentity: Equatable, Sendable {
    /// Lower-cased names of this Mac, including its registry name.
    public var thisMac: Set<String>
    /// The other Macs and machines the registry lists, by exact name.
    public var registry: [String]

    public init(thisMac: Set<String>, registry: [String]) {
        self.thisMac = Set(thisMac.map { $0.lowercased() })
        self.registry = registry
    }

    /// From the registry files and this Mac's own names. Reads files; call
    /// off the main thread.
    public static func current() -> HostIdentity {
        let registry = AgentHosts.load()
        return HostIdentity(thisMac: AgentHosts.thisMacNames.union(registry.map { [$0.selfName] } ?? []),
                            registry: registry?.hosts.map(\.name) ?? [])
    }

    /// Where an ssh destination is: this Mac for one of its own names, the
    /// registry entry's name for a bare alias that matches exactly one
    /// entry, nil for anything else.
    func place(alias: String) -> RunLocation? {
        if thisMac.contains(alias.lowercased()) { return .thisMac }
        let matches = registry.filter { $0 == alias }
        return matches.count == 1 ? .otherMac(matches[0]) : nil
    }

    /// Where the destination of an ssh the app launched is. A user prefix is
    /// dropped; a destination that is not this Mac stays as given.
    func place(destination: String) -> RunLocation {
        let bare = destination.split(separator: "@").last.map(String.init) ?? destination
        if thisMac.contains(bare.lowercased()) { return .thisMac }
        return .otherMac(destination)
    }
}

/// A strict reading of an ssh command line. Anything it does not fully
/// understand is rejected, because the destination is only worth trusting
/// when nothing else on the line can change where the connection ends up.
public enum SSHInvocation {
    public struct Parsed: Equatable, Sendable {
        public var destination: String
        public var hasRemoteCommand: Bool
        /// Whether ssh asks for a terminal: -t, or no command and no -T.
        public var interactive: Bool
        /// The words of the remote command, for a nested hop check.
        public var remoteCommand: [String]
    }

    private static let plainFlags = Set("46AaCgKkNnqsvXxYy")
    /// `-o` keys that cannot change the destination or run something.
    private static let safeOptions: Set<String> = [
        "connecttimeout", "batchmode", "serveraliveinterval", "serveralivecountmax", "requesttty",
        "loglevel", "forwardagent", "stricthostkeychecking", "tcpkeepalive", "connectionattempts",
        "controlmaster", "controlpath", "controlpersist", "user", "compression", "identitiesonly",
    ]

    /// `arguments` is the whole argv, `ssh` first. Nil for anything
    /// ambiguous: `-J`, `-W`, `-F`, `-p`, forwards, `ProxyCommand`,
    /// `HostName`, an unknown option, a missing destination, or a
    /// destination that is not a bare alias (`user@host` is not accepted).
    public static func parse(_ arguments: [String]) -> Parsed? {
        guard arguments.count >= 2 else { return nil }
        var i = 1
        var destination: String?
        var tty = false, noTTY = false
        var command: [String] = []
        var optionsEnded = false
        while i < arguments.count {
            let word = arguments[i]
            if destination != nil, optionsEnded || !isOption(word) {
                command = Array(arguments[i...])
                break
            }
            if word == "--" {
                optionsEnded = true
                i += 1
                continue
            }
            if !optionsEnded, isOption(word) {
                let flags = Array(word.dropFirst())
                var k = 0
                while k < flags.count {
                    let flag = flags[k]
                    if flag == "t" { tty = true }
                    else if flag == "T" { noTTY = true }
                    else if plainFlags.contains(flag) {}
                    else if flag == "o" || flag == "i" || flag == "l" {
                        let attached = String(flags[(k + 1)...])
                        let value: String
                        if attached.isEmpty {
                            i += 1
                            guard i < arguments.count else { return nil }
                            value = arguments[i]
                        } else {
                            value = attached
                        }
                        if flag == "o", !acceptsOption(value) { return nil }
                        k = flags.count
                        continue
                    } else {
                        return nil
                    }
                    k += 1
                }
                i += 1
                continue
            }
            destination = word
            i += 1
        }
        guard let destination, AgentHosts.isValidName(destination) else { return nil }
        return Parsed(destination: destination, hasRemoteCommand: !command.isEmpty,
                      interactive: !noTTY && (tty || command.isEmpty), remoteCommand: command)
    }

    private static func isOption(_ word: String) -> Bool { word.count > 1 && word.hasPrefix("-") }

    private static func acceptsOption(_ value: String) -> Bool {
        let parts = value.split(separator: "=", maxSplits: 1).map(String.init)
        let key = parts.first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        guard parts.count == 2 || value.contains(" ") else { return false }
        return safeOptions.contains(key.split(separator: " ").first.map(String.init) ?? key)
    }
}

/// Works out where a terminal's program runs from what is running under it.
public enum RunLocationResolver {
    /// Programs that carry a terminal to another machine other than ssh. A
    /// terminal with one of these in front is not on this Mac.
    static let otherTransports: Set<String> = [
        "mosh", "mosh-client", "mosh-server", "et", "etclient", "autossh", "telnet", "rlogin", "rsh",
        "nc", "ncat", "socat", "tailscale", "sshpass", "ssh-agent-proxy",
    ]

    /// - Parameters:
    ///   - shell: the process the terminal started.
    ///   - foreground: the terminal's foreground process group, nil when unreadable.
    ///   - processes: that process and everything under it.
    public static func resolve(shell: pid_t, foreground: pid_t?, processes: [ProcessEntry],
                               hosts: HostIdentity) -> RunLocation {
        guard shell > 0, let foreground, foreground > 0 else { return .unknown }
        let tree = descendants(of: shell, in: processes)
        let front = tree.filter { $0.group == foreground }
        guard !front.isEmpty else { return .unknown }
        if front.contains(where: { otherTransports.contains($0.name) }) { return .unknown }
        let ssh = front.filter { $0.name == "ssh" }
        // A background ssh (a helper, a control master) is not the program
        // on this terminal, but one with a ProxyCommand is a child of an
        // ssh in front, which is checked below.
        guard !ssh.isEmpty else { return .thisMac }
        guard ssh.count == 1, let only = ssh.first else { return .unknown }
        // Nested or helper processes under the ssh: ProxyCommand, a second hop.
        guard !processes.contains(where: { $0.parent == only.pid }) else { return .unknown }
        guard let parsed = SSHInvocation.parse(only.arguments), parsed.interactive else { return .unknown }
        // A hop started by the remote command: the program is not on the destination.
        if parsed.remoteCommand.contains(where: { word in
            word.split(whereSeparator: { " ;|&()\"'".contains($0) })
                .contains { ["ssh", "mosh", "mosh-client", "telnet"].contains(($0 as NSString).lastPathComponent) }
        }) { return .unknown }
        return hosts.place(alias: parsed.destination) ?? .unknown
    }

    static func descendants(of root: pid_t, in processes: [ProcessEntry]) -> [ProcessEntry] {
        var wanted: Set<pid_t> = [root]
        var grew = true
        while grew {
            grew = false
            for process in processes where wanted.contains(process.parent) && wanted.insert(process.pid).inserted { grew = true }
        }
        return processes.filter { wanted.contains($0.pid) }
    }

    /// The answer for a launch: its own ssh destination when it says one,
    /// else what the running processes show.
    public static func resolve(hint: LaunchLocation, shell: pid_t, foreground: pid_t?, processes: [ProcessEntry],
                               hosts: HostIdentity) -> RunLocation {
        if case .otherMac(let destination) = hint {
            // The app's own ssh replaced the shell. If it has ended and the
            // shell came back, the processes say so.
            let place = hosts.place(destination: destination)
            guard place != .thisMac else { return .thisMac }
            let tree = descendants(of: shell, in: processes)
            let live = tree.contains { $0.name == "ssh" && ($0.group == foreground) }
            return live ? place : .unknown
        }
        return resolve(shell: shell, foreground: foreground, processes: processes, hosts: hosts)
    }
}

/// Reads the process table natively, off the main thread, with a short cache
/// so several lanes asking in the same moment share one listing.
public final class ProcessTable: @unchecked Sendable {
    public static let shared = ProcessTable()

    struct Basic { var pid: pid_t; var parent: pid_t; var group: pid_t }

    private let lock = NSLock()
    private var cached: (at: Date, rows: [Basic])?
    private let maximumAge: TimeInterval = 1.5

    /// `root` and everything under it, with arguments. Empty when it is gone.
    public func tree(of root: pid_t) -> [ProcessEntry] {
        let rows = basicRows()
        var wanted: Set<pid_t> = [root]
        var grew = true
        while grew {
            grew = false
            for row in rows where wanted.contains(row.parent) && wanted.insert(row.pid).inserted { grew = true }
        }
        return rows.filter { wanted.contains($0.pid) }.compactMap { row in
            guard let (executable, arguments) = Self.arguments(of: row.pid) else { return nil }
            return ProcessEntry(pid: row.pid, parent: row.parent, group: row.group, executable: executable, arguments: arguments)
        }
    }

    private func basicRows() -> [Basic] {
        lock.lock(); defer { lock.unlock() }
        if let cached, Date().timeIntervalSince(cached.at) < maximumAge { return cached.rows }
        var pids = [pid_t](repeating: 0, count: 4096)
        let bytes = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        let count = max(0, min(Int(bytes), pids.count))
        var rows: [Basic] = []
        for pid in pids.prefix(count) where pid > 0 {
            var info = proc_bsdinfo()
            let size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
            guard size == Int32(MemoryLayout<proc_bsdinfo>.size) else { continue }
            rows.append(Basic(pid: pid, parent: pid_t(info.pbi_ppid), group: pid_t(info.pbi_pgid)))
        }
        cached = (Date(), rows)
        return rows
    }

    /// The executable path and argv of a process, from KERN_PROCARGS2.
    static func arguments(of pid: pid_t) -> (String, [String])? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size < 1 << 20 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return parseProcessArguments(Array(buffer.prefix(size)))
    }

    static func parseProcessArguments(_ buffer: [UInt8]) -> (String, [String])? {
        guard buffer.count > 4 else { return nil }
        let argc = Int(buffer[0]) | Int(buffer[1]) << 8 | Int(buffer[2]) << 16 | Int(buffer[3]) << 24
        var i = 4
        func string() -> String {
            var end = i
            while end < buffer.count, buffer[end] != 0 { end += 1 }
            defer { i = end }
            return String(decoding: buffer[i..<end], as: UTF8.self)
        }
        let executable = string()
        while i < buffer.count, buffer[i] == 0 { i += 1 }
        var arguments: [String] = []
        while arguments.count < argc, i < buffer.count {
            arguments.append(string())
            i += 1
        }
        return (executable, arguments)
    }
}
