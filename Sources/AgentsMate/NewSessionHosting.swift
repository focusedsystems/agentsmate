import Foundation

/// Where a new Claude or Codex session is hosted. The New Session menus never
/// offer this: they say Claude, Codex or Terminal, and the person's choice here
/// (Settings, New Sessions) decides how the session is kept.
public enum LaneHosting: String, CaseIterable, Codable, Sendable {
    /// Claude as a background session and Codex in a tmux session; where the app
    /// has no such backend, a persistent one, then the agent run directly.
    case automatic
    /// A Claude Code background session. Claude only.
    case background
    /// A persistent terminal session (tmux) kept by the app's wrapper.
    case persistent
    /// The agent run directly in the folder, ending with its terminal.
    case direct

    /// How Settings names it. Settings is the one place a hosting word may show.
    public var title: String {
        switch self {
        case .automatic: "Automatic"
        case .background: "Claude Background Session"
        case .persistent: "Persistent (tmux) Session"
        case .direct: "Direct, Ends with the Terminal"
        }
    }
}

public extension LaneAgentKind {
    /// "Claude", "Codex": what a New Session menu and Settings call the agent.
    var title: String { self == .claude ? "Claude" : "Codex" }
}

public extension AgentLaneStore {
    /// The person's hosting choice for new sessions on this Mac, saved under
    /// ``AgentsModeKeys/newSessionHosting``; ``LaneHosting/automatic`` when
    /// none was made.
    var newSessionHosting: LaneHosting {
        get { defaults.string(forKey: keys.newSessionHosting).flatMap(LaneHosting.init(rawValue:)) ?? .automatic }
        set {
            if newValue == .automatic { defaults.removeObject(forKey: keys.newSessionHosting) }
            else { defaults.set(newValue.rawValue, forKey: keys.newSessionHosting) }
            objectWillChange.send()
        }
    }

    /// The agent a backend runs and how it hosts it; nil for a shell or any
    /// other program.
    func agentHosting(ofBackend id: String) -> (agent: LaneAgentKind, hosting: LaneHosting)? {
        guard let backend = backend(id: id) else { return nil }
        if backend is ClaudeBackgroundLaneBackend { return (.claude, .background) }
        guard let kind = agentKind(ofBackend: id), let agent = kind.agentKind else { return nil }
        return (agent, kind.isRemote ? .persistent : .direct)
    }

    /// The backend a New Session menu starts `agent` on, or nil when the app
    /// has none that is installed and can start a session of its own. The
    /// person's hosting wins when the app has a backend for it; otherwise a
    /// Claude background session for Claude and a tmux session for Codex, then a direct one.
    /// Reads backends' own settings and runs nothing, so drawing a menu may ask.
    func newSessionBackendID(forAgent agent: LaneAgentKind) -> String? {
        guard allowedAgentSet.contains(agent) else { return nil }
        let candidates = availableBackends.filter { backend in
            backend.id != Self.customBackendID && agentHosting(ofBackend: backend.id)?.agent == agent
                && canStartSeparately(backendID: backend.id)
        }
        // A backend whose command is missing is offered only when nothing for this agent is installed.
        let installed = candidates.filter { ($0 as? CommandLaneBackend)?.isInstalled ?? true }
        let usable = (installed.isEmpty ? candidates : installed).map(\.id)
        func pick(_ hosting: LaneHosting) -> String? { usable.first { agentHosting(ofBackend: $0)?.hosting == hosting } }
        let wanted = newSessionHosting
        if wanted != .automatic, let id = pick(wanted) { return id }
        // A direct choice the person saved for this agent stays as they set it; only Automatic follows the default rule.
        if wanted == .automatic, let saved = newSessionAgent, saved.agentKind == agent, !saved.isRemote, let id = pick(.direct) { return id }
        // Automatic: Claude runs as a background session, Codex in a tmux session. Where an app lacks that
        // backend, the next best one stands in.
        return agent == .claude ? pick(.background) ?? pick(.persistent) ?? pick(.direct)
            : pick(.persistent) ?? pick(.direct)
    }

    /// Open a lane running a plain terminal, in `group`'s section, after asking
    /// for a folder. The shell backend is registered here, when the person
    /// chooses it, never while a menu is drawn.
    @discardableResult
    func newTerminalLane(in group: LaneGroup, origin: LaneChangeOrigin) async -> AgentLaneSession? {
        if backend(id: CommandLaneBackend.shell.id) == nil { register(CommandLaneBackend.shell) }
        return await newLane(in: group, backendID: CommandLaneBackend.shell.id, origin: origin)
    }
}
