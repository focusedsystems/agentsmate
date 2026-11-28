import Foundation
import AgentsMateStatus

/// Which row owns which agent session, in one place: who may own a Claude
/// session, which of two rows that both name it keeps it, and which agent
/// a status record may colour a row of. Pure, so the store and any other
/// way of binding a row to a session (a Codex lock owner, a merge) decide
/// the same way.
enum SessionIdentity {
    /// Where a row's claim on a session came from, strongest first.
    enum Source: Int, Comparable {
        /// The person merged the row into the session.
        case merged = 0
        /// The row's own saved id is the session's.
        case saved = 1
        /// The hosts' bindings tie the row to it.
        case bound = 2
        /// The row's own ledger file, the file for its session name, or the
        /// one session started for its lane name.
        case ledger = 3

        static func < (a: Source, b: Source) -> Bool { a.rawValue < b.rawValue }
    }

    struct Claim: Equatable {
        var lane: AgentLane.ID
        var owned: DetachedSessions.OwnedSession
        var source: Source
        /// The agent the row runs: "claude", "codex", or nil when unknown.
        var agent: String?
        var isClosable: Bool
    }

    /// The agent a backend's lanes run, from its status agent or the name of
    /// its wrapper. Nil when it cannot be told.
    static func agentName(of backend: any LaneBackend) -> String? {
        if backend is ClaudeBackgroundLaneBackend { return "claude" }
        guard let command = backend as? CommandLaneBackend else { return nil }
        for text in [command.statusAgent, command.command] {
            let lower = (text ?? "").lowercased()
            if lower.contains("codex") { return "codex" }
            if lower.contains("claude") { return "claude" }
        }
        return nil
    }

    /// Whether a status record of `recordAgent` may colour a row that runs
    /// `rowAgent`. Only a known Claude record on a known Codex row, or the
    /// reverse, is refused, so a title never crosses between agents.
    static func accepts(rowAgent: String?, recordAgent: String) -> Bool {
        let known: Set<String> = ["claude", "codex"]
        guard let rowAgent, known.contains(rowAgent), known.contains(recordAgent.lowercased()) else { return true }
        return rowAgent == recordAgent.lowercased()
    }

    /// Settle claims on sessions. A Codex row owns no Claude session. Of
    /// rows naming the same session on the same host, one keeps it: the
    /// strongest source (merged, saved id, bindings, ledger), then a row
    /// known to run Claude over one that is not known, then a row the person
    /// opened over one the app lists, then the lane id, so the answer never
    /// depends on order. The others get no ownership and are matched like
    /// any row, except that they never take a session another row owns.
    static func resolve(_ claims: [Claim]) -> [AgentLane.ID: DetachedSessions.OwnedSession] {
        var groups: [String: [Claim]] = [:]
        for claim in claims where claim.agent != "codex" {
            groups[(claim.owned.host ?? "") + "\u{1}" + claim.owned.agentID.lowercased(), default: []].append(claim)
        }
        var out: [AgentLane.ID: DetachedSessions.OwnedSession] = [:]
        for list in groups.values {
            let best = list.min { a, b in
                func key(_ c: Claim) -> (Int, Int, Int, String) {
                    (c.source.rawValue, c.agent == "claude" ? 0 : 1, c.isClosable ? 0 : 1, c.lane)
                }
                return key(a) < key(b)
            }
            if let best { out[best.lane] = best.owned }
        }
        return out
    }
}
