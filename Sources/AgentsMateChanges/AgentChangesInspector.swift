import AgentsMate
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

/// The column's width: about 40 percent of the window until the person drags
/// it, never more than leaves the terminal a usable width.
public enum AgentChangesWidth {
    public static let minimum: CGFloat = 280
    public static let maximum: CGFloat = 900
    /// The narrowest the terminal is left when the column opens at its ideal width.
    static let terminalRoom: CGFloat = 420

    public static func ideal(stored: Double?, windowWidth: CGFloat) -> CGFloat {
        let room = max(minimum, windowWidth - terminalRoom)
        if let stored, stored >= Double(minimum) { return min(CGFloat(stored), maximum, room) }
        return min(760, room, max(360, (windowWidth * 0.4).rounded()))
    }
}

public extension FocusedValues {
    /// Whether the Changes column of the window in front is shown. Nil when
    /// that window has no column to show, such as outside Agents mode.
    @Entry var agentChangesShown: Binding<Bool>?
}

public extension View {
    /// The Changes column as the window's trailing inspector, its toolbar
    /// toggle ("Changes", ⌥⌘I) and its menu command's target. Whether it is
    /// shown and how wide it is are kept per window; a new window starts as
    /// the last one was left.
    ///
    /// - Parameters:
    ///   - store: the lane store; the column follows its lane in front.
    ///   - isAvailable: false hides the column and its toggle, for example
    ///     outside Agents mode, without forgetting whether it was shown.
    ///   - windowWidth: the window's width, for the column's first width.
    ///     Nil uses the width this view is given.
    func agentChangesInspector(store: AgentLaneStore, isAvailable: Bool = true, windowWidth: CGFloat? = nil,
                               options: AgentChangesOptions = AgentChangesOptions()) -> some View {
        modifier(AgentChangesInspectorSlot(store: store, isAvailable: isAvailable, windowWidth: windowWidth,
                                           options: options, external: nil))
    }

    /// The same, for an app that keeps whether the column is shown itself.
    func agentChangesInspector(store: AgentLaneStore, isPresented: Binding<Bool>, isAvailable: Bool = true,
                               windowWidth: CGFloat? = nil, options: AgentChangesOptions = AgentChangesOptions()) -> some View {
        modifier(AgentChangesInspectorSlot(store: store, isAvailable: isAvailable, windowWidth: windowWidth,
                                           options: options, external: isPresented))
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

    var body: some View {
        Button(shown?.wrappedValue == true ? "Hide Changes" : "Show Changes") { shown?.wrappedValue.toggle() }
            .keyboardShortcut("i", modifiers: [.command, .option])
            .disabled(shown == nil)
    }
}

/// The toolbar toggle on its own, for an app that lays out its toolbar itself.
public struct AgentChangesToggle: View {
    @Binding var isOn: Bool

    public init(isOn: Binding<Bool>) { _isOn = isOn }

    public var body: some View {
        Toggle(isOn: $isOn) {
            Label("Changes", systemImage: "plus.forwardslash.minus")
        }
        // The same shortcut as the menu command; whichever is reached first handles it, once.
        .keyboardShortcut("i", modifiers: [.command, .option])
        .help(isOn ? "Hide the lane\u{2019}s branch changes (\u{2325}\u{2318}I)" : "Show the lane\u{2019}s branch changes (\u{2325}\u{2318}I)")
    }
}

struct AgentChangesInspectorSlot: ViewModifier {
    @ObservedObject var store: AgentLaneStore
    let isAvailable: Bool
    let windowWidth: CGFloat?
    let options: AgentChangesOptions
    let external: Binding<Bool>?

    @SceneStorage("agentsmate.changes.shown") private var storedShown: Bool?
    @SceneStorage("agentsmate.changes.width") private var storedWidth: Double?
    @State private var measuredWidth: CGFloat = 1000

    /// The last choice anywhere, which a new window starts from.
    static let lastShownKey = "agentsmate.changes.lastShown"

    private var shown: Binding<Bool> {
        if let external { return external }
        return Binding(get: { storedShown ?? UserDefaults.standard.bool(forKey: Self.lastShownKey) },
                       set: { value in
                           storedShown = value
                           UserDefaults.standard.set(value, forKey: Self.lastShownKey)
                       })
    }

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { measuredWidth = $0 }
            .inspector(isPresented: Binding(get: { isAvailable && shown.wrappedValue }, set: { shown.wrappedValue = $0 })) {
                AgentLaneInspectorHost(store: store, allowsRemote: true) { context in
                    AgentChangesColumn(store: store, context: context, options: options)
                }
                .inspectorColumnWidth(min: AgentChangesWidth.minimum,
                                      ideal: AgentChangesWidth.ideal(stored: storedWidth, windowWidth: windowWidth ?? measuredWidth),
                                      max: AgentChangesWidth.maximum)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width in
                    if width >= AgentChangesWidth.minimum, abs(width - CGFloat(storedWidth ?? 0)) > 1 { storedWidth = Double(width) }
                }
            }
            .toolbar {
                if isAvailable {
                    ToolbarItem(placement: .primaryAction) {
                        AgentChangesToggle(isOn: shown)
                    }
                }
            }
            .focusedSceneValue(\.agentChangesShown, isAvailable ? shown : nil)
    }
}

/// One lane's changes, here or on its Mac, with its pull request's checks.
struct AgentChangesColumn: View {
    let store: AgentLaneStore
    let context: LaneInspectorContext
    let options: AgentChangesOptions
    @State private var checks: ChangesPullRequest.Checks?

    private struct Reading: Equatable {
        var url: URL?
        var turn: Date?
    }

    var body: some View {
        if let checkout = Self.checkout(for: context, connectionOptions: options.sshConnectionOptions) {
            ChangesInspectorView(
                checkout: checkout,
                refreshToken: Int((context.turnEndedAt?.timeIntervalSince1970 ?? 0) * 1000),
                pullRequest: context.pullRequest.map { Self.pullRequest($0, checks: checks) },
                openPullRequest: { pr in
                    guard let url = pr.url else { return }
                    if options.openPullRequest?(url) != true { NSWorkspace.shared.open(url) }
                })
            .id(context.laneID)
            .task(id: Reading(url: context.pullRequest?.url, turn: context.turnEndedAt)) {
                guard let url = context.pullRequest?.url else { checks = nil; return }
                checks = await options.pullRequestChecks(url, context.turnEndedAt)
            }
        } else {
            ContentUnavailableView("No Folder", systemImage: "folder", description: Text("This lane has no folder yet."))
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
