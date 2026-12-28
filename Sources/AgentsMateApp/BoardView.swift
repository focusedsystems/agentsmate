import SwiftUI
import AgentsMateStatus

/// Every agent on every Mac, a column each for Needs You, Working, Idle &
/// Done and Not Running. Clicking a card opens its lane in the
/// app it belongs to.
struct BoardView: View {
    @ObservedObject var model: BoardModel
    @ObservedObject var ask: AskModel
    @Binding var selection: AgentBoard.Card.ID?
    /// Only cards on this Mac; empty for every Mac.
    @AppStorage("hostFilter") private var hostFilter = ""
    /// Only cards running this agent (`claude`, `codex`); empty for any.
    @AppStorage("agentFilter") private var agentFilter = ""
    @State private var query = ""
    @State private var confirmingStop: AgentBoard.Card?

    private var filtered: [AgentBoard.Card] {
        AgentBoard.filter(model.cards, query: query, host: hostFilter, agent: agentFilter) { AppInfo.name($0) }
    }

    var body: some View {
        let cards = filtered
        VStack(spacing: 0) {
            AskBar(ask: ask, model: model)
            Divider()
            if !model.notices.isEmpty || !model.unsent.isEmpty {
                NoticePanel(model: model)
                Divider()
            }
            header(cards)
            Divider()
            HStack(alignment: .top, spacing: 12) {
                ForEach(AgentBoard.columns(cards), id: \.column) { column in
                    ColumnView(column: column.column, cards: column.cards, selection: $selection,
                               isLocal: model.isLocal, open: model.open) { card in
                        CardMenu(card: card, model: model, confirmingStop: $confirmingStop)
                    }
                }
            }
            .padding(12)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .searchable(text: $query, placement: .toolbar, prompt: "Filter")
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            model.refresh(remote: true)
        }
        .confirmationDialog(confirmingStop.map { "Stop “\($0.title)”?" } ?? "",
                            isPresented: Binding(get: { confirmingStop != nil }, set: { if !$0 { confirmingStop = nil } }),
                            presenting: confirmingStop) { card in
            Button("Stop Agent", role: .destructive) { model.stop(card) }
            Button("Cancel", role: .cancel) {}
        } message: { card in
            Text("Ends the session on \(card.host). Its conversation is kept and can be resumed.")
        }
        .sheet(isPresented: $model.composingNotice) { MessageAllSheet(model: model) }
        .alert("Stop failed", isPresented: Binding(get: { model.stopMessage != nil }, set: { if !$0 { model.stopMessage = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.stopMessage ?? "")
        }
        .focusedSceneValue(\.stopRequest, StopRequest { confirmingStop = $0 })
    }

    private func header(_ cards: [AgentBoard.Card]) -> some View {
        HStack(spacing: 18) {
            total(cards.filter { $0.column == .needsYou }.count, "need you", "hand.raised.fill", .orange)
            total(cards.filter { $0.column == .working }.count, "working", "bolt.fill", .blue)
            total(cards.filter { $0.column == .idleOrDone }.count, "idle or done", "moon.fill", .secondary)
            Spacer()
            Button("Message All…", systemImage: "megaphone") { model.composingNotice = true }
                .help("Send one message to every running Claude and Codex session (⇧⌘M)")
            Divider().frame(height: 18)
            ForEach(["claude", "codex"], id: \.self) { agent in
                FilterChip(title: agent.capitalized, count: model.cards.filter { $0.agent == agent }.count,
                           isOn: agentFilter == agent) {
                    agentFilter = agentFilter == agent ? "" : agent
                }
            }
            Divider().frame(height: 18)
            ForEach([model.localHost] + model.remoteHosts, id: \.self) { host in
                FilterChip(title: host, count: model.cards.filter { $0.host.caseInsensitiveCompare(host) == .orderedSame }.count,
                           isOn: hostFilter.caseInsensitiveCompare(host) == .orderedSame) {
                    hostFilter = hostFilter.caseInsensitiveCompare(host) == .orderedSame ? "" : host
                } leading: {
                    HostBadge(state: model.hostStates[host] ?? .asking)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func total(_ count: Int, _ label: String, _ symbol: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).foregroundStyle(color)
            Text("\(count)").fontWeight(.semibold).monospacedDigit()
            Text(label).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Whether a Mac answered: green, asking: yellow, silent: red.
private struct HostBadge: View {
    let state: BoardModel.HostState

    var body: some View {
        Circle().fill(color).frame(width: 7, height: 7)
            .help(help)
            .accessibilityLabel(help)
    }

    private var color: Color {
        switch state {
        case .asking: .yellow
        case .answered: .green
        case .unreachable: .red
        }
    }

    private var help: String {
        switch state {
        case .asking: "Asking"
        case .answered(let at): "Answered \(at.formatted(date: .omitted, time: .standard))"
        case .unreachable: "Did not answer; showing what it last said"
        }
    }
}

/// A toggle in the header that narrows the board to one Mac or one agent.
private struct FilterChip<Leading: View>: View {
    let title: String
    let count: Int
    let isOn: Bool
    let action: () -> Void
    @ViewBuilder var leading: () -> Leading

    init(title: String, count: Int, isOn: Bool, action: @escaping () -> Void,
         @ViewBuilder leading: @escaping () -> Leading = { EmptyView() }) {
        self.title = title
        self.count = count
        self.isOn = isOn
        self.action = action
        self.leading = leading
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                leading()
                Text(title)
                Text("\(count)").monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(isOn ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.12)))
            .overlay(Capsule().strokeBorder(isOn ? Color.accentColor : Color.clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(isOn ? "Showing only \(title); click to show all" : "Show only \(title)")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

struct ColumnView<Menu: View>: View {
    let column: AgentBoard.Column
    let cards: [AgentBoard.Card]
    @Binding var selection: AgentBoard.Card.ID?
    let isLocal: (String) -> Bool
    let open: (AgentBoard.Card) -> Void
    /// Whether the cards scroll; an image render cannot draw a scroll view.
    var scrolls = true
    @ViewBuilder let menu: (AgentBoard.Card) -> Menu

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(column.title).font(.headline)
                Text("\(cards.count)").font(.headline).foregroundStyle(.secondary).monospacedDigit()
            }
            .padding(.horizontal, 4)
            if scrolls {
                ScrollView { LazyVStack(spacing: 8) { list } }
                    .scrollIndicators(.never)
            } else {
                VStack(spacing: 8) { list }
                Spacer(minLength: 0)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.secondary.opacity(0.2)))
    }

    @ViewBuilder private var list: some View {
        if cards.isEmpty {
            Text("None").foregroundStyle(.secondary).padding(.top, 20)
        }
        ForEach(cards) { card in
            CardView(card: card, selected: selection == card.id, isLocal: isLocal(card.host))
                .onTapGesture {
                    selection = card.id
                    open(card)
                }
                .contextMenu { menu(card) }
        }
    }
}

struct CardMenu: View {
    let card: AgentBoard.Card
    @ObservedObject var model: BoardModel
    @Binding var confirmingStop: AgentBoard.Card?

    var body: some View {
        if card.app != nil {
            Button("Open in \(AppInfo.name(card.app))") { model.open(card) }
        }
        Button("Open in Terminal") { model.openInTerminal(card) }
            .disabled(model.terminalOpening(card).line == nil)
        Button("Close (Keep Running)") { model.close(card) }
            .disabled(!model.canClose(card))
        Divider()
        Button("Stop Agent…", role: .destructive) { confirmingStop = card }
            .disabled(model.stopTarget(card) == nil)
        Divider()
        if let id = card.sessionID ?? card.conversationID {
            Button("Copy Session ID") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(id, forType: .string)
            }
        }
        Button("Show Folder in Finder") { model.revealFolder(card) }
            .disabled(card.folder == nil || !model.isLocal(card.host))
    }
}

struct CardView: View {
    let card: AgentBoard.Card
    let selected: Bool
    let isLocal: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle().fill(stateColor).frame(width: 8, height: 8)
                    .accessibilityLabel(card.column.title)
                Text(card.title).font(.headline).lineLimit(1)
                Spacer(minLength: 4)
                if let at = card.activity {
                    Text(min(at, Date()), format: .relative(presentation: .named, unitsStyle: .abbreviated))
                        .font(.caption).foregroundStyle(.secondary)
                        .help("Last active " + at.formatted(date: .complete, time: .standard))
                        .accessibilityLabel("Last active " + at.formatted(.relative(presentation: .named, unitsStyle: .wide)))
                } else {
                    Text("no activity seen").font(.caption).foregroundStyle(.tertiary)
                }
            }
            if let title = card.sessionTitle, !title.isEmpty {
                Text(title).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            if let summary = card.summary, !summary.isEmpty {
                Text(summary).font(.callout).lineLimit(3)
            } else if let reply = card.lastReply, !reply.isEmpty {
                Text(reply).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                    .help("The agent's last reply; no summary was written for this session")
            }
            HStack(spacing: 5) {
                if let icon = AppInfo.icon(card.app) {
                    Image(nsImage: icon).resizable().frame(width: 16, height: 16).accessibilityHidden(true)
                }
                Text(AppInfo.name(card.app)).font(.caption)
                if let section = card.section, !section.isEmpty {
                    Text("· \(section)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Label(card.host, systemImage: isLocal ? "desktopcomputer" : "server.rack")
                    .font(.caption).foregroundStyle(.secondary).labelStyle(.titleAndIcon)
            }
            HStack(spacing: 5) {
                Text(stateText).font(.caption).foregroundStyle(.secondary)
                if let agent = card.agent { Text("· \(agent)").font(.caption).foregroundStyle(.secondary) }
                if let folder = card.folder {
                    Text("· \((folder as NSString).lastPathComponent)").font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .textBackgroundColor).opacity(0.6)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(borderColor, lineWidth: borderWidth))
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .help(helpText)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(helpText)
    }

    private var borderColor: Color { selected ? Color.accentColor : Color.secondary.opacity(0.25) }
    private var borderWidth: CGFloat { selected ? 2 : 1 }
    private var helpText: String {
        guard card.app != nil else { return "No app lists this session: opens it in Terminal" }
        return "Open in " + AppInfo.name(card.app)
    }

    private var stateColor: Color {
        switch card.column {
        case .needsYou: .orange
        case .working: .blue
        case .idleOrDone: .gray
        case .notRunning: .gray.opacity(0.4)
        }
    }

    private var stateText: String {
        switch card.state {
        case .needsYou: "Needs you"
        case .working: "Working"
        case .active: card.attached ? "Attached" : "Idle"
        case .idle: "Idle"
        case .notAttached: "Not attached"
        case .stopped: "Stopped"
        case .unknown: "Status unknown"
        }
    }
}

struct StopRequest {
    let ask: (AgentBoard.Card) -> Void
}

private struct StopRequestKey: FocusedValueKey { typealias Value = StopRequest }

extension FocusedValues {
    var stopRequest: StopRequest? {
        get { self[StopRequestKey.self] }
        set { self[StopRequestKey.self] = newValue }
    }
}
