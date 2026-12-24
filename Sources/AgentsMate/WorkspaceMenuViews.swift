import AppKit
import SwiftUI

/// The New Session menu as SwiftUI menu content, for the places that cannot show an `NSMenu`: the Agent menu, the list's
/// empty-space menu and a section's context menu. It draws the same ``AgentLaneStore/newSessionMenuNodes(scope:)`` as
/// ``NewSessionMenuBuilder``. SwiftUI menus have no ⌥ alternates and no right-aligned column, so a workspace shows its
/// state after its name, and holding ⌥ while choosing it starts a new session.
struct NewSessionMenuItems: View {
    @ObservedObject var store: AgentLaneStore
    let group: LaneGroup
    var scope: NewSessionMenuScope = .all
    var pastSessionScope: PastSessionScope = .wholeList
    /// Show Open Workspace…'s shortcut: only the Agent menu binds it.
    var bindsShortcut = false
    var reveal: () -> Void = {}

    var body: some View {
        let nodes = store.newSessionMenuNodes(scope: scope)
        ForEach(Array(nodes.enumerated()), id: \.offset) { _, node in
            item(node)
        }
    }

    @ViewBuilder
    private func item(_ node: NewSessionMenuNode) -> some View {
        switch node {
        case .separator:
            Divider()
        case .header(let title):
            Text(title)
        case .workspace(let row):
            workspace(row)
        case .group(let title, let rows):
            Menu(title) {
                ForEach(rows, id: \.entry.id) { workspace($0) }
            }
        case .openWorkspace(let enabled):
            Button("Open Workspace…") { store.perform(.showWorkspacePalette, in: group, reveal: reveal) }
                .laneShortcut(bindsShortcut ? store.shortcuts.binding(for: .openWorkspace) : nil)
                .disabled(!enabled)
                .help("Type to find any workspace and open it")
        case .otherFolder(let local, let hosts):
            Menu("Other Folder") {
                ForEach(Array(local.enumerated()), id: \.offset) { _, entry in command(entry) }
                ForEach(hosts) { section in
                    if case .host(let name) = section.place { Menu(name) { startItems(section) } }
                }
            }
        case .command(let entry):
            command(entry)
        case .startOn(let section):
            startItems(section)
        }
    }

    @ViewBuilder
    private func workspace(_ row: WorkspaceMenuRow) -> some View {
        Button {
            let forceNew = NSEvent.modifierFlags.contains(.option)
            store.perform(.workspace(row.entry, forceNew: forceNew), in: group, reveal: reveal)
        } label: {
            Label { Text(row.state.text.map { "\(row.displayName)  (\($0))" } ?? row.displayName) }
                icon: { Image(nsImage: NewSessionMenuBuilder.image(for: row.entry.icon) ?? NSImage()) }
        }
        .help("Open \(row.displayName). Hold ⌥ for \(row.newSessionTitle).")
    }

    @ViewBuilder
    private func startItems(_ section: StartMenuSection) -> some View {
        ForEach(section.items) { start in
            Toggle(start.title, isOn: Binding(get: { start.isCurrent },
                                              set: { _ in store.perform(.start(start), in: group, reveal: reveal) }))
                .disabled(!start.isEnabled)
                .help(start.disabledReason ?? "Pick a folder, then start \(start.agent.title) there")
        }
    }

    @ViewBuilder
    private func command(_ entry: NewSessionMenuEntry) -> some View {
        switch entry {
        case .mainFolder(let title):
            Button(title) { store.perform(.command(entry), in: group, reveal: reveal) }
                .help("Start the default agent in the main folder, as a new session of its own")
        case .agent(let agent, let backendID):
            let reason = store.newSessionUnavailableReason(forAgent: agent, backendID: backendID)
            Button(entry.title) { store.perform(.command(entry), in: group, reveal: reveal) }
                .disabled(reason != nil)
                .help(reason ?? "Pick a folder, then start \(agent.title) there")
        case .terminal:
            Button(entry.title) { store.perform(.command(entry), in: group, reveal: reveal) }
                .help("Pick a folder, then start a terminal there")
        case .openPastSession:
            let target = store.pastSessionTarget(in: pastSessionScope)
            Button(entry.title) { store.perform(.command(entry), in: group, pastSessionScope: pastSessionScope, reveal: reveal) }
                .disabled(target == nil)
                .help(PastSessionMenu.help(for: target, scope: pastSessionScope))
        case .openSessionByID:
            Button(entry.title) { store.perform(.command(entry), in: group, reveal: reveal) }
                .help("Open a running Claude background session as a lane, from its id")
        }
    }
}

/// A + button that pops the New Session `NSMenu`, built when it is pressed so it shows what runs now.
struct NewSessionMenuButton: NSViewRepresentable {
    @ObservedObject var store: AgentLaneStore
    var scope: NewSessionMenuScope = .all
    var group: () -> LaneGroup
    var pastSessionScope: PastSessionScope = .wholeList
    var help: String
    var label: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: "plus", accessibilityDescription: label) ?? NSImage(),
                              target: context.coordinator, action: #selector(Coordinator.pop(_:)))
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.bezelStyle = .toolbar
        button.contentTintColor = .secondaryLabelColor
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        button.toolTip = help
        button.setAccessibilityLabel(label)
        button.setAccessibilityHelp(help)
        let coordinator = context.coordinator
        let (store, scope, pastSessionScope) = (store, scope, pastSessionScope)
        let group = group
        coordinator.makeMenu = {
            NewSessionMenuBuilder.makeMenu(store: store, scope: scope, group: group(), pastSessionScope: pastSessionScope)
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var makeMenu: (() -> NSMenu)?

        @objc func pop(_ sender: NSButton) {
            guard let menu = makeMenu?() else { return }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.isFlipped ? sender.bounds.height + 2 : -2), in: sender)
        }
    }
}

/// Open Workspace…: type to filter every workspace, move with the arrow keys, Return opens, Escape closes.
struct AgentWorkspacePalette: View {
    @ObservedObject var store: AgentLaneStore
    @State private var query = ""
    @State private var highlighted: String?
    @FocusState private var fieldFocused: Bool

    private var results: [AgentLaneStore.Configuration.WorkspaceEntry] { store.workspacePaletteResults(query) }

    private var names: [String: String] { store.workspaceDisplayNames(store.workspaceEntries()) }

    var body: some View {
        VStack(spacing: 0) {
            TextField("Open workspace", text: $query)
                .textFieldStyle(.plain)
                .font(.title3)
                .padding(12)
                .focused($fieldFocused)
                .onSubmit(openHighlighted)
                .onKeyPress(.downArrow) { move(1); return .handled }
                .onKeyPress(.upArrow) { move(-1); return .handled }
                .onKeyPress(.escape) { store.workspacePaletteVisible = false; return .handled }
                .accessibilityLabel("Search workspaces")
            Divider()
            List(selection: $highlighted) {
                ForEach(results) { entry in
                    HStack {
                        Image(nsImage: NewSessionMenuBuilder.image(for: entry.icon) ?? NSImage())
                        VStack(alignment: .leading) {
                            Text(names[entry.id] ?? entry.name)
                            if let section = entry.section { Text(section).font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        if let state = store.workspaceState(entry).text { Text(state).font(.caption).foregroundStyle(.secondary) }
                    }
                    .tag(entry.id)
                }
            }
            .listStyle(.plain)
            .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { ids in
                if let id = ids.first { open(id) }
            }
        }
        .frame(width: 480, height: 360)
        .onAppear {
            fieldFocused = true
            highlighted = results.first?.id
        }
        .onChange(of: query) { _, _ in highlighted = results.first?.id }
    }

    private func move(_ step: Int) {
        let ids = results.map(\.id)
        guard !ids.isEmpty else { return }
        let index = highlighted.flatMap { ids.firstIndex(of: $0) } ?? -1
        highlighted = ids[min(max(index + step, 0), ids.count - 1)]
    }

    private func openHighlighted() {
        if let id = highlighted ?? results.first?.id { open(id) }
    }

    private func open(_ id: String) {
        guard let entry = results.first(where: { $0.id == id }) else { return }
        store.workspacePaletteVisible = false
        store.openWorkspace(entry, forceNew: NSEvent.modifierFlags.contains(.option))
    }
}

extension View {
    func agentWorkspacePalette(_ store: AgentLaneStore) -> some View {
        sheet(isPresented: Binding(get: { store.workspacePaletteVisible }, set: { store.workspacePaletteVisible = $0 })) {
            AgentWorkspacePalette(store: store)
        }
    }
}
