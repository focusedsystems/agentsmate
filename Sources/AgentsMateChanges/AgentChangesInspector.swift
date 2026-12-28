import AgentsMate
import AgentsMateStatus
import AppKit
import DevMateGit
import DevMateGitHub
import DevMateUI
import SwiftUI

/// Agents mode's Changes column: the branch of the lane in front against its
/// base, beside the terminal. AgentsMate follows the lane and DevMate draws
/// the changes; this is where the two meet, so every app shows the same
/// column with one modifier.
///
/// A lane on another Mac in the hosts registry is read there over ssh, by the
/// registry's name for it, which is the alias the lane's own attach uses. It
/// is never read from this Mac's disk, even where the same path exists here.
public struct AgentChangesOptions {
    /// What choosing the pull request does. Return false to have the system
    /// open its address instead. Nil opens it in the browser.
    public var openPullRequest: (@MainActor (URL) -> Bool)?
    /// The pull request's checks, read when the column shows the pull request
    /// and again after the agent ends a turn. The default asks `gh`, and
    /// keeps the answer for two minutes.
    public var pullRequestChecks: @Sendable (URL, Date?) async -> ChangesPullRequest.Checks?
    /// Extra ssh `-o` options for reading a remote lane, such as a shared
    /// connection. The default keeps one connection per Mac for five minutes.
    public var sshConnectionOptions: [String]

    public init(openPullRequest: (@MainActor (URL) -> Bool)? = nil,
                pullRequestChecks: @escaping @Sendable (URL, Date?) async -> ChangesPullRequest.Checks? = AgentChangesOptions.gitHubChecks,
                sshConnectionOptions: [String] = RemoteCheckout.defaultConnectionOptions) {
        self.openPullRequest = openPullRequest
        self.pullRequestChecks = pullRequestChecks
        self.sshConnectionOptions = sshConnectionOptions
    }

    /// Checks read with `gh` for a github.com pull request, cached.
    public static let gitHubChecks: @Sendable (URL, Date?) async -> ChangesPullRequest.Checks? = { url, notBefore in
        guard let link = PullRequestAddress(url) else { return nil }
        return await PullRequestChecksCache.shared.checks(for: link, notBefore: notBefore)
    }
}

/// The column's width. It opens at about 40 percent of the window, and the
/// person drags it anywhere from ``minimum`` to what leaves the lane list and
/// a usable terminal (``terminalMinimum``) beside it.
public enum AgentChangesWidth {
    public static let minimum: CGFloat = 320
    /// The narrowest the terminal is left, by default and by a drag. The window minimum `agentWindowMinimumWidth`
    /// sets can leave more; how the rest is shared is the person's choice.
    public static let terminalMinimum: CGFloat = 480
    /// The per-window key apps need not touch: the slot keeps it.
    static let windowKey = "agentsmate.changes.columnWidth"
    /// The app's last dragged width, which a new window starts from. Widths
    /// saved under earlier keys by layout passes are not read.
    static let appKey = "agentsmate.changes.lastColumnWidth"

    /// What the column leaves the rest of the window: the lane list at its
    /// width, the divider and the terminal's minimum.
    public static func reserved(listWidth: CGFloat) -> CGFloat {
        listWidth + 1 + terminalMinimum
    }
}

public extension FocusedValues {
    /// Whether the Changes column of the window in front is shown. Nil when
    /// that window has no column to show, such as outside Agents mode.
    @Entry var agentChangesShown: Binding<Bool>?
}

public extension View {
    /// The Changes column as the window's trailing inspector, and its menu
    /// command's target. The app keeps whether it is shown, per window, and
    /// hands the same binding to the toolbar's toggle: ``AgentsMainToolbar``'s
    /// `changes`, or ``AgentChangesToggle`` in an app that builds its own
    /// toolbar. The column is a resizable trailing column: put it on the view
    /// that holds the lane list and terminal, the window's root in a dock app.
    ///
    /// ```swift
    /// @SceneStorage(AgentChangesToggle.shownKey) private var changesShown = false
    ///
    /// content
    ///     .agentChangesInspector(store: lanes, isPresented: $changesShown, isAvailable: inAgentsMode)
    /// ```
    ///
    /// - Parameters:
    ///   - store: the lane store; the column follows its lane in front.
    ///   - isPresented: whether the column is shown when it is available.
    ///   - isAvailable: false hides the column, for example outside Agents
    ///     mode, without forgetting whether it was shown.
    ///   - windowWidth: unused; the column measures the view it is put on.
    ///   - listWidth: the width of the lane list beside the terminal, which the
    ///     column never covers. Nil reads the dock's (``AgentLaneDock``).
    func agentChangesInspector(store: AgentLaneStore, isPresented: Binding<Bool>, isAvailable: Bool = true,
                               windowWidth: CGFloat? = nil, listWidth: CGFloat? = nil,
                               options: AgentChangesOptions = AgentChangesOptions()) -> some View {
        modifier(AgentChangesInspectorSlot(store: store, isAvailable: isAvailable, windowWidth: windowWidth,
                                           options: options, shown: isPresented, listWidth: listWidth))
    }
}

/// The View menu's Show Changes and Hide Changes (⌥⌘I), for the window in
/// front. Add it to the app's scene: `.commands { AgentChangesCommands() }`.
public struct AgentChangesCommands: Commands {
    public init() {}

    public var body: some Commands {
        CommandGroup(after: .sidebar) {
            AgentChangesMenuItem()
        }
    }
}

struct AgentChangesMenuItem: View {
    @FocusedValue(\.agentChangesShown) private var shown

    /// The shortcut, claimed only while the command can act, so it never
    /// takes ⌥⌘I from another command while there is no column to show.
    static func shortcut(enabled: Bool) -> KeyboardShortcut? {
        enabled ? KeyboardShortcut("i", modifiers: [.command, .option]) : nil
    }

    var body: some View {
        Button(shown?.wrappedValue == true ? "Hide Changes" : "Show Changes") { shown?.wrappedValue.toggle() }
            .keyboardShortcut(Self.shortcut(enabled: shown != nil))
            .disabled(shown == nil)
    }
}

struct AgentChangesInspectorSlot: ViewModifier {
    @ObservedObject var store: AgentLaneStore
    let isAvailable: Bool
    let windowWidth: CGFloat?
    let options: AgentChangesOptions
    let shown: Binding<Bool>
    let listWidth: CGFloat?

    @SceneStorage(AgentChangesWidth.windowKey) private var columnWidth: Double = 0

    /// The lane list's width: the app's, else the dock's as it was last left.
    private var list: CGFloat {
        if let listWidth { return listWidth }
        if store.dockListHidden { return 0 }
        let saved = UserDefaults.standard.double(forKey: store.keys.dockListWidth)
        return max(CGFloat(saved), store.sidebarMinimumWidth)
    }

    func body(content: Content) -> some View {
        content
            .trailingColumn(isPresented: isAvailable && shown.wrappedValue, minimum: AgentChangesWidth.minimum,
                            reserved: AgentChangesWidth.reserved(listWidth: list), label: "Changes",
                            windowWidth: $columnWidth, appKey: AgentChangesWidth.appKey) {
                AgentLaneInspectorHost(store: store, allowsRemote: true) { context in
                    AgentChangesColumn(store: store, context: context, options: options)
                }
            }
            .focusedSceneValue(\.agentChangesShown, isAvailable ? shown : nil)
    }
}

struct AgentChangesColumn: View {
    let store: AgentLaneStore
    let context: LaneInspectorContext
    let options: AgentChangesOptions
    @State private var checks: ChangesPullRequest.Checks?
    /// The session's working folder, for the lane and reading it was found for.
    @State private var found: (key: FolderReading, folder: SessionWorkFolder)?
    /// The repositories under the lane's folder when it is in none itself, for the folder they were read for.
    @State private var children: (of: ChangesCheckout, repositories: [ChildRepository])?
    /// What the person chose to see of them, over what the column would follow.
    @State private var choice: (laneID: String, view: ChildChoice)?

    enum ChildChoice: Equatable {
        case all
        case repository(String)
    }

    private struct Reading: Equatable {
        var url: URL?
        var turn: Date?
    }

    /// What the working folder is found from: read again when the session's
    /// trail grows here, or when it ends a turn on another Mac.
    struct FolderReading: Equatable {
        var laneID: String
        var folder: String?
        var trail: SessionWorkTrail?
        var conversation: LaneConversation?
        var turn: Date?
        var host: LaneInspectorHost
    }

    private var reading: FolderReading {
        FolderReading(laneID: context.laneID, folder: context.folder, trail: context.workTrail, conversation: context.conversation,
                      turn: context.host == .thisMac ? nil : context.turnEndedAt, host: context.host)
    }

    var body: some View {
        if let launch = Self.checkout(for: context, connectionOptions: options.sshConnectionOptions) {
            Group {
                if let found, found.key.laneID == context.laneID {
                    let repositories = children?.of == launch ? children?.repositories ?? [] : []
                    switch Self.shown(found.folder, choice: choice?.laneID == context.laneID ? choice?.view : nil,
                                      hasChildren: !repositories.isEmpty) {
                    case .children:
                        list(repositories, launch: launch)
                    case .repository(let root, let followed):
                        VStack(spacing: 0) {
                            backBar(root)
                            Divider()
                            inspector(Self.checkout(launch, at: root), following: nil, showsPullRequest: followed)
                        }
                    case .folder(let folder): switch folder {
                    case .launch:
                        inspector(launch, following: nil)
                    case .tree(let root):
                        inspector(Self.checkout(launch, at: root), following: root)
                    case .removed(let removed):
                        removedView(removed, launch: launch)
                    }
                    }
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .task(id: reading) {
                let key = reading
                let folder = await Self.workFolder(for: context, launch: launch)
                guard !Task.isCancelled else { return }
                // The list reads itself again while it is shown; here it is only found once per folder.
                if children?.of != launch {
                    if folder != .launch { found = (key, folder) }
                    let repositories = await Self.children(of: launch, folder: context.folder)
                    guard !Task.isCancelled else { return }
                    if let repositories { children = (launch, repositories) }
                }
                found = (key, folder)
            }
            .task(id: Reading(url: context.pullRequest?.url, turn: context.turnEndedAt)) {
                guard let url = context.pullRequest?.url else { checks = nil; return }
                checks = await options.pullRequestChecks(url, context.turnEndedAt)
            }
        } else {
            ContentUnavailableView("No Folder", systemImage: "folder", description: Text("This lane has no folder yet."))
        }
    }

    /// What the column draws.
    enum Shown: Equatable {
        case folder(SessionWorkFolder)
        /// Every repository under the lane's folder.
        case children
        /// One of them; `followed` when it is the one the session is working in.
        case repository(String, followed: Bool)
    }

    /// The person's choice wins; else the repository the session is working in, else all of them. With none under the
    /// lane's folder it is the folder as before.
    static func shown(_ folder: SessionWorkFolder, choice: ChildChoice?, hasChildren: Bool) -> Shown {
        guard hasChildren else { return .folder(folder) }
        var active: String?
        if case .tree(let root) = folder { active = root }
        switch choice {
        case .all: return .children
        case .repository(let path): return .repository(path, followed: path == active)
        case nil: break
        }
        if case .removed = folder { return .folder(folder) }
        return active.map { .repository($0, followed: true) } ?? .children
    }

    /// The repositories under the lane's folder: none when it is in one itself, nil when its Mac did not answer.
    static func children(of launch: ChangesCheckout, folder: String?) async -> [ChildRepository]? {
        guard let folder else { return [] }
        let probe = probe(for: launch)
        guard let place = await probe.places([folder])[folder] else { return nil }
        guard place.exists, place.top == nil else { return [] }
        return await probe.repositories(under: folder)
    }

    private func list(_ repositories: [ChildRepository], launch: ChangesCheckout) -> some View {
        let folder = context.folder ?? ""
        return ChildRepositoriesView(
            folder: folder, place: Self.place(of: launch), repositories: repositories,
            reload: { await Self.probe(for: launch).repositories(under: folder) },
            refreshToken: context.turnEndedAt,
            open: { choice = (context.laneID, .repository($0.path)) })
            .id(context.laneID)
    }

    private func backBar(_ root: String) -> some View {
        HStack {
            Button { choice = (context.laneID, .all) } label: {
                Label("All Repositories", systemImage: "chevron.left")
            }
            .buttonStyle(.accessoryBar)
            .help("Show every repository in \(context.folder ?? "this folder")")
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func inspector(_ checkout: ChangesCheckout, following root: String?, showsPullRequest: Bool = true) -> some View {
        VStack(spacing: 0) {
            if let root {
                Self.followingNote(root: root, launch: context.folder)
                Divider()
            }
            ChangesInspectorView(
                checkout: checkout,
                refreshToken: Int((context.turnEndedAt?.timeIntervalSince1970 ?? 0) * 1000),
                pullRequest: showsPullRequest ? context.pullRequest.map { Self.pullRequest($0, checks: checks) } : nil,
                openPullRequest: { pr in
                    guard let url = pr.url else { return }
                    if options.openPullRequest?(url) != true { NSWorkspace.shared.open(url) }
                })
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .id(context.laneID)
    }

    /// One line over the header naming the active worktree: the one the
    /// session is working in now, not the folder the lane started in.
    static func followingNote(root: String, launch: String?) -> some View {
        Label("Active worktree: \((root as NSString).lastPathComponent)", systemImage: "square.stack.3d.up")
            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 5)
            .help("Showing \(root), the worktree the session is working in now." + (launch.map { " The lane started in \($0)." } ?? ""))
    }

    @ViewBuilder
    private func removedView(_ removed: RemovedWorktree, launch: ChangesCheckout) -> some View {
        VStack(spacing: 0) {
            Self.removedNote(removed)
            Divider()
            if let repo = removed.repo, let commit = removed.commit {
                ChangesInspectorView(model: ChangesInspectorModel(source: RemovedWorktreeCommitSource(
                    removed: removed, repo: repo, commit: commit, probe: Self.probe(for: launch), place: Self.place(of: launch))))
                    .id("\(context.laneID)|\(removed.path)|\(commit)")
            } else {
                ContentUnavailableView("Worktree Removed", systemImage: "folder.badge.minus",
                                       description: Text("Its last commit is not known, so there is nothing more to show."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    static func removedNote(_ removed: RemovedWorktree) -> some View {
        let text = removed.commit == nil
            ? "The worktree \(removed.name) was removed."
            : "The worktree \(removed.name) was removed. Showing its last commit."
        return Label(text, systemImage: "folder.badge.minus")
            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 5)
            .help("\(removed.path) is no longer on disk.")
    }

    /// The working folder, found here for a lane on this Mac and on the lane's
    /// own Mac for one on another.
    static func workFolder(for context: LaneInspectorContext, launch: ChangesCheckout) async -> SessionWorkFolder {
        let probe = probe(for: launch)
        var trail = context.workTrail
        if let remote = probe as? RemoteWorkTreeProbe, let conversation = context.conversation {
            trail = await remote.trail(conversation)
        }
        guard let trail, !trail.isEmpty else { return .launch }
        return await SessionWorkFolder.resolve(trail, launch: context.folder, probe: probe)
    }

    static func probe(for checkout: ChangesCheckout) -> WorkTreeProbe {
        switch checkout {
        case .thisMac: LocalWorkTreeProbe()
        case .remote(let remote): RemoteWorkTreeProbe(checkout: remote)
        }
    }

    static func place(of checkout: ChangesCheckout) -> ChangesPlace {
        switch checkout {
        case .thisMac: .thisMac
        case .remote(let remote): .remote(remote.displayName)
        }
    }

    /// The same Mac as `launch`, at `folder`.
    static func checkout(_ launch: ChangesCheckout, at folder: String) -> ChangesCheckout {
        switch launch {
        case .thisMac: return .thisMac(folder: folder)
        case .remote(var remote):
            remote.folder = folder
            return .remote(remote)
        }
    }

    /// Where to read the lane: its folder here, or on its Mac over ssh. Nil
    /// with no folder, and for any place that is not confirmed.
    static func checkout(for context: LaneInspectorContext, connectionOptions: [String]) -> ChangesCheckout? {
        guard let folder = context.folder, !folder.isEmpty else { return nil }
        switch context.host {
        case .thisMac:
            return .thisMac(folder: folder)
        case .remote(let name):
            guard RemoteCheckout.isValidAlias(name), RemoteCheckout.isValidFolder(folder) else { return nil }
            return .remote(RemoteCheckout(alias: name, folder: folder, displayName: name, connectionOptions: connectionOptions))
        case .unknown:
            return nil
        }
    }

    static func pullRequest(_ pr: LaneRowMetadata.PullRequest, checks: ChangesPullRequest.Checks?) -> ChangesPullRequest {
        let state: ChangesPullRequest.State
        switch pr.state {
        case .open: state = .open
        case .draft: state = .draft
        case .merged: state = .merged
        case .closed: state = .closed
        }
        return ChangesPullRequest(number: pr.number, state: state, checks: checks, url: pr.url)
    }
}

/// The owner, repository and number a github.com pull request address names.
/// Every part is checked, since the values become `gh` arguments.
struct PullRequestAddress: Equatable, Sendable {
    var owner: String
    var repo: String
    var number: Int

    init?(_ url: URL) {
        guard url.scheme == "https", url.host(percentEncoded: true)?.lowercased() == "github.com",
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        let parts = url.path(percentEncoded: false).split(separator: "/").map(String.init)
        guard parts.count >= 4, parts[2] == "pull", let number = Int(parts[3]), number > 0,
              Self.isName(parts[0], extra: "-", max: 39), Self.isName(parts[1], extra: "._-", max: 100),
              parts[1] != ".", parts[1] != ".." else { return nil }
        owner = parts[0]
        repo = parts[1]
        self.number = number
    }

    private static func isName(_ text: String, extra: String, max: Int) -> Bool {
        !text.isEmpty && text.count <= max && text.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || extra.unicodeScalars.contains($0))
        }
    }

    var key: String { "\(owner)/\(repo)#\(number)".lowercased() }
}

/// A pull request's check state, read with `gh` and kept for a while, so the
/// header never costs a call per refresh. It is read again when the cache is
/// old, or when the agent has ended a turn since it was read.
@MainActor
final class PullRequestChecksCache {
    static let shared = PullRequestChecksCache()
    nonisolated static let lifetime: TimeInterval = 120

    private struct Entry {
        var date: Date
        var checks: ChangesPullRequest.Checks?
    }

    private var entries: [String: Entry] = [:]
    private var running: [String: Task<ChangesPullRequest.Checks?, Never>] = [:]

    func checks(for link: PullRequestAddress, notBefore: Date? = nil, now: Date = Date()) async -> ChangesPullRequest.Checks? {
        if let entry = entries[link.key], Self.isFresh(entry.date, now: now, notBefore: notBefore) { return entry.checks }
        if let task = running[link.key] { return await task.value }
        let task = Task.detached(priority: .utility) { Self.read(link) }
        running[link.key] = task
        let result = await task.value
        running[link.key] = nil
        entries[link.key] = Entry(date: Date(), checks: result)
        return result
    }

    nonisolated static func isFresh(_ read: Date, now: Date, notBefore: Date?) -> Bool {
        if now.timeIntervalSince(read) > lifetime { return false }
        if let notBefore, read < notBefore { return false }
        return true
    }

    nonisolated private static func read(_ link: PullRequestAddress) -> ChangesPullRequest.Checks? {
        guard let pull = try? GitHubCLI(owner: link.owner).pullRequest(repo: link.repo, number: link.number) else { return nil }
        switch CheckSummary.from(rollup: pull.statusCheckRollup ?? []).overall {
        case .none: return nil
        case .passing: return .passing
        case .failing: return .failing
        case .pending: return .pending
        }
    }
}
