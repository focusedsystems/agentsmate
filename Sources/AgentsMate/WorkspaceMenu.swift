import AppKit
import AgentsMateStatus

public extension AgentLaneStore.Configuration {
    /// A folder the New Session menus list, under its section's heading.
    /// ``Configuration/workspaces`` is where an app gives its own; with none
    /// given the store derives them from its section lanes.
    struct WorkspaceEntry: Equatable, Sendable, Identifiable {
        public var id: String
        public var name: String
        public var folder: URL
        /// The section it is listed under, as the sidebar names it; nil for
        /// a folder in no section.
        public var section: String?
        public var icon: LaneIcon?
        /// The host the folder is on, by its name in the hosts registry; nil is this Mac. Rows and sessions count
        /// toward the workspace only when their host is exactly this one.
        public var host: String?

        public init(id: String, name: String, folder: URL, section: String? = nil, icon: LaneIcon? = nil,
                    host: String? = nil) {
            self.id = id
            self.name = name
            self.folder = folder
            self.section = section
            self.icon = icon
            self.host = host
        }
    }
}

/// What a workspace's row says on the right of its menu item.
public enum WorkspaceState: Equatable, Sendable {
    /// No row of the store is in the folder.
    case none
    /// Rows are in the folder and none runs.
    case stopped
    /// This many sessions run in the folder.
    case running(Int)

    /// "running" for one, "N running" for more; nothing for a folder with no row or none running, since stopped is the
    /// normal state and needs no mark.
    public var text: String? {
        switch self {
        case .none, .stopped: nil
        case .running(let count): count == 1 ? "running" : "\(count) running"
        }
    }
}

/// What choosing a workspace does.
public enum WorkspaceRoute: Equatable, Sendable {
    /// Bring the most recently active running session's row forward and attach it: only when a new session cannot be
    /// started in the folder. Choosing a running workspace otherwise starts another lane there.
    case attach(AgentLane.ID)
    /// Continue the stopped row (the one Open action).
    case `continue`(AgentLane.ID)
    /// Start a new session in the folder, on the entry's host.
    case new
    /// The folder is on another Mac and nothing there can start a session from this one: no row to continue and
    /// no row to copy.
    case unavailable
}

/// A workspace and what runs in its folder.
struct WorkspaceMenuRow: Equatable {
    var entry: AgentLaneStore.Configuration.WorkspaceEntry
    var state: WorkspaceState

    /// The title of the ⌥ alternate: it always starts a session.
    var newSessionTitle: String { "New Session in \(displayName)" }

    /// The name as the menu shows it: with " on <host>" when the same folder is listed on two hosts.
    var displayName: String
    /// Whether a new session can be started on the entry's host from here.
    var canStartNew = true
}

/// One item of a New Session menu, top to bottom. Both renderers (the
/// `NSMenu` and the SwiftUI menu content) draw exactly these, so the menus
/// cannot differ.
enum NewSessionMenuNode: Equatable {
    /// Default Agent in …, Open Past Session…, Open Session by ID….
    case command(NewSessionMenuEntry)
    /// A disabled heading: a section's name.
    case header(String)
    case workspace(WorkspaceMenuRow)
    /// A palette over every workspace.
    case openWorkspace(enabled: Bool)
    /// A submenu of workspaces: one group's folders, or the folders of no group ("Other").
    case group(title: String, rows: [WorkspaceMenuRow])
    /// One Other Folder submenu: this Mac's folder-choosing starts (Claude…, Codex…, Terminal (zsh)…) first, then each
    /// other Mac as a submenu of its own agents.
    case otherFolder(local: [NewSessionMenuEntry], hosts: [StartMenuSection])
    /// Starting an agent in a folder still to be chosen on this Mac: the agents the app added here, such as a local
    /// model, shown at the top level.
    case startOn(StartMenuSection)
    case separator
}

/// Which workspaces a New Session menu lists.
enum NewSessionMenuScope: Equatable {
    /// Every workspace, in the sidebar's section order.
    case all
    /// Only the workspaces of one section (nil: those in no section).
    case section(String?)
}

/// Something a New Session menu item does.
enum NewSessionMenuAction {
    case command(NewSessionMenuEntry)
    case workspace(AgentLaneStore.Configuration.WorkspaceEntry, forceNew: Bool)
    case showWorkspacePalette
    /// Ask for a folder, then start the item's agent on its Mac.
    case start(StartMenuItem)
}

// MARK: Entries

extension AgentLaneStore {
    /// The workspaces the menus list: the app's own (``Configuration/workspaces``) or, with none given, the folders of
    /// the store's section lanes (one entry per section and folder), in the sidebar's order: lanes in no section first,
    /// then each section as the list shows them.
    public func workspaceEntries() -> [Configuration.WorkspaceEntry] {
        let given = configuration.workspaces?() ?? derivedWorkspaceEntries()
        // A stable sort by the sidebar's section order; an app's own order stands within a section.
        let order = sectionNames
        func rank(_ section: String?) -> Int { section.map { order.firstIndex(of: $0).map { $0 + 1 } ?? order.count + 1 } ?? 0 }
        return given.enumerated().sorted { a, b in
            let (ra, rb) = (rank(a.element.section), rank(b.element.section))
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }

    /// One entry per section and folder among the rows, named for the folder, with the icon the person gave its first row.
    internal func derivedWorkspaceEntries() -> [Configuration.WorkspaceEntry] {
        var seen = Set<String>()
        var out: [Configuration.WorkspaceEntry] = []
        for lane in lanes where lane.directory != nil && !detachedIDs.contains(lane.id) {
            let section = layout.section(of: lane)
            let path = LaneStatusMatch.normalizedPath(lane.path)
            let host = Self.normalizedHost(lane.host)
            let id = (section ?? "") + "\u{1}" + (host ?? "") + "\u{1}" + path
            guard seen.insert(id).inserted else { continue }
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            out.append(.init(id: id, name: folder.lastPathComponent, folder: folder, section: section,
                             icon: layout.icons[lane.id].flatMap(LaneIcon.init), host: host))
        }
        return out
    }

    nonisolated static func normalizedHost(_ host: String?) -> String? { host.flatMap { $0.isEmpty ? nil : $0 } }

    /// The rows whose folder and host are exactly these: never a folder inside it, never matched by title, and a row
    /// on another Mac is not this Mac's.
    public func workspaceLanes(in folder: URL, host: String? = nil) -> [AgentLane] {
        let path = LaneStatusMatch.normalizedPath(folder.path)
        let host = Self.normalizedHost(host)
        return lanes.filter {
            $0.directory != nil && LaneStatusMatch.normalizedPath($0.path) == path && Self.normalizedHost($0.host) == host
        }
    }

    /// The row a new session on another Mac is copied from: the most recently active row in the workspace that
    /// Duplicate can copy there.
    private func remoteSource(for entry: Configuration.WorkspaceEntry) -> AgentLane? {
        workspaceLanes(in: entry.folder, host: entry.host)
            .filter { canDuplicate($0.id) }
            .max { (sessions[$0.id]?.lastActivity ?? .distantPast) < (sessions[$1.id]?.lastActivity ?? .distantPast) }
    }

    /// The app's wrapper backend a new session on another Mac runs on: a persistent command backend that names a
    /// variant for a session of its own. It is the backend the workspace's rows already use when that is one; else
    /// the wrapper for the agent the workspace runs (its rows' agent, or what a new session in that folder starts).
    /// The wrapper itself reaches the host, from the lane's host (``AgentLaneSession/hostEnvironment(for:)``), so
    /// nothing here opens an ssh of its own. Nil when the app has no such wrapper, as with Claude background
    /// sessions only.
    func remoteWrapperBackendID(for entry: Configuration.WorkspaceEntry) -> String? {
        let folder = entry.folder
        func capable(_ id: String) -> Bool {
            guard let command = backend(id: id) as? CommandLaneBackend, command.keepsRunningWhenDetached,
                  command.variantFlag != nil else { return false }
            return command.isInstalled && canStartSeparately(backendID: id, folder: folder)
        }
        let rows = workspaceLanes(in: folder, host: entry.host)
            .sorted { (sessions[$0.id]?.lastActivity ?? .distantPast) > (sessions[$1.id]?.lastActivity ?? .distantPast) }
        if let own = rows.first(where: { capable($0.backendID) }) { return own.backendID }
        let agent = rows.lazy.compactMap { self.agentHosting(ofBackend: $0.backendID)?.agent }.first
            ?? agentHosting(ofBackend: newSessionPlan(in: folder).backendID)?.agent ?? .claude
        return availableBackends.first { backend in
            let hosting = agentHosting(ofBackend: backend.id)
            return hosting?.agent == agent && hosting?.hosting == .persistent && capable(backend.id)
        }?.id
    }

    /// Whether a new session can start in the workspace: always for this Mac's folders; for another Mac's by the app's
    /// wrapper, or failing that by copying one of its rows the way Duplicate does. Nothing starts locally for a remote
    /// folder.
    public func canStartNewSession(in entry: Configuration.WorkspaceEntry) -> Bool {
        isThisMac(entry.host) || remoteWrapperBackendID(for: entry) != nil || remoteSource(for: entry) != nil
    }

    /// Start a new session of its own on the entry's host: a lane there on the app's wrapper backend, with the next
    /// free variant, so the row's name and the session's name follow the one rule. The wrapper runs the session on
    /// the host and this Mac attaches it. The row joins the shared lane list like any other.
    @discardableResult
    func newSessionOnHost(_ entry: Configuration.WorkspaceEntry, focus: Bool = true,
                          origin: LaneChangeOrigin) -> AgentLaneSession? {
        guard let backendID = remoteWrapperBackendID(for: entry) else { return nil }
        let group = groups.first { $0.section == entry.section && !$0.isPinned && !$0.isDetached }
        var lane = AgentLane(id: UUID().uuidString, title: entry.folder.lastPathComponent, directory: entry.folder,
                             backendID: backendID, isClosable: true, section: group?.section ?? entry.section)
        lane.host = Self.normalizedHost(entry.host)
        let outcome = makeSeparateSession(&lane, host: .keep)
        guard outcome == .separate else {
            reportStartFailure(outcome, folder: lane.path, origin: origin)
            return nil
        }
        layout.move(lane.id, to: lane.section)
        let added = add(lane, focus: focus, open: true, after: nil, keepingVariant: true, origin: origin)
        if let added { claimOwnership(of: added, created: true) }
        return added
    }

    /// Each entry's name as shown: " on <host>" is added only where one folder is listed on two hosts.
    func workspaceDisplayNames(_ entries: [Configuration.WorkspaceEntry]) -> [String: String] {
        var hostsByFolder: [String: Set<String>] = [:]
        for entry in entries {
            hostsByFolder[LaneStatusMatch.normalizedPath(entry.folder.path), default: []].insert(Self.normalizedHost(entry.host) ?? "")
        }
        return Dictionary(uniqueKeysWithValues: entries.map { entry in
            let shared = (hostsByFolder[LaneStatusMatch.normalizedPath(entry.folder.path)]?.count ?? 0) > 1
            let host = Self.normalizedHost(entry.host) ?? (shared ? "this Mac" : nil)
            return (entry.id, shared ? entry.name + " on " + (host ?? "") : entry.name)
        })
    }

    private func isRunning(_ session: AgentLaneSession) -> Bool { session.isActive || session.isAlive }

    /// What runs in the workspace's folder, from the store's sessions.
    public func workspaceState(_ entry: Configuration.WorkspaceEntry) -> WorkspaceState {
        let rows = workspaceLanes(in: entry.folder, host: entry.host).compactMap { sessions[$0.id] }
        guard !rows.isEmpty else { return .none }
        let running = rows.filter(isRunning).count
        return running > 0 ? .running(running) : .stopped
    }

    /// What choosing the workspace does. `forceNew` is the ⌥ form, which always starts one.
    public func workspaceRoute(_ entry: Configuration.WorkspaceEntry, forceNew: Bool = false) -> WorkspaceRoute {
        let canStart = canStartNewSession(in: entry)
        if forceNew, canStart { return .new }
        let rows = workspaceLanes(in: entry.folder, host: entry.host).compactMap { sessions[$0.id] }
        func latest(_ list: [AgentLaneSession]) -> AgentLaneSession? {
            list.reduce(nil as AgentLaneSession?) { best, next in
                guard let best else { return next }
                return (next.lastActivity ?? .distantPast) > (best.lastActivity ?? .distantPast) ? next : best
            }
        }
        let running = latest(rows.filter(isRunning))
        // A workspace that already runs a session gets another lane of its own: several lanes per folder is the point
        // of choosing it again. The running row is still one click away in the sidebar.
        if running != nil, canStart { return .new }
        if let running { return .attach(running.id) }
        if let stopped = latest(rows) { return .continue(stopped.id) }
        return canStart ? .new : .unavailable
    }

    /// Choose a workspace as the person: start a new lane when it already runs one, continue its stopped one, or start a
    /// new one. The row
    /// is selected the moment it is chosen, so a click always shows something, and a start that cannot happen is told
    /// in the window's own alert, never dropped.
    @discardableResult
    public func openWorkspace(_ entry: Configuration.WorkspaceEntry, forceNew: Bool = false) -> WorkspaceRoute {
        let route = workspaceRoute(entry, forceNew: forceNew)
        let place = Self.normalizedHost(entry.host) ?? "this Mac"
        switch route {
        case .attach(let id), .continue(let id):
            guard sessions[id] != nil else {
                presentStartFailure("The session in \(entry.name) is no longer in the list, so nothing was opened.")
                break
            }
            if showingHome { showingHome = false }
            if selectedID != id { selectedID = id }
            openAction(id)
        case .unavailable:
            presentStartFailure("Nothing is running in \(entry.name) on \(place), and a new session can't be started there from here.")
        case .new where !isThisMac(entry.host):
            // Another Mac's folder: the app's wrapper starts a session there; failing that, copy a row the way
            // Duplicate does, which starts the copy on that row's host. Either tells the person itself when it fails.
            if remoteWrapperBackendID(for: entry) != nil { newSessionOnHost(entry, origin: .person) }
            else if let source = remoteSource(for: entry) { duplicate(source.id, origin: .person) }
        case .new:
            let group = groups.first { $0.section == entry.section && !$0.isPinned && !$0.isDetached }
                ?? LaneGroup(section: entry.section, lanes: [])
            var isDirectory: ObjCBool = false
            if !FileManager.default.fileExists(atPath: entry.folder.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
                presentStartFailure("The folder for \(entry.name) is not there, so nothing was started.")
            } else if backend(id: newSessionPlan(in: Self.canonicalFolder(entry.folder)).backendID) == nil {
                presentStartFailure("No agent is available to start a session in \(entry.name).")
            } else if !canAddLane(to: group) {
                presentStartFailure("A session can't be added to this section, so nothing was started in \(entry.name).")
            } else {
                newSessionInFolder(entry.folder, in: group, origin: .person)
            }
        }
        return route
    }

    /// The workspaces Open Workspace… lists for `query`: every word must be in the name or the section, in any case; a
    /// name that starts with the first word ranks first, and the menu's order holds otherwise.
    public func workspacePaletteResults(_ query: String) -> [Configuration.WorkspaceEntry] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let all = workspaceEntries()
        guard !words.isEmpty else { return all }
        let names = workspaceDisplayNames(all)
        let hits = all.filter { entry in
            let text = ((names[entry.id] ?? entry.name) + " " + (entry.section ?? "")).lowercased()
            return words.allSatisfy(text.contains)
        }
        return hits.enumerated().sorted { a, b in
            let (pa, pb) = (a.element.name.lowercased().hasPrefix(words[0]), b.element.name.lowercased().hasPrefix(words[0]))
            return pa != pb ? pa : a.offset < b.offset
        }.map(\.element)
    }

    // MARK: The menu

    /// The menu stays flat below this many items; past it the folders nest.
    static let nestingThreshold = 15
    /// The most running folders listed at the top level; the rest stay in their group.
    static let runningOnTopCap = 8

    /// The entries once per folder and Mac: the first, in the sidebar's order, stands for the others.
    private func uniquePlaces(_ entries: [Configuration.WorkspaceEntry]) -> [Configuration.WorkspaceEntry] {
        var seen = Set<String>()
        return entries.filter {
            seen.insert((Self.normalizedHost($0.host) ?? "") + "\u{1}" + LaneStatusMatch.normalizedPath($0.folder.path)).inserted
        }
    }

    /// The folders of the whole menu: running ones on top, then one submenu per group. A group of one folder shows
    /// that folder directly, and so do the folders of no group when there is only one.
    private func nestedWorkspaceNodes(_ rows: [WorkspaceMenuRow]) -> [NewSessionMenuNode] {
        var nodes: [NewSessionMenuNode] = []
        let top = rows.filter { if case .running = $0.state { true } else { false } }.prefix(Self.runningOnTopCap)
        let onTop = Set(top.map(\.entry.id))
        nodes += top.map { .workspace($0) }
        var order: [String?] = []
        var byGroup: [String?: [WorkspaceMenuRow]] = [:]
        for row in rows {
            if byGroup[row.entry.section] == nil { order.append(row.entry.section) }
            byGroup[row.entry.section, default: []].append(row)
        }
        for key in order {
            let members = byGroup[key] ?? []
            if members.count == 1 {
                if !onTop.contains(members[0].entry.id) { nodes.append(.workspace(members[0])) }
            } else {
                nodes.append(.group(title: key ?? "Other", rows: members))
            }
        }
        return nodes
    }

    /// The New Session menu, from one definition, top to bottom: Default Agent in …; the workspaces; Open Workspace…;
    /// Other Folder; the local model; Open Past Session… and Open Session by ID…. A short menu lists the workspaces flat,
    /// each section under its heading. A long one nests them: the running ones on top, then a submenu per section.
    /// A section's own + lists just that section, flat.
    func newSessionMenuNodes(scope: NewSessionMenuScope = .all) -> [NewSessionMenuNode] {
        var groupsOfNodes: [[NewSessionMenuNode]] = []
        let commands = newSessionMenuEntries(includingMainFolder: true)
        let mainFolder = commands.filter { if case .mainFolder = $0 { true } else { false } }
        if !mainFolder.isEmpty { groupsOfNodes.append(mainFolder.map { .command($0) }) }

        let all = workspaceEntries()
        let shown: [Configuration.WorkspaceEntry]
        switch scope {
        case .all: shown = uniquePlaces(all)
        case .section(let name): shown = all.filter { $0.section == name }
        }
        let names = workspaceDisplayNames(all)

        let starts = commands.filter { if case .agent = $0 { true } else if case .terminal = $0 { true } else { false } }
        var hostSections: [StartMenuSection] = []
        var localExtras: [NewSessionMenuNode] = []
        for var section in startMenu(for: nil) {
            // This Mac's Claude and Codex are Other Folder's own items.
            if section.place == .thisMac { section.items.removeAll { $0.agent.kind != nil } }
            guard !section.items.isEmpty else { continue }
            if section.place == .thisMac { localExtras.append(.startOn(section)) } else { hostSections.append(section) }
        }
        var folderGroup: [NewSessionMenuNode] = [.openWorkspace(enabled: !all.isEmpty)]
        if !starts.isEmpty || !hostSections.isEmpty { folderGroup.append(.otherFolder(local: starts, hosts: hostSections)) }
        folderGroup += localExtras
        let opens = commands.filter { if case .openPastSession = $0 { true } else if case .openSessionByID = $0 { true } else { false } }

        if !shown.isEmpty {
            let rows = shown.map {
                WorkspaceMenuRow(entry: $0, state: workspaceState($0), displayName: names[$0.id] ?? $0.name,
                                 canStartNew: canStartNewSession(in: $0))
            }
            let flat: [NewSessionMenuNode]
            var headings: [NewSessionMenuNode] = []
            var current: String?
            var started = false
            for row in rows {
                if !started || current != row.entry.section {
                    started = true
                    current = row.entry.section
                    if let section = row.entry.section, configuration.showsSectionHeadings { headings.append(.header(section)) }
                }
                headings.append(.workspace(row))
            }
            flat = headings
            let total = flat.count + mainFolder.count + folderGroup.count + opens.count
            if scope == .all, configuration.showsSectionHeadings, total >= Self.nestingThreshold {
                groupsOfNodes.append(nestedWorkspaceNodes(rows))
            } else {
                groupsOfNodes.append(flat)
            }
        }

        groupsOfNodes.append(folderGroup)
        if !opens.isEmpty { groupsOfNodes.append(opens.map { .command($0) }) }

        return groupsOfNodes.enumerated().flatMap { index, nodes in
            (index > 0 ? [NewSessionMenuNode.separator] : []) + nodes
        }
    }

    /// Do what a New Session menu item says. `group` is where a start goes; `reveal` brings the lanes forward first.
    func perform(_ action: NewSessionMenuAction, in group: LaneGroup, pastSessionScope: PastSessionScope = .wholeList,
                 reveal: () -> Void = {}) {
        switch action {
        case .showWorkspacePalette:
            reveal()
            workspacePaletteVisible = true
        case .start(let item):
            reveal()
            Task { await startNewSession(item.agent, at: item.place, in: group, origin: .person) }
        case .workspace(let entry, let forceNew):
            reveal()
            openWorkspace(entry, forceNew: forceNew)
        case .command(let entry):
            switch entry {
            case .mainFolder:
                reveal()
                newSessionInMainFolder(in: group, origin: .person)
            case .agent(let agent, let backendID):
                reveal()
                Task { await newAgentLane(in: group, agent: agent, backendID: backendID, origin: .person) }
            case .terminal:
                reveal()
                Task { await newTerminalLane(in: group, origin: .person) }
            case .openPastSession:
                reveal()
                openPastSessionList(in: pastSessionScope)
            case .openSessionByID:
                reveal()
                askForSessionID(in: group.isPinned ? nil : group.section)
            }
        }
    }
}

// MARK: NSMenu

/// The `NSMenu` of a New Session menu, with the menu's targets kept alive with it.
@MainActor
final class NewSessionNSMenu: NSMenu {
    fileprivate var controller: NewSessionMenuController?
}

@MainActor
final class NewSessionMenuController: NSObject {
    let store: AgentLaneStore
    let group: LaneGroup
    let pastSessionScope: PastSessionScope
    let reveal: () -> Void

    init(store: AgentLaneStore, group: LaneGroup, pastSessionScope: PastSessionScope, reveal: @escaping () -> Void) {
        self.store = store
        self.group = group
        self.pastSessionScope = pastSessionScope
        self.reveal = reveal
    }

    @objc func commandItem(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? NewSessionMenuEntryBox else { return }
        store.perform(.command(entry.entry), in: group, pastSessionScope: pastSessionScope, reveal: reveal)
    }

    @objc func workspaceItem(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? WorkspaceEntryBox else { return }
        store.perform(.workspace(box.entry, forceNew: false), in: group, reveal: reveal)
    }

    @objc func newSessionItem(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? WorkspaceEntryBox else { return }
        store.perform(.workspace(box.entry, forceNew: true), in: group, reveal: reveal)
    }

    @objc func paletteItem(_ sender: NSMenuItem) {
        store.perform(.showWorkspacePalette, in: group, reveal: reveal)
    }

    @objc func startItem(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? StartMenuItemBox else { return }
        store.perform(.start(box.item), in: group, reveal: reveal)
    }
}

final class StartMenuItemBox: NSObject {
    let item: StartMenuItem
    init(_ item: StartMenuItem) { self.item = item }
}

final class NewSessionMenuEntryBox: NSObject {
    let entry: NewSessionMenuEntry
    init(_ entry: NewSessionMenuEntry) { self.entry = entry }
}

final class WorkspaceEntryBox: NSObject {
    let entry: AgentLaneStore.Configuration.WorkspaceEntry
    init(_ entry: AgentLaneStore.Configuration.WorkspaceEntry) { self.entry = entry }
}

enum NewSessionMenuBuilder {
    /// The one function every New Session menu is built from: the + button, a section's +, and any other place that can
    /// show an `NSMenu`. The SwiftUI places (the Agent menu, the list's context menu) draw the same
    /// ``AgentLaneStore/newSessionMenuNodes(scope:)``.
    @MainActor
    static func makeMenu(store: AgentLaneStore, scope: NewSessionMenuScope, group: LaneGroup,
                         pastSessionScope: PastSessionScope = .wholeList,
                         reveal: @escaping () -> Void = {}) -> NewSessionNSMenu {
        let menu = NewSessionNSMenu(title: "New Session")
        menu.autoenablesItems = false
        let controller = NewSessionMenuController(store: store, group: group, pastSessionScope: pastSessionScope, reveal: reveal)
        menu.controller = controller
        store.refreshAgentAvailability()
        let nodes = store.newSessionMenuNodes(scope: scope)
        for node in nodes {
            switch node {
            case .separator:
                menu.addItem(.separator())
            case .header(let title):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            case .workspace(let row):
                addWorkspaceItems(row, to: menu, controller: controller)
            case .group(let title, let rows):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.image = image(for: nil)
                let submenu = NSMenu(title: title)
                submenu.autoenablesItems = false
                for row in rows { addWorkspaceItems(row, to: submenu, controller: controller) }
                item.submenu = submenu
                menu.addItem(item)
            case .openWorkspace(let enabled):
                let item = NSMenuItem(title: "Open Workspace…", action: #selector(NewSessionMenuController.paletteItem(_:)), keyEquivalent: "")
                item.target = controller
                item.isEnabled = enabled
                if let binding = store.shortcuts.binding(for: .openWorkspace), binding.key.count == 1 {
                    item.keyEquivalent = binding.key
                    var mask: NSEvent.ModifierFlags = []
                    if binding.command { mask.insert(.command) }
                    if binding.shift { mask.insert(.shift) }
                    if binding.option { mask.insert(.option) }
                    if binding.control { mask.insert(.control) }
                    item.keyEquivalentModifierMask = mask
                }
                item.toolTip = "Type to find any workspace and open it"
                menu.addItem(item)
            case .otherFolder(let local, let hosts):
                let item = NSMenuItem(title: "Other Folder", action: nil, keyEquivalent: "")
                let submenu = NSMenu(title: "Other Folder")
                submenu.autoenablesItems = false
                for entry in local { submenu.addItem(commandItem(entry, store: store, controller: controller)) }
                for section in hosts {
                    guard case .host(let name) = section.place else { continue }
                    let hostItem = NSMenuItem(title: name, action: nil, keyEquivalent: "")
                    let hostMenu = NSMenu(title: name)
                    hostMenu.autoenablesItems = false
                    startItems(section, controller: controller).forEach(hostMenu.addItem)
                    hostItem.submenu = hostMenu
                    submenu.addItem(hostItem)
                }
                item.submenu = submenu
                menu.addItem(item)
            case .command(let entry):
                menu.addItem(commandItem(entry, store: store, controller: controller))
            case .startOn(let section):
                startItems(section, controller: controller).forEach(menu.addItem)
            }
        }
        return menu
    }

    @MainActor
    private static func startItems(_ section: StartMenuSection, controller: NewSessionMenuController) -> [NSMenuItem] {
        section.items.map { start -> NSMenuItem in
            let item = NSMenuItem(title: start.title, action: #selector(NewSessionMenuController.startItem(_:)), keyEquivalent: "")
            item.target = controller
            item.representedObject = StartMenuItemBox(start)
            item.isEnabled = start.isEnabled
            item.state = start.isCurrent ? .on : .off
            item.toolTip = start.disabledReason ?? "Pick a folder, then start \(start.agent.title) there"
            return item
        }
    }

    /// A workspace's item with its ⌥ alternate. The running count is the item's own badge, so the title stays the
    /// name and type-to-select matches it.
    @MainActor
    private static func addWorkspaceItems(_ row: WorkspaceMenuRow, to menu: NSMenu, controller: NewSessionMenuController) {
        let item = NSMenuItem(title: row.displayName, action: #selector(NewSessionMenuController.workspaceItem(_:)), keyEquivalent: "")
        item.target = controller
        item.representedObject = WorkspaceEntryBox(row.entry)
        item.image = image(for: row.entry.icon)
        if let text = row.state.text { item.badge = NSMenuItemBadge(string: text) }
        item.toolTip = [row.displayName, row.state.text].compactMap { $0 }.joined(separator: ", ")
        menu.addItem(item)
        // Holding ⌥ swaps it for a new session in the same workspace.
        let alternate = NSMenuItem(title: row.newSessionTitle, action: #selector(NewSessionMenuController.newSessionItem(_:)), keyEquivalent: "")
        alternate.target = controller
        alternate.representedObject = WorkspaceEntryBox(row.entry)
        alternate.image = item.image
        alternate.isAlternate = true
        if !row.canStartNew {
            alternate.isEnabled = false
            alternate.toolTip = "A new session can't be started on \(row.entry.host ?? "that Mac") from here"
        }
        alternate.keyEquivalentModifierMask = .option
        menu.addItem(alternate)
    }

    @MainActor
    private static func commandItem(_ entry: NewSessionMenuEntry, store: AgentLaneStore,
                                    controller: NewSessionMenuController) -> NSMenuItem {
        let item = NSMenuItem(title: entry.title, action: #selector(NewSessionMenuController.commandItem(_:)), keyEquivalent: "")
        item.target = controller
        item.representedObject = NewSessionMenuEntryBox(entry)
        switch entry {
        case .agent(let agent, let backendID):
            let reason = store.newSessionUnavailableReason(forAgent: agent, backendID: backendID)
            item.isEnabled = reason == nil
            item.toolTip = reason ?? "Pick a folder, then start \(agent.title) there"
        case .terminal:
            item.toolTip = "Pick a folder, then start a terminal there"
        case .mainFolder:
            item.toolTip = "Start the default agent in the main folder, as a new session of its own"
        case .openPastSession:
            let target = store.pastSessionTarget(in: controller.pastSessionScope)
            item.isEnabled = target != nil
            item.toolTip = PastSessionMenu.help(for: target, scope: controller.pastSessionScope)
        case .openSessionByID:
            item.toolTip = "Open a running Claude background session as a lane, from its id"
        }
        return item
    }

    @MainActor
    static func image(for icon: LaneIcon?) -> NSImage? {
        let base: NSImage?
        switch icon {
        case .symbol(let name)?: base = LaneIconLibrary.symbolImage(name)
        case .bundled(let name)?: base = LaneIconLibrary.bundledImage(name)
        case nil: base = nil
        }
        guard let image = (base ?? LaneIconLibrary.symbolImage("folder"))?.copy() as? NSImage else { return nil }
        image.size = NSSize(width: 16, height: 16)
        return image
    }
}
