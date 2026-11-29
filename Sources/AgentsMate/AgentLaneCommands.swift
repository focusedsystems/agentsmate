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

    public init(store: AgentLaneStore, menuTitle: String = "Agent", labels: AgentsModeLabels = .init(),
                numberShortcuts: Bool = true, emptyText: String = "No Lanes", fontCommands: Bool = true,
                inboxWindowID: String? = nil, historyCommands: Bool = true,
                agentsMode: AgentsModeSwitch? = nil, reveal: @escaping () -> Void = {}) {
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
    /// front, and on the selected lane otherwise.
    private var markReadTarget: AgentLane.ID? { inboxSelection ?? store.selectedID }

    /// The group of the selected lane, where New Lane in Section starts one.
    private var selectedGroup: LaneGroup? { store.selectedID.flatMap { store.group(containing: $0) } }

    public var body: some Commands {
        CommandGroup(before: .sidebar) {
            if store.configuration.showsHome {
                allAgentsButton
                Divider()
            }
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
            Button("Mark Read") { if let id = markReadTarget { store.markRead(id) } }
                .disabled(markReadTarget.flatMap { store.sessions[$0]?.needsAttention } != true)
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
            if let title = store.mainFolderItemTitle, store.canStartInMainFolder {
                Button(title) {
                    reveal()
                    store.newSessionInMainFolder(origin: .person)   // the person chose the menu item
                }
            }
            Menu("New \(noun) in Section") {
                NewSessionMenuItems(store: store, group: selectedGroup ?? LaneGroup(section: nil, lanes: []),
                                    includingMainFolder: false, reveal: reveal)
            }
            .disabled(selectedGroup.map { !store.canAddLane(to: $0) } ?? true)
            // The selected lane's own menu, the one its row shows: the same
            // commands, names and shortcuts. Mark Read and Message Agent are
            // listed above, where Mark Read also follows the inbox's selection.
            if let session = store.selected {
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
