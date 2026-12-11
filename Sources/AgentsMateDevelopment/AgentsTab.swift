import AgentsMateStatus
import DevMateUI

/// The window's views, in the order of the toolbar control and ⌘1 to ⌘6.
public enum AgentsTab: String, CaseIterable, Identifiable, Sendable {
    /// Agents, then the Development views in the order every app shows them,
    /// then Projects.
    case agents, repos, pulls, commits, pipelines, skills, projects

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .agents: "Agents"
        case .pulls: "Pulls"
        case .pipelines: "Pipelines"
        case .commits: "Commits"
        case .repos: "Repos"
        case .skills: "Skills"
        case .projects: "Projects"
        }
    }

    /// The digit of the ⌘ shortcut.
    public var shortcutKey: Character { Character(String((Self.allCases.firstIndex(of: self) ?? 0) + 1)) }

    /// The saved choice, or Agents when nothing valid was saved.
    public init(saved: String?) { self = saved.flatMap(Self.init(rawValue:)) ?? .agents }

    /// The view an `agentsmate://` link opens.
    public init(link kind: AgentsMateLink.Kind) {
        switch kind {
        case .pull: self = .pulls
        case .pipeline: self = .pipelines
        case .commit: self = .commits
        case .workItem: self = .projects
        }
    }

    /// The Development view this tab shows; Agents and Projects have none.
    @MainActor
    var segment: DevelopmentModel.Segment? {
        switch self {
        case .pulls: .pullRequests
        case .pipelines: .pipelines
        case .commits: .commits
        case .repos: .repos
        case .skills: .skills
        case .agents, .projects: nil
        }
    }
}
