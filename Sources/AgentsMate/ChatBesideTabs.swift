import AppKit
import SwiftUI

/// The docked agent: one live agent beside whichever tab a window shows, so a conversation
/// follows the person out of Agents mode and around the app.
///
/// The store holds one of these (``AgentLaneStore/chatBesideTabs``). What it
/// keeps:
///
/// - per window, whether the column is shown and how wide it is, under a key
///   the app names (`"main"` for a single-window app);
/// - per app, the chat the column is kept on ("Keep This Agent"), and the chats
///   it showed last, most recent first, for the fallback when a row goes.
///
/// Which chat the column shows is ``target(locked:selected:recent:exists:)``:
/// the kept chat while there is one, else the chat selected in Agents, else
/// the last one the column showed that still has a row.
///
/// Nothing here starts, attaches or selects a session by itself; the column
/// view asks the store to show the selected chat as Agents would when it
/// comes on screen, and every other start is the person's click.
@MainActor
public final class ChatBesideTabs: ObservableObject {
    /// The narrowest a terminal is still useful at.
    nonisolated public static let minimumWidth: CGFloat = 360
    /// The part of the window the column takes until the person drags it to a width of their own.
    nonisolated public static let defaultFraction: CGFloat = 0.3
    /// The symbol of every "dock the agent" control: something moving into a pane at the right. Never the plain
    /// sidebar glyph, which every other column uses.
    nonisolated public static let dockSymbol = "rectangle.trailinghalf.inset.filled.arrow.trailing"
    /// The room the tab keeps beside the column, however wide it is dragged.
    nonisolated public static let tabMinimumWidth: CGFloat = 420
    /// The bar over the column's terminal: a title and a status line.
    nonisolated static let headerHeight: CGFloat = 40
    /// How far in from its edge a borderless menu draws its title (measured on macOS 27); the header's status line is
    /// moved in by the same amount so the two lines start together.
    nonisolated static let menuTitleInset: CGFloat = 3
    /// How many chats the fallback remembers.
    static let recentLimit = 20

    /// The chat the column is kept on, whatever is selected in Agents. Saved per app.
    @Published public private(set) var lockedID: AgentLane.ID?
    /// The chats the column showed, most recent first. Saved per app.
    @Published private(set) var recent: [AgentLane.ID] = []
    /// An app put the column in a window once. Until then nothing about it is
    /// offered: no toolbar button, menu item, row command or shortcut.
    @Published public private(set) var isAdopted: Bool
    /// Each window's column, by the key the app gave it.
    @Published private(set) var windows: [String: WindowState] = [:]

    struct WindowState {
        var shown: Bool
        /// The width the person dragged it to; nil opens it at ``defaultFraction`` of the window.
        var width: CGFloat?
        weak var window: NSWindow?
        /// The chat the column draws now, while it is on screen; nil while hidden.
        var visibleTarget: AgentLane.ID?
    }

    /// What each window's toolbar says about leaving Agents mode, so the menu
    /// bar's command does what its toggle does. Not published: the toolbar
    /// writes it as it draws.
    struct AgentsExit {
        var isOn: Bool
        var leave: () -> Void
    }
    var agentsExits: [String: AgentsExit] = [:]

    private let defaults: UserDefaults
    private let prefix: String
    /// The lanes and selection the column follows. Weak: the store owns this.
    weak var store: AgentLaneStore?

    init(store: AgentLaneStore?, defaults: UserDefaults, prefix: String) {
        self.store = store
        self.defaults = defaults
        self.prefix = prefix + "chatBesideTabs."
        lockedID = defaults.string(forKey: self.prefix + "locked")
        recent = defaults.stringArray(forKey: self.prefix + "recent") ?? []
        isAdopted = defaults.bool(forKey: self.prefix + "adopted")
    }

    // MARK: Rules

    /// The chat the column shows: the kept one while its row exists, else the
    /// one selected in Agents, else the most recent one the column showed that
    /// still exists. Nil leaves the column's empty state.
    nonisolated static func target(locked: AgentLane.ID?, selected: AgentLane.ID?, recent: [AgentLane.ID],
                                   exists: (AgentLane.ID) -> Bool) -> AgentLane.ID? {
        if let locked, exists(locked) { return locked }
        if let selected, exists(selected) { return selected }
        return recent.first(where: exists)
    }

    /// A window's minimum width with the column open or closed: the app's own minimum, plus the column's
    /// minimum and its divider while it shows.
    nonisolated static func windowMinimumWidth(base: CGFloat, shown: Bool) -> CGFloat {
        shown ? base + minimumWidth + 1 : base
    }

    /// The terminal's floor beside a trailing column in Agents mode.
    nonisolated public static let agentsTerminalMinimumWidth: CGFloat = 480
    /// About 80 columns of the terminal's text: what the terminal keeps when the screen has room for it.
    nonisolated public static let agentsTerminalComfortableWidth: CGFloat = 660

    /// A window's minimum width in Agents mode with a trailing column (such as Changes) open: the sidebar at its
    /// widest, the terminal and the column. The terminal keeps about 80 columns when the screen has room for that,
    /// and never less than ``agentsTerminalMinimumWidth``.
    nonisolated static func agentsWindowMinimumWidth(base: CGFloat, sidebar: CGFloat, column: CGFloat?,
                                                     screen: CGFloat?) -> CGFloat {
        guard let column else { return base }
        let fixed = sidebar + column + 2
        let comfortable = fixed + agentsTerminalComfortableWidth
        let terminal = screen.map { comfortable <= $0 } ?? false ? agentsTerminalComfortableWidth : agentsTerminalMinimumWidth
        return max(base, fixed + terminal)
    }

    /// The width the column is drawn at: the saved width, never under
    /// ``minimumWidth``, and narrowed so the tab keeps ``tabMinimumWidth`` of
    /// `available`. There is no fixed cap, so a large display gives a wide chat. A window too narrow for both still
    /// gets a usable terminal.
    /// `tabMinimum` is the app's own minimum for the tab, from ``SwiftUI/View/agentWindowMinimumWidth(_:window:base:showsTabs:sidebar:agentsColumn:)``:
    /// the column leaves the tab at least that, so at the window's minimum the column is at its own minimum and
    /// the tab gets all of its width.
    /// With no `saved` width it is ``defaultFraction`` of `available`.
    nonisolated static func columnWidth(saved: CGFloat?, available: CGFloat, tabMinimum: CGFloat = 0) -> CGFloat {
        let wanted = max(saved ?? (available * defaultFraction).rounded(), minimumWidth)
        guard available > 0 else { return wanted }
        let tabRoom = max(tabMinimumWidth, tabMinimum)
        return max(minimumWidth, min(wanted, available - tabRoom - 1))
    }

    /// The chat the column shows now.
    public var target: AgentLane.ID? {
        guard let store else { return nil }
        return Self.target(locked: lockedID, selected: store.selectedID, recent: recent) { store.sessions[$0] != nil }
    }

    /// Whether the column shows the kept chat rather than following Agents.
    public var isLocked: Bool { lockedID != nil && lockedID == target }

    // MARK: Windows

    /// The column's state in a window, read from what was saved the first time.
    func state(_ key: String) -> WindowState {
        if let state = windows[key] { return state }
        let saved = defaults.double(forKey: prefix + key + ".width")
        return WindowState(shown: defaults.bool(forKey: prefix + key + ".shown"),
                           width: saved > 0 ? CGFloat(saved) : nil)
    }

    public func isShown(in key: String = "main") -> Bool { state(key).shown }

    /// The width the person dragged the column to, or nil while it opens at ``defaultFraction`` of the window.
    public func width(in key: String = "main") -> CGFloat? { state(key).width }

    /// An app has put the column in a window: from now on the toolbar, menus
    /// and rows offer it. Kept, so the commands are there at the next launch
    /// before a tab is shown.
    func adopt(window key: String, window: NSWindow?) {
        if !isAdopted {
            isAdopted = true
            defaults.set(true, forKey: prefix + "adopted")
        }
        note(window: window, for: key)
    }

    /// Remember which NSWindow a key is, for the menu bar's commands.
    func note(window: NSWindow?, for key: String) {
        var state = state(key)
        guard state.window !== window || windows[key] == nil else { return }
        if window != nil || state.window == nil { state.window = window }
        windows[key] = state
    }

    /// The key of the window in front: the key window's, else the only one.
    var frontWindowKey: String? {
        if let key = NSApp?.keyWindow, let hit = windows.first(where: { $0.value.window === key }) { return hit.key }
        if let main = NSApp?.mainWindow, let hit = windows.first(where: { $0.value.window === main }) { return hit.key }
        return windows.count == 1 ? windows.first?.key : (windows["main"] != nil ? "main" : nil)
    }

    /// Show or hide the column. `byPerson` gives the chat the keyboard when it
    /// opens; a restore or a tab switch never takes it from the tab.
    public func setShown(_ shown: Bool, in key: String = "main", byPerson: Bool = true) {
        var state = state(key)
        let changed = state.shown != shown
        state.shown = shown
        windows[key] = state
        defaults.set(shown, forKey: prefix + key + ".shown")
        if changed, shown, byPerson, let id = target { store?.sessions[id]?.wantsFocus = true }
    }

    public func toggle(in key: String = "main") { setShown(!isShown(in: key), in: key) }

    public func setWidth(_ width: CGFloat, in key: String = "main") {
        var state = state(key)
        let width = max(width, Self.minimumWidth)
        state.width = width
        windows[key] = state
        defaults.set(Double(width), forKey: prefix + key + ".width")
    }

    /// Back to ``defaultFraction`` of the window, with no width saved.
    func resetWidth(in key: String = "main") {
        var state = state(key)
        state.width = nil
        windows[key] = state
        defaults.removeObject(forKey: prefix + key + ".width")
    }

    // MARK: Keeping a chat

    /// Keep the column on `id` (nil goes back to following Agents).
    public func setLocked(_ id: AgentLane.ID?) {
        guard lockedID != id else { return }
        lockedID = id
        defaults.set(id, forKey: prefix + "locked")
    }

    /// Keep Docked, from a row's menu: keep the column on this row and
    /// turn it on in the window in front. It shows when a tab is chosen.
    public func keep(_ id: AgentLane.ID) {
        setLocked(id)
        if let key = frontWindowKey ?? windows.keys.sorted().first { setShown(true, in: key, byPerson: false) }
        noteRecent(id)
    }

    /// Stop keeping the row, if it is the kept one.
    public func stopKeeping(_ id: AgentLane.ID) {
        if lockedID == id { setLocked(nil) }
    }

    public func isKept(_ id: AgentLane.ID) -> Bool { lockedID == id }

    // MARK: Docking

    /// The window `key` went from Agents to a tab: the agent the person was working with comes along, docked. The
    /// board of all agents, or a row with no terminal open, brings nothing; a kept agent stays the one shown.
    func dockAfterAgents(in key: String) {
        guard isAdopted, let store, !store.isHomeShown, let id = store.selectedID,
              store.sessions[id]?.isAttached == true else { return }
        setShown(true, in: key, byPerson: false)
    }

    /// Whether Agents mode fills the window, so there is no tab to dock beside.
    private func agentsFills(_ key: String) -> Bool {
        guard let store else { return false }
        return store.dockVisible ? store.dockMaximized : agentsExits[key]?.isOn == true
    }

    /// See ``AgentLaneStore/dockAgent(_:window:intent:)``.
    func dock(_ id: AgentLane.ID?, in key: String?, intent: LaneOpenIntent) -> Bool {
        guard isAdopted, let store, let key = key ?? frontWindowKey else { return false }
        if let id, store.sessions[id] == nil { return false }
        if !agentsFills(key) {
            if store.dockVisible { store.hideDock() }
            if let id, lockedID != nil { setLocked(id) }
            setShown(true, in: key, byPerson: id == nil)
        }
        if let id { store.open(id, focus: true, origin: .person, intent: intent) }
        return true
    }

    /// The agent New Lane in Same Folder starts from: the docked one while it is on screen, else the selected one.
    var newLaneSource: AgentLane.ID? {
        if let key = frontWindowKey, isOnScreen(in: key), let target { return target }
        return store?.selectedID
    }

    /// Whether a new lane can start in the folder `id` works in: as a copy of the row, or, for a row that cannot be
    /// copied, as a plain new lane when the folder is on this Mac.
    func canStartInSameFolder(as id: AgentLane.ID) -> Bool {
        guard let store else { return false }
        return store.canDuplicate(id) || localFolder(of: id) != nil
    }

    private func localFolder(of id: AgentLane.ID) -> URL? {
        guard let lane = store?.sessions[id]?.lane, store?.isThisMac(lane.host) == true else { return nil }
        return lane.directory
    }

    /// Start a new lane in the folder `id` works in, and show it where `id` was.
    @discardableResult
    func newLaneInSameFolder(as id: AgentLane.ID) -> AgentLaneSession? {
        guard let store else { return nil }
        let started = store.canDuplicate(id) ? store.duplicate(id, origin: .person)
            : localFolder(of: id).flatMap { store.openNewLane(in: $0, separate: true, origin: .person, intent: .resume) }
        guard let added = started else { return nil }
        if isLocked { setLocked(added.id) }
        return added
    }

    // MARK: What is on screen

    /// The column in `key` draws `id` now, or nothing (nil). A chat on screen
    /// in a column counts as seen, as it does in Agents.
    func noteVisible(_ id: AgentLane.ID?, in key: String) {
        var state = state(key)
        guard state.visibleTarget != id || windows[key] == nil else { return }
        state.visibleTarget = id
        windows[key] = state
        if let id { noteRecent(id) }
        store?.besideTabsShown = Set(windows.values.compactMap(\.visibleTarget))
    }

    private func noteRecent(_ id: AgentLane.ID) {
        guard recent.first != id else { return }
        recent.removeAll { $0 == id }
        recent.insert(id, at: 0)
        if recent.count > Self.recentLimit { recent.removeLast(recent.count - Self.recentLimit) }
        defaults.set(recent, forKey: prefix + "recent")
    }
}

/// Where a terminal is drawn: Agents mode (its detail pane or a dock), or
/// the column beside the tabs.
enum TerminalPlace: Sendable { case agents, column }

/// One session's terminal is one NSView, so it can be in one place at a time.
/// This decides which host has it when more than one wants it, so two never
/// take it from each other in turn.
///
/// - A host that has nothing to take it from, or whose rival is gone or out
///   of every window, takes it.
/// - A host in the same window as the holder takes it: that is the window
///   switching between a tab and Agents, which re-hosts the view in place.
/// - Agents takes it from another Agents window, as it always has, and from a
///   column in another window that only followed the selection there.
/// - A column never takes it from another window by itself; it shows a
///   placeholder with Show Here, and Show Here takes it from anyone. A view
///   taken with Show Here stays until the person moves it again.
@MainActor
final class TerminalHosting {
    struct Holder {
        weak var host: TerminalContainer?
        var place: TerminalPlace
        var explicit: Bool
    }

    private(set) var holders: [AgentLane.ID: Holder] = [:]
    /// Hosts that wanted a session's view and were turned away, so they can
    /// take it when its holder goes.
    private var waiting: [AgentLane.ID: NSHashTable<TerminalContainer>] = [:]

    /// The host that has the session's view, if it is still alive.
    func holder(of id: AgentLane.ID) -> TerminalContainer? { holders[id]?.host }

    /// Whether `host`, drawn at `place`, may take the session's view now.
    func mayTake(_ id: AgentLane.ID, host: TerminalContainer, place: TerminalPlace) -> Bool {
        guard let current = holders[id], let holder = current.host, holder !== host else { return true }
        guard let theirs = holder.window else { return true }
        if theirs === host.window { return true }
        if current.explicit { return false }
        return place == .agents
    }

    /// `host` has the session's view now.
    func took(_ id: AgentLane.ID, host: TerminalContainer, place: TerminalPlace, explicit: Bool) {
        let previous = holders[id]?.host
        let keepExplicit = previous === host && holders[id]?.explicit == true
        holders[id] = Holder(host: host, place: place, explicit: explicit || keepExplicit)
        waiting[id]?.remove(host)
        if let previous, previous !== host { previous.lostView() }
    }

    func wait(_ id: AgentLane.ID, host: TerminalContainer) {
        let table = waiting[id] ?? NSHashTable<TerminalContainer>.weakObjects()
        table.add(host)
        waiting[id] = table
    }

    /// `host` is going away or no longer shows the session: a host that was
    /// turned away for it may take it now.
    func release(_ id: AgentLane.ID, host: TerminalContainer) {
        waiting[id]?.remove(host)
        guard holders[id]?.host === host else { return }
        holders[id] = nil
        for other in waiting[id]?.allObjects ?? [] where other.window != nil {
            other.retake()
            if holders[id] != nil { break }
        }
    }
}

extension AgentLaneStore {
    /// Show an agent docked beside the tab the person is on: what every "ask the agent" or "send to the agent"
    /// button in an app calls, so the page stays in view. `id` names the lane, opened as a click on its row would;
    /// nil shows the docked agent as it is. While Agents mode fills the window the lane opens there instead.
    ///
    /// Call it only from the person's own action. False, with nothing done, when the app has no docked agent or no
    /// such lane; the app then shows its agents its own way.
    @discardableResult
    public func dockAgent(_ id: AgentLane.ID? = nil, window: String? = nil, intent: LaneOpenIntent = .select) -> Bool {
        chatBesideTabs.dock(id, in: window, intent: intent)
    }
}
