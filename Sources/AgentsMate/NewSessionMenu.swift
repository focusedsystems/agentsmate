import SwiftUI

/// One entry of a New Session menu, in the order the menu shows them. The
/// + button, a section's +, the sidebar's empty space and the Agent menu all
/// build theirs from ``AgentLaneStore/newSessionMenuEntries()``.
public enum NewSessionMenuEntry: Equatable, Sendable {
    /// Start the default agent in the app's main folder, with no folder panel.
    case mainFolder(title: String)
    /// Ask for a folder, then start the default agent there. `reason` is why
    /// usage moved it, when it did.
    case defaultAgent(title: String, reason: String?)
    case backend(id: String, title: String)
    /// Choose a conversation from the folder of the lane the list shows as
    /// selected (``AgentLaneStore/pastSessionTarget(in:)``); off when none.
    case openPastSession
    case openSessionByID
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

    /// The entries of every New Session menu, from one definition.
    func newSessionMenuEntries(includingMainFolder: Bool = true) -> [NewSessionMenuEntry] {
        var entries: [NewSessionMenuEntry] = []
        if includingMainFolder, let title = mainFolderItemTitle, canStartInMainFolder { entries.append(.mainFolder(title: title)) }
        let plan = newSessionPlan()
        if let kind = plan.kind, canStartSeparately(backendID: plan.backendID) {
            entries.append(.defaultAgent(title: "Default Agent: \(kind.title)…", reason: plan.reason))
        }
        entries += availableBackends.filter { canStartSeparately(backendID: $0.id) }
            .map { .backend(id: $0.id, title: "\($0.displayName)…") }
        if listsPastSessions { entries.append(.openPastSession) }
        if opensSessionsByID { entries.append(.openSessionByID) }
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
    /// Whose folder Open Past Session… lists: the selected lane's, when this
    /// menu is for the whole list or for the group that holds it.
    var pastSessionScope: PastSessionScope = .wholeList
    var reveal: () -> Void = {}

    var body: some View {
        let entries = store.newSessionMenuEntries(includingMainFolder: includingMainFolder)
        ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
            if index > 0, Self.divides(entries[index - 1], entry) { Divider() }
            item(entry)
        }
    }

    static func divides(_ previous: NewSessionMenuEntry, _ next: NewSessionMenuEntry) -> Bool {
        switch (previous, next) {
        case (.backend, .backend): false
        case (.mainFolder, .defaultAgent): false
        case (.openPastSession, .openSessionByID): false
        case (_, .backend), (_, .openPastSession), (_, .openSessionByID), (.defaultAgent, _): true
        default: false
        }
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
        case .defaultAgent(let title, let reason):
            Button(title) {
                reveal()
                Task { await store.newSessionLane(in: group, origin: .person) }
            }
            .help(reason ?? "Pick a folder, then start the default agent there")
        case .backend(let id, let title):
            Button(title) {
                reveal()
                Task { await store.newLane(in: group, backendID: id, origin: .person) }
            }
        case .openPastSession:
            let target = store.pastSessionTarget(in: pastSessionScope)
            Button(PastSessionMenu.title) {
                reveal()
                store.openPastSessionList(in: pastSessionScope)
            }
            .disabled(target == nil)
            .help(PastSessionMenu.help(for: target, scope: pastSessionScope))
        case .openSessionByID:
            Button("Open Session by ID…") {
                reveal()
                store.askForSessionID(in: group.isPinned ? nil : group.section)
            }
            .help("Open a running Claude background session as a lane, from its id")
        }
    }
}
