import SwiftUI
import AgentsMateStatus

/// What a lane row says at a glance: where its session runs, how it runs,
/// and which agent is in it. Everything comes from data the store already
/// has (the backend, the lane's host against this Mac, the agent kind), so
/// the sidebar rows, All Agents cards and `displayed.json` agree.
public struct LaneBadges: Equatable, Sendable {
    /// `unknown` is a lane whose place nothing confirms and nothing configures.
    public enum HostKind: String, Sendable { case local, remote, unknown }
    /// Where a place comes from. `confirmed` is a session a host lists as
    /// running; `configured` is where the lane is set to run, and is shown as
    /// that, never as running there. Never the other way round.
    public enum HostBasis: String, Sendable { case confirmed, configured }
    public enum RunKind: String, Sendable { case tmux, bg, terminal }

    public var hostKind: HostKind
    public var hostBasis: HostBasis
    /// The host's name, when the lane's session has one.
    public var hostName: String?
    public var runKind: RunKind
    /// `claude`, `codex`, another agent's id, or nil for a plain shell or command.
    public var agent: String?

    public init(hostKind: HostKind, hostName: String? = nil, runKind: RunKind, agent: String? = nil,
                hostBasis: HostBasis = .confirmed) {
        self.hostKind = hostKind
        self.hostBasis = hostBasis
        self.hostName = hostName
        self.runKind = runKind
        self.agent = agent
    }

    /// The run kind a backend's `displayed.json` kind (`tmux`, `claude-bg`,
    /// `command`, `shell`, or its own id) stands for.
    public static func runKind(forBackendKind kind: String) -> RunKind {
        switch kind {
        case TmuxLaneSessions.kind: .tmux
        case ClaudeBackgroundLaneBackend.kind: .bg
        default: .terminal
        }
    }

    public var agentName: String {
        switch agent {
        case "claude": "Claude"
        case "codex": "Codex"
        case let other?: other.prefix(1).uppercased() + other.dropFirst()
        case nil: "Terminal (zsh)"
        }
    }

    public var runName: String {
        switch runKind {
        case .tmux: "tmux"
        case .bg: "background"
        case .terminal: "terminal"
        }
    }

    /// "Running on far-mac" for a confirmed place, "Set to run on far-mac"
    /// for a configured one; nil for this Mac and for no place, which draw nothing.
    public var placePhrase: String? {
        guard hostKind == .remote else { return nil }
        let name = hostName ?? "another Mac"
        return hostBasis == .confirmed ? "Running on \(name)" : "Set to run on \(name)"
    }

    /// "Claude · background · Running on far-mac": the tooltip and the spoken label.
    public var summary: String {
        [agentName, runName, placePhrase].compactMap { $0 }.joined(separator: " · ")
    }

    static func symbol(forAgent agent: String?) -> String? {
        switch agent {
        case "claude": "asterisk"
        case "codex": "curlybraces"
        case nil: nil
        default: "sparkle"
        }
    }

    var hostSymbol: String { "desktopcomputer" }

    var runSymbol: String {
        switch runKind {
        case .tmux: "rectangle.split.2x1"
        case .bg: "moon.zzz"
        case .terminal: "terminal"
        }
    }
}

/// The one mark at the end of a row's metadata line: a globe on a lane that
/// runs, or is set to run, on another Mac, with where, how and which agent in
/// its tooltip and spoken label. A lane on this Mac, or whose place is not
/// known, carries no mark.
struct LaneBadgeStrip: View {
    let badges: LaneBadges

    var body: some View {
        HStack(spacing: 5) {
            if badges.hostKind == .remote {
                Image(systemName: "globe")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 12)
                    .help(badges.summary)
            }
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(badges.summary)
    }
}

extension AgentLaneStore {
    /// The agent in a lane: its Reopen As kind, or Claude for a background
    /// session; nil for a plain shell.
    func laneAgent(_ lane: AgentLane) -> String? {
        agentKind(ofBackend: lane.backendID)?.agent
            ?? (backend(id: lane.backendID) is ClaudeBackgroundLaneBackend ? "claude" : nil)
            ?? Self.commandAgent((backend(id: lane.backendID) as? CommandLaneBackend)?.command)
    }

    /// `gemini` for a lane whose command is the Gemini CLI; nil for anything else.
    nonisolated static func commandAgent(_ command: String?) -> String? {
        guard let first = command?.split(separator: " ").first else { return nil }
        return first.split(separator: "/").last.map(String.init)?.lowercased() == "gemini" ? "gemini" : nil
    }

    /// The badges for a lane's row. A place is confirmed only by a session
    /// the lane's host lists as running, or one found on a host; the app's
    /// own ssh destination is a configured place. A lane with neither is
    /// never counted as this Mac.
    func laneBadges(for lane: AgentLane) -> LaneBadges {
        let backend = self.backend(id: lane.backendID)
        var kind = LaneBadges.HostKind.unknown, name: String?, basis = LaneBadges.HostBasis.confirmed
        func place(_ host: String) {
            let bare = LaneRunsOn.bare(host)
            guard !bare.isEmpty else { return }
            (kind, name) = isThisMac(bare) ? (.local, liveSelfName) : (.remote, bare)
        }
        if let remote = sessions[lane.id]?.remoteStatus, remote.known, remote.alive {
            place(remote.host)
        } else if detachedIDs.contains(lane.id) {
            // Found by a sweep: on the host that listed it, or on this Mac.
            if let host = lane.host ?? backend.flatMap(DetachedSessions.laneHost) { place(host) } else { (kind, name) = (.local, liveSelfName) }
        } else if let host = backend.flatMap(DetachedSessions.laneHost), !isThisMac(LaneRunsOn.bare(host)) {
            // The app's own ssh to this host is where the lane is set to run.
            (kind, name, basis) = (.remote, LaneRunsOn.bare(host), .configured)
        }
        return LaneBadges(hostKind: kind, hostName: name.flatMap { $0.isEmpty ? nil : $0 },
                          runKind: LaneBadges.runKind(forBackendKind: backendKind(backend, id: lane.backendID)),
                          agent: laneAgent(lane), hostBasis: basis)
    }
}
