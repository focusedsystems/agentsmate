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
        /// Other names for the same machine, a fourth column of comma-separated
        /// names (`mac-desktop hub mac mac-desktop.example.net`). They are exact
        /// names, each as valid as a host name.
        public var aliases: [String]
        public var id: String { name }

        public init(name: String, role: Role, platform: String? = nil, aliases: [String] = []) {
            self.name = name
            self.role = role
            self.platform = platform
            self.aliases = aliases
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
            let aliases = fields.count > 3 ? fields[3].split(separator: ",").map(String.init).filter(isValidName) : []
            hosts.append(Host(name: fields[0], role: role, platform: fields.count > 2 ? fields[2] : nil, aliases: aliases))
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

    /// The names this Mac answers to, worked out without waiting for anything:
    /// the kernel's host name and that name without its domain, and the Bonjour
    /// name (`LocalHostName`) with and without `.local` and the user-facing
    /// name (`ComputerName`) as the system configuration daemon last gave them
    /// to this app, which are kept in its defaults. The name the hosts
    /// registry gives this Mac is added by ``localNames(registry:)``.
    ///
    /// No name is looked up on the network, and nothing here waits. An earlier
    /// version asked `ProcessInfo.hostName`, which reverse-resolves this Mac's
    /// addresses and waits for the answer with no timeout of its own; it took
    /// seconds when a resolver did not answer, and the name it returned was
    /// whichever reverse answer came first (a `.local` name, a tailnet name, an
    /// internet provider's name), so the set changed from one launch to the next.
    ///
    /// The set is fixed at first use and never changes during a run. The
    /// system names are fetched on a background thread and written to the
    /// defaults for the next launch only, never merged into the set in use:
    /// the first launch of an app lacks them, and renaming the computer shows
    /// in the next launch (the kernel name changes at once). The registry name
    /// is the same in every app, so it is the one name the apps agree on.
    public static let thisMacNames: Set<String> = computeThisMacNames()

    /// The defaults key for the system names last fetched.
    static let systemNamesKey = "agentsmate.thisMac.systemNames"

    static func computeThisMacNames(kernelName: () -> String = kernelHostName,
                                    defaults: UserDefaults = .standard,
                                    lookup: @Sendable @escaping () -> [String] = systemConfigurationNames,
                                    background: (@escaping @Sendable () -> Void) -> Void = { DispatchQueue.global(qos: .utility).async(execute: $0) }) -> Set<String> {
        let stored = sanitisedStoredNames(defaults.stringArray(forKey: systemNamesKey) ?? [])
        var names: Set<String> = []
        for raw in [kernelName()] + stored where !raw.isEmpty {
            names.insert(raw)
            if let short = raw.split(separator: ".").first { names.insert(String(short)) }
        }
        nonisolated(unsafe) let defaults = defaults
        background {
            let found = lookup()
            if !found.isEmpty, found != stored { defaults.set(found, forKey: systemNamesKey) }
        }
        return names
    }

    /// What may be kept of the stored system names. Another process running as
    /// the user can write to the defaults, so the value is not trusted: at most
    /// four names, each at most 100 characters and made of letters, digits,
    /// spaces, hyphens, dots, underscores and apostrophes, which is what a
    /// computer name and a Bonjour name are made of. Anything else is dropped.
    /// ``localNames(registry:names:)`` then drops a name that is another
    /// registry host's.
    static func sanitisedStoredNames(_ stored: [String]) -> [String] {
        stored.prefix(4).filter { name in
            !name.isEmpty && name.count <= 100
                && name.allSatisfy { $0.isLetter || $0.isNumber || " -._'\u{2019}".contains($0) }
        }
    }

    /// `gethostname`: a read of the kernel's own host name. It does no lookup.
    static func kernelHostName() -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count - 1) == 0 else { return "" }
        return String(cString: buffer)
    }

    /// The computer name and the local host name, with `.local`, from the
    /// system configuration daemon. Both come from its store in memory, with
    /// no network. The calls take no timeout, so this is only called from a
    /// background thread.
    @Sendable static func systemConfigurationNames() -> [String] {
        var found: [String] = []
        if let computer = SCDynamicStoreCopyComputerName(nil, nil) as String? { found.append(computer) }
        if let local = SCDynamicStoreCopyLocalHostName(nil) as String? { found.append(local); found.append(local + ".local") }
        return found
    }

    /// The names the registry gives this Mac: its name in `self` and the
    /// aliases on its line in `hosts.conf`.
    public var selfNames: Set<String> {
        Set([selfName] + (hosts.first { $0.name.lowercased() == selfName.lowercased() }?.aliases ?? []))
    }

    /// Every name that means this Mac: ``thisMacNames`` and the names the
    /// hosts registry gives it. A local name that is another registry host's
    /// name or alias, or whose first label is, is left out, so a value written
    /// into the stored names cannot make another Mac this one.
    public static func localNames(registry: AgentHosts? = loadCached(), names: Set<String> = thisMacNames) -> Set<String> {
        guard let registry else { return names }
        let mine = registry.selfNames
        let mineLowered = Set(mine.map { $0.lowercased() })
        let others = Set(registry.hosts.filter { $0.name.lowercased() != registry.selfName.lowercased() }
            .flatMap { [$0.name] + $0.aliases }.map { $0.lowercased() })
        let kept = names.filter { name in
            let lowered = name.lowercased()
            if mineLowered.contains(lowered) { return true }
            if others.contains(lowered) { return false }
            if lowered.contains("."), let first = lowered.split(separator: ".").first, others.contains(String(first)) { return false }
            return true
        }
        return kept.union(mine)
    }

    /// Whether `host` names this Mac. Every place that asks uses this, so
    /// they cannot disagree.
    ///
    /// A host matches when it is one of `names` (this Mac's own names and the
    /// registry's names for it, aliases included), ignoring case. It also
    /// matches when it is the registry name with one of the two domains a
    /// Mac's own name legitimately appears under: `.local`, and a tailnet,
    /// which ends in `.ts.net`. That is the registry name only. Under any
    /// other domain a name is another machine unless it is written out in the
    /// registry as an alias: `registry-name.other.example` may be a different
    /// machine, and a lane meant for it must not be started, stopped or
    /// resumed here. The kernel and computer names are generic, so they match
    /// exactly and their first labels match nothing: a Mac called `MacBook-Pro`
    /// does not make `macbook-pro.example.net` this Mac.
    public static func namesThisMac(_ host: String?, names: Set<String>, registryNames: Set<String>) -> Bool {
        guard let host, !host.isEmpty else { return false }
        let lowered = host.lowercased()
        if names.contains(where: { $0.lowercased() == lowered }) { return true }
        let bare = LaneRunsOn.bare(lowered)
        guard let dot = bare.firstIndex(of: ".") else { return false }
        let rest = bare[dot...]
        guard rest == ".local" || rest.hasSuffix(".ts.net") else { return false }
        return registryNames.contains { $0.lowercased() == String(bare[..<dot]) }
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cached: [URL: (stamp: [Stamp], registry: AgentHosts)] = [:]

    private struct Stamp: Equatable { var modified: Date; var size: Int }

    private static func stamp(_ url: URL) -> Stamp? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modified = values.contentModificationDate, let size = values.fileSize else { return nil }
        return Stamp(modified: modified, size: size)
    }

    /// The registry in `directory`, read from the two files only when one of
    /// them has changed since the last read (its modification time or size; a
    /// rewrite that keeps both is not seen until one of them changes), so a launch that needs it in
    /// several places reads them once and a registry written, or a `self`
    /// changed, while an app runs is seen on the next ask. A missing registry
    /// is not remembered.
    public static func loadCached(from directory: URL = defaultDirectory) -> AgentHosts? {
        let stamps = ["hosts.conf", "self"].map { stamp(directory.appendingPathComponent($0)) }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let known = stamps.compactMap({ $0 }) as [Stamp]?, known.count == 2 else {
            cached[directory] = nil
            return nil
        }
        if let hit = cached[directory], hit.stamp == known { return hit.registry }
        guard let registry = load(from: directory) else {
            cached[directory] = nil
            return nil
        }
        cached[directory] = (known, registry)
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
