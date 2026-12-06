import SwiftUI

/// A New Sessions section for an app's Agent settings: which agent a new
/// session starts on here, Claude or Codex, in a persistent session or run
/// directly, and whether it moves to the other agent when the chosen one is
/// near its usage limit. Saved per Mac under the app's ``AgentsModeKeys``.
/// Shows nothing when the app runs neither agent. Sessions already open
/// keep their agent. ``AgentsLaunchSettingsSection`` brings it with it.
public struct AgentNewSessionsSettingsSection: View {
    @ObservedObject var store: AgentLaneStore

    public init(store: AgentLaneStore) { self.store = store }

    private static let thresholds: [Double] = [50, 60, 70, 75, 80, 85, 90, 95, 100]

    /// The agent by name; how it is hosted is the separate Sessions Run As
    /// choice. A saved choice keeps its mode, and a new pick takes the
    /// app's persistent kind where there is one, else the direct one.
    private var agent: Binding<String> {
        Binding(get: { store.newSessionAgent?.agent ?? "" },
                set: { name in
                    let kinds = store.availableAgentKinds.filter { $0.agent == name }
                    store.newSessionAgent = kinds.first { $0 == store.newSessionAgent } ?? kinds.first { $0.isRemote } ?? kinds.first
                })
    }

    /// The app's default, by the agent it runs when that is Claude or Codex.
    private var appDefaultTitle: String {
        let id = store.configuredNewLaneBackendID
        let name = store.agentKind(ofBackend: id)?.agentName ?? store.backend(id: id)?.displayName ?? "Terminal (zsh)"
        return "App Default (\(name))"
    }

    private var footer: String {
        var text = "Applies to new sessions on this Mac; sessions already open keep their agent."
        if store.configuration.agentAllowedForFolder != nil {
            text += " Each agent works only in the folders this app allows it; elsewhere a new session starts on the app’s default."
        } else {
            text += " This app keeps new sessions on its own agent; only the mode can change."
        }
        if !store.canSwitchAgents {
            return text
        } else if store.usage == nil {
            text += " This app reads no usage figures, so new sessions always start on the chosen agent."
        } else {
            text += " Near the limit, a new session starts on the other agent in the same mode, unless it is as full. Unknown usage keeps the chosen agent."
        }
        return text
    }

    public var body: some View {
        let kinds = store.availableAgentKinds
        if !kinds.isEmpty {
            Section {
                Picker("Agent", selection: agent) {
                    Text(appDefaultTitle).tag("")
                    Divider()
                    ForEach(LaneAgentKind.allCases.filter { agent in kinds.contains { $0.agentKind == agent } }, id: \.self) { agent in
                        Text(agent.title).tag(agent.rawValue)
                    }
                }
                .help("What a new session runs: Claude or Codex. Sessions Run As says how it is kept.")
                Picker("Sessions Run As", selection: Binding(get: { store.newSessionHosting },
                                                              set: { store.newSessionHosting = $0 })) {
                    ForEach(LaneHosting.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .help("How a new Claude or Codex session is kept. The New Session menus say only Claude, Codex or Terminal. Automatic uses what the app sets up; a choice the app has no backend for falls back to Automatic.")
                if store.canSwitchAgents { switchControls }
                if let reason = store.newSessionPlan().reason {
                    LabeledContent("Now", value: reason)
                }
            } header: {
                Text("New Sessions")
            } footer: {
                Text(footer).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var switchControls: some View {
                Toggle("Switch agents near the usage limit", isOn: Binding(get: { store.switchesAgentNearLimit },
                                                                         set: { store.switchesAgentNearLimit = $0 }))
                    .disabled(store.usage == nil)
                    .help("Start a new session on the other agent when the chosen one has used the threshold of any limit.")
                Picker("Switch at", selection: Binding(get: { store.agentSwitchThreshold },
                                                       set: { store.agentSwitchThreshold = $0 })) {
                    ForEach(Self.thresholds, id: \.self) { value in
                        Text("\(Int(value))% used").tag(value)
                    }
                    if !Self.thresholds.contains(store.agentSwitchThreshold) {
                        Text("\(Int(store.agentSwitchThreshold))% used").tag(store.agentSwitchThreshold)
                    }
                }
                .disabled(store.usage == nil || !store.switchesAgentNearLimit)
    }
}
