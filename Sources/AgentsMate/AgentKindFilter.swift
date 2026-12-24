import SwiftUI

/// The agent a sidebar row runs, as the Agent filter groups it. The list of agents comes from the rows' own agent
/// (``AgentLaneStore/laneAgent(_:)``, the one the row icon uses) and from ``LocalModels``; nothing is classified twice.
enum AgentKindFilter: String, CaseIterable, Sendable, Identifiable {
    case claude, codex, local, other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .local: "Local"
        case .other: "Other"
        }
    }

    /// The name the shared list and the saved state use.
    var sharedName: String { "agent" + rawValue.prefix(1).uppercased() + rawValue.dropFirst() }

    var help: String {
        switch self {
        case .claude: "Only rows running Claude"
        case .codex: "Only rows running Codex"
        case .local: "Only rows running an agent on a local model"
        case .other: "Only terminals and rows whose agent is not listed"
        }
    }

    /// The View menu key, with Option and Command: 1 is All.
    var shortcutKey: Character {
        switch self {
        case .claude: "2"
        case .codex: "3"
        case .local: "4"
        case .other: "5"
        }
    }

    /// Where a row falls: a local-model row is Local whatever its command, Claude and Codex by the row's agent, and
    /// everything else (a shell, Gemini, an agent nothing is known about) is Other.
    static func kind(agent: String?, isLocalModel: Bool) -> AgentKindFilter {
        if isLocalModel { return .local }
        switch AgentMark(agent: agent) {
        case .claude: return .claude
        case .codex: return .codex
        case .gemini, .shell: return .other
        }
    }

    /// Whether a row of this kind shows while `kinds` are checked; none checked shows everything.
    static func admits(_ kinds: Set<AgentKindFilter>, _ kind: AgentKindFilter) -> Bool {
        kinds.isEmpty || kinds.contains(kind)
    }

    /// "Codex only", "Claude and Codex only": what the search field says while the filter is on.
    static func summary(_ kinds: Set<AgentKindFilter>) -> String? {
        let names = allCases.filter(kinds.contains).map(\.title)
        guard !names.isEmpty else { return nil }
        let joined = names.count == 1 ? names[0] : names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        return joined + " only"
    }

    static func loaded(_ defaults: UserDefaults, keys: AgentsModeKeys) -> Set<AgentKindFilter> {
        Set(allCases.filter { defaults.bool(forKey: keys.agentFilter($0)) })
    }
}

extension AgentsModeKeys {
    func agentFilter(_ kind: AgentKindFilter) -> String { prefix + kind.sharedName }
}

extension AgentLaneStore {
    /// Which Agent filter group a row belongs to.
    func agentFilterKind(of lane: AgentLane) -> AgentKindFilter {
        let local = lane.backendID.hasPrefix(LocalModels.backendPrefix)
            || localStartAgents.contains { $0.backendID == lane.backendID && $0.isLocalModel }
        return .kind(agent: laneAgent(lane), isLocalModel: local)
    }

    /// Whether the Agent menu lists Local: a row runs on a local model, or local agents can be started here.
    var offersLocalAgentFilter: Bool {
        sidebarLanes.contains { agentFilterKind(of: $0) == .local } || !localModelAgents(at: .thisMac).isEmpty
    }

    /// The Agent filter as saved.
    var agentFilterKinds: Set<AgentKindFilter> { AgentKindFilter.loaded(defaults, keys: keys) }

    /// Check or uncheck one kind. Used by the View menu and the filter button, which read the same saved values.
    func setAgentFilter(_ kind: AgentKindFilter, _ on: Bool) { defaults.set(on, forKey: keys.agentFilter(kind)) }

    /// All: clear every kind.
    func clearAgentFilter() { for kind in AgentKindFilter.allCases { setAgentFilter(kind, false) } }
}
