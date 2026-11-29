import Foundation

/// What kind of launch the app made, as far as the app itself knows. This is
/// where a lane was configured to go, not proof of where its program runs.
public enum PasteRoute: Equatable, Sendable {
    /// Runs on this Mac, for the stated reason. A launch is only ever local
    /// through one of these explicit proofs; anything new is `uncertain`.
    case local(LocalProof)
    /// The app's own ssh, to exactly this destination.
    case ssh(alias: String)
    /// A wrapper that picks a host from the environment the process gets.
    case hostWrapper(HostWrapper)
    /// Anything else, a wrapper script included.
    case uncertain
}

/// Why a launch is certain to run on this Mac.
public enum LocalProof: String, Equatable, Sendable {
    /// The login shell itself.
    case shell
    /// An attach built by the app with no fallback: `exec tmux attach-session`
    /// or `exec claude attach`. The program name is resolved by the login
    /// shell, so a profile that shadows it is outside this proof.
    case exactAttach
    /// A plain program named by the lane's command, not a wrapper, and
    /// whose launch has no fallback. Same remark about the login shell.
    case plainProgram
    /// A Claude background session started or attached here.
    case claudeBackground
}

/// The wrappers that choose a host from `CLAUDE_REMOTE_HOST` or
/// `CODEX_REMOTE_HOST`, a marker in the workspace name, or the registry's hub.
public enum HostWrapper: Equatable, Sendable {
    case claude, codex

    /// The wrapper a command's first word names, if any.
    static func named(by command: String) -> HostWrapper? {
        guard let word = command.split(whereSeparator: { $0 == " " || $0 == "\t" }).first else { return nil }
        switch (String(word) as NSString).lastPathComponent {
        case "claude-remote": return .claude
        case "codex-remote": return .codex
        default: return nil
        }
    }
}

extension PasteRoute {
    var isLocal: Bool { if case .local = self { true } else { false } }
}

/// How this Mac relates to the hosts registry, which decides how an image
/// paste behaves.
public enum PasteMode: Equatable, Sendable {
    /// No registry: images paste exactly as they always did.
    case legacy
    /// A registry that does not parse or does not name this Mac.
    case broken
    /// A valid registry whose hub is another Mac.
    case client
    /// A valid registry whose hub is this Mac.
    case hub
}

/// Where an image paste is configured to go for one launch of one terminal.
enum PasteTarget: Equatable, Sendable {
    case thisMac
    /// A registry Mac (a Mac by platform) that is not this one.
    case registryMac(String)
    case uncertain
}

/// The mode and target of one launch, saved with its generation. Never
/// recomputed from a label or a later edit.
struct PasteConfiguration: Equatable, Sendable {
    var mode: PasteMode
    var target: PasteTarget
    var generation: Int

    static let legacy = PasteConfiguration(mode: .legacy, target: .uncertain, generation: 0)
}

enum RegistryState: Equatable {
    var isBroken: Bool { self == .broken }
    case none
    case broken
    case valid(AgentHosts)
}

extension AgentHosts {
    /// No registry files, a registry that is usable by the wrappers' own
    /// rule (this Mac named in it, exactly one hub), or a broken one.
    static func state(in directory: URL = AgentHosts.defaultDirectory, environment: [String: String] = ProcessInfo.processInfo.environment) -> RegistryState {
        let fm = FileManager.default
        let hasConf = fm.fileExists(atPath: directory.appendingPathComponent("hosts.conf").path)
        let hasSelf = fm.fileExists(atPath: directory.appendingPathComponent("self").path)
        if !hasConf && !hasSelf { return .none }
        // The wrappers read their registry from AGENT_HOSTS_DIR when it is set;
        // the app does not, so with registry files here the two could disagree.
        if let dir = environment["AGENT_HOSTS_DIR"], !dir.isEmpty { return .broken }
        guard strictConf(directory), let registry = load(from: directory), registry.hosts.contains(where: { $0.name == registry.selfName }),
              registry.hosts.filter({ $0.role == .hub }).count == 1 else { return .broken }
        return .valid(registry)
    }
}

extension AgentHosts {
    /// The wrappers read `hosts.conf` more strictly than the app: a line is
    /// `name role platform` with at least three fields, roles and platforms in
    /// lower case, `#` only as a whole-line comment, and `self` holds the name
    /// on its first line. A file the app would accept but a wrapper would not
    /// is broken, so the two never disagree about where a lane goes.
    static func strictConf(_ directory: URL) -> Bool {
        guard let conf = try? String(contentsOf: directory.appendingPathComponent("hosts.conf"), encoding: .utf8),
              let me = try? String(contentsOf: directory.appendingPathComponent("self"), encoding: .utf8),
              !conf.unicodeScalars.contains("\r"), !me.unicodeScalars.contains("\r"),
              let firstLine = me.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).first,
              firstLine.trimmingCharacters(in: .whitespaces) == String(firstLine), !firstLine.isEmpty else { return false }
        for raw in conf.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.contains("#") { return false }
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard fields.count >= 3, fields[1] == fields[1].lowercased(), fields[2] == fields[2].lowercased() else { return false }
        }
        return true
    }
}

enum PasteTargets {
    static let winMarkers = ["(win)", "(windows)"]

    /// The configuration for a launch. `environment` is what the process
    /// really gets; `command` is the wrapper command line.
    static func resolve(route: PasteRoute, environment: [String: String], command: String,
                        state: RegistryState, generation: Int) -> PasteConfiguration {
        switch state {
        case .none:
            return PasteConfiguration(mode: .legacy, target: .uncertain, generation: generation)
        case .broken:
            return PasteConfiguration(mode: .broken, target: (route.isLocal ? .thisMac : .uncertain), generation: generation)
        case .valid(let registry):
            let mode: PasteMode = registry.isHub ? .hub : .client
            return PasteConfiguration(mode: mode, target: target(route, environment, command, registry), generation: generation)
        }
    }

    private static func target(_ route: PasteRoute, _ environment: [String: String], _ command: String, _ registry: AgentHosts) -> PasteTarget {
        switch route {
        case .local:
            return .thisMac
        case .uncertain:
            return .uncertain
        case .ssh(let alias):
            return place(alias, registry)
        case .hostWrapper(let wrapper):
            // The wrapper reads its registry from AGENT_HOSTS_DIR when set; the app does not.
            if let dir = environment["AGENT_HOSTS_DIR"], !dir.isEmpty { return .uncertain }
            let words = command.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            if words.contains(where: { $0 == "--resume" || $0.hasPrefix("--resume=") || $0 == "-r" || $0 == "resume" }) { return .uncertain }
            func value(_ key: String) -> String? { environment[key].flatMap { $0.isEmpty ? nil : $0 } }
            let explicit: String? = wrapper == .codex ? (value("CODEX_REMOTE_HOST") ?? value("CLAUDE_REMOTE_HOST")) : value("CLAUDE_REMOTE_HOST")
            if let explicit { return place(explicit, registry) }
            let name = (environment["CMUX_WORKSPACE_NAME"] ?? "").lowercased()
            if winMarkers.contains(where: { name.contains($0) }) { return .uncertain }
            return registry.hub.map { place($0.name, registry) } ?? .uncertain
        }
    }

    /// A bare alias: this Mac's own name is this Mac; one registry entry whose
    /// platform is `mac` is that Mac; anything else is uncertain.
    private static func place(_ alias: String, _ registry: AgentHosts) -> PasteTarget {
        guard AgentHosts.isValidName(alias) else { return .uncertain }
        if alias == registry.selfName { return registry.hosts.first { $0.name == alias }?.platform == "mac" ? .thisMac : .uncertain }
        let matches = registry.hosts.filter { $0.name == alias }
        guard matches.count == 1, matches[0].platform == "mac",
              !registry.hosts.contains(where: { $0.name != alias && $0.name.lowercased() == alias.lowercased() }) else { return .uncertain }
        return .registryMac(alias)
    }
}
