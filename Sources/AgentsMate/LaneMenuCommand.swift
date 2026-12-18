import SwiftUI
import AppKit

/// A command on a lane's menu. One definition of each command's name,
/// shortcut and action serves the row's contextual menu and the menu bar's
/// Agent menu, so both list the same thing in every app.
///
/// ``detach``, ``resume`` and ``resumeSession`` are retired from every menu and kept only
/// so an app or saved setting that names them still compiles and decodes:
/// ``LaneMenuPlan`` never lists them, ``detach`` does nothing, and Open Past
/// Session… now lives in the New Session menus.
public enum LaneMenuCommand: String, CaseIterable, Sendable {
    case open, openInOwner, reattach, resume, resumeHere, resumeSession, bringSessionHere, takeOverHere, switchToClaude, switchToCodex, detach, message, markRead
    case changeIcon, rename, automaticName, pin
    case close, stop
    case copyBranch, copyPath, copySummary, copyLastPrompt, showInFinder, copySessionName
    /// Keep the row in the column beside the tabs (``ChatBesideTabs``), or stop keeping it there.
    case keepBesideTabs

    /// The name the menu shows, for a lane in this state.
    public func title(for state: LaneMenuState) -> String {
        switch self {
        case .open: "Open \(state.laneTitle)"
        case .openInOwner: "Open in \(state.openElsewhereApp ?? "Other App")"
        // A lane whose session does not outlive its terminal starts again
        // rather than reattaching.
        case .reattach: state.keepsRunningWhenDetached ? "Reattach" : "Start Again"
        case .resume: "Resume"
        case .resumeHere: "Resume Here (Stop Background)"
        case .resumeSession: "Open Past Session…"
        case .bringSessionHere: "Bring Session Here…"
        case .takeOverHere: "Take Over Here"
        // Both sit at the top of the Switch Agent submenu.
        case .switchToClaude: "Claude"
        case .switchToCodex: "Codex"
        case .detach: "Detach"
        case .message: "Message Agent…"
        case .markRead: "Mark Read"
        case .changeIcon: "Change Icon…"
        case .rename: "Rename…"
        case .automaticName: "Use Automatic Name"
        case .pin: state.isPinned ? "Unpin" : "Pin"
        // Close hides the row and ends the terminal here. Only a lane whose
        // session outlives its terminal keeps running.
        case .close: state.keepsRunningWhenDetached ? "Close (Keep Running)" : "Close"
        // No ellipsis: it stops at once, and the note it leaves has Undo.
        case .stop: "Stop Agent"
        case .copyBranch: "Copy Branch Name"
        case .copyPath: "Copy Path"
        case .copySummary: "Copy Summary"
        case .copyLastPrompt: "Copy Last Prompt"
        case .showInFinder: "Show in Finder"
        case .copySessionName: "Copy Session Name"
        case .keepBesideTabs: state.isKeptBesideTabs ? "Stop Keeping Beside Tabs" : "Keep Beside Tabs"
        }
    }

    /// The rebindable shortcut the command is on, in both menus. ⌘W is Close
    /// Window's and ⌥⌘W Close All's in the menu bar, so Close is on ⌃⌘W; a
    /// focused terminal still answers ⌘W itself.
    public var shortcutAction: LaneShortcutAction? {
        switch self {
        case .openInOwner: .openInOwnerApp
        case .reattach: .reattach
        case .switchToClaude: .reopenClaudeRemote
        case .switchToCodex: .reopenCodexRemote
        case .message: .messageAgent
        case .takeOverHere: .takeOverHere
        case .close: .closeKeepRunning
        case .stop: .stopAgent
        default: nil
        }
    }

    /// Whether the key works only while a lane has the keyboard, so it stays
    /// free for the app's own views otherwise.
    public var keyNeedsLaneFocus: Bool { self == .switchToClaude || self == .switchToCodex }

    /// What the command does, shown as its help tag.
    public func help(for state: LaneMenuState) -> String? {
        switch self {
        case .openInOwner: "Another app on this Mac has this session open. Bring it forward with this row selected; nothing is attached here."
        case .resume: "Continue this stopped session's conversation in this pane"
        case .resumeHere: "Stop the background session, then continue its conversation in this pane"
        case .resumeSession: "Choose a conversation from this lane's folder: a running one is attached, a stopped one resumes in a new row"
        case .bringSessionHere: "This conversation is open in another app. Find who has it and move it into this row, without stopping anything unasked"
        case .takeOverHere:
            "This conversation is open in another app or terminal. Make it usable here: a terminal's tmux clients are detached, or that one idle Codex is asked to exit. Nothing else is touched, and if the holder is not certain nothing is done."
        case .switchToClaude, .switchToCodex:
            "Run this lane on the other agent. The session it was on keeps running."
        case .reattach:
            state.keepsRunningWhenDetached ? "Attach this session here, or continue its conversation if it is stopped" : "End this terminal and start the lane again"
        case .detach: nil
        case .close:
            state.keepsRunningWhenDetached
                ? "Take the row away and close its terminal here. The agent keeps running, and the row stays away until you open it again."
                : "Take the row away. This lane's agent ends with its terminal."
        case .keepBesideTabs:
            state.isKeptBesideTabs
                ? "Let the chat beside the tabs follow the row selected in Agents again"
                : "Show this chat beside every tab, and keep it there whichever row is selected in Agents"
        case .stop:
            state.isDetached
                ? "End the agent's process; this row goes with it"
                : "End the agent's process. Its conversation is kept: Undo, or opening the lane again, resumes it."
        default: nil
        }
    }
}

/// A submenu on a lane's menu.
public enum LaneMenuSubmenu: Hashable, Sendable {
    /// Folded into ``switchAgent``, which lists the same backends; no plan
    /// has it any more.
    @available(*, deprecated, message: "Reopen As is part of Switch Agent")
    case reopenAs
    /// Switch to Claude and Switch to Codex on their keys, then each backend.
    case switchAgent
    case duplicate, runOn, adopt, moveToSection, pullRequests
    /// Start With: each agent on each Mac (``AgentLaneStore/startMenu(for:)``). A row with a session keeps it and gets a
    /// new one in the same folder; a row that never had one starts as the agent chosen.
    case startWith
    /// A found session's rows to merge it into: the saved lanes in its folder.
    case mergeInto
    /// The lane's other live sessions, which the list keeps collapsed.
    case otherSessions
}

/// One entry of a lane's menu, in the order it is shown.
public enum LaneMenuItem: Hashable, Sendable {
    case command(LaneMenuCommand)
    case submenu(LaneMenuSubmenu)
    /// An Open localhost item for each port the lane listens on.
    case ports
    case divider
    /// The app's own items, after a divider (see ``LaneAction``).
    case appItems
}

/// What decides which items a lane's menu has.
public struct LaneMenuState: Equatable, Sendable {
    public var laneTitle = "Lane"
    /// A session found running with no row.
    public var isDetached = false
    public var isStarted = true
    /// The name of the app on this Mac that has the row's running session in its terminal, when one does.
    public var openElsewhereApp: String?
    public var isAttached = true
    public var isPinned = false
    public var needsAttention = false
    public var hasCustomName = false
    public var isClosable = true
    public var canStop = false
    public var canResume = false
    /// A Claude can list this lane's folder, for Open Past Session….
    public var canResumeSession = false
    /// A Codex lane is on the lock screen: its conversation is open elsewhere.
    public var canBringSession = false
    /// The same lock screen, where Take Over Here acts on the one conversation the lane was started with.
    public var canTakeOver = false
    /// The lane's session outlives its terminal, so closing it leaves it running.
    public var keepsRunningWhenDetached = true
    public var hasReopenChoices = false
    public var hasRunOnHosts = false
    /// The row has a folder a session can be started in with a chosen agent and Mac.
    public var hasStartChoices = false
    public var hasPullRequests = false
    public var hasPorts = false
    public var hasBranch = false
    public var hasDirectory = true
    public var summariesAvailable = false
    public var hasAppItems = false
    /// A found session has a saved lane in its folder to merge into.
    public var canMerge = false
    /// The lane has other live sessions than the one it shows.
    public var hasOtherSessions = false
    /// The app shows a chat beside its tabs, so the row can be kept there.
    public var offersBesideTabs = false
    /// The row is the one kept beside the tabs.
    public var isKeptBesideTabs = false

    public init() {}
}

/// The menu: every lane menu, in every app, is this list.
public enum LaneMenuPlan {
    public static func items(_ state: LaneMenuState) -> [LaneMenuItem] {
        // A found session already open in a terminal here is in use like any
        // lane, so it gets the lane's menu (Duplicate, Rename, Stop, ...); one
        // not attached is only offered what can bring it back.
        state.isDetached && !state.isAttached ? detachedItems(state) : laneItems(state)
    }

    /// Six groups, each under a divider: the session, the agent, the row's
    /// name and place, what to copy or open, the app's own items, and last
    /// the commands that take the row away or end its agent.
    private static func laneItems(_ s: LaneMenuState) -> [LaneMenuItem] {
        var items: [LaneMenuItem] = [.command(.open)]
        if s.openElsewhereApp != nil { items.append(.command(.openInOwner)) }
        // A found session open here has nothing to reattach.
        if !s.isDetached { items.append(.command(.reattach)) }
        if s.canResume { items.append(.command(.resumeHere)) }
        if s.canTakeOver { items.append(.command(.takeOverHere)) }
        if s.canBringSession { items.append(.command(.bringSessionHere)) }
        if s.offersBesideTabs { items.append(.command(.keepBesideTabs)) }
        items.append(.divider)

        items.append(.command(.message))
        if s.needsAttention { items.append(.command(.markRead)) }
        items.append(.submenu(.switchAgent))
        if s.hasStartChoices { items.append(.submenu(.startWith)) }
        if s.hasRunOnHosts { items.append(.submenu(.runOn)) }
        items.append(.submenu(.duplicate))
        if s.hasOtherSessions { items.append(.submenu(.otherSessions)) }
        items.append(.divider)

        items.append(.command(.rename))
        if s.hasCustomName { items.append(.command(.automaticName)) }
        // A found session becomes a lane of the person's own by keeping it in a section.
        items += [.command(.changeIcon), .command(.pin), .submenu(s.isDetached ? .adopt : .moveToSection)]
        if s.isDetached, s.canMerge { items.append(.submenu(.mergeInto)) }
        items.append(.divider)

        if s.hasPullRequests { items.append(.submenu(.pullRequests)) }
        if s.hasPorts { items.append(.ports) }
        if s.hasBranch { items.append(.command(.copyBranch)) }
        items.append(.command(.copyPath))
        if s.summariesAvailable { items.append(.command(.copySummary)) }
        items += [.command(.copyLastPrompt), .command(.showInFinder)]

        if s.hasAppItems { items += [.divider, .appItems] }

        // Every row can be closed: a saved lane is taken away, a found row
        // hidden, and an app's own row has its terminal ended. The session
        // keeps running; Stop Agent is what ends it.
        items += [.divider, .command(.close)]
        if s.canStop { items.append(.command(.stop)) }
        return items
    }

    /// The commands at the top of the Switch Agent submenu, above its list
    /// of backends.
    public static let switchAgentCommands: [LaneMenuCommand] = [.switchToClaude, .switchToCodex]

    private static func detachedItems(_ s: LaneMenuState) -> [LaneMenuItem] {
        var items: [LaneMenuItem] = []
        if s.openElsewhereApp != nil { items.append(.command(.openInOwner)) }
        items.append(.command(.reattach))
        if s.canResume { items.append(.command(.resumeHere)) }
        if s.canTakeOver { items.append(.command(.takeOverHere)) }
        if s.canBringSession { items.append(.command(.bringSessionHere)) }
        items.append(.submenu(.adopt))
        if s.canMerge { items.append(.submenu(.mergeInto)) }
        items += [.divider, .command(.close), .command(.stop), .divider]
        if s.hasDirectory { items += [.command(.copyPath), .command(.showInFinder)] }
        items.append(.command(.copySessionName))
        return items
    }

    /// The commands of ``items(_:)`` in order, with Switch Agent's own
    /// commands where that submenu is.
    public static func commands(_ state: LaneMenuState) -> [LaneMenuCommand] {
        items(state).flatMap { item -> [LaneMenuCommand] in
            switch item {
            case .command(let command): [command]
            case .submenu(.switchAgent): switchAgentCommands
            default: []
            }
        }
    }
}

extension AgentLaneStore {
    /// The state a lane's menu is built from.
    func menuState(for session: AgentLaneSession, hasAppItems: Bool = false) -> LaneMenuState {
        let lane = session.lane
        var state = LaneMenuState()
        state.laneTitle = session.title
        state.isDetached = isDetached(lane.id)
        state.isStarted = session.isStarted
        state.openElsewhereApp = session.openElsewhere?.appName
        state.isAttached = session.isAttached
        state.isPinned = layout.pinned.contains(lane.id)
        state.needsAttention = session.needsAttention
        state.hasCustomName = session.customTitle != nil
        state.isClosable = lane.isClosable
        state.canStop = canStop(lane.id)
        // Resume Here stops a running background session first; a stopped one is resumed by Reattach.
        state.canResume = canResumeBackground(lane.id) && isBackgroundLive(lane.id)
        state.canResumeSession = canResumeSession(lane.id)
        state.canBringSession = canBringSession(lane.id)
        state.canTakeOver = canTakeOver(lane.id)
        state.keepsRunningWhenDetached = session.backend.keepsRunningWhenDetached
        state.hasReopenChoices = !configuration.reopenChoices.isEmpty
        state.hasRunOnHosts = !runOnHosts(for: lane.id).isEmpty
        state.hasStartChoices = !detachedIDs.contains(lane.id) && (lane.directory != nil || session.isStarted)
        state.hasPullRequests = !session.displayedPullRequests.isEmpty
        state.hasPorts = !session.rowMetadata.ports.isEmpty
        state.hasBranch = session.rowMetadata.branch != nil
        state.hasDirectory = lane.directory != nil
        state.summariesAvailable = summariesAvailable
        state.hasAppItems = hasAppItems
        state.canMerge = !(mergeTargets[lane.id] ?? []).isEmpty
        state.hasOtherSessions = !(siblingRows[lane.id] ?? []).isEmpty
        state.offersBesideTabs = chatBesideTabs.isAdopted
        state.isKeptBesideTabs = chatBesideTabs.isKept(lane.id)
        return state
    }

    /// The key a menu item for `command` shows and answers: its binding, and for
    /// Switch to Claude and Codex only while a lane has the keyboard.
    func menuBinding(for command: LaneMenuCommand) -> LaneKeyBinding? {
        guard let action = command.shortcutAction else { return nil }
        if command.keyNeedsLaneFocus, !(lanesHaveKeyboard && configuration.shortcuts.contains(.reopen)) { return nil }
        return shortcuts.binding(for: action)
    }

    /// Whether a lane's menu offers the command now.
    func isEnabled(_ command: LaneMenuCommand, for session: AgentLaneSession) -> Bool {
        let id = session.lane.id
        switch command {
        // A row whose session ended has the same Reattach here as in its bar: exactly that session, or nothing.
        case .openInOwner: return session.openElsewhere != nil
        case .reattach: return isDetached(id) || session.isStarted || session.endedSession != nil || canResumeBackground(id)
        case .resume: return canResumeBackground(id)
        case .resumeHere: return isBackgroundLive(id)
        case .resumeSession: return canResumeSession(id)
        case .bringSessionHere: return canBringSession(id)
        case .takeOverHere: return canTakeOver(id)
        case .switchToClaude: return canSwitch(id, to: .claude)
        case .switchToCodex: return canSwitch(id, to: .codex)
        // Retired: no menu lists it, and an old binding must find it off.
        case .detach: return false
        case .stop: return canStop(id)
        case .copySummary: return !(session.summary?.isEmpty ?? true)
        case .copyLastPrompt: return !session.recentPrompts.isEmpty
        default: return true
        }
    }

    /// Run a menu command on a lane. Stop stops at once: the note it leaves in the sidebar has Undo, as ⌘Z does.
    func perform(_ command: LaneMenuCommand, on session: AgentLaneSession, openWindow: OpenWindowAction?) {
        let lane = session.lane
        switch command {
        case .open: openAction(lane.id)
        // If the owner has gone since the menu was drawn, the row opens here as it would have.
        case .openInOwner: if !openInOwner(session) { openAction(lane.id) }
        case .reattach: reattach(lane.id, origin: .person)
        // Retired from the menus; the ended-agent bar's button runs it, once the agent has said its session ended.
        case .resume: resumeBackground(lane.id, stoppingBackground: false, forced: true)
        case .resumeHere: resumeBackground(lane.id, stoppingBackground: true)
        case .resumeSession: chooseSessionToResume(in: lane.id)
        case .bringSessionHere: startBringSession(lane.id)
        case .takeOverHere: takeOverHere(lane.id)
        case .switchToClaude: switchAgent(lane.id, to: .claude)
        case .switchToCodex: switchAgent(lane.id, to: .codex)
        // Retired: a saved or custom binding to it does nothing.
        case .detach: break
        case .message: if let openWindow { _ = showMessageAgent(to: lane.id, openWindow: openWindow) }
        case .markRead: markRead(lane.id)
        case .changeIcon: menus.choosingIcon = lane.id
        case .rename: menus.rename(session)
        case .automaticName: rename(lane.id, to: nil)
        case .pin: setPinned(lane.id, !layout.pinned.contains(lane.id))
        case .close: close(lane.id, origin: .person)
        case .stop: stopLanes([lane.id])
        case .copyBranch: if let branch = session.rowMetadata.branch { Self.copyToPasteboard(branch) }
        case .copyPath: Self.copyToPasteboard(session.currentDirectory)
        case .copySummary: copySummary(of: lane.id)
        case .copyLastPrompt: copyLastPrompt(of: lane.id)
        case .showInFinder:
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: session.currentDirectory)])
        case .copySessionName: Self.copyToPasteboard(lane.sessionName ?? lane.title)
        case .keepBesideTabs:
            if chatBesideTabs.isKept(lane.id) { chatBesideTabs.stopKeeping(lane.id) } else { chatBesideTabs.keep(lane.id) }
        }
    }

    static func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// One command of a lane's menu, as a button with its shared name, shortcut and help.
struct LaneMenuButton: View {
    @ObservedObject var store: AgentLaneStore
    @ObservedObject var session: AgentLaneSession
    let command: LaneMenuCommand
    var reveal: () -> Void = {}
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let state = store.menuState(for: session)
        Button(command.title(for: state)) {
            reveal()
            store.perform(command, on: session, openWindow: openWindow)
        }
        .laneShortcut(store.menuBinding(for: command))
        .disabled(!store.isEnabled(command, for: session))
        .help(command.help(for: state) ?? "")
    }
}

extension AgentLaneStore {
    /// The backend that runs `agent` for a lane: in the mode the lane is in
    /// now (a session that outlives the terminal, or run directly), else the
    /// other mode, else none.
    func switchBackendID(for id: AgentLane.ID, to agent: LaneAgentKind) -> String? {
        let current = lanes.first { $0.id == id }.flatMap { agentKind(ofBackend: $0.backendID) }
        let modes = [current?.isRemote ?? true, !(current?.isRemote ?? true)]
        for remote in modes {
            if let kind = LaneReopenChoice.Kind(agent: agent.rawValue, remote: remote), let backend = backendID(forAgent: kind) {
                return backend
            }
        }
        return nil
    }

    func canSwitch(_ id: AgentLane.ID, to agent: LaneAgentKind) -> Bool {
        sessions[id] != nil && switchBackendID(for: id, to: agent) != nil
    }

    /// Run a lane on `agent`: the row keeps its place, name and folder, and
    /// the session it was on keeps running. False when no backend runs it.
    @discardableResult
    public func switchAgent(_ id: AgentLane.ID, to agent: LaneAgentKind) -> Bool {
        guard sessions[id] != nil, let backend = switchBackendID(for: id, to: agent) else { return false }
        reopen(id, as: backend)
        return true
    }
}
