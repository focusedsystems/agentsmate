import AppKit
import SwiftUI

// MARK: Adopting it

public extension View {
    /// The docked agent: a live agent in a resizable column at the trailing side of this
    /// view, so a conversation follows the person from Agents mode to any tab.
    ///
    /// Put it around the tab content only, the view Agents mode replaces, and
    /// give it the closure that enters Agents mode:
    ///
    /// ```swift
    /// tabContent
    ///     .agentChatBesideTabs(store) { shell.agentsMode = true }
    /// ```
    ///
    /// That is the whole wiring. ``AgentsMainToolbar`` then shows its toggle
    /// (from `agent.store`), ``AgentLaneCommands`` adds View › Dock
    /// Agent on ⌃⌘J (rebindable as ``LaneShortcutAction/chatBesideTabs``), and
    /// every row's menu offers Keep Docked. An app with more than one
    /// window of this kind passes each window its own `window` key, and the
    /// same key as `chatWindow` to ``AgentsMainToolbar``.
    ///
    /// The column holds the real terminal of one lane: the kept one, else the
    /// one selected in Agents, else the last one it showed. It is hidden while
    /// the dock (``AgentLaneDock``) is open, and since Agents mode removes the
    /// tab content, there too; the terminal moves to Agents and back without
    /// ending. Its width and whether it shows are saved per window, the kept
    /// chat per app. Off, it draws nothing and changes nothing.
    func agentChatBesideTabs(_ store: AgentLaneStore, window: String = "main",
                             showAgents: @escaping () -> Void) -> some View {
        modifier(ChatBesideTabsModifier(store: store, chat: store.chatBesideTabs, windowKey: window,
                                        showAgents: showAgents))
    }
}

struct ChatBesideTabsModifier: ViewModifier {
    @ObservedObject var store: AgentLaneStore
    @ObservedObject var chat: ChatBesideTabs
    let windowKey: String
    let showAgents: () -> Void
    @State private var available: CGFloat = 0
    @Environment(\.agentTabMinimumWidth) private var tabMinimum
    @State private var dragStart: CGFloat?
    @State private var liveWidth: CGFloat?

    private var isShown: Bool { chat.isShown(in: windowKey) && !store.dockVisible }

    private var width: CGFloat {
        ChatBesideTabs.columnWidth(saved: liveWidth ?? chat.width(in: windowKey), available: available,
                                   tabMinimum: tabMinimum)
    }

    func body(content: Content) -> some View {
        HStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ToolbarCentring())
            if isShown {
                Divider()
                    .frame(width: 1)
                ChatBesideTabsColumn(store: store, chat: chat, windowKey: windowKey, showAgents: showAgents)
                    .frame(width: width)
                    .transition(.move(edge: .trailing))
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
        .overlay(alignment: .trailing) {
            if isShown {
                handle
                    .frame(width: TrailingColumnWidth.handleWidth)
                    .frame(maxHeight: .infinity)
                    .offset(x: -(width + 0.5) + TrailingColumnWidth.handleWidth / 2)
            }
        }
        .background(WindowProbe { chat.adopt(window: windowKey, window: $0) })
    }

    /// The same divider as ``SwiftUI/View/trailingColumn(isPresented:minimum:reserved:label:windowWidth:appKey:column:)``
    /// has, so the chat and Changes columns drag alike. Only the end of a drag is saved.
    private var handle: some View {
        let current = width
        return ColumnResizeHandle(
            changed: { delta in
                let start = dragStart ?? current
                dragStart = start
                liveWidth = start + delta
            },
            ended: {
                if liveWidth != nil { chat.setWidth(width, in: windowKey) }
                liveWidth = nil
                dragStart = nil
            },
            reset: { chat.resetWidth(in: windowKey) })
            .accessibilityElement()
            .accessibilityLabel("Docked agent divider")
            .accessibilityValue("\(Int(current)) points wide")
            .accessibilityAdjustableAction { direction in
                let step: CGFloat = direction == .increment ? 40 : -40
                chat.setWidth(ChatBesideTabs.columnWidth(saved: current + step, available: available, tabMinimum: tabMinimum),
                              in: windowKey)
            }
            .help("Drag to resize. Double-click for the default width.")
    }
}

/// Finds the window a view is in, for state that is kept per window.
struct WindowProbe: NSViewRepresentable {
    let found: (NSWindow?) -> Void

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.found = found
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) { view.found = found }

    final class ProbeView: NSView {
        var found: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            // After the update that put it here: the callback publishes.
            DispatchQueue.main.async { [weak self] in
                guard self?.window === window else { return }
                self?.found?(window)
            }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

// MARK: The column

struct ChatBesideTabsColumn: View {
    @ObservedObject var store: AgentLaneStore
    @ObservedObject var chat: ChatBesideTabs
    let windowKey: String
    let showAgents: () -> Void

    var body: some View {
        let target = chat.target
        VStack(spacing: 0) {
            if let target, let session = store.sessions[target] {
                ChatBesideTabsHeader(store: store, chat: chat, session: session, windowKey: windowKey,
                                     showAgents: showAgents)
                Divider()
                LaneTerminalPane(session: session, store: store, place: .column)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ChatBesideTabsEmpty(chat: chat, windowKey: windowKey, showAgents: showAgents)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .modifier(LaneMenuSheets(store: store, presentation: store.menus))
        .onAppear { came(on: target) }
        .onChange(of: target) { _, new in came(on: new) }
        .onDisappear { chat.noteVisible(nil, in: windowKey) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Docked Agent")
    }

    /// The column shows `id` now: it counts as seen, and the selected chat is
    /// shown as Agents would show it, which attaches a running session (and
    /// after launch starts one) but never anything else.
    private func came(on id: AgentLane.ID?) {
        chat.noteVisible(id, in: windowKey)
        guard let id, id == store.selectedID, let session = store.sessions[id], !session.isAttached else { return }
        store.openSelectedOnShow(focus: false)
    }
}

/// The slim bar over the column's terminal: which chat, how it is, and what
/// to do with it. Every button is also in the bar's contextual menu.
struct ChatBesideTabsHeader: View {
    @ObservedObject var store: AgentLaneStore
    @ObservedObject var chat: ChatBesideTabs
    @ObservedObject var session: AgentLaneSession
    let windowKey: String
    let showAgents: () -> Void

    private var mark: AgentMark { AgentMark(agent: store.laneBadges(for: session.lane).agent) }

    /// The agent's mark, unless the person gave the row an icon of their own, as the row draws it.
    private var icon: LaneIcon {
        guard session.customIcon == nil, let agentIcon = mark.icon, LaneIconLibrary.hasBundled(agentIcon.name) else {
            return session.icon
        }
        return agentIcon
    }

    private var statusText: String {
        session.isOrphan && !session.isAttached ? "Running, nothing attached" : session.status.title
    }

    var body: some View {
        HStack(spacing: 6) {
            switcher
                .layoutPriority(1)
            Spacer(minLength: 4)
            if session.needsAttention {
                Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(.tint)
                    .accessibilityLabel("Unread")
            }
            newLaneButton
            keepButton
            openInAgentsButton
            closeButton
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .frame(height: ChatBesideTabs.headerHeight)
        .background(.bar)
        .contextMenu { ChatBesideTabsCommands(store: store, chat: chat, session: session, windowKey: windowKey,
                                              showAgents: showAgents) }
    }

    /// The icon, the title as a menu of the other chats, and the status under it.
    private var switcher: some View {
        HStack(spacing: 7) {
            LaneIconView(icon: icon, tintHex: session.tintHex, size: 16, label: mark.name)
                .help(mark.name)
            VStack(alignment: .leading, spacing: 0) {
                Menu {
                    ChatBesideTabsSwitchItems(store: store, chat: chat, current: session.id)
                } label: {
                    Text(session.title)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Choose another agent to show here")
                .accessibilityLabel("Agent: \(session.title)")
                .accessibilityHint("Shows a menu of the other agents")
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(statusText)
                    // A borderless menu draws its title this far in from its edge, so the status starts where the title does.
                    .padding(.leading, ChatBesideTabs.menuTitleInset)
            }
        }
    }

    /// The one filled button here: a new lane in this agent's folder, shown in its place.
    private var newLaneButton: some View {
        let key = store.shortcuts.binding(for: .newLaneInFolder)?.display
        return Button {
            chat.newLaneInSameFolder(as: session.id)
        } label: {
            Label("New Lane in Same Folder", systemImage: "plus")
                .fontWeight(.semibold)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.circle)
        .controlSize(.small)
        .disabled(!chat.canStartInSameFolder(as: session.id))
        .help("Start a new lane in the same folder" + (key.map { " (\($0))" } ?? ""))
        .padding(.trailing, 4)
    }

    private var keepButton: some View {
        let kept = chat.isKept(session.id)
        return Button {
            chat.setLocked(kept ? nil : session.id)
        } label: {
            Label(kept ? "Follow Agents" : "Keep This Agent", systemImage: kept ? "lock.fill" : "lock.open")
        }
        .foregroundStyle(kept ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
        .help(kept ? "Kept here. Click to follow the agent selected in Agents again."
                   : "Keep this agent here, even when another is selected in Agents")
        .accessibilityLabel("Keep This Agent")
        .accessibilityValue(kept ? "On" : "Off")
    }

    private var openInAgentsButton: some View {
        Button {
            ChatBesideTabsCommands.openInAgents(session.id, store: store, showAgents: showAgents)
        } label: {
            Label("Open in Agents", systemImage: "arrow.up.left.and.arrow.down.right")
        }
        .foregroundStyle(.secondary)
        .help("Open this agent in Agents mode")
    }

    private var closeButton: some View {
        Button {
            chat.setShown(false, in: windowKey)
        } label: {
            Label("Undock Agent", systemImage: "xmark")
        }
        .foregroundStyle(.secondary)
        .help("Undock the agent (\(store.shortcuts.binding(for: .chatBesideTabs)?.display ?? "View menu"))")
    }
}

/// The chats the column can switch to: those with a terminal open here
/// first, in the list's order, then the rest in a submenu.
struct ChatBesideTabsSwitchItems: View {
    @ObservedObject var store: AgentLaneStore
    @ObservedObject var chat: ChatBesideTabs
    let current: AgentLane.ID?

    var body: some View {
        let order = store.displayOrder.compactMap { store.sessions[$0.id] }
        let open = order.filter(\.isStarted)
        let others = order.filter { !$0.isStarted }
        if open.isEmpty { Text("No Open Agents") }
        ForEach(open, id: \.id) { session in item(session) }
        if !others.isEmpty {
            Divider()
            Menu("Other Agents") {
                ForEach(others, id: \.id) { session in item(session) }
            }
        }
    }

    private func item(_ session: AgentLaneSession) -> some View {
        Toggle(isOn: Binding(get: { session.id == current }, set: { _ in choose(session.id) })) {
            Text("\(session.title) — \(session.status.title)")
        }
    }

    /// Kept, the column moves its keeping to the new chat; following, the
    /// chat is opened as a click in Agents would, so Agents follows too.
    private func choose(_ id: AgentLane.ID) {
        if chat.lockedID != nil {
            chat.setLocked(id)
            store.sessions[id]?.wantsFocus = true
        } else {
            store.open(id, focus: true, origin: .person)
        }
    }
}

/// The column's commands, for its header's contextual menu.
struct ChatBesideTabsCommands: View {
    @ObservedObject var store: AgentLaneStore
    @ObservedObject var chat: ChatBesideTabs
    @ObservedObject var session: AgentLaneSession
    let windowKey: String
    let showAgents: () -> Void

    var body: some View {
        Toggle("Keep This Agent", isOn: Binding(get: { chat.isKept(session.id) },
                                               set: { chat.setLocked($0 ? session.id : nil) }))
        Button("New Lane in Same Folder") { chat.newLaneInSameFolder(as: session.id) }
            .disabled(!chat.canStartInSameFolder(as: session.id))
        Button("Open in Agents") { Self.openInAgents(session.id, store: store, showAgents: showAgents) }
        Menu("Show Another Agent") { ChatBesideTabsSwitchItems(store: store, chat: chat, current: session.id) }
        Divider()
        Button("Undock Agent") { chat.setShown(false, in: windowKey) }
    }

    static func openInAgents(_ id: AgentLane.ID, store: AgentLaneStore, showAgents: () -> Void) {
        showAgents()
        store.open(id, focus: true, origin: .person)
    }
}

/// No chat to show: the kept or selected one has gone and none shown before is left.
struct ChatBesideTabsEmpty: View {
    @ObservedObject var chat: ChatBesideTabs
    let windowKey: String
    let showAgents: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Agent").font(.callout.weight(.semibold))
                Spacer()
                Button {
                    chat.setShown(false, in: windowKey)
                } label: {
                    Label("Undock Agent", systemImage: "xmark")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Undock the agent")
            }
            .padding(.leading, 10)
            .padding(.trailing, 8)
            .frame(height: ChatBesideTabs.headerHeight)
            .background(.bar)
            Divider()
            ContentUnavailableView {
                Label("No Agent Open", systemImage: ChatBesideTabs.dockSymbol)
            } description: {
                Text("Open an agent in Agents and it docks here, beside every tab.")
            } actions: {
                Button("Open Agents", action: showAgents)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: Toolbar and menus

extension ChatBesideTabs {
    /// The toggle, from the toolbar or the menu bar: in Agents mode (or with
    /// the dock open) it leaves for the tab with the chat beside it; on a tab
    /// it shows or hides the column.
    func toggleFromCommand(in key: String? = nil) {
        guard let key = key ?? frontWindowKey else { return }
        if let exit = agentsExits[key], exit.isOn {
            setShown(true, in: key)
            exit.leave()
        } else if store?.dockVisible == true {
            setShown(true, in: key)
            store?.hideDock()
        } else {
            toggle(in: key)
        }
    }

    /// Whether the column is on screen in the window `key`, for the toggle's state.
    func isOnScreen(in key: String) -> Bool {
        isShown(in: key) && agentsExits[key]?.isOn != true && store?.dockVisible != true
    }
}

/// The docked agent's toolbar button, for an app that lays out its own toolbar
/// instead of using ``AgentsMainToolbar`` (which adds this itself once the app
/// has put the column in a window).
///
/// ```swift
/// ToolbarItem { AgentChatBesideTabsToggle(store: store, isInAgents: agentsMode) { agentsMode = false } }
/// ```
///
/// Pass the same `window` key as to ``SwiftUI/View/agentChatBesideTabs(_:window:showAgents:)``. On a tab it docks or
/// undocks the agent. In Agents mode it draws nothing, so give its `ToolbarItem` `.hidden(agentsMode)` only if the
/// bar leaves a gap; the View menu's Dock Agent then leaves for the tab with the agent docked, through `leaveAgents`.
public extension View {
    /// The window's minimum width, widened while a column beside the main content is open, so a window at its
    /// narrowest grows to fit rather than squeezing a page or the terminal into a sliver. Put it where the
    /// window's minimum is set today, on the root view, in place of `frame(minWidth:)`; a minimum set lower down,
    /// inside a split view, does not reach the window.
    ///
    /// - Parameters:
    ///   - base: the app's own minimum width.
    ///   - showsTabs: false while Agents mode fills the window, where the chat column is not drawn.
    ///   - sidebar: the sidebar's widest, for Agents mode.
    ///   - agentsColumn: the minimum width of the trailing column open in Agents mode, such as Changes
    ///     (`AgentChangesWidth.minimum`), or nil while none is open. The terminal then keeps about 80 columns when
    ///     the screen has room, and never less than 480 points.
    func agentWindowMinimumWidth(_ store: AgentLaneStore, window: String = "main", base: CGFloat,
                                 showsTabs: Bool = true, sidebar: CGFloat = 0, agentsColumn: CGFloat? = nil) -> some View {
        modifier(AgentWindowMinimumWidth(store: store, chat: store.chatBesideTabs, windowKey: window, base: base,
                                         showsTabs: showsTabs, sidebar: sidebar, agentsColumn: agentsColumn))
    }
}

extension EnvironmentValues {
    /// The app's own minimum width for a tab, which the chat column beside it leaves free.
    @Entry var agentTabMinimumWidth: CGFloat = 0
}

struct AgentWindowMinimumWidth: ViewModifier {
    @ObservedObject var store: AgentLaneStore
    @ObservedObject var chat: ChatBesideTabs
    let windowKey: String
    let base: CGFloat
    let showsTabs: Bool
    let sidebar: CGFloat
    let agentsColumn: CGFloat?

    func body(content: Content) -> some View {
        content
            .frame(minWidth: minimum)
            // The chat column leaves the tab this much, so at the window's minimum the tab is not squeezed.
            .environment(\.agentTabMinimumWidth, base)
            // Leaving Agents for a tab brings the agent along, docked. Every app sets this on its root view, so it
            // sees the change whichever way Agents is drawn.
            .onChange(of: showsTabs && !store.dockVisible) { _, onTab in
                if onTab { chat.dockAfterAgents(in: windowKey) }
            }
    }

    private var minimum: CGFloat {
        if showsTabs {
            return ChatBesideTabs.windowMinimumWidth(base: base, shown: chat.isShown(in: windowKey) && !store.dockVisible)
        }
        return ChatBesideTabs.agentsWindowMinimumWidth(base: base, sidebar: sidebar, column: agentsColumn,
                                                       screen: NSScreen.main?.visibleFrame.width)
    }
}

public struct AgentChatBesideTabsToggle: View {
    @ObservedObject private var chat: ChatBesideTabs
    private let window: String
    private let isInAgents: Bool
    private let leaveAgents: () -> Void

    public init(store: AgentLaneStore, window: String = "main", isInAgents: Bool, leaveAgents: @escaping () -> Void) {
        self.chat = store.chatBesideTabs
        self.window = window
        self.isInAgents = isInAgents
        self.leaveAgents = leaveAgents
    }

    public var body: some View {
        ZStack {
            Color.clear.frame(width: 0, height: 0)
            if chat.isAdopted, !isInAgents { ChatBesideTabsToolbarToggle(chat: chat, windowKey: window) }
        }
        .background(AgentsExitNote(chat: chat, windowKey: window, agentsOn: isInAgents, leaveAgents: leaveAgents))
    }
}

/// The toolbar's toggle. ``AgentsMainToolbar`` adds it once the app has put
/// the column in a window.
struct ChatBesideTabsToolbarToggle: View {
    @ObservedObject var chat: ChatBesideTabs
    let windowKey: String

    var body: some View {
        let shortcut = chat.store?.shortcuts.binding(for: .chatBesideTabs)?.display
        let on = chat.isOnScreen(in: windowKey)
        Toggle(isOn: Binding(get: { on }, set: { _ in chat.toggleFromCommand(in: windowKey) })) {
            Label("Dock Agent", systemImage: ChatBesideTabs.dockSymbol)
        }
        .help((on ? "Undock the agent" : "Dock the agent beside this tab")
              + (shortcut.map { " (\($0))" } ?? ""))
        .accessibilityLabel("Dock Agent")
        .background(WindowProbe { chat.note(window: $0, for: windowKey) })
    }
}

/// Tells the menu bar's Dock Agent whether Agents mode is on in a window and how to leave it. The toolbar's button is
/// not there in Agents mode, so this sits behind something that always is.
struct AgentsExitNote: View {
    let chat: ChatBesideTabs
    let windowKey: String
    let agentsOn: Bool
    let leaveAgents: () -> Void

    var body: some View {
        Color.clear
            .background(WindowProbe { chat.note(window: $0, for: windowKey) })
            .onAppear { chat.agentsExits[windowKey] = .init(isOn: agentsOn, leave: leaveAgents) }
            .onChange(of: agentsOn) { _, isOn in chat.agentsExits[windowKey] = .init(isOn: isOn, leave: leaveAgents) }
            .accessibilityHidden(true)
    }
}

/// Agent › New Lane in Same Folder, on its rebindable shortcut: the docked agent's folder while one is on screen, else
/// the selected lane's.
struct NewLaneInFolderMenuItem: View {
    @ObservedObject var store: AgentLaneStore
    @ObservedObject var chat: ChatBesideTabs

    var body: some View {
        let source = chat.newLaneSource
        Button("New Lane in Same Folder") { if let source { chat.newLaneInSameFolder(as: source) } }
            .laneShortcut(store.shortcuts.binding(for: .newLaneInFolder))
            .disabled(source.map { !chat.canStartInSameFolder(as: $0) } ?? true)
    }
}

/// View › Dock Agent, on its rebindable shortcut. Present only
/// once the app has put the column in a window.
struct ChatBesideTabsMenuItem: View {
    @ObservedObject var store: AgentLaneStore
    @ObservedObject var chat: ChatBesideTabs

    var body: some View {
        if chat.isAdopted {
            let key = chat.frontWindowKey ?? "main"
            Button(chat.isOnScreen(in: key) ? "Undock Agent" : "Dock Agent") {
                chat.toggleFromCommand()
            }
            .laneShortcut(store.shortcuts.binding(for: .chatBesideTabs))
            Divider()
        }
    }
}

/// Keep Docked for the selected row, at the top of the lane list, once
/// the app shows a chat beside its tabs.
struct ChatBesideTabsKeepButton: View {
    @ObservedObject var store: AgentLaneStore
    @ObservedObject var chat: ChatBesideTabs

    var body: some View {
        if chat.isAdopted, let id = store.selectedID, store.sessions[id] != nil {
            let kept = chat.isKept(id)
            Button {
                if kept { chat.stopKeeping(id) } else { chat.keep(id) }
            } label: {
                Label(kept ? "Stop Keeping Docked" : "Keep Docked",
                      systemImage: ChatBesideTabs.dockSymbol)
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(kept ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .help(kept ? "The selected agent is kept docked. Click to let the docked agent follow Agents again."
                       : "Keep the selected agent docked beside every tab")
        }
    }
}
