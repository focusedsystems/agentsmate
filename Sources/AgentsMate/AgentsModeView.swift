import SwiftUI
import AppKit

/// The words Agents mode uses for its lanes, so each app can call them what
/// its people do: areas, sessions, repositories.
public struct AgentsModeLabels: Sendable {
    /// The list's heading, such as "Areas".
    public var listTitle: String
    /// One lane, lower case, such as "area".
    public var laneNoun: String

    public init(listTitle: String = "Lanes", laneNoun: String = "lane") {
        self.listTitle = listTitle
        self.laneNoun = laneNoun
    }
}

/// A command added to each row's contextual menu.
public struct LaneAction: Identifiable {
    public let id = UUID()
    public var title: String
    public var isEnabled: (AgentLane) -> Bool
    public var perform: (AgentLane) -> Void

    public init(_ title: String, isEnabled: @escaping (AgentLane) -> Bool = { _ in true },
                perform: @escaping (AgentLane) -> Void) {
        self.title = title
        self.isEnabled = isEnabled
        self.perform = perform
    }
}

/// The lanes as a native sidebar list: put it in a `NavigationSplitView`'s
/// sidebar column, so it collapses, resizes and draws like every other Mac
/// sidebar. Status filters sit above the list and search is the sidebar's own
/// search field. Every row attaches its lane's persistent session, so the
/// conversation open here is the one other terminals and devices see.
public struct AgentLaneSidebar<Accessory: View>: View {
    @ObservedObject var store: AgentLaneStore
    let labels: AgentsModeLabels
    let rowActions: [LaneAction]
    let accessory: Accessory
    /// Set by ``AgentLaneDock``: outside a split view's sidebar the bars
    /// above and below the list need their own background, and the panel
    /// needs a way to fill the window and come back.
    var inDock = false

    /// The narrowest the list may be, whatever the controls above it need:
    /// apps that put the sidebar in their own split view can start from it.
    public static var minimumWidth: CGFloat { AgentLaneStore.sidebarBaseMinimumWidth }

    @State private var chipsWidth: CGFloat = 0
    @State private var controlsWidth: CGFloat = 0

    @AppStorage private var filterAttached: Bool
    @AppStorage private var filterRunning: Bool
    @AppStorage private var filterNeedsYou: Bool
    @AppStorage private var filterIdle: Bool
    @AppStorage private var filterUnread: Bool
    @AppStorage private var filterPinned: Bool
    @AppStorage private var agentClaude: Bool
    @AppStorage private var agentCodex: Bool
    @AppStorage private var agentLocal: Bool
    @AppStorage private var agentOther: Bool
    @AppStorage private var showsHeadings: Bool
    @AppStorage private var showsIcons: Bool
    @AppStorage private var showsPullRequests: Bool
    @AppStorage private var parallelPlacement: String
    @State private var searchText = ""
    @State private var renaming: String?
    @State private var sectionName = ""
    @FocusState private var renameFocused: Bool
    @State private var savingWorkspace = false
    @State private var workspaceName = ""
    @State private var message = ""
    @Environment(\.undoManager) private var undoManager

    public init(store: AgentLaneStore, labels: AgentsModeLabels = .init(), rowActions: [LaneAction] = [],
                @ViewBuilder accessory: () -> Accessory) {
        self.store = store
        self.labels = labels
        self.rowActions = rowActions
        self.accessory = accessory()
        let keys = store.keys
        _filterAttached = AppStorage(wrappedValue: false, keys.filterOpen)
        _filterRunning = AppStorage(wrappedValue: false, keys.filterRunning)
        _filterNeedsYou = AppStorage(wrappedValue: false, keys.filterWaiting)
        _filterIdle = AppStorage(wrappedValue: false, keys.filterIdle)
        _filterUnread = AppStorage(wrappedValue: false, keys.filterUnread)
        _filterPinned = AppStorage(wrappedValue: false, keys.filterPinned)
        _agentClaude = AppStorage(wrappedValue: false, keys.agentFilter(.claude))
        _agentCodex = AppStorage(wrappedValue: false, keys.agentFilter(.codex))
        _agentLocal = AppStorage(wrappedValue: false, keys.agentFilter(.local))
        _agentOther = AppStorage(wrappedValue: false, keys.agentFilter(.other))
        let shape = store.sidebarDefaults
        _showsHeadings = AppStorage(wrappedValue: shape.headings, keys.showsSectionHeadings)
        _showsIcons = AppStorage(wrappedValue: shape.icons, keys.showsLaneIcons)
        _showsPullRequests = AppStorage(wrappedValue: shape.pullRequests, keys.showsPullRequestPills)
        _parallelPlacement = AppStorage(wrappedValue: shape.parallel.rawValue, keys.parallelSessions)
    }

    init(store: AgentLaneStore, labels: AgentsModeLabels, rowActions: [LaneAction] = [], inDock: Bool,
         @ViewBuilder accessory: () -> Accessory) {
        self.init(store: store, labels: labels, rowActions: rowActions, accessory: accessory)
        self.inDock = inDock
    }

    public var body: some View {
        // Read once for the whole list; every header and row uses this copy.
        let snapshot = store.listSnapshot
        let flat = isFlat(snapshot)
        let stages = store.laneLoadStages
        List(selection: selectionBinding) {
            // Every group with a heading folds the same way. The header draws its own chevron, always shown, instead of the
            // sidebar's, which appears only under the pointer and moves the
            // header's buttons when it does.
            // With section headings off, or only one section, the lanes are
            // one list with no heading; Pinned and Detached keep theirs. The
            // lanes in no section never have a heading: they lead the list,
            // above the first section.
            ForEach(displayedGroups(snapshot, flat: flat)) { group in
                if flat || group.section == nil, !group.isPinned, !group.isDetached {
                    Section { rows(group, numbers: snapshot.shortcutNumbers, stages: stages) }
                } else {
                    Section {
                        if isExpanded(group) { rows(group, numbers: snapshot.shortcutNumbers, stages: stages) }
                    } header: {
                        sectionHeader(group, snapshot: snapshot)
                    }
                    .collapsible(false)
                }
            }
        }
        .listStyle(.sidebar)
        // The Reopen As keys act on the selected lane while the list has
        // the keyboard, ahead of any app shortcut on the same keys.
        .background(LaneListKeys(store: store))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                // What a Stop did, with Undo: in the window, never a dialog over it.
                if let note = store.sidebarNote {
                    LaneSidebarNoteBar(store: store, note: note)
                }
                if let usage = store.usage {
                    AgentUsageFooter(model: usage, barBackground: inDock)
                }
            }
        }
        .onAppear { store.undoManager = undoManager }
        .onChange(of: undoManager) { store.undoManager = undoManager }
        .alert("Save Lanes as Workspace", isPresented: $savingWorkspace) {
            TextField("Name", text: $workspaceName)
            Button("Save") { store.saveWorkspace(named: workspaceName.trimmingCharacters(in: .whitespaces)) }
                .disabled(workspaceName.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saves the \(labels.laneNoun)s you opened, with their sections. A workspace with the same name is replaced.")
        }
        .alert("Message", isPresented: Binding(get: { store.messageAlertTarget != nil },
                                               set: { if !$0 { store.messageAlertTarget = nil } })) {
            TextField("Message", text: $message)
            Button("Send") {
                let text = message
                if let id = store.messageAlertTarget, !text.trimmingCharacters(in: .whitespaces).isEmpty {
                    Task { await store.message(text, to: id) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Typed into \(store.messageAlertTarget.flatMap { store.sessions[$0]?.title } ?? "the agent") and sent. A \(labels.laneNoun) not attached here is attached in the background first. If nothing takes it, it goes on the clipboard instead.")
        }
        .onChange(of: store.messageAlertTarget) { if store.messageAlertTarget != nil { message = "" } }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                filterBar(progress: store.laneLoadProgress(stages))
                    .padding(.horizontal, 10)
                    .frame(height: AgentsModeMetrics.headerRowHeight)
                // The field belongs to the top of the list in every host. The
                // system's own sidebar search moves into the toolbar when the
                // sidebar collapses, which would put a second field there.
                AgentsSearchField(text: $searchText, prompt: searchPrompt, controlSize: .small)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
                if store.orphanSummaryCount > 0 {
                    // One warning for what is true of every running row, instead of the same mark on each.
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text("\(store.orphanSummaryCount) \(labels.laneNoun)s are running with nothing attached")
                            .font(.caption).foregroundStyle(.primary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
                    .accessibilityElement(children: .combine)
                }
                Divider()
            }
            // The bar material, as a standard sidebar header has, so rows
            // scroll under it and do not show through.
            .background(.bar)
            .onGeometryChange(for: CGFloat.self) { ($0.frame(in: .global).maxY * 2).rounded() / 2 } action: {
                store.sidebarHeader.report($0)
            }
            .onDisappear { store.sidebarHeader.report(nil) }
        }
        .contextMenu(forSelectionType: AgentLane.ID.self) { ids in
            // A click on a row of a multiple selection acts on all of it; a click on any other row, on that row alone.
            if ids.count > 1 {
                LaneBatchMenu(store: store, ids: store.orderedTargets(ids))
            } else if let id = ids.first, let session = store.sessions[id] {
                LaneContextMenu(store: store, session: session, rowActions: rowActions)
            } else if ids.isEmpty {
                // The list's empty space: the + button's menu.
                newLaneItems(store.newSessionGroupForSelection)
            }
        } primaryAction: { ids in
            if ids.count == 1, let id = ids.first { store.openAction(id) }
        }
        .onDeleteCommand {
            store.closeLanes(store.deletable(store.commandTargets), origin: .person)
        }
        // Right and Left Arrow open and close the selected lane's other
        // sessions, as they do for a disclosure in any list.
        .onKeyPress(.rightArrow) { setSelectedSiblings(expanded: true) }
        .onKeyPress(.leftArrow) { setSelectedSiblings(expanded: false) }
        // Escape leaves the lane for All Agents, as a list's empty selection.
        .onExitCommand { store.showHome() }
        // A filter that would leave the list empty turns itself off; a search
        // that matches nothing says so over the empty list.
        .onChange(of: statusFilteredCount) { settleFilters(newest: nil) }
        // Settling waits while the lanes load, and a list that stays empty
        // never changes its count, so look again once loading ends, and
        // whenever the lanes listed change.
        .onChange(of: lanesLoading) { settleFilters(newest: nil) }
        .onChange(of: store.sidebarLanes.count) { settleFilters(newest: nil) }
        .onChange(of: searchText) {
            store.displayedSidebarSearch = searchText
            // Typing a search searches every lane, so the status chips go off.
            if !searchText.trimmingCharacters(in: .whitespaces).isEmpty { dropStatusFilters() }
        }
        .onAppear { settleFilters(newest: nil) }
        .overlay {
            if visibleLanes.isEmpty, !store.sidebarLanes.isEmpty {
                let query = searchText.trimmingCharacters(in: .whitespaces)
                VStack(spacing: 6) {
                    Text(query.isEmpty ? "No Matching \(labels.listTitle)" : "Nothing matches “\(query)”")
                        .font(.callout).foregroundStyle(.secondary)
                    Button(query.isEmpty ? "Show All" : "Clear Search", action: clearFilters).controlSize(.small)
                }
                .padding(.horizontal, 12)
                .multilineTextAlignment(.center)
            }
        }
    }

    private var sessions: [AgentLaneSession] { store.sidebarLanes.compactMap { store.sessions[$0.id] } }

    /// Open or close the other sessions of the selected lane; ignored, so the
    /// key goes on to the list, when it has none or is already so.
    private func setSelectedSiblings(expanded: Bool) -> KeyPress.Result {
        guard !store.isHomeShown, store.multiSelection.isEmpty, let id = store.selectedID, store.siblingRows[id]?.isEmpty == false,
              store.expandedSiblings.contains(id) != expanded else { return .ignored }
        store.setSiblingsExpanded(expanded, for: id)
        return .handled
    }

    @ViewBuilder
    private func rows(_ group: LaneGroup, numbers: [AgentLane.ID: Int],
                      stages: [AgentLane.ID: LaneLoadStage]) -> some View {
        ForEach(group.lanes) { lane in
            if let session = store.session(for: lane) {
                let look = store.rowIcon(for: session)
                LaneRow(session: session,
                        shortcutNumber: numbers[lane.id],
                        loadStage: stages[lane.id],
                        isSplit: lane.id == store.splitID,
                        style: store.configuration.rowStyle,
                        icon: look.icon, tintHex: look.tintHex, showsIcon: showsIcons, showsPullRequests: showsPullRequests,
                        isNested: parallelPlacement == ParallelSessionPlacement.nested.rawValue
                            && !group.isDetached && store.parallelOwner(of: lane.id) != nil,
                        badges: store.laneBadges(for: lane),
                        otherSessions: store.siblingRows[lane.id].map { rows in
                            OtherSessionsToggle(count: rows.count, isExpanded: store.expandedSiblings.contains(lane.id)) {
                                store.setSiblingsExpanded(!store.expandedSiblings.contains(lane.id), for: lane.id)
                            }
                        })
                    .tag(lane.id)
                    // A found session follows its folder's row, as a row of
                    // its own with that row's icon (or indented under it,
                    // if the person chose that); it moves once adopted.
                    .moveDisabled(store.isDetached(lane.id))
            }
        }
        .onMove { from, to in move(in: group, from: from, to: to) }
    }

    /// Whether the lanes show as one list with no section headings: the
    /// app turned them off, or there is only one section.
    private func isFlat(_ snapshot: AgentLaneStore.ListSnapshot) -> Bool {
        Self.isFlat(snapshot, showsHeadings: showsHeadings)
    }

    static func isFlat(_ snapshot: AgentLaneStore.ListSnapshot, showsHeadings: Bool) -> Bool {
        !showsHeadings || snapshot.regularGroupCount <= 1
    }

    /// ``visibleGroups``, with the sections run together into one headless
    /// group when the list is flat.
    private func displayedGroups(_ snapshot: AgentLaneStore.ListSnapshot, flat: Bool) -> [LaneGroup] {
        Self.displayedGroups(snapshot, flat: flat, visible: Set(visibleLanes.map(\.id)), filtering: isFiltering)
    }

    static func displayedGroups(_ snapshot: AgentLaneStore.ListSnapshot, flat: Bool, visible: Set<AgentLane.ID>,
                                filtering: Bool) -> [LaneGroup] {
        let groups = visibleGroups(snapshot, visible: visible, filtering: filtering)
        guard flat else { return groups }
        let regular = groups.filter { !$0.isPinned && !$0.isDetached }
        var out = groups.filter(\.isPinned)
        let lanes = regular.flatMap(\.lanes)
        if !regular.isEmpty { out.append(LaneGroup(section: nil, lanes: lanes)) }
        out += groups.filter(\.isDetached)
        return out
    }

    /// The groups with only the lanes the search and filters let through.
    /// While searching every group is shown open, so a match is never hidden.
    static func visibleGroups(_ snapshot: AgentLaneStore.ListSnapshot, visible: Set<AgentLane.ID>,
                              filtering: Bool) -> [LaneGroup] {
        snapshot.groups.compactMap { group in
            var group = group
            group.lanes = group.lanes.filter { visible.contains($0.id) }
            if filtering, group.lanes.isEmpty { return nil }
            return group
        }
    }

    private var isFiltering: Bool {
        !searchText.trimmingCharacters(in: .whitespaces).isEmpty || !activeFilters.isEmpty || !agentKinds.isEmpty
    }

    private var agentKinds: Set<AgentKindFilter> {
        var on: Set<AgentKindFilter> = []
        if agentClaude { on.insert(.claude) }
        if agentCodex { on.insert(.codex) }
        if agentLocal { on.insert(.local) }
        if agentOther { on.insert(.other) }
        return on
    }

    private func agentBinding(_ kind: AgentKindFilter) -> Binding<Bool> {
        Binding(get: { agentKinds.contains(kind) }, set: { store.setAgentFilter(kind, $0) })
    }

    /// The search field says what is filtered, so rows are never hidden without a word.
    private var searchPrompt: String {
        let base = "Search \(labels.laneNoun)s"
        return AgentKindFilter.summary(agentKinds).map { "\(base) (\($0))" } ?? base
    }

    /// Open while searching or filtering, so a match is never hidden; the
    /// saved fold is left as it was and comes back when the search ends.
    private func isExpanded(_ group: LaneGroup) -> Bool {
        isFiltering || !store.layout.collapsed.contains(group.collapseKey)
    }

    /// Fold or open a group; with Option held, every group, as an Option-click
    /// on a disclosure triangle does elsewhere on the Mac.
    private func toggleExpanded(_ group: LaneGroup) {
        guard !isFiltering else { return }
        let open = !isExpanded(group)
        withAnimation(.easeInOut(duration: 0.15)) {
            if NSEvent.modifierFlags.contains(.option) {
                store.setAllCollapsed(!open)
            } else {
                store.toggleCollapsed(group.collapseKey)
            }
        }
    }

    private func beginRenaming(_ name: String) {
        sectionName = name
        renaming = name
    }

    /// Return, or leaving the field, keeps the name; ⎋ puts it back.
    private func commitRename() {
        guard let old = renaming else { return }
        renaming = nil
        store.renameSection(old, to: sectionName)
    }

    /// Dragging within a group sets the manual order (and switches the sort
    /// to manual, since a recency sort would undo the move at once).
    private func move(in group: LaneGroup, from source: IndexSet, to destination: Int) {
        var ids = group.lanes.map(\.id)
        ids.move(fromOffsets: source, toOffset: destination)
        let moved = source.map { group.lanes[$0].id }
        let after = destination < group.lanes.count ? group.lanes[destination].id : nil
        for id in moved { store.moveLane(id, before: after.flatMap { moved.contains($0) ? nil : $0 }) }
        if store.layout.sort != .manual { store.setSort(.manual) }
    }

    @ViewBuilder
    private func sectionHeader(_ group: LaneGroup, snapshot: AgentLaneStore.ListSnapshot) -> some View {
        let title = group.title ?? labels.listTitle
        let movable = group.section != nil && !group.isPinned && !group.isDetached
        let expanded = isExpanded(group)
        HStack(spacing: 4) {
            SectionDisclosure(isExpanded: expanded, title: title, isEnabled: !isFiltering) {
                toggleExpanded(group)
            }
            if movable, let name = group.section, renaming == name {
                TextField("Section Name", text: $sectionName)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .focused($renameFocused)
                    .onSubmit(commitRename)
                    .onExitCommand { renaming = nil }
                    .onAppear { DispatchQueue.main.async { renameFocused = true } }
                    .onChange(of: renameFocused) { if !renameFocused { commitRename() } }
                    .accessibilityLabel("Section name")
            } else {
                Text(title)
            }
            Spacer(minLength: 4)
            if store.canAddLane(to: group) {
                NewSessionMenuButton(store: store, scope: group.isPinned ? .all : .section(group.section), group: { group },
                                     pastSessionScope: .group(group),
                                     help: "Start a \(labels.laneNoun) in \(title): open a workspace, or pick an agent and a folder",
                                     label: "New \(labels.laneNoun) in \(title)")
                    .fixedSize()
            }
        }
        .modifier(SectionDragging(name: movable ? group.section : nil, store: store))
        .contextMenu {
            if group.isDetached {
                Button("Look for Detached Sessions Again") { store.sweepForDetachedSessions() }
                Divider()
            } else {
                Menu("New \(labels.laneNoun.capitalized) in Section") {
                    newLaneItems(group, scope: .group(group), section: group.isPinned ? .all : .section(group.section))
                }
                Divider()
                if movable, let name = group.section {
                    Button("Rename Section") { beginRenaming(name) }
                    Button("Move Section Up") { store.moveSection(name, by: -1) }
                        .disabled(snapshot.sectionNames.first == name)
                    Button("Move Section Down") { store.moveSection(name, by: 1) }
                        .disabled(snapshot.sectionNames.last == name)
                    Button("Remove Section") { store.removeSection(name) }
                    Divider()
                }
            }
            Button("New Section…") { store.menus.newSection() }
            Divider()
            Button("Collapse Other Sections") { store.collapseOtherSections(than: group) }
                .disabled(!(snapshot.groups.count > 1
                    && snapshot.collapseKeys.subtracting([group.collapseKey]) != store.layout.collapsed))
            Button("Collapse All") { store.setAllCollapsed(true) }
            Button("Expand All") { store.setAllCollapsed(false) }
        }
    }

    /// The New Session menu for `group`, the same one the empty space's
    /// context menu and the Agent menu show.
    @ViewBuilder
    private func newLaneItems(_ group: LaneGroup, scope: PastSessionScope = .wholeList,
                              section: NewSessionMenuScope = .all) -> some View {
        NewSessionMenuItems(store: store, group: group, scope: section, pastSessionScope: scope)
    }

    /// The list takes a multiple selection the Mac way: ⌘-click, ⇧-click, ⌘A and ⇧↑/⇧↓. One row selected is opened,
    /// as a click always opened it; several are only selected, and the commands act on all of them.
    private var selectionBinding: Binding<Set<AgentLane.ID>> {
        Binding(get: { store.selectedLaneIDs },
                set: { ids in
                    // A click hands the keyboard to the lane's terminal so
                    // typing goes straight to the agent. Moving through the
                    // list with the arrow keys attaches each lane but leaves
                    // the keyboard in the list; Return then hands it over.
                    let fromKeyboard = NSApp.currentEvent?.type == .keyDown
                    if case .single(let id) = store.selectRows(ids) {
                        store.open(id, focus: !fromKeyboard, origin: .person)
                    }
                })
    }

    /// The lanes the search and status filters let through. A search that
    /// matches a section's name lets all of that section's lanes through.
    private var visibleLanes: [AgentLane] {
        Self.visibleLanes(store: store, query: searchText, filters: activeFilters, agents: agentKinds)
    }

    /// A search is made across all lanes, so it sets the status filters aside.
    /// One that finds nothing shows nothing, and the list says so: showing
    /// every lane instead read as a search that did not work.
    static func visibleLanes(store: AgentLaneStore, query: String, filters: Set<LaneStatusFilter>,
                             agents: Set<AgentKindFilter> = []) -> [AgentLane] {
        let found = matchingLanes(store: store, query: query, filters: filters, agents: agents)
        guard found.isEmpty, !query.trimmingCharacters(in: .whitespaces).isEmpty, !filters.isEmpty else { return found }
        // A search the status filters hide drops the filters and keeps the search.
        return matchingLanes(store: store, query: query, filters: [], agents: agents)
    }

    private static func matchingLanes(store: AgentLaneStore, query rawQuery: String,
                                      filters: Set<LaneStatusFilter>, agents: Set<AgentKindFilter>) -> [AgentLane] {
        let query = rawQuery.trimmingCharacters(in: .whitespaces).lowercased()
        let sectionHits = query.isEmpty ? [] : lanesInSections(matching: query, groups: store.groups,
                                                               section: store.layout.section(of:))
        let selected = store.selectedID
        return store.sidebarLanes.filter { lane in
            guard let session = store.session(for: lane) else { return false }
            guard AgentKindFilter.admits(agents, store.agentFilterKind(of: lane)) else { return false }
            if !query.isEmpty, !sectionHits.contains(lane.id), !matches(session, query: query),
               !AgentMark.matches(agent: store.laneAgent(lane), query: query) { return false }
            var state = filterState(session, pinned: store.layout.pinned)
            // Opening an unread row reads it; it stays in the Unread list
            // while it is the one open, rather than vanishing under the click.
            if lane.id == selected { state.unread = true }
            return filters.allSatisfy { $0.admits(state) }
        }
    }

    private var activeFilters: Set<LaneStatusFilter> {
        var on: Set<LaneStatusFilter> = []
        if filterAttached { on.insert(.active) }
        if filterRunning { on.insert(.running) }
        if filterNeedsYou { on.insert(.needsYou) }
        if filterIdle { on.insert(.idle) }
        if filterUnread { on.insert(.unread) }
        if filterPinned { on.insert(.pinned) }
        return on
    }

    private func setFilter(_ filter: LaneStatusFilter, _ on: Bool) {
        switch filter {
        case .active: filterAttached = on
        case .running: filterRunning = on
        case .needsYou: filterNeedsYou = on
        case .idle: filterIdle = on
        case .unread: filterUnread = on
        case .pinned: filterPinned = on
        }
    }

    /// How many lanes the status filters alone let through.
    private var statusFilteredCount: Int {
        let filters = activeFilters
        return sessions.filter { s in filters.allSatisfy { $0.admits(Self.filterState(s, pinned: store.layout.pinned)) } }.count
    }

    /// What the status filters look at in a row. A session that waits for the person counts as open even with
    /// nothing attached here: a background session whose row was closed would otherwise ask from no sidebar at all.
    static func filterState(_ session: AgentLaneSession, pinned: Set<String> = []) -> LaneStatusFilter.Lane {
        .init(isActive: session.isActive || LaneStatusFilter.wantsYou(session.status), status: session.status,
              unread: session.needsAttention, pinned: pinned.contains(session.lane.id))
    }

    /// Whether the lanes or the hosts are still loading.
    private var lanesLoading: Bool {
        store.homeLoading.isLoading || store.laneLoadProgress(store.laneLoadStages).isLoading
    }

    /// Turn off whatever filters would leave nothing to show.
    private func settleFilters(newest: LaneStatusFilter?) {
        let on = activeFilters
        guard !on.isEmpty else { return }
        // While the lanes are still loading, an empty list says nothing yet:
        // Active, on at launch, stays on until the hosts have answered.
        guard newest != nil || !lanesLoading else { return }
        let kept = LaneStatusFilter.settled(on, newest: newest, lanes: sessions.map { Self.filterState($0, pinned: store.layout.pinned) })
        for filter in on.subtracting(kept) { setFilter(filter, false) }
    }

    private func filterBinding(_ filter: LaneStatusFilter) -> Binding<Bool> {
        Binding(get: { activeFilters.contains(filter) },
                set: { on in
                    setFilter(filter, on)
                    if on {
                        // A chip starts from the whole list, not from a search.
                        searchText = ""
                        settleFilters(newest: filter)
                    }
                })
    }

    /// Whether a search finds the lane: by its name, folder, summary or the
    /// person's recent prompts in it.
    static func matches(_ session: AgentLaneSession, query: String) -> Bool {
        matches(query: query, in: [session.title, session.subtitle ?? "", session.lane.path, session.summary ?? ""] + session.recentPrompts)
    }

    /// The lanes a search finds by the name of their section: every lane of
    /// a group whose title matches, and pinned lanes by the section they
    /// belong to.
    static func lanesInSections(matching query: String, groups: [LaneGroup],
                                section: (AgentLane) -> String?) -> Set<AgentLane.ID> {
        var hits: Set<AgentLane.ID> = []
        for group in groups {
            for lane in group.lanes {
                let names = [group.title, section(lane)].compactMap { $0 }
                if !names.isEmpty, matches(query: query, in: names) { hits.insert(lane.id) }
            }
        }
        return hits
    }

    nonisolated static func matches(query: String, in fields: [String]) -> Bool {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return true }
        return fields.contains { $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    static func wantsYou(_ status: LaneDisplayStatus) -> Bool { LaneStatusFilter.wantsYou(status) }

    private func dropStatusFilters() {
        for filter in LaneStatusFilter.allCases { setFilter(filter, false) }
    }

    private func clearFilters() {
        dropStatusFilters()
        store.clearAgentFilter()
        searchText = ""
    }

    /// Status toggles with their counts.
    private func filterBar(progress: LaneLoadProgress) -> some View {
        let all = sessions
        return HStack(spacing: 2) {
            // Each half keeps its full size, so no count or button is ever
            // cut; the list's minimum width is what the two need.
            HStack(spacing: 2) {
                ForEach(LaneStatusFilter.allCases, id: \.self) { filter in
                    LaneFilterToggle(symbol: filter.symbol, symbolScale: filter.symbolScale, title: filter.title,
                                     help: filter.help(noun: labels.laneNoun),
                                     count: all.filter { filter.admits(Self.filterState($0, pinned: store.layout.pinned)) }.count,
                                     progress: progress,
                                     isOn: filterBinding(filter))
                }
            }
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { chipsWidth = $0; reportWidth() }
            Spacer(minLength: 0)
            filterBarControls
                .fixedSize()
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { controlsWidth = $0; reportWidth() }
        }
    }

    /// Tell the store how wide the list must be for the bar above it:
    /// both halves, the gap between them, the bar's padding and some room.
    private func reportWidth() {
        let needed = AgentLaneStore.sidebarMinimumWidth(chips: chipsWidth, controls: controlsWidth)
        if store.sidebarMinimumWidth != needed { store.sidebarMinimumWidth = needed }
    }

    /// The list's own controls at the right of the filter bar.
    @ViewBuilder
    private var filterBarControls: some View {
        HStack(spacing: 2) {
            // The app's accessory and the + menu are the whole list's, so
            // they sit here rather than on a section's heading; each
            // section's heading keeps its own + for that section.
            accessory
            ForEach(store.accessoryLanes) { lane in
                if let accessory = lane.accessory { AgentAccessoryLaneButton(store: store, lane: lane, accessory: accessory) }
            }
            // Keep Beside Tabs for the selected row, only in an app that shows a chat beside its tabs.
            ChatBesideTabsKeepButton(store: store, chat: store.chatBesideTabs)
            NewSessionMenuButton(store: store, group: { store.newSessionGroupForSelection },
                                 help: "Start a \(labels.laneNoun): open a workspace, or pick an agent and a folder",
                                 label: "New \(labels.laneNoun.capitalized)")
                .fixedSize()
            // The inbox sits with the other list controls at the top; the
            // foot belongs to the usage meter.
            if let inboxID = store.configuration.inboxWindowID {
                AgentInboxButton(store: store, windowID: inboxID)
            }
            Menu {
                Picker("Sort", selection: Binding(get: { store.layout.sort }, set: { store.setSort($0) })) {
                    ForEach(LaneLayout.Sort.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                Divider()
                Section("Show Only") {
                    ForEach(LaneStatusFilter.allCases, id: \.self) { filter in
                        Toggle(filter.title, isOn: filterBinding(filter))
                    }
                }
                Section("Agent") {
                    Toggle("All", isOn: Binding(get: { agentKinds.isEmpty }, set: { _ in store.clearAgentFilter() }))
                    ForEach(AgentKindFilter.allCases.filter { $0 != .local || store.offersLocalAgentFilter || agentKinds.contains(.local) }) { kind in
                        Toggle(kind.title, isOn: agentBinding(kind))
                    }
                }
                Divider()
                Button("New Section…") { store.menus.newSection() }
                Button("Collapse Other Sections") { store.collapseOtherSectionsThanSelected() }
                    .disabled(store.selectedID.flatMap { store.group(containing: $0) }
                        .map { !store.canCollapseOtherSections(than: $0) } ?? true)
                Button("Collapse All") { store.setAllCollapsed(true) }
                Button("Expand All") { store.setAllCollapsed(false) }
                if store.configuration.workspaceFile != nil {
                    Divider()
                    Menu("Workspaces") {
                        AgentWorkspaceMenu(store: store) { workspaceName = ""; savingWorkspace = true }
                    }
                }
            } label: {
                // The Mac's filter symbol, circled while a Show Only filter
                // is on, as Mail and Finder mark a filtered list.
                Label("Sort and Filter", systemImage: activeFilters.isEmpty && agentKinds.isEmpty ? "line.3.horizontal.decrease"
                                                                                       : "line.3.horizontal.decrease.circle")
                    .labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(activeFilters.isEmpty && agentKinds.isEmpty ? "Sort or filter the list, or add and fold sections"
                                        : "Sort or filter the list, or add and fold sections (a filter is on)")
            if inDock {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { store.dockMaximized.toggle() }
                } label: {
                    Label(store.dockMaximized ? "Restore Panel" : "Fill Window",
                          systemImage: store.dockMaximized ? "arrow.down.right.and.arrow.up.left"
                                                           : "arrow.up.left.and.arrow.down.right")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help(store.dockMaximized ? "Back to the split under the content (⇧⌘↩)" : "Fill the window (⇧⌘↩)")
            }
        }
    }
}

public extension AgentLaneSidebar where Accessory == EmptyView {
    init(store: AgentLaneStore, labels: AgentsModeLabels = .init(), rowActions: [LaneAction] = []) {
        self.init(store: store, labels: labels, rowActions: rowActions, accessory: { EmptyView() })
    }
}

/// The selected lane's live terminal, and a second beside it when split: put
/// it in a `NavigationSplitView`'s detail column. `empty` shows when the app
/// has no lanes.
public struct AgentLaneDetail<Empty: View>: View {
    @ObservedObject var store: AgentLaneStore
    let empty: Empty
    let labels: AgentsModeLabels
    let rowActions: [LaneAction]

    /// `labels` and `rowActions` are All Agents' (``AgentHomeView``), shown here
    /// while ``AgentLaneStore/isHomeShown``.
    public init(store: AgentLaneStore, labels: AgentsModeLabels = .init(), rowActions: [LaneAction] = [],
                @ViewBuilder empty: () -> Empty) {
        self.store = store
        self.labels = labels
        self.rowActions = rowActions
        self.empty = empty()
    }

    public var body: some View {
        Group {
            if store.lanes.isEmpty {
                empty
            } else if store.isHomeShown {
                AgentHomeView(store: store, labels: labels, rowActions: rowActions)
            } else if store.multiSelection.count > 1 {
                // As Mail and Finder do: how many are selected, and no one row's terminal.
                LaneMultipleSelectionView(count: store.multiSelection.count, noun: labels.laneNoun)
            } else {
                HStack(spacing: 0) {
                    if let session = store.selected {
                        LaneTerminalPane(session: session, store: store)
                    } else {
                        Color.clear
                    }
                    if let split = store.split, split.id != store.selectedID {
                        Divider()
                        LaneTerminalPane(session: split, store: store)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
        .agentLanePalette(store)
        .agentWorkspacePalette(store)
        .agentLaneResumePicker(store)
        .agentLaneBringSession(store)
        // The dialogs every lane menu asks for (rename, icon, stop, switch,
        // new section) are presented here, once, whichever menu asked.
        .modifier(LaneMenuSheets(store: store, presentation: store.menus))
        .onAppear {
            store.isShowing = true
            store.openSelectedOnShow()
        }
        .onDisappear { store.isShowing = false }
    }
}

/// Agents mode as a whole window's content: the native sidebar of lanes and
/// the terminal beside it. An app that already has a `NavigationSplitView`
/// puts ``AgentLaneSidebar`` and ``AgentLaneDetail`` in its own columns
/// instead, so switching modes keeps the same window chrome.
public struct AgentsModeView<Accessory: View, Empty: View>: View {
    @ObservedObject var store: AgentLaneStore
    let labels: AgentsModeLabels
    let rowActions: [LaneAction]
    let accessory: Accessory
    let empty: Empty

    public init(store: AgentLaneStore, labels: AgentsModeLabels = .init(), rowActions: [LaneAction] = [],
                @ViewBuilder accessory: () -> Accessory, @ViewBuilder empty: () -> Empty) {
        self.store = store
        self.labels = labels
        self.rowActions = rowActions
        self.accessory = accessory()
        self.empty = empty()
    }

    public var body: some View {
        NavigationSplitView {
            AgentLaneSidebar(store: store, labels: labels, rowActions: rowActions) { accessory }
                .navigationSplitViewColumnWidth(min: store.sidebarMinimumWidth, ideal: store.sidebarMinimumWidth,
                                                max: max(520, store.sidebarMinimumWidth))
        } detail: {
            AgentLaneDetail(store: store, labels: labels, rowActions: rowActions) { empty }
        }
    }
}

public extension AgentsModeView where Accessory == EmptyView {
    init(store: AgentLaneStore, labels: AgentsModeLabels = .init(), rowActions: [LaneAction] = [],
         @ViewBuilder empty: () -> Empty) {
        self.init(store: store, labels: labels, rowActions: rowActions, accessory: { EmptyView() }, empty: empty)
    }
}

/// One lane's terminal, with a bar to reattach once it has ended.
struct LaneTerminalPane: View {
    @ObservedObject var session: AgentLaneSession
    let store: AgentLaneStore
    /// Agents mode, or the column beside the tabs.
    var place: TerminalPlace = .agents

    /// What the bar under an ended terminal says. A row an app asked to close when its session ends says only what is known
    /// about that session; any other row keeps the text it always had.
    static func endedBarText(for session: AgentLaneSession) -> String {
        if let ended = session.endedSession { return ended.message(title: session.title) }
        guard session.backend.keepsRunningWhenDetached else { return "\(session.title) has ended." }
        // Said only when something has confirmed it: the agent's own report or list, or tmux listing this very session.
        if session.agentSaysSessionEnded { return "The session for \(session.title) has ended. Reattach opens it again if it can." }
        if session.sessionConfirmedRunning { return "Detached from \(session.title). The agent keeps running in its lane." }
        return "The terminal for \(session.title) ended. Reattach opens its session if it's still running."
    }

    /// The bar for a row whose terminal is open but whose Claude has reported its session ended. The buttons are the
    /// row menu's own Resume and Stop Agent, and only a click runs them; Return is left to the terminal.
    private func endedAgentBar(_ way: EndedAgentWayOut) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "pause.circle").foregroundStyle(.secondary)
            Text(AgentLaneStore.endedAgentText(way, title: session.title)).font(.callout)
            Spacer()
            switch way {
            case .resume:
                Button("Resume") { store.resumeBackground(session.id, stoppingBackground: false) }
                    .help(LaneMenuCommand.resume.help(for: LaneMenuState()) ?? "")
            case .stop:
                Button("Stop Agent") { store.stopLanes([session.id]) }
                    .help(LaneMenuCommand.stop.help(for: LaneMenuState()) ?? "")
            case .message:
                EmptyView()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let phrase = store.laneBadges(for: session.lane).placePhrase {
                HStack(spacing: 8) {
                    Label(phrase, systemImage: "globe")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(.bar)
                .accessibilityElement(children: .combine)
                Divider()
            }
            BringSessionBanner(session: session, flow: store.bringSession, store: store)
            if session.isStarted {
                TerminalHost(session: session, store: store, place: place)
                    .id("\(session.id)#\(session.generation)")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let other = session.openElsewhere, session.endedSession == nil {
                // Another app on this Mac has the terminal: one terminal per session per Mac. Opening brings that app
                // forward at this row; nothing is attached here.
                VStack(spacing: 10) {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                    Text(session.title).font(.title3)
                    Text("Open in \(other.appName)").foregroundStyle(.secondary)
                    Button("Open in \(other.appName)") { store.open(session.id, focus: true, origin: .person) }
                        .keyboardShortcut(.defaultAction)
                        .controlSize(.large)
                        .help(LaneMenuCommand.openInOwner.help(for: LaneMenuState()) ?? "")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityElement(children: .contain)
            } else {
                // Not attached: what it last said, read only, and Resume. Showing it starts nothing.
                LaneStoppedPane(session: session, store: store)
            }
            if let way = store.endedAgentWayOut(for: session) {
                Divider()
                endedAgentBar(way)
            } else if session.hasExited || session.endedSession != nil {
                Divider()
                HStack(spacing: 10) {
                    Image(systemName: "pause.circle").foregroundStyle(.secondary)
                    Text(Self.endedBarText(for: session))
                        .font(.callout)
                    Spacer()
                    Button(session.backend.keepsRunningWhenDetached ? "Reattach" : "Start Again") {
                        store.reattach(session.id, origin: .person)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(session.endedSession == .checking)
                    .help(session.endedSession == nil ? "" : "Attach exactly the session this terminal had, if it is still running. Nothing new is started.")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.bar)
            }
        }
    }
}

/// Keep in Section ▸ No Section, then each section: the same submenu on a
/// found (Detached) row and in the menu bar. It saves a running session the
/// app found as one of the person's own lanes.
struct DetachedAdoptMenu: View {
    @ObservedObject var store: AgentLaneStore
    let id: AgentLane.ID?
    var title = DetachedAdoptMenu.title

    static let title = "Keep in Section"
    static let help = "Save this running session, which the app found, as a lane of your own in a section"
    static let accessibilityHint = "Saves this running session, which the app found, as one of your own lanes in the section you choose"

    /// Only a found row can be kept; a saved lane is already one of the person's own.
    static func isAvailable(_ id: AgentLane.ID?, in store: AgentLaneStore) -> Bool {
        id.map { store.isDetached($0) } ?? false
    }

    var body: some View {
        Menu(title) {
            Button("No Section") { if let id { store.adopt(id, into: nil) } }
            if !store.sectionNames.isEmpty { Divider() }
            ForEach(store.sectionNames, id: \.self) { name in
                Button(name) { if let id { store.adopt(id, into: name) } }
            }
        }
        .disabled(!Self.isAvailable(id, in: store))
        .help(Self.help)
        .accessibilityHint(Self.accessibilityHint)
    }
}

struct LaneRow: View {
    @ObservedObject var session: AgentLaneSession
    /// The ⌘ number that reaches the row: pinned rows only.
    let shortcutNumber: Int?
    /// What the row is waiting on while the window fills in.
    var loadStage: LaneLoadStage? = nil
    let isSplit: Bool
    var style: LaneRowStyle = .standard
    /// The icon to draw, when it is not the session's own: a parallel
    /// session draws its lane's (``AgentLaneStore/rowIcon(for:)``).
    var icon: LaneIcon? = nil
    var tintHex: String? = nil
    /// Off, the row shows its status dot alone.
    var showsIcon = true
    var showsPullRequests = false
    /// Indented under the row above: a parallel session, when the person
    /// chose ``ParallelSessionPlacement/nested``.
    var isNested = false
    /// Where, how and by which agent the lane runs; nil draws no marks.
    var badges: LaneBadges? = nil
    /// The lane's other running sessions, collapsed until the person opens them.
    var otherSessions: OtherSessionsToggle? = nil

    /// The agent this row runs, from the one source the badges and `displayed.json` use.
    private var mark: AgentMark { AgentMark(agent: badges?.agent) }

    /// The agent's mark, unless the person gave the row an icon of their own.
    private var leadingIcon: LaneIcon {
        let own = icon ?? session.icon
        guard session.customIcon == nil, let agentIcon = mark.icon, LaneIconLibrary.hasBundled(agentIcon.name) else { return own }
        return agentIcon
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if showsIcon {
                LaneIconView(icon: leadingIcon, tintHex: icon == nil ? session.tintHex : tintHex, size: 16,
                             label: mark.name)
                    .frame(width: 20)
                    .help(mark.name)
                    .overlay(alignment: .bottomTrailing) { statusDot.offset(x: 3, y: 3) }
                    .padding(.top, 1)
            } else {
                statusDot
                    .frame(width: 10, height: 16)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(session.title)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: 2)
                    trailingIndicators
                    if let otherSessions { OtherSessionsButton(toggle: otherSessions) }
                }
                let detail = detailText
                let status = statusLine
                if let subtitle = session.subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                } else if !status.isEmpty, badges == nil {
                    statusText(status)
                }
                let carriesStatus = (detail != nil || badges != nil) && !status.isEmpty
                if carriesStatus || hasPullRequestPills || badges != nil {
                    HStack(spacing: 4) {
                        if hasPullRequestPills {
                            pullRequestPills.layoutPriority(1)
                        }
                        if carriesStatus {
                            statusText(status).frame(minWidth: 24, alignment: .leading)
                        }
                        if let badges {
                            Spacer(minLength: 2)
                            LaneBadgeStrip(badges: badges).layoutPriority(2)
                        }
                    }
                    .padding(.top, 1)
                }
            }
        }
        .padding(.vertical, 2)
        .padding(.leading, isNested ? 14 : 0)
        .opacity(session.unavailableReason == nil ? 1 : 0.5)
        .help(helpText)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(session.title)
        .accessibilityValue(accessibilityValue)
        .accessibilityActions {
            if let otherSessions {
                Button(otherSessions.isExpanded ? "Hide Other Sessions" : "Show Other Sessions") { otherSessions.toggle() }
            }
        }
    }

    /// The status and branch: one caption line, cut from the front so the
    /// branch stays readable.
    private func statusText(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .lineLimit(1)
            .truncationMode(.head)
    }

    /// The small marks that stay beside the title: progress, ports, the
    /// unread dot and the row's ⌘ number.
    @ViewBuilder
    private var trailingIndicators: some View {
        if let loadStage { LaneLoadIndicator(stage: loadStage) }
        if let progress = session.note?.progress {
            ProgressView(value: progress)
                .progressViewStyle(.circular)
                .controlSize(.mini)
                .help("\(Int(progress * 100))% done")
        }
        if !session.rowMetadata.ports.isEmpty {
            Image(systemName: "network")
                .font(.caption)
                .foregroundStyle(.secondary)
                .help("Listening on " + session.rowMetadata.ports.map(String.init).joined(separator: ", "))
                .accessibilityLabel("Listening on ports " + session.rowMetadata.ports.map(String.init).joined(separator: ", "))
        }
        if session.needsAttention {
            Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(.tint)
                .accessibilityHidden(true)
        }
        if let shortcutNumber {
            Text("⌘\(shortcutNumber)").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var hasPullRequestPills: Bool {
        showsPullRequests && !session.displayedPullRequests.isEmpty || session.rowMetadata.pullRequest != nil
    }

    /// The pull request pills on their own line under the title: as many of
    /// the newest as fit, and a count of the rest.
    @ViewBuilder
    private var pullRequestPills: some View {
        let pullRequests = session.displayedPullRequests
        if !pullRequests.isEmpty {
            ViewThatFits(in: .horizontal) {
                ForEach(Array(stride(from: min(pullRequests.count, Self.rowChipLimit), through: 1, by: -1)), id: \.self) { shown in
                    pills(Array(pullRequests.suffix(shown)), hidden: pullRequests.count - shown)
                }
                overflowCount(pullRequests.count)
            }
        } else if let pr = session.rowMetadata.pullRequest {
            Text("#\(pr.number)")
                .font(.caption.monospacedDigit())
                .padding(.horizontal, 5)
                .background(Capsule().fill(Self.color(for: pr.state).opacity(0.18)))
                .foregroundStyle(Self.color(for: pr.state))
                .help("Pull request #\(pr.number), \(pr.state.rawValue)")
                .accessibilityLabel("Pull request \(pr.number), \(pr.state.rawValue)")
        }
    }

    private func pills(_ shown: [LanePullRequest], hidden: Int) -> some View {
        HStack(spacing: 4) {
            ForEach(shown) { PullRequestBadge(pullRequest: $0).fixedSize() }
            if hidden > 0 { overflowCount(hidden) }
        }
    }

    private func overflowCount(_ count: Int) -> some View {
        Text("+\(count)")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize()
    }

    /// The summary the row leads with, in the summary-first style.
    private var leadingSummary: String? {
        guard style == .summaryFirst, let summary = session.summary, !summary.isEmpty else { return nil }
        return summary
    }

    /// The most pull request chips a row shows; the rest, and any that do
    /// not fit the width, are counted.
    static let rowChipLimit = 4

    private var accessibilityValue: String {
        let status = session.showsOrphanMark ? "Running, nothing attached"
            : session.needsAttention ? "\(session.status.title), new" : session.status.title
        var parts = [loadStage?.title ?? status]
        if let other = session.openElsewhere, !session.isAttached { parts.append("open in \(other.appName)") }
        if let badges { parts.append(badges.summary) }
        if let subtitle = session.subtitle { parts.append(subtitle) }
        if let notice = session.renameNotice { parts.append(notice) }
        if let summary = session.summary, !summary.isEmpty { parts.append(summary) }
        parts += session.displayedPullRequests.map(\.accessibilityDescription)
        return parts.joined(separator: ", ")
    }

    private var isActive: Bool {
        switch session.status {
        case .running, .waitingForInput, .permissionRequested: true
        default: false
        }
    }

    /// The agent's own words for the row: its note, or the summary once it
    /// stops working (always, in the summary-first style). Up to two lines.
    private var detailText: String? {
        if session.renameNotice != nil { return nil }
        if let text = session.note?.text, !text.isEmpty { return text }
        if let summary = leadingSummary { return summary }
        if let summary = session.summary, !summary.isEmpty, session.status != .running { return summary }
        return nil
    }

    /// The compact status and branch: on the line under the title when the
    /// row has no summary, beside the pills when it does.
    private var statusLine: String {
        if let notice = session.renameNotice { return notice }
        let base = detailText == nil || loadStage != nil ? statusSubtitle : ""
        guard let branch = session.rowMetadata.branch else { return base }
        return base.isEmpty ? branch : base + " · " + branch
    }

    private var statusSubtitle: String {
        let base = baseStatusSubtitle
        guard let other = session.openElsewhere, !session.isAttached else { return base }
        return base.isEmpty ? "Open in \(other.appName)" : base + " · Open in \(other.appName)"
    }

    private var baseStatusSubtitle: String {
        if let loadStage { return loadStage.title }
        if session.showsOrphanMark, !session.isAttached { return "Running, nothing attached" }
        if session.lane.isClosable, session.status == .attached || session.status == .detached {
            return session.shortDirectory
        }
        // Every row says what it is doing, a lane that needs the person
        // too, beside its dot.
        let title = session.status.title
        if isSplit { return title.isEmpty ? "split" : title + " · split" }
        return title
    }

    static func color(for state: LaneRowMetadata.PullRequest.State) -> Color {
        switch state {
        case .open: .green
        case .draft: .secondary
        case .merged: .purple
        case .closed: .red
        }
    }

    private var helpText: String {
        var lines = ["\(session.title) — \(session.status.title)", session.shortDirectory]
        if let reason = session.unavailableReason { lines.append(reason) }
        if let subtitle = session.subtitle { lines.insert(subtitle, at: 1) }
        if let summary = session.summary, !summary.isEmpty { lines.append(summary) }
        if !session.recentPrompts.isEmpty {
            lines.append("Recent requests:")
            lines.append(contentsOf: session.recentPrompts.map { "• " + String($0.prefix(140)) })
        }
        if let note = session.note {
            if let progress = note.progress { lines.append("\(Int(progress * 100))% done") }
            lines.append(contentsOf: note.log.suffix(5))
        }
        if let message = session.record?.said { lines.append(message) }
        let pullRequests = session.displayedPullRequests
        if !pullRequests.isEmpty {
            lines.append("Pull requests:")
            lines.append(contentsOf: pullRequests.map { "• " + $0.menuTitle })
        }
        if let reply = Self.hoverReply(session.lastReply) {
            lines.append("Last reply:")
            lines.append(reply)
        }
        return lines.joined(separator: "\n")
    }

    /// The agent's last reply for the hover: one paragraph, cut short.
    static func hoverReply(_ reply: String?, limit: Int = 400) -> String? {
        guard let reply else { return nil }
        let flat = reply.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !flat.isEmpty else { return nil }
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }

    /// Green while the agent works, orange when it asks permission, blue
    /// while it waits for you, grey when done or attached and quiet, an
    /// outline when not attached here.
    @ViewBuilder
    private var statusDot: some View {
        if session.showsOrphanMark {
            Circle().strokeBorder(Color.orange, lineWidth: 1.5).frame(width: 8, height: 8)
                .background(Circle().fill(Color(nsColor: .windowBackgroundColor)))
        } else {
            statusDotForStatus
        }
    }

    @ViewBuilder
    private var statusDotForStatus: some View {
        switch session.status {
        case .notOpened, .detached:
            Circle().strokeBorder(Color.secondary, lineWidth: 1).frame(width: 7, height: 7)
                .background(Circle().fill(Color(nsColor: .windowBackgroundColor)))
        case .unknown:
            Circle().strokeBorder(Color.secondary.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [2, 1.5]))
                .frame(width: 7, height: 7)
                .background(Circle().fill(Color(nsColor: .windowBackgroundColor)))
        case .running:
            Circle().fill(Color.green).frame(width: 7, height: 7)
        case .permissionRequested:
            Circle().fill(Color.orange).frame(width: 7, height: 7)
        case .waitingForInput:
            Circle().fill(Color.blue).frame(width: 7, height: 7)
        case .done, .idle, .attached:
            Circle().fill(Color.secondary).frame(width: 7, height: 7)
        }
    }
}

/// The status chips above the lane list. Several on at once must all hold.
enum LaneStatusFilter: String, CaseIterable, Sendable {
    case active, running, needsYou, idle, unread, pinned

    /// What a filter looks at in one row.
    struct Lane: Sendable {
        var isActive: Bool
        var status: LaneDisplayStatus
        /// The row has news the person has not seen: its blue dot.
        var unread = false
        /// The lane is pinned to the top of the list.
        var pinned = false
    }

    static func wantsYou(_ status: LaneDisplayStatus) -> Bool {
        status == .waitingForInput || status == .permissionRequested
    }

    /// Whether a lane with this state passes the filter. Idle is a lane
    /// that is alive (attached here or running elsewhere) with an agent that
    /// is neither working nor waiting for the person.
    func admits(isActive: Bool, status: LaneDisplayStatus, unread: Bool = false, pinned: Bool = false) -> Bool {
        switch self {
        case .active: isActive
        case .running: status == .running
        case .needsYou: Self.wantsYou(status)
        case .idle: isActive && status != .running && !Self.wantsYou(status)
        case .unread: unread
        case .pinned: pinned
        }
    }

    func admits(_ lane: Lane) -> Bool { admits(isActive: lane.isActive, status: lane.status, unread: lane.unread, pinned: lane.pinned) }

    /// The filters to keep on so the list is not left empty: all of `on`
    /// when some lane passes them, else only `newest` (the chip just turned
    /// on) when some lane passes it, else none.
    static func settled(_ on: Set<LaneStatusFilter>, newest: LaneStatusFilter?,
                        lanes: [Lane]) -> Set<LaneStatusFilter> {
        func passes(_ filters: Set<LaneStatusFilter>) -> Bool {
            lanes.contains { lane in filters.allSatisfy { $0.admits(lane) } }
        }
        if on.isEmpty || passes(on) { return on }
        if let newest, on.contains(newest), passes([newest]) { return [newest] }
        return []
    }

    var title: String {
        switch self {
        case .active: "Active"
        case .running: "Running"
        case .needsYou: "Needs You"
        case .idle: "Idle"
        case .unread: "Unread"
        case .pinned: "Pinned"
        }
    }

    var symbol: String {
        switch self {
        case .active: "circle.fill"
        case .running: "bolt.fill"
        case .needsYou: "hand.raised.fill"
        case .idle: "moon.fill"
        case .unread: "bell.badge.fill"
        case .pinned: "pin.fill"
        }
    }

    var symbolScale: CGFloat { self == .active ? 0.7 : 1 }

    func help(noun: String) -> String {
        switch self {
        case .active: "Show only \(noun)s attached here or running elsewhere"
        case .running: "Show only \(noun)s whose agent is working"
        case .needsYou: "Show only \(noun)s waiting for input or permission"
        case .idle: "Show only \(noun)s that are open but not working or waiting for you"
        case .unread: "Show only \(noun)s with news you have not seen yet"
        case .pinned: "Show only pinned \(noun)s"
        }
    }
}

/// A section header's chevron: always shown, in a fixed frame, so the header
/// never moves as the pointer comes and goes. Down while the section is open.
struct SectionDisclosure: View {
    let isExpanded: Bool
    let title: String
    var isEnabled = true
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .frame(width: 12, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .help(isExpanded ? "Collapse \(title) (Option-click for every section)"
                         : "Expand \(title) (Option-click for every section)")
        .accessibilityLabel(title)
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
        .accessibilityHint(isExpanded ? "Collapses the section" : "Expands the section")
    }
}

/// Drag a section's header onto another's to put it before that one.
/// Move Section Up and Down in the header's menu do the same from the
/// keyboard.
private struct SectionDragging: ViewModifier {
    let name: String?
    let store: AgentLaneStore
    @State private var targeted = false

    static let prefix = "agentsmate-section:"

    func body(content: Content) -> some View {
        if let name {
            content
                .draggable(Self.prefix + name) { Text(name).padding(4) }
                .dropDestination(for: String.self) { items, _ in
                    guard let item = items.first, item.hasPrefix(Self.prefix) else { return false }
                    let moved = String(item.dropFirst(Self.prefix.count))
                    guard moved != name else { return false }
                    store.moveSection(moved, before: name)
                    return true
                } isTargeted: { targeted = $0 }
                .overlay(alignment: .top) {
                    if targeted { Rectangle().fill(Color.accentColor).frame(height: 2).offset(y: -3) }
                }
        } else {
            content
        }
    }
}

/// A status filter: an icon and its count, tinted while it is on.
struct LaneFilterToggle: View {
    let symbol: String
    let symbolScale: CGFloat
    let title: String
    let help: String
    let count: Int
    var progress = LaneLoadProgress(finished: 0, total: 0)
    @Binding var isOn: Bool
    @State private var hovered = false

    private var isDisabled: Bool { count == 0 && !isOn }

    var body: some View {
        Button { isOn.toggle() } label: {
            HStack(spacing: 3) {
                Image(systemName: symbol)
                    .font(.system(size: 10 * symbolScale, weight: .semibold))
                    .foregroundStyle(isOn ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                // Room for two digits whatever the count, so the bar is as
                // wide at 5 as at 55 and the list's minimum covers both.
                ZStack(alignment: .leading) {
                    Text("88").hidden().accessibilityHidden(true)
                    Text(progress.display(count)).foregroundStyle(.secondary)
                }
                .font(.system(size: 11, weight: .medium)).monospacedDigit()
            }
            .padding(.horizontal, 5)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(isOn ? Color.accentColor.opacity(0.15)
                          : hovered && !isDisabled ? Color.primary.opacity(0.08) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.5 : 1)
        .onHover { hovered = $0 }
        .help(isOn ? "Show all" : help)
        .accessibilityLabel(title)
        .accessibilityValue(progress.accessibleCount(count))
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// Takes the Reopen As keys while the lane list has the keyboard. It sits
/// behind the list, filling the same frame, and answers a key press only when
/// the focused view is a table inside that frame — the list itself, not its
/// search field or the window's other content.
struct LaneListKeys: NSViewRepresentable {
    let store: AgentLaneStore

    func makeNSView(context: Context) -> LaneListKeysView {
        let view = LaneListKeysView()
        view.store = store
        return view
    }

    func updateNSView(_ view: LaneListKeysView, context: Context) { view.store = store }
}

final class LaneListKeysView: NSView {
    weak var store: AgentLaneStore?
    private var monitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard window != nil else { return }
        store?.keyboard.register(self)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return handled ? nil : event
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Whether the window's focused view is the list this view sits behind.
    var listHasKeyboard: Bool {
        guard let window, !isHiddenOrHasHiddenAncestor,
              let focused = window.firstResponder as? NSTableView else { return false }
        let list = (focused.enclosingScrollView ?? focused).convert((focused.enclosingScrollView ?? focused).bounds, to: nil)
        let mine = convert(bounds, to: nil)
        return mine.insetBy(dx: -2, dy: -2).contains(list) || list.insetBy(dx: -2, dy: -2).contains(mine)
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard let store, event.window === window, listHasKeyboard, store.multiSelection.isEmpty,
              let kind = store.shortcuts.reopenKind(for: event),
              store.configuration.shortcuts.contains(.reopen) else { return false }
        return store.reopenSelected(kind: kind)
    }
}

/// Hosts a session's terminal and hands it keyboard focus once it is
/// actually in a window — focus asked for before then is silently dropped.
final class TerminalContainer: NSView {
    var session: AgentLaneSession?
    weak var store: AgentLaneStore?

    /// The pane that had the keyboard when the window last stopped being
    /// key: the terminal, the sidebar search, a list.
    private weak var lastFocused: NSResponder?
    private var keyNotes: [NSObjectProtocol] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        keyNotes.forEach(NotificationCenter.default.removeObserver)
        keyNotes = []
        if let window {
            let center = NotificationCenter.default
            keyNotes.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.rememberFocus() }
            })
            keyNotes.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.restoreFocus() }
            })
        }
        store?.keyboard.watch(window)
        if window == nil {
            releaseHosting()
        } else if place == .column || placeholder != nil, let session, session.view.superview !== self {
            // A column claims once it is in a window, where it can tell whether the holder is in the same one; so
            // does a host that was turned away before it had a window.
            claim(explicit: false)
        }
        focusIfWanted()
    }

    private func rememberFocus() {
        guard let window, let responder = window.firstResponder, responder !== window else { return }
        if let text = responder as? NSText, text.isFieldEditor, let owner = text.delegate as? NSResponder {
            lastFocused = owner
        } else {
            lastFocused = responder
        }
    }

    /// When the window becomes key, hand the keyboard back to the pane that
    /// had it, or to this terminal if none did. A sheet, a popover or a
    /// field being edited keeps it.
    func restoreFocus() {
        guard let window, let view = session?.view, view.window === window,
              !isHiddenOrHasHiddenAncestor, window.attachedSheet == nil,
              window.childWindows?.contains(where: { $0.isVisible }) != true else { return }
        if let text = window.firstResponder as? NSText, text.isFieldEditor { return }
        // The column beside a tab gives the keyboard back only to its own terminal: the tab keeps it otherwise.
        if place == .column, lastFocused !== view { return }
        var target: NSResponder = view
        if let last = lastFocused, last !== window {
            if let v = last as? NSView {
                if v.window === window, !v.isHiddenOrHasHiddenAncestor, v.acceptsFirstResponder { target = v }
            }
        }
        if window.firstResponder !== target { window.makeFirstResponder(target) }
        store?.updateLanesHaveKeyboard()
    }

    // MARK: Hosting

    /// Agents mode or the column beside the tabs.
    var place: TerminalPlace = .agents
    private var placeholder: NSView?

    /// Take the session's terminal if no other window should keep it, else
    /// show a placeholder with Show Here. `explicit` is the person's Show Here.
    func claim(explicit: Bool) {
        guard let session else { return }
        let hosting = store?.terminalHosting
        if let hosting, !explicit, !hosting.mayTake(session.id, host: self, place: place) {
            showPlaceholder()
            hosting.wait(session.id, host: self)
            return
        }
        attachView()
        hosting?.took(session.id, host: self, place: place, explicit: explicit)
        if explicit {
            session.wantsFocus = true
            focusIfWanted()
        }
    }

    /// A host that was turned away tries again: the holder has gone.
    func retake() {
        guard let session, session.view.superview !== self else { return }
        claim(explicit: false)
    }

    /// Another host took the terminal: say where it went, and wait for it.
    func lostView() {
        guard let session, session.view.superview !== self else { return }
        if window != nil { showPlaceholder() }
        store?.terminalHosting.wait(session.id, host: self)
    }

    /// This host no longer shows the session.
    func releaseHosting() {
        guard let session else { return }
        store?.terminalHosting.release(session.id, host: self)
    }

    private func attachView() {
        guard let session else { return }
        placeholder = nil
        subviews.forEach { $0.removeFromSuperview() }
        session.view.removeFromSuperview()
        session.view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(session.view)
        NSLayoutConstraint.activate([
            session.view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            session.view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: AgentTerminalView.hiddenScrollerWidth),
            session.view.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            session.view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        focusIfWanted()
    }

    private func showPlaceholder() {
        guard let session, placeholder == nil else { return }
        if session.view.superview === self { session.view.removeFromSuperview() }
        let view = NSHostingView(rootView: ShownElsewhereView(title: session.title) { [weak self] in
            self?.claim(explicit: true)
        })
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        placeholder = view
    }

    var showsPlaceholder: Bool { placeholder != nil }

    func focusIfWanted() {
        guard let session, session.wantsFocus, let window else { return }
        // Deferred: this runs inside a SwiftUI update, which must not publish.
        DispatchQueue.main.async {
            session.wantsFocus = false
            window.makeFirstResponder(session.view)
            self.store?.updateLanesHaveKeyboard()
        }
    }
}

/// The terminal drawn by a session, hosted in SwiftUI. The session owns the
/// view, so the same NSView is re-hosted when the pane reappears.
struct TerminalHost: NSViewRepresentable {
    @ObservedObject var session: AgentLaneSession
    let store: AgentLaneStore
    /// Agents mode, or the column beside the tabs (``ChatBesideTabs``).
    var place: TerminalPlace = .agents

    func makeNSView(context: Context) -> TerminalContainer {
        let container = TerminalContainer()
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        container.store = store
        container.place = place
        container.session = session
        // Agents takes the view at once, as it always has. A column waits until it is in a window, so it can tell
        // whether the holder is in the same one.
        if place == .agents { container.claim(explicit: false) }
        return container
    }

    func updateNSView(_ container: TerminalContainer, context: Context) {
        if container.session !== session {
            container.releaseHosting()
            container.session = session
        }
        if session.view.superview !== container, container.place == .agents || container.window != nil {
            container.claim(explicit: false)
        }
        container.focusIfWanted()
    }

    static func dismantleNSView(_ container: TerminalContainer, coordinator: ()) {
        container.releaseHosting()
    }
}

/// What a host shows while another window has the session's terminal.
struct ShownElsewhereView: View {
    let title: String
    let showHere: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "macwindow.on.rectangle")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Shown in Another Window").font(.headline)
            Text(title).foregroundStyle(.secondary).lineLimit(1)
            Button("Show Here", action: showHere)
                .controlSize(.large)
                .help("Move \(title)'s terminal into this window. The other window shows this note instead.")
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
        .accessibilityElement(children: .contain)
    }
}

extension Color {
    /// `#RRGGBB` or `RRGGBB`.
    init?(laneHex: String) {
        var hex = laneHex.trimmingCharacters(in: .whitespaces)
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        self.init(red: Double((value >> 16) & 0xFF) / 255,
                  green: Double((value >> 8) & 0xFF) / 255,
                  blue: Double(value & 0xFF) / 255)
    }
}


/// The button for a lane the app lists nowhere else (``AgentLane/Accessory``):
/// it sits in the filter bar, opens the lane in the detail pane and shows as
/// selected while that pane is showing. A plain borderless button, as its
/// neighbours are, tinted only while selected.
struct AgentAccessoryLaneButton: View {
    @ObservedObject var store: AgentLaneStore
    let lane: AgentLane
    let accessory: AgentLane.Accessory

    var body: some View {
        let selected = store.isShowingAccessory(lane.id)
        Button { store.open(lane.id, origin: .person) } label: {
            LaneIconView(icon: accessory.icon, tint: selected ? .accentColor : .primary, size: 14)
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(accessory.label)
        .accessibilityLabel(accessory.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}


/// What a lane row needs to draw the control for its other sessions.
struct OtherSessionsToggle {
    var count: Int
    var isExpanded: Bool
    var toggle: () -> Void
}

/// The disclosure triangle on a lane row that has other running sessions. A
/// real button, so it is reachable by VoiceOver and by Full Keyboard Access;
/// Right and Left Arrow do the same on the selected row, and the lane's menu
/// has the same command.
struct OtherSessionsButton: View {
    let toggle: OtherSessionsToggle

    var body: some View {
        Button(action: toggle.toggle) {
            HStack(spacing: 2) {
                Text("\(toggle.count)").font(.caption2.monospacedDigit())
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .rotationEffect(.degrees(toggle.isExpanded ? 90 : 0))
            }
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(toggle.isExpanded ? "Hide this lane's other sessions" : "Show this lane's other sessions")
        .accessibilityLabel(toggle.count == 1 ? "1 other session" : "\(toggle.count) other sessions")
        .accessibilityValue(toggle.isExpanded ? "Shown" : "Hidden")
        .accessibilityHint("Shows or hides the lane's other running sessions")
    }
}
