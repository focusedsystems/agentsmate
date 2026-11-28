import Foundation

/// What kind of launch the app made, as far as the app itself knows. This is
/// where a lane was configured to go, not proof of where its program runs.
public enum PasteRoute: Equatable, Sendable {
    /// A login shell, a plain program, or a local tmux or Claude attach.
    case local
    /// The app's own ssh, to exactly this destination.
    case ssh(alias: String)
    /// A wrapper that picks a host from the environment the process gets.
    case hostWrapper(HostWrapper)
    /// Anything else, a wrapper script included.
    case uncertain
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
    case none
    case broken
    case valid(AgentHosts)
}

extension AgentHosts {
    /// No registry files, a registry that is usable by the wrappers' own
    /// rule (this Mac named in it, exactly one hub), or a broken one.
    static func state(in directory: URL = AgentHosts.defaultDirectory) -> RegistryState {
        let fm = FileManager.default
        let hasConf = fm.fileExists(atPath: directory.appendingPathComponent("hosts.conf").path)
        let hasSelf = fm.fileExists(atPath: directory.appendingPathComponent("self").path)
        if !hasConf && !hasSelf { return .none }
        guard let registry = load(from: directory), registry.hosts.contains(where: { $0.name == registry.selfName }),
              registry.hosts.filter({ $0.role == .hub }).count == 1 else { return .broken }
        return .valid(registry)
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
            return PasteConfiguration(mode: .broken, target: route == .local ? .thisMac : .uncertain, generation: generation)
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
        if alias == registry.selfName { return registry.hosts.first { $0.name == alias }?.platform?.lowercased() == "mac" ? .thisMac : .uncertain }
        let matches = registry.hosts.filter { $0.name == alias }
        guard matches.count == 1, matches[0].platform?.lowercased() == "mac",
              !registry.hosts.contains(where: { $0.name != alias && $0.name.lowercased() == alias.lowercased() }) else { return .uncertain }
        return .registryMac(alias)
    }
}
