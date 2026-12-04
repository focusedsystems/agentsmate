import Foundation
import AgentsMateStatus

/// What a row whose terminal is still open offers once its agent has reported that its own session ended.
///
/// Only what the agent reports counts, never what the terminal shows: Claude Code's `SessionEnd` hook record for
/// the row's own tmux session, or the background list no longer showing the row's own session id. Nothing here
/// starts anything; the person's click on the command it names does.
enum EndedAgentWayOut: Equatable {
    /// A Claude background row: Resume continues the row's own conversation, by its exact session id, in this pane.
    case resume
    /// A Claude tmux row: Reattach would attach the same dead pane again, so the way out is Stop Agent…, which ends
    /// that tmux session after asking; Reattach then runs the lane's wrapper again.
    case stop
    /// No command can safely do it from here; the bar says what to do.
    case message
}

extension AgentLaneStore {
    /// How a row whose terminal is open and whose Claude has ended can go on, or nil when the agent has not said it ended.
    func endedAgentWayOut(for session: AgentLaneSession) -> EndedAgentWayOut? {
        guard session.isAttached, session.endedSession == nil, !detachedIDs.contains(session.id) else { return nil }
        let lane = session.lane
        if let background = session.backend as? ClaudeBackgroundLaneBackend {
            // Only the row's own bound session id, never one found by name or folder.
            guard lane.host == nil, let short = lane.agentSessionID, HostSessions.isValidAgentID(short),
                  background.liveness(of: short) == .stopped else { return nil }
            return canResumeBackground(lane.id) ? .resume : .message
        }
        guard let command = session.backend as? CommandLaneBackend, command.statusAgent == "claude",
              command.keepsRunningWhenDetached, let tmux = command.tmuxSessions, tmux.host == nil,
              lane.host?.isEmpty ?? true, let name = command.sessionName(for: lane),
              TmuxLaneSessions.isValidSessionName(name) else { return nil }
        // The record the hook wrote from inside this very tmux session, and the newest one for it.
        guard let record = LaneStatusMatch.lane(name).find(in: statusFeed?.records ?? []),
              record.agent == "claude", record.lane == name, !record.isPolled,
              record.event == "SessionEnd", record.state == .ended else { return nil }
        return canStop(lane.id) ? .stop : .message
    }

    /// What the bar under the pane says for each way out.
    static func endedAgentText(_ way: EndedAgentWayOut, title: String) -> String {
        switch way {
        case .resume: "\(title)'s Claude session has ended. Resume continues the same conversation in this pane."
        case .stop: "Claude has ended in \(title)'s terminal. Stop Agent… ends this terminal's session; Reattach then starts the lane again."
        case .message: "Claude has ended in \(title)'s terminal. Close this row and start a new session for the folder from the + menu."
        }
    }
}
