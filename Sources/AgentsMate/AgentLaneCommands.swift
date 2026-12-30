import SwiftUI
import AppKit

/// The lanes' menu: the pinned lanes on ⌘1–⌘9 (when the app gives it those keys),
/// moving between them, and attaching, detaching or clearing the selected
/// one. Every command here is also on the row's contextual menu or a
/// terminal shortcut, so the menu bar is where people find them.
public struct AgentLaneCommands: Commands {
    @ObservedObject var store: AgentLaneStore
    let menuTitle: String
    let labels: AgentsModeLabels
    let numberShortcuts: Bool
    let emptyText: String
    /// Bigger Text, Smaller Text and Actual Size on ⌘+, ⌘- and ⌘0. Off for
    /// an app whose View menu already owns those keys.
    let fontCommands: Bool
    /// Called before a menu command acts, so the app can bring its lanes on screen.
    let reveal: () -> Void
    /// The id of the app's inbox window scene, if it has one.
    let inboxWindowID: String?
    /// Back and Forward through lanes visited, on ⌘[ and ⌘].
    let historyCommands: Bool
    /// Agents mode as a command on ⇧⌘A. Nil leaves the command out.
    let agentsMode: AgentsModeSwitch?
    /// The row selected in the inbox, when the inbox window is in front.
    @FocusedValue(\.agentInboxSelection) private var inboxSelection
    /// The Agent filter, read from the same saved values as the sidebar, so the menu's checkmarks follow it.
    @AppStorage private var agentClaude: Bool
    @AppStorage private var agentCodex: Bool
    @AppStorage private var agentLocal: Bool
    @AppStorage private var agentOther: Bool

    public init(store: AgentLaneStore, menuTitle: String = "Agent", labels: AgentsModeLabels = .init(),
                numberShortcuts: Bool = true, emptyText: String = "No Lanes", fontCommands: Bool = true,
                inboxWindowID: String? = nil, historyCommands: Bool = true,
                agentsMode: AgentsModeSwitch? = nil, reveal: @escaping () -> Void = {}) {
        _agentClaude = AppStorage(wrappedValue: false, store.keys.agentFilter(.claude))
        _agentCodex = AppStorage(wrappedValue: false, store.keys.agentFilter(.codex))
        _agentLocal = AppStorage(wrappedValue: false, store.keys.agentFilter(.local))
        _agentOther = AppStorage(wrappedValue: false, store.keys.agentFilter(.other))
        self.agentsMode = agentsMode
        self.historyCommands = historyCommands
        self.inboxWindowID = inboxWindowID
        self.fontCommands = fontCommands
        self.store = store
        self.menuTitle = menuTitle
        self.labels = labels
        self.numberShortcuts = numberShortcuts
        self.emptyText = emptyText
        self.reveal = reveal
    }

    private var noun: String { labels.laneNoun.capitalized }

    /// Mark Read acts on the inbox's selected row while the inbox is in
    /// front, and on the selected lanes otherwise.
    private var markReadTargets: [AgentLane.ID] {
        if let inboxSelection { return [inboxSelection] }
        return store.multiSelection.count > 1 ? store.commandTargets : store.selectedID.map { [$0] } ?? []
    }

    public var body: some Commands {
        CommandGroup(before: .sidebar) {
            if store.configuration.showsHome {
                allAgentsButton
                Divider()
            }
            // Only once the app shows a chat beside its tabs.
            ChatBesideTabsMenuItem(store: store, chat: store.chatBesideTabs)
        }
        CommandMenu(menuTitle) {
            // The only binding of ⇧⌘A: the switcher's Agents segment carries none.
            if let agentsMode {
                Button(agentsMode.title) { agentsMode.perform() }
                    .keyboardShortcut("a", modifiers: [.command, .shift])
                Divider()
            }
            // Also here, beside the lanes it overviews; the View menu's
            // item carries the shortcut, so one key is never listed twice.
            if store.configuration.showsHome {
                Button("All Agents") {
                    reveal()
                    store.showHome()
                }
                .disabled(store.lanes.isEmpty)
                Divider()
            }
            // Lanes the app reaches from a filter-bar button have no row to
            // find them by, so each has its menu item.
            ForEach(store.accessoryLanes) { lane in
                if let accessory = lane.accessory {
                    Button(accessory.label) {
                        reveal()
                        store.open(lane.id, origin: .person)
                    }
                    .disabled(store.sessions[lane.id] == nil)
                }
            }
            if !store.accessoryLanes.isEmpty { Divider() }
            // The pinned rows, on ⌘1–⌘9 in the order the list shows them.
            ForEach(Array(store.numberedLanes.enumerated()), id: \.element.id) { index, lane in
                laneButton(lane, index: index)
            }
            if store.lanes.isEmpty {
                Text(emptyText)
            } else if store.numberedLanes.isEmpty {
                Text("Pin a \(labels.laneNoun) to reach it with ⌘1–⌘9")
            }
            Divider()
            Button("Next \(noun)") {
                reveal()
                store.cycle(by: 1)
            }
            .laneShortcut(store.shortcuts.binding(for: .next))
            .disabled(store.lanes.isEmpty)
            Button("Previous \(noun)") {
                reveal()
                store.cycle(by: -1)
            }
            .laneShortcut(store.shortcuts.binding(for: .previous))
            .disabled(store.lanes.isEmpty)
            Divider()
            if let inboxID = inboxWindowID ?? store.configuration.inboxWindowID {
                AgentInboxMenuItem(store: store, windowID: inboxID)
            }
            Button("Jump to Unread") {
                reveal()
                store.jumpToUnread()
            }
            .laneShortcut(store.shortcuts.binding(for: .jumpToUnread))
            .disabled(store.unreadLanes.isEmpty)
            Button("Mark Read") { store.markRead(markReadTargets) }
                .disabled(!markReadTargets.contains { store.sessions[$0]?.needsAttention == true })
            Button("Mark All Read") { store.markAllRead() }
                .disabled(store.unreadLanes.isEmpty)
            AgentMessageMenuItem(store: store, reveal: reveal)
            Button("Go to \(noun)…") {
                reveal()
                store.paletteVisible = true
            }
            .laneShortcut(store.shortcuts.binding(for: .goToLane))
            .disabled(store.lanes.isEmpty)
            if historyCommands {
                Button("Back") { reveal(); store.goBack() }
                    .laneShortcut(store.shortcuts.binding(for: .back))
                    .disabled(!store.canGoBack)
                Button("Forward") { reveal(); store.goForward() }
                    .laneShortcut(store.shortcuts.binding(for: .forward))
                    .disabled(!store.canGoForward)
            }
            Divider()
            NewLaneInFolderMenuItem(store: store, chat: store.chatBesideTabs)
            // The same menu as the list's +, starting in the selected lane's section.
            NewSessionMenuItems(store: store, group: store.newSessionGroupForSelection, bindsShortcut: true, reveal: reveal)
            // The selected lane's own menu, the one its row shows: the same
            // commands, names and shortcuts. Mark Read and Message Agent are
            // listed above, where Mark Read also follows the inbox's selection.
            // With several rows selected, the commands that make sense for all of them, on the same keys.
            if store.multiSelection.count > 1 {
                LaneBatchMenu(store: store, ids: store.commandTargets, unavailable: .dimmed, reveal: reveal)
            } else if let session = store.selected {
                LaneContextMenu(store: store, session: session, hiding: [.markRead, .message],
                                unavailable: .dimmed, reveal: reveal)
            } else {
                Text("No \(noun) Selected")
            }
            Divider()
            Button("Look for Detached Sessions") { store.sweepForDetachedSessions() }
                .disabled(!store.configuration.findsDetachedSessions)
            Button("Clear Screen") { store.clearSelected() }
                .laneShortcut(store.shortcuts.binding(for: .clear))
                .disabled(!store.selectedIsAttached)
            if fontCommands {
                Divider()
                Button("Bigger Text") { store.adjustFont(by: 1) }
                    .laneShortcut(store.shortcuts.binding(for: .biggerFont))
                    .disabled(store.fontSize >= AgentLaneStore.fontSizeRange.upperBound)
                Button("Smaller Text") { store.adjustFont(by: -1) }
                    .laneShortcut(store.shortcuts.binding(for: .smallerFont))
                    .disabled(store.fontSize <= AgentLaneStore.fontSizeRange.lowerBound)
                Button("Actual Size") { store.resetFont() }
                    .laneShortcut(store.shortcuts.binding(for: .resetFont))
                    .disabled(store.fontOffset == 0)
            }
            Divider()
            Picker("Sort", selection: Binding(get: { store.layout.sort }, set: { store.setSort($0) })) {
                ForEach(LaneLayout.Sort.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            agentFilterMenu
            Button("Collapse Other Sections") {
                reveal()
                store.collapseOtherSectionsThanSelected()
            }
            .disabled(store.selectedID.flatMap { store.group(containing: $0) }
                .map { !store.canCollapseOtherSections(than: $0) } ?? true)
            Button("Collapse All Sections") { store.setAllCollapsed(true) }
                .disabled(store.sectionNames.isEmpty && store.layout.pinned.isEmpty)
            Button("Expand All Sections") { store.setAllCollapsed(false) }
                .disabled(store.layout.collapsed.isEmpty)
        }
    }

    /// Show only the rows of some agents, on ⌥⌘1 (All) to ⌥⌘5. The filter button's Agent section is the same setting.
    private var agentFilterMenu: some View {
        let on: [AgentKindFilter: Bool] = [.claude: agentClaude, .codex: agentCodex, .local: agentLocal, .other: agentOther]
        let none = !on.values.contains(true)
        return Menu("Show Agent") {
            Toggle("All", isOn: Binding(get: { none }, set: { _ in store.clearAgentFilter() }))
                .keyboardShortcut("1", modifiers: [.command, .option])
            ForEach(AgentKindFilter.allCases.filter { $0 != .local || store.offersLocalAgentFilter || on[.local] == true }) { kind in
                Toggle(kind.title, isOn: Binding(get: { on[kind] == true }, set: { store.setAgentFilter(kind, $0) }))
                    .keyboardShortcut(KeyEquivalent(kind.shortcutKey), modifiers: [.command, .option])
            }
        }
    }

    /// All Agents, the board of every active session, on its shortcut.
    private var allAgentsButton: some View {
        Button("All Agents") {
            reveal()
            store.showHome()
        }
        .laneShortcut(store.shortcuts.binding(for: .home))
        .disabled(store.lanes.isEmpty)
    }

    @ViewBuilder
    private func laneButton(_ lane: AgentLane, index: Int) -> some View {
        let button = Button(store.sessions[lane.id]?.title ?? lane.title) {
            reveal()
            store.open(lane.id, origin: .person)
        }
        if numberShortcuts {
            button.keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
        } else {
            button
        }
    }
}
