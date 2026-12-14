import Foundation

/// Which agent a sidebar row runs, and the mark that says so.
///
/// There is one source: the row's agent string, as ``AgentLaneStore/laneAgent(_:)`` gives it and
/// `displayed.json` writes it (`claude`, `codex`, `gemini`, or nil for a plain shell). Every app and
/// both Macs derive the mark from that, so they agree.
public enum AgentMark: String, CaseIterable, Sendable {
    case claude, codex, gemini, shell

    public init(agent: String?) {
        switch agent?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "claude": self = .claude
        case "codex": self = .codex
        case "gemini": self = .gemini
        default: self = .shell
        }
    }

    /// The name for the tooltip, VoiceOver and search.
    public var name: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .gemini: "Gemini"
        case .shell: "Shell"
        }
    }

    /// The row's leading icon. A shell, or an agent nothing is drawn for, keeps the row's own icon (nil).
    var icon: LaneIcon? {
        switch self {
        case .shell: nil
        default: .bundled("agent-" + rawValue)
        }
    }

    /// Whether a search finds a row running `agent` ("codex" finds Codex rows).
    public static func matches(agent: String?, query: String) -> Bool {
        AgentMark(agent: agent).matches(query: query)
    }

    /// Whether a search for `query` finds a row with this mark: by the agent's name.
    public func matches(query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespaces)
        return query.isEmpty || name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
}
