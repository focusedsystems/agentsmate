import SwiftUI

/// One entry of a New Session menu, in the order the menu shows them. The
/// + button, a section's +, the sidebar's empty space and the Agent menu all
/// build theirs from ``AgentLaneStore/newSessionMenuEntries()``. Every app
/// shows the same entries in the same order and words: Claude, Codex and
/// Terminal, never how a session is hosted (that is ``LaneHosting``, in
/// Settings). No app hides an item; one whose program is missing shows it disabled.
public enum NewSessionMenuEntry: Equatable, Sendable {
    /// Start the default agent in the app's main folder, with no folder panel.
    case mainFolder(title: String)
    /// Ask for a folder, then start `agent` there, on the backend the person's
    /// hosting choice picks.
    case agent(LaneAgentKind, backendID: String)
    /// Ask for a folder, then start a terminal there.
    case terminal
    /// A submenu of the sections: each offers the starts above, in that section.
    case inSection(names: [String])
    /// Choose a conversation from the folder of the lane the list shows as
    /// selected (``AgentLaneStore/pastSessionTarget(in:)``); off when none.
    case openPastSession
    case openSessionByID

    /// The menu item's title.
    public var title: String {
        switch self {
        case .mainFolder(let title): title
        case .agent(let agent, _): "\(agent.title)…"
        case .terminal: "Terminal (zsh)…"
        case .inSection: "In Section"
        case .openPastSession: PastSessionMenu.title
        case .openSessionByID: "Open Session by ID…"
        }
    }
}

public extension AgentLaneStore {
    /// The menu item that starts the default agent in the main folder: nil
    /// when the app gave none or the folder is not there.
    var mainFolderItemTitle: String? {
        guard let folder = configuration.mainFolder else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue
        else { return nil }
        let name = configuration.mainFolderName.flatMap { $0.isEmpty ? nil : $0 } ?? folder.lastPathComponent
        return "Default Agent in \(name)"
    }

    /// Where the list's + starts a session: the selected lane's section, with
    /// that section's lanes so the folder panel opens beside them; no section
    /// when no lane is selected or Home is showing.
    var newSessionGroupForSelection: LaneGroup {
        guard !isHomeShown, let id = selectedID, let lane = lanes.first(where: { $0.id == id }) else {
            return LaneGroup(section: nil, lanes: [])
        }
        let section = layout.section(of: lane)
        let members = groups.first { !$0.isPinned && !$0.isDetached && $0.section == section }?.lanes ?? []
        return LaneGroup(section: section, lanes: members)
    }

    /// The sections a new session can be started in, in the list's order.
    var sectionsForNewSession: [String] { sectionNames }

    /// The entries of every New Session menu, from one definition. Order:
    /// the main folder, Claude, Codex, Terminal, the sections, then Open Past
    /// Session… and Open Session by ID…. `includingSections` is for a menu
    /// that is not already for one section. `startsOnly` leaves out the two
    /// Open items and the sections, for the menu inside a section.
    func newSessionMenuEntries(includingMainFolder: Bool = true, includingSections: Bool = false,
                               startsOnly: Bool = false) -> [NewSessionMenuEntry] {
        var entries: [NewSessionMenuEntry] = []
        if includingMainFolder, let title = mainFolderItemTitle, canStartInMainFolder { entries.append(.mainFolder(title: title)) }
        for agent in LaneAgentKind.allCases {
            if let id = menuBackendID(forAgent: agent) { entries.append(.agent(agent, backendID: id)) }
        }
        if configuration.offersAllAgentsEverywhere || backend(id: CommandLaneBackend.shell.id) != nil { entries.append(.terminal) }
        if includingSections, !startsOnly {
            let names = sectionsForNewSession
            if !names.isEmpty { entries.append(.inSection(names: names)) }
        }
        if !startsOnly {
            if listsPastSessions { entries.append(.openPastSession) }
            if opensSessionsByID { entries.append(.openSessionByID) }
        }
        return entries
    }
}

/// The New Session menu's items for `group`: the one definition behind the
/// sidebar's + button, a section's +, a right-click on the list's empty
/// space and the Agent menu.
struct NewSessionMenuItems: View {
    @ObservedObject var store: AgentLaneStore
    let group: LaneGroup
    var includingMainFolder = true
    /// Whether the menu offers a section to start in: the list's + does; a
    /// section's own + is already for one.
    var includingSections = false
    /// Only the starts, for the menu inside one section.
    var startsOnly = false
    /// Whose folder Open Past Session… lists: the selected lane's, when this
    /// menu is for the whole list or for the group that holds it.
    var pastSessionScope: PastSessionScope = .wholeList
    var reveal: () -> Void = {}

    var body: some View {
        let entries = store.newSessionMenuEntries(includingMainFolder: includingMainFolder,
                                                  includingSections: includingSections, startsOnly: startsOnly)
        ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
            if index > 0, Self.divides(entries[index - 1], entry) { Divider() }
            item(entry)
        }
    }

    static func divides(_ previous: NewSessionMenuEntry, _ next: NewSessionMenuEntry) -> Bool {
        switch (previous, next) {
        case (.mainFolder, _): true
        case (.agent, .agent), (.agent, .terminal), (.openPastSession, .openSessionByID): false
        case (_, .inSection), (_, .openPastSession), (_, .openSessionByID): true
        default: false
        }
    }

    /// The group a section's own + would start in: its lanes, so the folder
    /// panel opens where they are, and an empty section as well.
    private func sectionGroup(_ name: String) -> LaneGroup {
        store.groups.first { $0.section == name && !$0.isPinned && !$0.isDetached } ?? LaneGroup(section: name, lanes: [])
    }

    @ViewBuilder
    private func item(_ entry: NewSessionMenuEntry) -> some View {
        switch entry {
        case .mainFolder(let title):
            Button(title) {
                reveal()
                store.newSessionInMainFolder(in: group, origin: .person)   // the person chose the item
            }
            .help("Start the default agent in the main folder, as a new session of its own")
        case .agent(let agent, let backendID):
            let reason = store.newSessionUnavailableReason(forAgent: agent, backendID: backendID)
            Button(entry.title) {
                reveal()
                Task { await store.newAgentLane(in: group, agent: agent, backendID: backendID, origin: .person) }
            }
            .disabled(reason != nil)
            .help(reason ?? "Pick a folder, then start \(agent.title) there")
        case .terminal:
            Button(entry.title) {
                reveal()
                Task { await store.newTerminalLane(in: group, origin: .person) }
            }
            .help("Pick a folder, then start a terminal there")
        case .inSection(let names):
            Menu(entry.title) {
                ForEach(names, id: \.self) { name in
                    Menu(name) {
                        NewSessionMenuItems(store: store, group: sectionGroup(name), includingMainFolder: false, startsOnly: true,
                                            reveal: reveal)
                    }
                }
            }
            .help("Start a session in a section")
        case .openPastSession:
            let target = store.pastSessionTarget(in: pastSessionScope)
            Button(entry.title) {
                reveal()
                store.openPastSessionList(in: pastSessionScope)
            }
            .disabled(target == nil)
            .help(PastSessionMenu.help(for: target, scope: pastSessionScope))
        case .openSessionByID:
            Button(entry.title) {
                reveal()
                store.askForSessionID(in: group.isPinned ? nil : group.section)
            }
            .help("Open a running Claude background session as a lane, from its id")
        }
    }
}

/// The New Session menu's items, for an app that draws a + of its own (a dock
/// header, say): the same items, order and wording as the list's +, starting
/// in the selected lane's section. Put it inside a `Menu`.
public struct AgentNewSessionMenuItems: View {
    @ObservedObject var store: AgentLaneStore
    var reveal: () -> Void

    public init(store: AgentLaneStore, reveal: @escaping () -> Void = {}) {
        self.store = store
        self.reveal = reveal
    }

    public var body: some View {
        NewSessionMenuItems(store: store, group: store.newSessionGroupForSelection, includingSections: true, reveal: reveal)
    }
}
