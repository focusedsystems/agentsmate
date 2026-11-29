import Foundation
import SystemConfiguration

/// The Macs (and other machines) that open agent apps or run lanes, as
/// `~/.config/agent-hosts/hosts.conf` lists them, and which one this is.
///
/// `hosts.conf` has one host per line, `#` starting a comment:
///
///     # name     role    platform
///     hub-mac    hub     mac
///     laptop     client  mac
///     mini-1     lane    mac
///
/// A name is an ssh host alias every machine can reach. `self` in the same
/// folder holds this machine's name. AgentsMate only reads these files;
/// with either missing, lanes stay per-Mac as before.
public struct AgentHosts: Equatable, Sendable {
    public enum Role: String, Sendable, CaseIterable {
        /// Holds the shared lane lists and runs lanes by default. Exactly one.
        case hub
        /// Can run lanes.
        case lane
        /// Opens apps and attaches; never runs lanes.
        case client
    }

    public struct Host: Equatable, Sendable, Identifiable {
        public var name: String
        public var role: Role
        public var platform: String?
        public var id: String { name }

        public init(name: String, role: Role, platform: String? = nil) {
            self.name = name
            self.role = role
            self.platform = platform
        }

        /// Whether a lane can be sent to run here.
        public var runsLanes: Bool { role != .client }
    }

    public var hosts: [Host]
    /// This machine's name, from `self`.
    public var selfName: String

    public init(hosts: [Host], selfName: String) {
        self.hosts = hosts
        self.selfName = selfName
    }

    /// `~/.config/agent-hosts`.
    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/agent-hosts", isDirectory: true)
    }

    /// The registry in `directory`, or nil when `hosts.conf` or `self` is
    /// missing or empty, or no host is the hub.
    public static func load(from directory: URL = defaultDirectory) -> AgentHosts? {
        guard let conf = try? String(contentsOf: directory.appendingPathComponent("hosts.conf"), encoding: .utf8),
              let me = try? String(contentsOf: directory.appendingPathComponent("self"), encoding: .utf8) else { return nil }
        let selfName = me.split(whereSeparator: \.isNewline).lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        guard !selfName.isEmpty else { return nil }
        let registry = AgentHosts(hosts: parse(conf), selfName: selfName)
        return registry.hub == nil ? nil : registry
    }

    /// The hosts in a `hosts.conf`. Lines with an unknown role, or a name
    /// that is not a plain ssh alias, are skipped.
    public static func parse(_ text: String) -> [Host] {
        var hosts: [Host] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard fields.count >= 2, isValidName(fields[0]), let role = Role(rawValue: fields[1].lowercased()),
                  !hosts.contains(where: { $0.name == fields[0] }) else { continue }
            hosts.append(Host(name: fields[0], role: role, platform: fields.count > 2 ? fields[2] : nil))
        }
        return hosts
    }

    /// A name safe to hand ssh as a destination and to put in an
    /// environment variable: letters, digits, `.`, `-` and `_`, not
    /// starting with `-`.
    public static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("-")
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }

    /// The names this Mac answers to, from sources that are local to it: the
    /// kernel's host name and that name without its domain, the Bonjour name
    /// (`LocalHostName`) with and without `.local`, and the Mac's user-facing
    /// name (`ComputerName`). The name the hosts registry gives this Mac is
    /// added by ``localNames(registry:)``.
    ///
    /// No name is looked up on the network. An earlier version asked
    /// `ProcessInfo.hostName`, which reverse-resolves this Mac's addresses and
    /// waits for the answer with no timeout of its own; it took seconds when a
    /// resolver did not answer, and the name it returned was whichever reverse
    /// answer came first (a `.local` name, a tailnet name, an internet
    /// provider's name), so the set changed from one launch to the next.
    ///
    /// Worked out once, on first use, and never changed afterwards, so an
    /// answer the app has acted on does not flip.
    public static let thisMacNames: Set<String> = computeThisMacNames()

    /// How long the system configuration lookups may take before they are
    /// left out of ``thisMacNames`` for good.
    static let systemNamesTimeout: TimeInterval = 1

    static func computeThisMacNames(kernelName: () -> String = kernelHostName,
                                    systemNames: @Sendable @escaping () -> [String] = systemConfigurationNames,
                                    timeout: TimeInterval = systemNamesTimeout) -> Set<String> {
        var names: Set<String> = []
        for raw in [kernelName()] + boundedSystemNames(systemNames, timeout: timeout) where !raw.isEmpty {
            names.insert(raw)
            if let short = raw.split(separator: ".").first { names.insert(String(short)) }
        }
        return names
    }

    /// `gethostname`: a read of the kernel's own host name. It does no lookup.
    static func kernelHostName() -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count - 1) == 0 else { return "" }
        return String(cString: buffer)
    }

    /// The computer name and the local host name, with `.local`, from the
    /// system configuration daemon. Both come from its store in memory, with
    /// no network. The calls take no timeout and wait for the daemon's answer.
    @Sendable static func systemConfigurationNames() -> [String] {
        var found: [String] = []
        if let computer = SCDynamicStoreCopyComputerName(nil, nil) as String? { found.append(computer) }
        if let local = SCDynamicStoreCopyLocalHostName(nil) as String? { found.append(local); found.append(local + ".local") }
        return found
    }

    private final class SystemNamesBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: [String] = []
        func set(_ names: [String]) { lock.lock(); value = names; lock.unlock() }
        var names: [String] { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// Runs the system configuration lookups off the calling thread and waits
    /// at most `timeout` for them. An answer that comes later is dropped, not
    /// merged in, so the set never changes after it is first worked out.
    private static func boundedSystemNames(_ lookup: @Sendable @escaping () -> [String], timeout: TimeInterval) -> [String] {
        let box = SystemNamesBox()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            box.set(lookup())
            done.signal()
        }
        return done.wait(timeout: .now() + timeout) == .success ? box.names : []
    }

    /// Every name that means this Mac: ``thisMacNames`` and the name the
    /// hosts registry gives it.
    public static func localNames(registry: AgentHosts? = loadCached(), names: Set<String> = thisMacNames) -> Set<String> {
        names.union(registry.map { [$0.selfName] } ?? [])
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cached: (at: Date, registry: AgentHosts?)?

    /// The registry in ``defaultDirectory``, read at most once every `maxAge`
    /// seconds however many callers ask, so a launch that needs it in several
    /// places reads the two files once, and a registry written while an app
    /// runs is still seen soon after.
    public static func loadCached(maxAge: TimeInterval = 2) -> AgentHosts? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cached, Date().timeIntervalSince(cached.at) < maxAge { return cached.registry }
        let registry = load()
        cached = (Date(), registry)
        return registry
    }

    /// The first host with role hub.
    public var hub: Host? { hosts.first { $0.role == .hub } }

    /// Whether this machine is the hub.
    public var isHub: Bool { hub?.name == selfName }

    /// The hosts a lane can run on, the hub first.
    public var laneHosts: [Host] {
        hosts.filter { $0.role == .hub } + hosts.filter { $0.role == .lane }
    }
}
