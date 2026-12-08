import SwiftUI

/// One command of a New Session menu. The + button, a section's +, the
/// sidebar's empty space and the Agent menu all build theirs from
/// ``AgentLaneStore/newSessionMenuNodes(scope:)``, which arranges these and
/// the workspaces (``WorkspaceMenu``). Every app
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

    /// The commands behind every New Session menu: the main folder, Claude,
    /// Codex, Terminal, then Open Past Session… and Open Session by ID….
    /// ``newSessionMenuNodes(scope:)`` arranges them, with the workspaces,
    /// into the menu. `startsOnly` leaves out the two Open items.
    func newSessionMenuEntries(includingMainFolder: Bool = true, startsOnly: Bool = false) -> [NewSessionMenuEntry] {
        var entries: [NewSessionMenuEntry] = []
        if includingMainFolder, let title = mainFolderItemTitle, canStartInMainFolder { entries.append(.mainFolder(title: title)) }
        for agent in LaneAgentKind.allCases {
            if let id = menuBackendID(forAgent: agent) { entries.append(.agent(agent, backendID: id)) }
        }
        if configuration.offersAllAgentsEverywhere || backend(id: CommandLaneBackend.shell.id) != nil { entries.append(.terminal) }
        if !startsOnly {
            if listsPastSessions { entries.append(.openPastSession) }
            if opensSessionsByID { entries.append(.openSessionByID) }
        }
        return entries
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
        NewSessionMenuItems(store: store, group: store.newSessionGroupForSelection, reveal: reveal)
    }
}
