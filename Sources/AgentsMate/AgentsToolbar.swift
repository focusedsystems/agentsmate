import AppKit
import SwiftUI

/// Constants of the main window toolbar every app shares.
public enum AgentsToolbar {
    /// The one symbol for every button that asks an agent about something on a page, in every app.
    public static let agentSymbol = "sparkles"

    /// The Agents button's icon: Lucide's `bot`, bundled. One value, so a
    /// different robot (Phosphor `robot`, Tabler `robot-face`) is one change.
    public static let agentsIcon = LaneIcon.bundled("bot")

    /// The Agents button's title, and the label AppKit knows its item by.
    public static let agentsTitle = "Agents"

    /// The height of the circular sidebar toggle the button sits beside, and
    /// so of the button.
    public static let buttonHeight: CGFloat = 36

    /// The toolbar's leading and trailing controls each take up to this much,
    /// and the tab bar is centred, so it can use the window less twice this.
    public static let sideReserve: CGFloat = 620

    /// The search field is narrower in a narrow window, so it keeps its place.
    public static func searchWidth(forWindow width: CGFloat) -> CGFloat { width < 1200 ? 240 : 320 }

    /// The labels of the window-wide items, which AppKit keeps ahead of the
    /// app's own when the toolbar runs short.
    public static let windowItemLabels: Set<String> = ["Back", "Forward", "Show Sidebar", "Hide Sidebar", "Search"]
}

/// What the toolbar's Agents button shows and does: one control for Agents
/// mode, with All Agents as the view it opens on.
public struct AgentsToolbarAgent {
    public var isOn: Bool
    public var icon: LaneIcon
    public var help: String
    public var action: () -> Void
    /// Entering Agents mode (the button pressed while off) selects All Agents
    /// in this store first.
    public var store: AgentLaneStore?

    public init(isOn: Bool, store: AgentLaneStore? = nil, icon: LaneIcon = AgentsToolbar.agentsIcon,
                help: String? = nil, action: @escaping () -> Void) {
        self.isOn = isOn
        self.store = store
        self.icon = icon
        self.help = help ?? (isOn ? "Leave Agents (⇧⌘A)" : "Work with your agents (⇧⌘A)")
        self.action = action
    }

    /// Press the button: All Agents first when it is entering Agents mode.
    @MainActor
    func press() {
        if !isOn { store?.showHome() }
        action()
    }

    /// What a second click on the selected Agents segment says it does, or nil
    /// when it does nothing: the app has no Home, or there are no lanes to show.
    @MainActor
    var secondClickHint: String? {
        guard isOn, let store, store.configuration.showsHome, !store.lanes.isEmpty else { return nil }
        return "Click again to show All Agents"
    }

    /// Choose the Agents segment of the switcher: enters Agents mode (on All
    /// Agents) when it is off. When it is already on, it shows All Agents,
    /// which only sets what the window shows and never opens a lane.
    @MainActor
    func chooseSegment() {
        guard isOn else { return press() }
        guard secondClickHint != nil else { return }
        store?.showHome()
    }
}

/// Agents mode as a menu command: ⇧⌘A toggles it in every app, from the Agent
/// menu, so the key is bound once and works with or without a toolbar. `isOn`
/// is read when the menu is built.
public struct AgentsModeSwitch {
    public var isOn: @MainActor () -> Bool
    public var store: AgentLaneStore?
    public var toggle: @MainActor () -> Void

    public init(isOn: @escaping @MainActor () -> Bool, store: AgentLaneStore? = nil,
                toggle: @escaping @MainActor () -> Void) {
        self.isOn = isOn
        self.store = store
        self.toggle = toggle
    }

    /// The menu item's title.
    @MainActor
    public var title: String { isOn() ? "Leave Agents" : "Work with Agents" }

    /// Toggle: entering lands on All Agents.
    @MainActor
    public func perform() {
        if !isOn() { store?.showHome() }
        toggle()
    }
}

/// The tabs of the centre switcher, Agents first. Agents is a segment of its
/// own, not one of the app's tabs, so the apps' tab type is wrapped.
public enum AgentsTabID<ID: Hashable>: Hashable {
    case agents
    case tab(ID)
}

enum AgentsSegments {
    /// Agents (when the app has it) followed by the app's tabs.
    @MainActor
    static func tabs<ID: Hashable>(agent: AgentsToolbarAgent?, _ tabs: [CollapsingTab<ID>]) -> [CollapsingTab<AgentsTabID<ID>>] {
        var all: [CollapsingTab<AgentsTabID<ID>>] = []
        if let agent {
            var agentsTab = CollapsingTab<AgentsTabID<ID>>(id: .agents, title: AgentsToolbar.agentsTitle, icon: agent.icon,
                                                           shortcut: "⇧⌘A")
            agentsTab.hint = agent.secondClickHint
            all.append(agentsTab)
        }
        all += tabs.map {
            var tab = CollapsingTab<AgentsTabID<ID>>(id: .tab($0.id), title: $0.title, systemImage: $0.systemImage,
                                                    shortcut: $0.shortcut)
            tab.icon = $0.icon
            return tab
        }
        return all
    }

    /// Agents is the only selected segment while Agents mode is on.
    static func selected<ID: Hashable>(agent: AgentsToolbarAgent?, _ selection: ID) -> AgentsTabID<ID> {
        agent?.isOn == true ? .agents : .tab(selection)
    }

    /// A click on a segment. Another tab leaves Agents mode through the
    /// app's `onSelect`, which runs on every click, the open tab included,
    /// and is where the app ends Agents mode; Agents itself is entered once.
    @MainActor
    static func choose<ID: Hashable>(_ segment: AgentsTabID<ID>, agent: AgentsToolbarAgent?, selection: Binding<ID>,
                                     onSelect: () -> Void) {
        switch segment {
        case .agents: agent?.chooseSegment()
        case .tab(let id):
            onSelect()
            selection.wrappedValue = id
        }
    }
}

/// What Back and Forward in the toolbar know and do.
public struct AgentsToolbarHistory {
    public var canGoBack: Bool
    public var canGoForward: Bool
    public var goBack: () -> Void
    public var goForward: () -> Void
    /// The shortcuts the app's menu really gives Back and Forward, such as
    /// `⌘[`, for the tooltips. Nil shows none, so a tooltip never names a key
    /// the app does not use.
    public var backShortcut: String?
    public var forwardShortcut: String?

    public init(canGoBack: Bool, canGoForward: Bool, backShortcut: String? = nil, forwardShortcut: String? = nil,
                goBack: @escaping () -> Void, goForward: @escaping () -> Void) {
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.backShortcut = backShortcut
        self.forwardShortcut = forwardShortcut
        self.goBack = goBack
        self.goForward = goForward
    }
}

/// The toolbar's Agents control: a robot and "Agents", as tall as the circular
/// sidebar toggle it sits beside. Always on neutral glass, never a coloured
/// fill: the robot and label are in the accent colour while Agents mode is
/// off, as the way in, and in the label colour while it is on. It carries
/// ⇧⌘A, which toggles Agents mode from anywhere.
public struct AgentsToolbarButton: View {
    private let agent: AgentsToolbarAgent
    /// Off only offscreen, where the system's glass does not draw.
    private var drawsGlass = true

    public init(_ agent: AgentsToolbarAgent) { self.agent = agent }

    init(_ agent: AgentsToolbarAgent, drawsGlass: Bool) {
        self.agent = agent
        self.drawsGlass = drawsGlass
    }

    public var body: some View {
        let isOn = agent.isOn
        let button = Button { agent.press() } label: {
            HStack(spacing: 6) {
                LaneIconView(icon: agent.icon, tint: isOn ? Color.primary : Color.accentColor, size: 16)
                    .accessibilityHidden(true)
                Text(AgentsToolbar.agentsTitle)
            }
            .foregroundStyle(isOn ? Color.primary : Color.accentColor)
            .padding(.horizontal, 14)
            .frame(height: AgentsToolbar.buttonHeight)
        }
        styled(button, isOn: isOn)
            .keyboardShortcut("a", modifiers: [.command, .shift])
            .help(agent.help)
            .accessibilityLabel(AgentsToolbar.agentsTitle)
            .accessibilityValue(isOn ? "On" : "Off")
            .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    @ViewBuilder
    private func styled(_ button: some View, isOn: Bool) -> some View {
        if !drawsGlass {
            button.buttonStyle(.plain)
                .background(Color.primary.opacity(0.08), in: Capsule())
        } else {
            button.buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .capsule)
                .contentShape(Capsule())
        }
    }
}

/// Back and Forward, the same pair on every app.
public struct AgentsToolbarHistoryButtons: View {
    private let history: AgentsToolbarHistory
    /// Drawn behind Back, which is in the toolbar in every mode.
    private var note: AgentsExitNote?

    public init(_ history: AgentsToolbarHistory) { self.history = history }

    init(_ history: AgentsToolbarHistory, note: AgentsExitNote?) {
        self.history = history
        self.note = note
    }

    public var body: some View {
        Button(action: history.goBack) {
            Label("Back", systemImage: "chevron.left")
        }
        .help(history.backShortcut.map { "Back (\($0))" } ?? "Back")
        .disabled(!history.canGoBack)
        .background { note }
        Button(action: history.goForward) {
            Label("Forward", systemImage: "chevron.right")
        }
        .help(history.forwardShortcut.map { "Forward (\($0))" } ?? "Forward")
        .disabled(!history.canGoForward)
    }
}

/// The main window's toolbar: the sidebar toggle, Back and Forward, the
/// switcher in the centre with Agents as its first segment, then whatever the
/// app puts at the right. The same in every app, so only the tabs and the
/// trailing controls differ.
public struct AgentsMainToolbar<ID: Hashable, Trailing: ToolbarContent>: ToolbarContent {
    private let agent: AgentsToolbarAgent?
    private let history: AgentsToolbarHistory
    private let tabs: [CollapsingTab<ID>]
    private let selection: Binding<ID>
    private let windowWidth: CGFloat
    private let onSelect: () -> Void
    private let sidebar: Binding<NavigationSplitViewVisibility>?
    private let trailing: Trailing?
    private let chatWindow: String
    private let changes: AgentsToolbarChanges?

    /// `onSelect` runs when an app tab is chosen, the open one included, and
    /// must leave Agents mode: choosing a tab while Agents is on is how the
    /// person leaves it. `sidebar`, when the app has one, adds the toggle
    /// that leads the toolbar while the sidebar is collapsed (the one that
    /// leads an open sidebar is ``View/agentsSidebarToggle(_:)``).
    ///
    /// Once the app shows a chat beside its tabs (``View/agentChatBesideTabs(_:window:showAgents:)``),
    /// the toolbar ends with its toggle, read from `agent.store`. `chatWindow`
    /// is the key the window's column was given. `changes`, for an app with
    /// Agents mode's Changes column, puts its toggle right after the chat's;
    /// the window's search field follows both, at the trailing edge.
    public init(agent: AgentsToolbarAgent?, history: AgentsToolbarHistory, tabs: [CollapsingTab<ID>],
                selection: Binding<ID>, windowWidth: CGFloat,
                sidebar: Binding<NavigationSplitViewVisibility>? = nil,
                chatWindow: String = "main", changes: AgentsToolbarChanges? = nil,
                onSelect: @escaping () -> Void = {}, @ToolbarContentBuilder trailing: () -> Trailing) {
        self.init(agent: agent, history: history, tabs: tabs, selection: selection, windowWidth: windowWidth,
                  sidebar: sidebar, chatWindow: chatWindow, changes: changes, onSelect: onSelect, content: trailing())
    }

    private init(agent: AgentsToolbarAgent?, history: AgentsToolbarHistory, tabs: [CollapsingTab<ID>],
                 selection: Binding<ID>, windowWidth: CGFloat,
                 sidebar: Binding<NavigationSplitViewVisibility>?, chatWindow: String, changes: AgentsToolbarChanges?,
                 onSelect: @escaping () -> Void, content: Trailing?) {
        self.chatWindow = chatWindow
        self.changes = changes
        self.sidebar = sidebar
        self.agent = agent
        self.history = history
        self.tabs = tabs
        self.selection = selection
        self.windowWidth = windowWidth
        self.onSelect = onSelect
        self.trailing = content
    }

    private var exitNote: AgentsExitNote? {
        guard let agent, let store = agent.store else { return nil }
        return AgentsExitNote(chat: store.chatBesideTabs, windowKey: chatWindow, agentsOn: agent.isOn, leaveAgents: onSelect)
    }

    public var body: some ToolbarContent {
        // The sidebar's toggle is the first control after the traffic lights.
        // Open, it sits in the sidebar column's titlebar space; collapsed, it
        // leads here, ahead of history. Never both.
        if let sidebar, sidebar.wrappedValue == .detailOnly {
            ToolbarItem(placement: .navigation) {
                AgentsSidebarToggle(visibility: sidebar)
            }
        }
        // An app whose lanes are in the dock has no split view to collapse:
        // its toggle hides the dock's list, from the same place.
        if sidebar == nil, let agent, agent.isOn, let store = agent.store {
            ToolbarItem(placement: .navigation) {
                AgentsDockListToggle(store: store)
            }
        }
        // Browser-style history, mirrored on the app's own shortcuts.
        ToolbarItemGroup(placement: .navigation) {
            AgentsToolbarHistoryButtons(history, note: exitNote)
        }
        // A single segment needs no switcher. Agents counts as one.
        // The bar draws its own glass and hugs its visible tabs; the item
        // reserves a width that does not change with the selected tab or a
        // hovered name, so the system's glass behind the item is hidden or it
        // shows empty on both sides.
        if tabs.count + (agent == nil ? 0 : 1) > 1 {
            ToolbarItem(placement: .principal) {
                AgentsSwitcher(agent: agent, tabs: tabs, selection: selection, windowWidth: windowWidth,
                               onSelect: onSelect)
            }
            .sharedBackgroundVisibility(.hidden)
        }
        // Push every trailing control to the window's right edge.
        ToolbarSpacer(.flexible, placement: .primaryAction)
        if let trailing { trailing }
        // Dock Agent, in the same place in every app, once the app has the column. In Agents mode the agent already
        // fills the window, so there is nothing to dock.
        if let agent, !agent.isOn, let store = agent.store, store.chatBesideTabs.isAdopted {
            ToolbarItem(placement: .primaryAction) {
                ChatBesideTabsToolbarToggle(chat: store.chatBesideTabs, windowKey: chatWindow)
            }
        }
        // The Changes column's toggle beside it, while the column can show.
        if let changes, changes.isAvailable {
            ToolbarItem(placement: .primaryAction) {
                AgentChangesToggle(isOn: changes.isOn)
            }
        }
    }
}

/// The centre switcher: Agents, then the app's tabs.
struct AgentsSwitcher<ID: Hashable>: View {
    let agent: AgentsToolbarAgent?
    let tabs: [CollapsingTab<ID>]
    let selection: Binding<ID>
    let windowWidth: CGFloat
    let onSelect: () -> Void

    var body: some View {
        let combined = Binding<AgentsTabID<ID>>(
            get: { AgentsSegments.selected(agent: agent, selection.wrappedValue) },
            set: { AgentsSegments.choose($0, agent: agent, selection: selection, onSelect: onSelect) })
        CollapsingTabBar(selection: combined, tabs: AgentsSegments.tabs(agent: agent, tabs),
                         availableWidth: windowWidth - AgentsToolbar.sideReserve * 2)
    }
}

/// No controls after the tabs. A toolbar built this way never draws it.
public struct AgentsNoTrailing: ToolbarContent {
    public init() {}
    public var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) { EmptyView() }
    }
}

extension AgentsMainToolbar where Trailing == AgentsNoTrailing {
    /// A toolbar with nothing after the tabs.
    public init(agent: AgentsToolbarAgent?, history: AgentsToolbarHistory, tabs: [CollapsingTab<ID>],
                selection: Binding<ID>, windowWidth: CGFloat,
                sidebar: Binding<NavigationSplitViewVisibility>? = nil,
                chatWindow: String = "main", changes: AgentsToolbarChanges? = nil,
                onSelect: @escaping () -> Void = {}) {
        self.init(agent: agent, history: history, tabs: tabs, selection: selection, windowWidth: windowWidth,
                  sidebar: sidebar, chatWindow: chatWindow, changes: changes, onSelect: onSelect, content: nil)
    }
}

/// The window chrome that goes with ``AgentsMainToolbar``: the window's width
/// for the tab bar, AppKit's ranking of the toolbar items, and the search
/// field as the toolbar's last item.
private struct AgentsMainWindowChrome<Search: View>: ViewModifier {
    @Binding var windowWidth: CGFloat
    let labels: Set<String>
    let search: ((CGFloat) -> Search)?

    func body(content: Content) -> some View {
        content
            // A preference read through a background GeometryReader stopped
            // updating once the window had been narrowed, so widening it
            // again left the toolbar compact. Observe the geometry directly.
            .modifier(WindowWidthReader(width: $windowWidth))
            .background(AgentsToolbarPriorityBridge(labels: labels))
            .modifier(AgentsToolbarSearchItem(width: AgentsToolbar.searchWidth(forWindow: windowWidth), search: search))
    }
}

/// The search field as a toolbar item, so the system draws it as the glass
/// capsule every native toolbar search has, the one Mail's toolbar shows. A
/// fixed space keeps the capsule apart from the items before it. The priority
/// bridge keeps the item out of the overflow menu.
private struct AgentsToolbarSearchItem<Search: View>: ViewModifier {
    let width: CGFloat
    let search: ((CGFloat) -> Search)?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let search {
            content.toolbar {
                ToolbarSpacer(.fixed, placement: .primaryAction)
                ToolbarItem(placement: .primaryAction) { search(width) }
            }
        } else {
            content
        }
    }
}

private struct WindowWidthReader: ViewModifier {
    @Binding var width: CGFloat

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
    }
}

extension View {
    /// The sidebar's toggle in the sidebar column's titlebar space, while the
    /// sidebar is showing, so it is the first control after the traffic lights
    /// whether the sidebar is open or collapsed. Put it on the sidebar's
    /// content and pass the same `visibility` as `sidebar` to
    /// ``AgentsMainToolbar``, which draws the toggle while it is collapsed.
    /// The item is declared only while the sidebar shows, so none is left
    /// behind, empty, when it is collapsed.
    public func agentsSidebarToggle(_ visibility: Binding<NavigationSplitViewVisibility>) -> some View {
        modifier(AgentsSidebarToolbar(visibility: visibility))
    }

    /// Gives the window the toolbar's chrome: the width the tab bar needs,
    /// the ranking of its items, and, when `search` is given, the search field
    /// pinned to the title bar at the width it is handed. Put the
    /// ``AgentsMainToolbar`` in `.toolbar` on the same view, after this
    /// modifier, so the search field stays the last item: the app's own
    /// items, then the chat and Changes toggles, then search, in every app.
    public func agentsMainWindowChrome<Search: View>(
        windowWidth: Binding<CGFloat>,
        extraItemLabels: Set<String> = [],
        @ViewBuilder search: @escaping (CGFloat) -> Search
    ) -> some View {
        modifier(AgentsMainWindowChrome(windowWidth: windowWidth,
                                        labels: AgentsToolbar.windowItemLabels.union(extraItemLabels),
                                        search: search))
    }

    /// As above, for an app with no search field.
    public func agentsMainWindowChrome(windowWidth: Binding<CGFloat>, extraItemLabels: Set<String> = []) -> some View {
        modifier(AgentsMainWindowChrome<EmptyView>(windowWidth: windowWidth,
                                                  labels: AgentsToolbar.windowItemLabels.union(extraItemLabels),
                                                  search: nil))
    }
}

/// Ranks secondary toolbar actions after the module navigation. The search
/// field's item ranks highest of all, so it never enters overflow.
struct AgentsToolbarPriorityBridge: NSViewRepresentable {
    let labels: Set<String>

    func makeNSView(context: Context) -> BridgeView { BridgeView() }

    func updateNSView(_ view: BridgeView, context: Context) {
        view.labels = labels
        // SwiftUI rebuilds the toolbar's items when the module changes.
        view.scheduleApply()
    }

    final class BridgeView: NSView {
        var labels: Set<String> = []
        nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
        private var applyPending = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: NSToolbar.willAddItemNotification,
                                                object: nil, queue: .main) { [weak self] note in
                let toolbar = note.object as? NSToolbar
                MainActor.assumeIsolated {
                    guard let self, let toolbar, toolbar === self.window?.toolbar else { return }
                    self.scheduleApply()
                }
            })
            observers.append(center.addObserver(forName: NSWindow.didResizeNotification,
                                                object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleApply() }
            })
            scheduleApply()
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }

        /// Coalesced and deferred: items are announced before they are added.
        func scheduleApply() {
            guard !applyPending else { return }
            applyPending = true
            DispatchQueue.main.async { [weak self] in
                self?.applyPending = false
                self?.apply()
            }
        }

        private func apply() {
            guard let toolbar = window?.toolbar else { return }
            for item in toolbar.items {
                if item.itemIdentifier == .flexibleSpace || item.itemIdentifier == .space { continue }
                let priority: NSToolbarItem.VisibilityPriority
                if item.itemIdentifier == toolbar.centeredItemIdentifier || Self.holdsSearchField(item) {
                    priority = .high
                } else if labels.contains(item.label) {
                    priority = .high
                } else {
                    priority = .low
                }
                if item.visibilityPriority != priority { item.visibilityPriority = priority }
            }
        }

        private static func holdsSearchField(_ item: NSToolbarItem) -> Bool {
            func find(_ view: NSView) -> Bool {
                view is NSSearchField || view.subviews.contains(where: find)
            }
            return item.view.map(find) ?? false
        }
    }
}

/// The toolbar's controls in a row, drawn without a window, so a snapshot can
/// show what a window at `width` would. The system draws glass only on screen,
/// so each control falls back to a flat fill here.
public struct AgentsToolbarStrip<ID: Hashable, Trailing: View>: View {
    private let agent: AgentsToolbarAgent?
    private let tabs: [CollapsingTab<ID>]
    private let selection: ID
    private let width: CGFloat
    private let hovered: AgentsTabID<ID>?
    private let search: (prompt: String, hint: String)?
    private let sidebarToggle: Bool
    private let trailing: Trailing?

    public init(agent: AgentsToolbarAgent?, tabs: [CollapsingTab<ID>], selection: ID, width: CGFloat,
                search: (prompt: String, hint: String)? = nil, sidebarToggle: Bool = false,
                @ViewBuilder trailing: () -> Trailing) {
        self.agent = agent
        self.tabs = tabs
        self.selection = selection
        self.width = width
        self.hovered = nil
        self.search = search
        self.sidebarToggle = sidebarToggle
        self.trailing = trailing()
    }

    init(agent: AgentsToolbarAgent?, tabs: [CollapsingTab<ID>], selection: ID, width: CGFloat,
         hovered: AgentsTabID<ID>?, search: (prompt: String, hint: String)? = nil, sidebarToggle: Bool = false,
         @ViewBuilder trailing: () -> Trailing) {
        self.agent = agent
        self.tabs = tabs
        self.selection = selection
        self.width = width
        self.hovered = hovered
        self.search = search
        self.sidebarToggle = sidebarToggle
        self.trailing = trailing()
    }

    private func circle(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 30, height: 30)
            .background(Color.primary.opacity(0.07), in: Circle())
    }

    public var body: some View {
        ZStack {
            CollapsingTabBar(selection: .constant(AgentsSegments.selected(agent: agent, selection)),
                             tabs: AgentsSegments.tabs(agent: agent, tabs),
                             availableWidth: width - AgentsToolbar.sideReserve * 2, hovered: hovered)
            HStack(spacing: 8) {
                if sidebarToggle { circle("sidebar.left") }
                ForEach(["chevron.left", "chevron.right"], id: \.self) { circle($0) }
                Spacer(minLength: 0)
                trailing
                if let search {
                    AgentsToolbarSearchField(offscreen: .constant(""), prompt: search.prompt, hint: search.hint,
                                             width: AgentsToolbar.searchWidth(forWindow: width))
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(width: width, height: 52)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// The sidebar column's toggle, declared only while the sidebar shows. The
/// condition is a plain Bool, not an availability check: an app target linking
/// an older SwiftUI cannot resolve limited-availability toolbar content.
private struct AgentsSidebarToolbar: ViewModifier {
    @Binding var visibility: NavigationSplitViewVisibility

    func body(content: Content) -> some View {
        content.toolbar { AgentsSidebarItem(visibility: $visibility) }
    }
}

/// The sidebar's own show-and-hide button, drawn here so it can sit in the
/// same place in every mode; the system's is removed from these windows.
struct AgentsSidebarToggle: View {
    @Binding var visibility: NavigationSplitViewVisibility

    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                visibility = visibility == .detailOnly ? .all : .detailOnly
            }
        } label: {
            Label(visibility == .detailOnly ? "Show Sidebar" : "Hide Sidebar", systemImage: "sidebar.left")
        }
        .help(visibility == .detailOnly ? "Show the sidebar (⌃⌘S)" : "Hide the sidebar (⌃⌘S)")
    }
}

/// The same button for the lane list of ``AgentLaneDock``.
struct AgentsDockListToggle: View {
    @ObservedObject var store: AgentLaneStore

    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { store.toggleDockList() }
        } label: {
            Label(store.dockListHidden ? "Show Sidebar" : "Hide Sidebar", systemImage: "sidebar.left")
        }
        .keyboardShortcut("s", modifiers: [.command, .control])
        .help(store.dockListHidden ? "Show the sidebar (⌃⌘S)" : "Hide the sidebar (⌃⌘S)")
    }
}

private struct AgentsSidebarItem: ToolbarContent {
    @Binding var visibility: NavigationSplitViewVisibility

    var body: some ToolbarContent {
        if visibility != .detailOnly {
            ToolbarItem(placement: .automatic) {
                AgentsSidebarToggle(visibility: $visibility)
            }
        }
    }
}
