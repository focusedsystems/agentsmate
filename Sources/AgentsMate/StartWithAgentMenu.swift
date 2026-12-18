import SwiftUI

/// The Start With items for one row: a heading per Mac, then each agent there. The agent and Mac the row runs on now
/// is checked. An item that cannot start says why in its tooltip; a Mac that cannot start any says it once under its
/// heading. The stopped pane's pull-down, the row's context menu and the Lane menu all show these.
public struct LaneStartWithItems: View {
    @ObservedObject var store: AgentLaneStore
    let id: AgentLane.ID
    var reveal: () -> Void

    public init(store: AgentLaneStore, id: AgentLane.ID, reveal: @escaping () -> Void = {}) {
        self.store = store
        self.id = id
        self.reveal = reveal
    }

    public var body: some View {
        let sections = store.startMenu(for: id)
        ForEach(sections) { section in
            Section(section.title) {
                if let note = Self.note(for: section) {
                    Text(note)
                }
                ForEach(section.items) { item in
                    Toggle(item.title, isOn: Binding(get: { item.isCurrent }, set: { _ in
                        reveal()
                        store.start(item.agent, at: item.place, from: id)
                    }))
                    .disabled(!item.isEnabled)
                    .help(item.disabledReason ?? help(for: item))
                }
            }
        }
        .onAppear { store.refreshAgentAvailability() }
    }

    private func help(for item: StartMenuItem) -> String {
        let place = item.place.hostName.map { "on \($0)" } ?? "on this Mac"
        return item.title.hasPrefix("New") ? "Start a new \(item.agent.title) session \(place) in this folder; this row keeps its own"
            : "Start this row with \(item.agent.title) \(place)"
    }

    /// The one reason every item of another Mac shares, such as that Mac not answering; nil when they differ.
    static func note(for section: StartMenuSection) -> String? {
        guard section.place != .thisMac, let first = section.items.first?.disabledReason,
              section.items.allSatisfy({ $0.disabledReason == first }), !first.contains(" isn’t installed") else { return nil }
        return first
    }
}
