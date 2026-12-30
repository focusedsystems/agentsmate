import AppKit
import Network
import os
import UserNotifications
import Combine
import AgentsMateStatus

/// Every lane, the terminal behind each, and which one is showing. Owned by
/// the app rather than a window, so terminals outlive the view that shows them.
@MainActor
public final class AgentLaneStore: ObservableObject {
    /// What the app injects: how terminals look and what they are told.
    public struct Configuration {
        /// `TERM_PROGRAM` for every lane.
        public var termProgram: String
        /// Added to every lane's environment.
        public var environment: [String: String]
        /// The terminals' text size before the person's ⌘+ / ⌘- changes.
        /// Apps with a text size setting pass it; the default follows the
        /// system's.
        public var baseFontSize: CGFloat
        public var scrollback: Int
        /// How far a lane's terminal scrolls for a given trackpad travel or
        /// wheel turn. 1 moves a line per row height of trackpad travel and
        /// a step per wheel notch; above 1 is faster, below slower.
        public var scrollSensitivity: CGFloat
        /// The shortcuts a focused terminal answers itself.
        public var shortcuts: TerminalShortcut.Set
        /// Prefix for the saved filters, selection and text size.
        public var defaultsPrefix: String
        /// Mark lanes whose session runs with no terminal attached anywhere.
        /// Off for an app whose lanes are kept running on purpose.
        public var highlightsOrphans: Bool
        /// Whether a placeholder row's one-time title is made by a small model (`claude -p --model claude-haiku-5-5`,
        /// one call of a few hundred tokens per session, 20 seconds at most) rather than cut from the first request. A
        /// failed call falls back to the cut title. On by default.
        public var titlesPlaceholdersWithModel: Bool
        /// The command that prints the title for the prompt given as its last argument, in place of `claude`; for tests.
        public var placeholderTitleCommand: [String]?
        /// No longer used. Closing a lane never stops its session: a lane
        /// attaches a session that outlives the app, so closing its row only
        /// ends the terminal here, the session is listed as a found session
        /// (``findsDetachedSessions``), and Stop Agent is what ends it.
        public var closeStopsLane: Bool
        /// Where each lane's `$AGENTSMATE_SESSION` file lives, for agents to
        /// label their row. Nil turns the files off.
        public var sessionFileDirectory: URL?
        /// ⌃Tab and ⇧⌘[ ] skip lanes that have not been started yet.
        public var cycleSkipsUnstarted: Bool
        /// The workspaces file. Nil turns workspaces and restore off.
        public var workspaceFile: URL?
        /// Show each lane's git branch, pull request and listening ports.
        public var showsRowMetadata: Bool
        /// Post a macOS notification when a lane wants the person while
        /// they are looking elsewhere, and badge the Dock with the count.
        public var notifies: Bool
        /// The Claude model that writes one-line lane summaries, such as
        /// "haiku". Nil turns summaries off. Each lane is summarised by its
        /// own agent: Claude lanes by this model, Codex lanes by
        /// ``codexSummaryModel``, each a short call on the person's own
        /// account. The person can still turn them off in Settings.
        public var summaryModel: String?
        /// The Codex model for Codex lanes' summaries; nil is Codex's default,
        /// at low reasoning effort.
        public var codexSummaryModel: String?
        /// Summarizers that replace the built-in one for their agent, or add
        /// one for another agent. They run only while ``summaryModel`` is set.
        public var summarizers: [any LaneSummarizing]
        /// Where summaries are kept between launches; nil keeps them in
        /// memory only.
        public var summaryCacheFile: URL?
        /// How each sidebar row is laid out.
        public var rowStyle: LaneRowStyle
        /// The app's main folder. When set, the New Session menus offer to
        /// start the default agent there at once, with no folder panel, as a
        /// session of its own. Nil, the default, leaves the item out.
        public var mainFolder: URL?
        /// The name the main folder goes by in that menu item; the folder's
        /// own name when nil.
        public var mainFolderName: String?
        /// The workspaces the New Session menus list: the folders a person
        /// starts sessions in, each under its section's heading, with how
        /// many sessions run there. Nil, the default, derives them from the
        /// folders the store already knows (the sections' lanes), so an app
        /// gets the menu without code. An app that keeps its own list of
        /// folders gives it here; the menu follows it, in the sidebar's
        /// section order.
        public var workspaces: (@MainActor () -> [WorkspaceEntry])? = nil
        /// Whether the New Session menus offer Claude, Codex and Terminal (zsh) in this app even when it
        /// registered no backend for one: choosing it registers a standard backend (Claude as a background
        /// session, Codex and the terminal run directly). An agent whose program is not installed shows
        /// disabled, never hidden. On by default; off, an item shows only where the app registered a backend.
        public var offersAllAgentsEverywhere = true
        /// A command that starts Codex in a persistent tmux session, for the Codex backend the menu registers
        /// when the app has none. It follows the lane wrapper contract: it takes the lane's folder as its
        /// argument and `-n <variant>` for a second session in that folder. Nil, the default, runs Codex
        /// directly. The package names no wrapper of its own.
        public var codexTmuxCommand: String?
        /// What that wrapper puts before the tmux session names it keeps for a folder.
        public var codexTmuxSessionPrefix = "codex-"

        /// `~/Library/Caches/<bundle id>/agent-summaries.json`, or the process
        /// name in place of the bundle id when there is none.
        public static var defaultSummaryCacheFile: URL { LaneSummaryCache.defaultURL() }
        /// Where to read the agents' usage limits; the lane sidebar always
        /// shows the meters at its foot. The default is Claude's status-line
        /// cache and Codex's session files on this Mac
        /// (``AgentUsageSources/standard(claudeHost:)``).
        public var usageSources: [any AgentUsageSource]
        /// What Reopen As offers, in order. Each names a registered backend;
        /// a choice's ``LaneReopenChoice/kind`` gives it that kind's shortcut.
        public var reopenChoices: [LaneReopenChoice]
        /// The agents a new session may start on when the person or the
        /// usage switch picks one. Nil until the app says: then only the
        /// agent of the app's own default is picked. The near-limit switch
        /// works only when the app sets both agents here and
        /// ``agentAllowedForFolder``. The app's default backend is not
        /// checked against it.
        public var allowedAgents: Set<LaneAgentKind>? = nil
        /// Whether an agent may work in a folder, for an app whose agents
        /// are each signed in to an account that may only see some folders.
        /// Without it nothing moves a new session to an agent other than the
        /// app's default: neither the New Sessions choice nor the usage
        /// switch. With it, they apply only to a session whose folder is
        /// known and allowed for the agent picked. It is handed the folder
        /// with symlinks, `~` and `..` resolved, as an absolute path; compare
        /// whole path components (``laneFolder(_:isInside:)``), never a raw
        /// string prefix.
        public var agentAllowedForFolder: (@Sendable (LaneAgentKind, URL) -> Bool)? = nil
        /// Whether a session name is already taken for a new lane's variant
        /// beyond what the sidebar knows: a session running on the lane's host
        /// (this Mac or another), or a resume ledger that still maps the name
        /// to an old conversation. A variant it reports taken is skipped, so a
        /// new lane never attaches or resumes something old. It runs on the
        /// main actor while a lane is added, so keep it quick. The default is
        /// ``VariantOccupancy/standard``: a tmux session of that name on the
        /// lane's host, or a resume ledger entry under it. Set nil to skip the
        /// check, or your own closure to replace it.
        public var variantOccupied: (@Sendable (_ backendID: String, _ sessionName: String, _ host: String?) -> Bool)? = VariantOccupancy.standardIsOccupied
        /// The ledger files that say which background session a lane owns
        /// (``SessionLedgerSource``). A session a lane owns by them is that
        /// lane's alone and never also a found row, whatever either is named
        /// and however many times the session's conversation id has changed.
        /// The default reads the files of an app bundle on this Mac; nil
        /// reads none.
        public var sessionLedger: SessionLedgerSource? = .standard
        /// The id of the app's inbox window scene (a `Window` holding
        /// ``AgentInboxView``). Set, the sidebar's foot gets an inbox button
        /// with a badge, and the Agent menu an Agent Inbox item.
        public var inboxWindowID: String?
        /// The id of the app's ``AgentMessageWindow`` scene. Set, Message
        /// Agent opens that window; nil keeps the sidebar's alert.
        public var messageWindowID: String?
        /// Resolvers for pull request links the agents post, asked before
        /// the built-in ``GitHubPullRequestResolver``. Add one for Azure
        /// DevOps or a GitHub Enterprise host here.
        public var pullRequestResolvers: [any PullRequestResolver]
        /// Where each lane's pull request links and their last known state
        /// are kept between launches; nil keeps them in memory only.
        public var pullRequestLedgerFile: URL?
        /// Claude Code's pull request status cache, read once at launch as a
        /// warm start for GitHub links. Nil skips it; a missing file is fine.
        public var pullRequestSeedFile: URL?
        /// At launch, about every ten minutes, and soon after the status feed
        /// shows a session start or end, ask each backend for its lane
        /// sessions (``LaneBackend/discoverSessions()``) and list the ones no
        /// row attaches. Each is listed beside the row whose folder holds it
        /// (``placesDetachedSessions``), else in a Detached group.
        public var findsDetachedSessions: Bool
        /// List a session no row attaches just under the row whose folder
        /// holds it, in that row's section, so the list shows every agent
        /// where it works. Off, every such session is in the Detached group.
        public var placesDetachedSessions: Bool
        /// The lane list shared by every Mac through the hub, when the hosts
        /// registry (``AgentHosts``) is there. On by default for an app
        /// bundle; without the registry lanes stay per-Mac. Nil turns it off.
        public var sharedLanes: SharedLaneSettings?
        /// Whether the lane or Home the person has open follows them from one
        /// Mac to the next. On by default. With ``sharedLanes`` on, each Mac
        /// writes its selection to the shared list when the person changes it,
        /// and takes the list's only when the person arrives there (the app
        /// becomes active, or the screen unlocks or wakes with the app in
        /// view). Taking it selects the lane and attaches that exact session
        /// only if it already runs (see `docs/shared-lanes.md`); it never
        /// starts, resumes or creates one.
        public var followsSelectionAcrossMacs: Bool = true
        /// Asks the person for a folder when a section header's + starts a
        /// lane, opening at the folder given (nil for the system's choice),
        /// and returns nil when they cancel. The default is an `NSOpenPanel`
        /// (``AgentLaneStore/chooseFolderWithOpenPanel(startingAt:)``); an
        /// app can offer its own recent folders or repositories instead.
        public var chooseFolder: @MainActor (_ startingAt: URL?) async -> URL?
        /// Read what every lane host has running at launch, so launch can
        /// reattach a lane whose session runs on another Mac
        /// (``HostSessionsConfiguration``). Nil, the default, reads nothing.
        public var hostSessions: HostSessionsConfiguration?
        /// Head the list with its sections (the default; the person can
        /// change it in ``AgentSidebarSettingsSection``). Off, the lanes are one list
        /// with no section headings, for an app with few lanes; the Pinned
        /// and Detached groups keep theirs. With only one section the
        /// heading is left out either way.
        public var showsSectionHeadings: Bool
        /// Draw each row's icon. Off, a row shows its status dot alone.
        public var showsLaneIcons: Bool
        /// Draw pull request pills on rows and All Agents cards. Off by
        /// default; the person can turn them on in ``AgentSidebarSettingsSection``.
        /// Pull requests stay in a row's menu and hover either way.
        public var showsPullRequestPills: Bool
        /// Where a session found for a lane (a parallel session) goes:
        /// a top-level row like its lane's, or indented under it.
        public var parallelSessions: ParallelSessionPlacement
        /// The app's order for its lanes, as folder paths, such as the
        /// order of its repository list: sections come in the order their
        /// first lane does, and lanes within a section in this order. It
        /// applies until the person moves a section or a lane; their order
        /// always wins. Folders not in it follow, in the lanes' order.
        public var defaultRepositoryOrder: [String]
        /// Show All Agents (``AgentHomeView``, first called Home): a board
        /// of every active session, reached from the top of the sidebar and
        /// View ▸ All Agents. Off, the detail area only ever shows terminals.
        public var showsHome: Bool
        /// What the detail area shows the first time Agents mode comes on
        /// screen after launch: Home, attaching nothing until the person
        /// picks a row, or the selected lane, reattached when its session
        /// already runs.
        public var launchShows: AgentsLaunchDestination
        /// Whether launch reattaches every lane the restore snapshot brought
        /// back whose exact session still runs, without showing or focusing
        /// it: a tmux session of the same name on the same host, or the same
        /// Claude background session id the host listing shows running. It
        /// uses the attach-only launch, so a session that has ended stays an
        /// inactive row and nothing is started, resumed, created, stopped
        /// or renamed. A lane on any other backend is never attached by
        /// itself. What shows stays ``launchShows``. On by default.
        public var reattachesOpenLanesAtLaunch: Bool
        /// Whether a session in a folder, on a host (nil for this Mac), is this
        /// app's to list. Nil lists everything its backends find. Applied to
        /// found sessions and to saved or shared lanes before they get a row,
        /// so a list written by an older version cannot bring one back.
        public var sessionScope: (@Sendable (_ directory: String?, _ host: String?) -> Bool)?
        /// A file an outside watcher keeps of every host's live sessions
        /// (``LiveSessionSnapshot``), read once at launch so the lanes'
        /// states, and the found sessions in ``sessionScope``, show before
        /// any host is asked. What the hosts then say replaces it. Nil reads
        /// nothing. The default is ``LiveSessionSnapshot/standardURL``.
        public var liveSnapshotFile: URL?
        /// Open the sidebar with only the active sessions showing: the Active
        /// filter is turned on at each launch. One click on it shows every
        /// lane. All Agents ignores that filter and always shows every lane.
        public var opensActiveOnly: Bool
        /// Where the running app writes what its sidebar and All Agents
        /// board show (``DisplayedExport``), so other tools can check them
        /// without a screenshot. Nil turns it off. The default is
        /// ``defaultDisplayedExportFile``: nothing outside an app bundle.
        public var displayedExportFile: URL?
        /// The AgentsMate commit the app was built from, for that file; when
        /// nil, the `AgentsMateCommit` key of the app's Info.plist.
        public var agentsMateCommit: String?
        /// Where apps record which of them the person last worked in for each
        /// session (``SessionOwners``), so that only that app notifies and
        /// badges the Dock for it. Nil turns the gate off: every app notifies.
        /// The default is ``defaultSessionOwnerFile``: nothing outside an app bundle.
        public var sessionOwnerFile: URL?
        /// The bundle id this app records itself under in ``sessionOwnerFile``;
        /// nil is the running bundle's.
        public var ownerAppID: String?
        /// Which app attaches a session that several apps on one Mac list. A session is attached in one terminal
        /// per Mac: the app with the higher number attaches it, and on a tie the app with the lexically smaller
        /// bundle id does. The others show the row running with "Open in <app>". The default, 0, leaves the choice
        /// to the bundle ids. An app that lists everything (a hub) sets a lower number than the apps that list a
        /// part of it, so each part is attached where it belongs.
        public var attachPriority: Int = 0
        /// Where the other apps on this Mac and what they list are read, to apply ``attachPriority``. The running
        /// app's own by default, nil outside an app bundle; nil turns the rule off.
        public var attachPeers: AttachPeers? = .standard
        /// The apps' scope files, which decide whether a found session belongs to a smaller app, the same on every Mac
        /// whichever apps are open. Nil outside an app bundle.
        public var scopeRegistry: AppScopeRegistry? = .standard
        /// Whether a lane's repository is shared with another app. A lane it
        /// says is not shared is always this app's to notify about; nil
        /// treats every lane that way, so an app that cannot tell notifies as
        /// it always did.
        public var isLaneShared: (@Sendable (_ lane: AgentLane) -> Bool)?
        /// Whether a lane's row is closed when the tmux session its terminal was attached to is proved to have ended. Nil,
        /// the default, turns this off for every lane, so an app that does not set it behaves as it always did.
        ///
        /// Only a Codex lane run by a tmux wrapper on this Mac is ever considered, and only one the app is asked about:
        /// answer false for a lane that must stay (a standing row). The answer is read again just before the row is
        /// closed. A lane this is on for, whose terminal has ended, never starts a new session by itself: Reattach attaches
        /// exactly the session its terminal had, or does nothing, and New Session starts another. The row closes as the
        /// person's own close does (so another Mac's copy closes too), only after tmux and the operating system have shown
        /// that exact session is gone; whatever the reason it ended, and nothing else is a reason to close.
        public var closesLaneWhenSessionEnds: (@Sendable (_ lane: AgentLane) -> Bool)?
        /// Whether a Claude background lane's row is closed when its pane ended and Claude's own list (`claude agents --json
        /// --all`) shows that exact session as over, for example after `/exit`. On by default, for every app. A session the list
        /// shows still running is never closed: the row shows its Reattach bar. A lane on another Mac, or a found (Detached)
        /// row, is never closed. When ``closesLaneWhenSessionEnds`` is set and answers false for a lane, that lane stays.
        public var closesClaudeLaneWhenSessionEnds: Bool = true

        /// `~/Library/Caches/<bundle id>/agent-pull-requests.json`.
        public static var defaultPullRequestLedgerFile: URL { PullRequestLedgerCache.defaultURL() }
        /// `gh-pr-status-cache.json` in Claude Code's config folder
        /// (`$CLAUDE_CONFIG_DIR`, else `~/.claude`).
        public static var defaultPullRequestSeedFile: URL { ClaudePullRequestSeed.defaultURL() }

        public init(termProgram: String, environment: [String: String] = [:],
                    baseFontSize: CGFloat = NSFont.systemFontSize,
                    scrollback: Int = 20_000, shortcuts: TerminalShortcut.Set = .fixedLanes,
                    defaultsPrefix: String = "agentsmate.", highlightsOrphans: Bool = false, titlesPlaceholdersWithModel: Bool = true,
                    placeholderTitleCommand: [String]? = nil,
                    closeStopsLane: Bool = false,
                    sessionFileDirectory: URL? = FileManager.default.temporaryDirectory
                        .appendingPathComponent("agentsmate-sessions", isDirectory: true),
                    cycleSkipsUnstarted: Bool = false, workspaceFile: URL? = nil,
                    showsRowMetadata: Bool = false, notifies: Bool = false, summaryModel: String? = nil,
                    usageSources: [any AgentUsageSource] = AgentUsageSources.standard(), reopenChoices: [LaneReopenChoice] = [],
                    codexSummaryModel: String? = nil, summarizers: [any LaneSummarizing] = [],
                    summaryCacheFile: URL? = Configuration.defaultSummaryCacheFile, rowStyle: LaneRowStyle = .standard,
                    inboxWindowID: String? = nil, messageWindowID: String? = nil,
                    pullRequestResolvers: [any PullRequestResolver] = [],
                    pullRequestLedgerFile: URL? = Configuration.defaultPullRequestLedgerFile,
                    pullRequestSeedFile: URL? = Configuration.defaultPullRequestSeedFile,
                    findsDetachedSessions: Bool = true,
                    sharedLanes: SharedLaneSettings? = SharedLaneSettings.automatic(),
                    chooseFolder: @escaping @MainActor (_ startingAt: URL?) async -> URL? = AgentLaneStore.chooseFolderWithOpenPanel,
                    scrollSensitivity: CGFloat = 1, placesDetachedSessions: Bool = true,
                    hostSessions: HostSessionsConfiguration? = nil, showsSectionHeadings: Bool = true,
                    defaultRepositoryOrder: [String] = [], showsHome: Bool = true,
                    launchShows: AgentsLaunchDestination = .home, reattachesOpenLanesAtLaunch: Bool = true,
                    showsLaneIcons: Bool = true,
                    showsPullRequestPills: Bool = false,
                    parallelSessions: ParallelSessionPlacement = .topLevel,
                    liveSnapshotFile: URL? = LiveSessionSnapshot.standardURL, opensActiveOnly: Bool = true,
                    displayedExportFile: URL? = Configuration.defaultDisplayedExportFile,
                    agentsMateCommit: String? = nil,
                    sessionOwnerFile: URL? = Configuration.defaultSessionOwnerFile,
                    ownerAppID: String? = nil,
                    isLaneShared: (@Sendable (_ lane: AgentLane) -> Bool)? = nil,
                    mainFolder: URL? = nil, mainFolderName: String? = nil,
                    closesLaneWhenSessionEnds: (@Sendable (_ lane: AgentLane) -> Bool)? = nil,
                    followsSelectionAcrossMacs: Bool = true,
                    closesClaudeLaneWhenSessionEnds: Bool = true) {
            self.closesClaudeLaneWhenSessionEnds = closesClaudeLaneWhenSessionEnds
            self.followsSelectionAcrossMacs = followsSelectionAcrossMacs
            self.closesLaneWhenSessionEnds = closesLaneWhenSessionEnds
            self.mainFolder = mainFolder
            self.mainFolderName = mainFolderName
            self.sessionOwnerFile = sessionOwnerFile
            self.ownerAppID = ownerAppID
            self.isLaneShared = isLaneShared
            self.displayedExportFile = displayedExportFile
            self.agentsMateCommit = agentsMateCommit
            self.liveSnapshotFile = liveSnapshotFile
            self.opensActiveOnly = opensActiveOnly
            self.showsLaneIcons = showsLaneIcons
            self.showsPullRequestPills = showsPullRequestPills
            self.parallelSessions = parallelSessions
            self.showsHome = showsHome
            self.launchShows = launchShows
            self.reattachesOpenLanesAtLaunch = reattachesOpenLanesAtLaunch
            self.hostSessions = hostSessions
            self.showsSectionHeadings = showsSectionHeadings
            self.defaultRepositoryOrder = defaultRepositoryOrder
            self.placesDetachedSessions = placesDetachedSessions
            self.scrollSensitivity = scrollSensitivity
            self.findsDetachedSessions = findsDetachedSessions
            self.sharedLanes = sharedLanes
            self.chooseFolder = chooseFolder
            self.pullRequestResolvers = pullRequestResolvers
            self.pullRequestLedgerFile = pullRequestLedgerFile
            self.pullRequestSeedFile = pullRequestSeedFile
            self.inboxWindowID = inboxWindowID
            self.messageWindowID = messageWindowID
            self.codexSummaryModel = codexSummaryModel
            self.summarizers = summarizers
            self.summaryCacheFile = summaryCacheFile
            self.rowStyle = rowStyle
            self.reopenChoices = reopenChoices
            self.usageSources = usageSources
            self.summaryModel = summaryModel
            self.notifies = notifies
            self.showsRowMetadata = showsRowMetadata
            self.workspaceFile = workspaceFile
            self.sessionFileDirectory = sessionFileDirectory
            self.cycleSkipsUnstarted = cycleSkipsUnstarted
            self.highlightsOrphans = highlightsOrphans
            self.titlesPlaceholdersWithModel = titlesPlaceholdersWithModel
            self.placeholderTitleCommand = placeholderTitleCommand
            self.closeStopsLane = closeStopsLane
            self.termProgram = termProgram
            self.environment = environment
            self.baseFontSize = baseFontSize
            self.scrollback = scrollback
            self.shortcuts = shortcuts
            self.defaultsPrefix = defaultsPrefix
        }
    }

    @Published public internal(set) var lanes: [AgentLane] = [] {
        didSet {
            if lanes != oldValue {
                scheduleRestoreWrite()
                sharedLanes?.localChanged()
                placeDetached()
                updateBadge()
            }
        }
    }
    @Published public private(set) var sessions: [AgentLane.ID: AgentLaneSession] = [:] {
        didSet { if sessions.count != oldValue.count { updateBadge() } }
    }
    @Published public var selectedID: AgentLane.ID? {
        didSet {
            if selectedID != oldValue { scheduleRestoreWrite() }
            defaults.set(selectedID, forKey: keys.selectedLane)
            // Going to one row, by a click, a key, ⌘1–⌘9 or a command, ends a multiple selection.
            if selectedID != oldValue, !multiSelection.isEmpty { multiSelection = [] }
            updateShown()
            if selectedID != oldValue { rowMetadataSelectionChanged() }
        }
    }
    /// The rows selected together with ⌘-click, ⇧-click, ⌘A or ⇧↑/⇧↓, when more than one is: the sidebar's commands act
    /// on all of them, and the detail pane says how many are selected instead of showing a terminal. Empty while one row
    /// (``selectedID``) is selected. Not saved: like a Finder selection, it lasts until the next click.
    @Published public internal(set) var multiSelection: Set<AgentLane.ID> = [] {
        didSet { if multiSelection != oldValue { updateShown() } }
    }
    /// The note the sidebar shows after a Stop, with Undo: never a dialog. Nil when none is showing.
    @Published public internal(set) var sidebarNote: LaneSidebarNote?
    /// The window's undo manager, given by the sidebar from its environment, so ⌘Z undoes a Stop.
    weak var undoManager: UndoManager?
    /// The stops still waiting for `claude stop` to answer, so an Undo resumes a session only once it has ended.
    var stopsInFlight: [AgentLane.ID: Task<Void, Never>] = [:]
    /// The stops the window's undo manager can undo, kept here because an undo manager does not keep its targets.
    var undoTargets: [StoppedLanes] = []
    /// Ends a Claude background session by its exact id: `claude stop`, then a read of its list. Replaceable for tests.
    var stopRunner: @Sendable (_ id: String, _ claude: String) async -> AgentSessionStop.Outcome = { id, claude in
        await AgentSessionStop.run(.claudeBackground(id: id), host: nil, claude: claude)
    }
    /// The lane shown beside the selected one, when split.
    @Published public var splitID: AgentLane.ID? {
        didSet {
            updateShown()
            if splitID != oldValue { rowMetadataSelectionChanged() }
        }
    }
    /// Home is showing in place of the selected lane's terminal. The
    /// selection is kept, so leaving Home goes back to it. Saved.
    @Published public internal(set) var showingHome = false {
        didSet {
            guard showingHome != oldValue else { return }
            defaults.set(showingHome, forKey: keys.showingHome)
            if showingHome { multiSelection = [] }
            updateShown()
        }
    }
    /// Whether a lane's terminal or the lane list has the keyboard. The
    /// Reopen As keys are the lanes' only then.
    @Published public internal(set) var lanesHaveKeyboard = false
    let keyboard = LaneKeyboardTracker()

    /// The rows a column beside the tabs draws now (``ChatBesideTabs``): on screen, so seen, as the selected row is
    /// while the lanes show.
    var besideTabsShown: Set<AgentLane.ID> = [] {
        didSet { if besideTabsShown != oldValue { updateShown() } }
    }
    /// Which view has each session's terminal, across windows and places.
    let terminalHosting = TerminalHosting()
    /// The chat beside the tabs. Made the first time something asks for it.
    public private(set) lazy var chatBesideTabs = ChatBesideTabs(store: self, defaults: defaults, prefix: keys.prefix)

    /// Whether the lanes are on screen; set by the view that shows them.
    public var isShowing = false {
        didSet {
            updateShown()
            if isShowing != oldValue { transcriptTimer?.setInterval(TranscriptSchedule.interval(showing: isShowing)) }
        }
    }

    public var configuration: Configuration {
        didSet { if configuration.baseFontSize != oldValue.baseFontSize { applyFont() } }
    }
    /// Points added to the base size with ⌘+ and ⌘-, kept across launches.
    @Published public private(set) var fontOffset: CGFloat = 0
    public static let fontSizeRange: ClosedRange<CGFloat> = 8...36
    public let keys: AgentsModeKeys
    public let statusFeed: LaneStatusFeed?
    /// What ⌘T opens, when the app allows it.
    public var onNewLane: (() -> Void)?
    /// Called just before a lane's process starts, so the app can prepare
    /// it: write a per-lane instructions file, set its environment, or pick
    /// the backend a lane that follows a default should run. The lane it
    /// returns is the one started.
    public var willStartLane: ((AgentLane) -> AgentLane)?

    /// What closing a lane does: take the row away, or end its terminal and
    /// keep the row so it can start again (an app's standing rows).
    public enum CloseDecision: Sendable { case remove, keepRow }
    /// Asked when a lane is closed, with whether its terminal is attached.
    public var willCloseLane: ((AgentLane, Bool) -> CloseDecision)?
    /// Told after a lane is closed, with what happened to it.
    public var didCloseLane: ((AgentLane, CloseDecision) -> Void)?

    /// The file the agent in a lane may write its row label to
    /// (`$AGENTSMATE_SESSION`), or nil when session files are off.
    public func sessionFile(for id: AgentLane.ID) -> URL? {
        configuration.sessionFileDirectory?.appendingPathComponent(AgentLaneSession.fileName(id) + ".json")
    }

    /// Whether an app's preparation of a lane changed what it attaches: another
    /// agent, another Mac, or another session than one the row already had. A
    /// name or id the row did not have yet is the row finding out, not a switch.
    /// For a row that never had a session, ``rowHasHadSession`` says it is not one.
    func sessionChange(from old: AgentLane, to new: AgentLane) -> Bool {
        if old.backendID != new.backendID { return true }
        if old.host != new.host, !samePlace(old, new) { return true }
        if let a = old.agentSessionID, let b = new.agentSessionID, a != b { return true }
        if let a = old.sessionName, let b = new.sessionName, a != b { return true }
        return false
    }

    /// Whether a row has had a session before, as far as what it carries shows: this
    /// session object was started before (and may have exited or been detached since),
    /// a record or a title was read from one, or the row holds a session id, a
    /// conversation id, a session name or a binding to one, here or from a restart.
    /// Nothing of this is not proof that it never did, but the app's preparation of
    /// a row's very first start can change its agent and host without that being a
    /// switch to another session, so only that is told apart here.
    func rowHasHadSession(_ session: AgentLaneSession, lane: AgentLane) -> Bool {
        func namesSession(_ match: LaneStatusMatch?) -> Bool {
            switch match {
            case .session: return true
            case .firstOf(let matches): return matches.contains { namesSession($0) }
            default: return false
            }
        }
        if session.isStarted || session.hasExited { return true }
        if session.record != nil || session.polledRecord != nil || session.titleSync.acknowledged != nil { return true }
        if lane.agentSessionID != nil || lane.agentConversationID != nil || lane.sessionName != nil { return true }
        if namesSession(lane.statusMatch) { return true }
        return mergedSessions[lane.id] != nil || ledgerSessions[lane.id] != nil || ownedSession(for: lane) != nil
    }

    /// Where a lane's session really runs, as its backend runs it: a Claude
    /// background session where its host says (none is this Mac); a lane
    /// wrapper on its host, else the hub, which is another Mac on a Mac that is
    /// not the hub; any other program here. Unknown when the registry needed to
    /// say is missing, and an unknown place is never taken to be this Mac.
    enum RunPlace: Equatable { case thisMac, host(String), unknown }

    func runPlace(of lane: AgentLane) -> RunPlace {
        guard let backend = backends[lane.backendID] else { return .unknown }
        func place(_ name: String) -> RunPlace { isThisMac(name) ? .thisMac : .host(name) }
        if backend is ClaudeBackgroundLaneBackend {
            guard let host = lane.host, !host.isEmpty else { return .thisMac }
            return place(host)
        }
        guard let command = backend as? CommandLaneBackend else { return .thisMac }
        // The place a launch is configured to go to, by the same rules the app uses
        // for pasting an image: the wrapper's own order of CLAUDE_REMOTE_HOST and
        // CODEX_REMOTE_HOST, a lane host (which the app turns into both), the
        // workspace-name marker and the registry's hub, over the environment the
        // terminal really gets. Anything the rules cannot confirm is unknown.
        let launch = command.launch(for: lane, shell: AgentLaneSession.loginShell)
        var environment = AgentLaneSession.scrubbed(ProcessInfo.processInfo.environment)
        for (key, value) in configuration.environment { environment[key] = value }
        for (key, value) in launch.environment { environment[key] = value }
        for (key, value) in AgentLaneSession.hostEnvironment(for: lane) { environment[key] = value }
        for (key, value) in lane.environment { environment[key] = value }
        switch launch.route {
        case .local: return .thisMac
        case .uncertain: return .unknown
        case .ssh, .hostWrapper:
            guard let registry = agentHosts ?? listingHosts else { return .unknown }
            switch PasteTargets.target(launch.route, environment, launch.command, registry) {
            case .thisMac: return .thisMac
            case .registryMac(let name): return place(name)
            case .uncertain: return .unknown
            }
        }
    }

    /// Whether two lanes (or one before and after a change) really run in the
    /// same place; a place that cannot be confirmed is not the same.
    func samePlace(_ a: AgentLane, _ b: AgentLane) -> Bool {
        let (x, y) = (runPlace(of: a), runPlace(of: b))
        return x != .unknown && x == y
    }

    /// Attach a lane's running session, or with `.resume` start its process, letting the app prepare it first. Left at its
    /// default it starts nothing: a session not known to be running stays as it is (see ``LaneOpenIntent``).
    func start(_ session: AgentLaneSession, intent: LaneOpenIntent = .select) {
        guard intent == .resume else { return attachIfRunning(session) }
        selectionAwaiting.remove(session.id)
        if hubFoundRowIDs.contains(session.id) {
            // A session on the hub is only ever attached by its exact id or name there. If the hub does
            // not list it any more, nothing is started in its place.
            guard !session.isAttached else { return }
            guard let launch = hubFoundLaunch(for: session.lane) else { return }
            session.attachOnlyLaunch = launch
            session.start(configuration: configuration, font: font)
            return
        }
        if session.endedSession != nil, !session.isAttached {
            // Only the person's Reattach, with its exact attach ready, starts a lane whose session ended or is not confirmed.
            guard session.permitsGuardedStart, session.attachOnlyLaunch != nil else {
                session.attachOnlyLaunch = nil
                return
            }
            session.start(configuration: configuration, font: font)
            return
        }
        if !session.isAttached, let willStartLane, let index = lanes.firstIndex(where: { $0.id == session.id }) {
            let prepared = willStartLane(lanes[index])
            if prepared != lanes[index] {
                let was = lanes[index]
                lanes[index] = prepared
                session.update(lane: prepared)
                if let backend = backends[prepared.backendID] { session.update(backend: backend) }
                if sessionChange(from: was, to: prepared), rowHasHadSession(session, lane: was) { rowSessionChanged(session.id) }
            }
        }
        if !session.isAttached, session.attachOnlyLaunch == nil, let launch = boundSessionLaunch(for: session) {
            session.attachOnlyLaunch = launch
            session.startsIfNotRunning = true
        }
        session.start(configuration: configuration, font: font)
    }

    /// The launch for a row whose bindings own a live Claude background
    /// session: `claude attach` of exactly that id, so the pane is the
    /// session the row's summary and status come from, whatever backend the
    /// row defaults to. Nil when no session is bound or the bound one is not
    /// live; then the backend's own launch runs, which never replaces a live
    /// session.
    func boundSessionLaunch(for session: AgentLaneSession) -> TerminalLaunch? {
        guard let owned = ownedSession(for: session.lane), isLive(owned) else { return nil }
        // A ledger's choice is a guess until the host's bindings are known.
        if ledgerSessions[session.lane.id] == owned, mergedSessions[session.lane.id] == nil,
           !bindingsAllowLedger(host: owned.host) { return nil }
        let config = effectiveHostSessions ?? HostSessionsConfiguration()
        return HostSessions.launch(.claude(id: owned.agentID, host: owned.host), lane: session.lane,
                                   shell: AgentLaneSession.loginShell, config: config)
    }

    /// Whether the Claude background session a row owns is running now, by
    /// its exact short id on its host.
    private func isLive(_ owned: DetachedSessions.OwnedSession) -> Bool {
        let live = { (records: [LaneStatus]) in
            records.contains { $0.agentID == owned.agentID && $0.isAttachable }
        }
        if let host = owned.host { return hostListings[host].map { live($0.claude) } ?? false }
        if let local = localListing, live(local.claude) { return true }
        if let own = liveSelfName, let listing = hostListings[own], live(listing.claude) { return true }
        return live(statusFeed?.records ?? [])
    }

    /// The person's keyboard shortcuts for the lanes' commands.
    @Published public var shortcuts = LaneShortcutBindings() {
        didSet {
            guard shortcuts != oldValue, let data = try? JSONEncoder().encode(shortcuts) else { return }
            defaults.set(data, forKey: keys.shortcuts)
        }
    }

    /// Sections, pins, order and sort, as the person left them.
    @Published public var layout = LaneLayout() {
        didSet {
            guard layout != oldValue, let data = try? JSONEncoder().encode(layout) else { return }
            defaults.set(data, forKey: keys.layout)
            defaults.set(SharedLaneList.now(), forKey: keys.layoutChanged)
            scheduleRestoreWrite()
            sharedLanes?.localChanged()
        }
    }

    var backends: [String: any LaneBackend] = [:]
    let defaults: UserDefaults
    /// Where the number in a separate wrapper session's name comes from: random
    /// and large, so a session no list shows is no more likely to have it than
    /// the lists are to be incomplete. Replaceable so a test can name the numbers.
    var variantNumberSource: () -> Int = { Int.random(in: 1_000_000...999_999_999) }
    /// How many times the names in use have been gathered, for a test to show that drawing a menu gathers none.
    var takenNameScans = 0
    /// How a failed start of a separate session is shown. The default is an alert on the key window, which
    /// needs no particular view on screen; a test replaces it.
    var presentStartFailure: (String) -> Void = AgentLaneStore.showStartFailureAlert
    private var feedSubscription: AnyCancellable?
    private var presenceSubscription: AnyCancellable?
    private var notesSubscription: AnyCancellable?
    private var usageSubscription: AnyCancellable?

    public init(configuration: Configuration, backends: [any LaneBackend],
                statusFeed: LaneStatusFeed? = LaneStatusFeed(), defaults: UserDefaults = .standard) {
        // A live test of open lanes is asked for by a launch argument, for this launch only; without it this does nothing.
        OpenLaneSync.applyLaunchArguments()
        self.configuration = configuration
        self.defaultRepositoryOrder = configuration.defaultRepositoryOrder
        self.keys = AgentsModeKeys(prefix: configuration.defaultsPrefix)
        self.statusFeed = statusFeed
        self.defaults = defaults
        dockListHidden = defaults.bool(forKey: keys.dockListHidden)
        for backend in backends { self.backends[backend.id] = backend }
        self.selectedID = defaults.string(forKey: keys.selectedLane)
        self.hiddenSessions = defaults.stringArray(forKey: keys.hiddenSessions) ?? []
        self.hiddenAt = (defaults.dictionary(forKey: keys.hiddenAt) as? [String: Double] ?? [:])
            .mapValues { Date(timeIntervalSince1970: $0) }
        self.expandedSiblings = Set(defaults.stringArray(forKey: keys.expandedSiblings) ?? [])
        self.mergedSessions = defaults.dictionary(forKey: keys.mergedSessions) as? [String: String] ?? [:]
        self.showingHome = configuration.showsHome && defaults.bool(forKey: keys.showingHome)
        if configuration.showsHome, configuration.opensActiveOnly { defaults.set(true, forKey: keys.filterOpen) }
        liveSnapshot = configuration.liveSnapshotFile.flatMap { LiveSessionSnapshot.load($0) }
        liveSnapshotRead = liveSnapshot != nil
        keyboard.onChange = { [weak self] in self?.updateLanesHaveKeyboard() }
        self.fontOffset = CGFloat(defaults.double(forKey: keys.fontOffset))
        if let data = defaults.data(forKey: keys.shortcuts),
           let saved = try? JSONDecoder().decode(LaneShortcutBindings.self, from: data) {
            self.shortcuts = saved
        }
        if let data = defaults.data(forKey: keys.layout),
           let saved = try? JSONDecoder().decode(LaneLayout.self, from: data) {
            self.layout = saved
        }
        feedSubscription = statusFeed?.$records.sink { [weak self] records in
            MainActor.assumeIsolated {
                self?.apply(records)
                self?.resurfaceAndReconcile()
                self?.attachAwaitingSelections()
            }
        }
        presenceSubscription = statusFeed?.$presence.sink { [weak self] presence in
            MainActor.assumeIsolated {
                self?.apply(presence: presence)
                self?.attachAwaitingSelections()
            }
        }
        presenceAnsweredSubscription = statusFeed?.$presenceAnswered.sink { [weak self] answered in
            MainActor.assumeIsolated {
                self?.presenceAnswered = answered
                if answered { self?.reattachOpenLanes() }
            }
        }
        notesSubscription = statusFeed?.$notes.sink { [weak self] notes in
            MainActor.assumeIsolated { self?.apply(notes: notes) }
        }
        statusFeed?.start()
        startSessionOwnership()
        startDisplayedExport()
        if statusFeed != nil { startTranscripts() }
        if configuration.showsRowMetadata { startRowMetadata() }
        if configuration.notifies { notifier = LaneNotifier(store: self) }
        startSummaries()
        startPullRequestLedger()
        if !configuration.usageSources.isEmpty {
            let model = AgentUsageModel(sources: configuration.usageSources)
            usage = model
            // Menus that say which agent a new session starts on follow the figures.
            usageSubscription = model.$usages.dropFirst().removeDuplicates().sink { [weak self] _ in
                MainActor.assumeIsolated { self?.objectWillChange.send() }
            }
        }
        if configuration.findsDetachedSessions { startDiscovery() }
        if let settings = configuration.sharedLanes, let resolved = settings.resolve() {
            agentHosts = resolved.hosts
            sharedLanes = SharedLaneSync(store: self, transport: resolved.transport, cacheFile: settings.cacheFile,
                                       restores: settings.restores)
            // An app that never calls restoreAtLaunch() or performLaunchBehavior(),
            // or is reopened hidden, still mirrors its rows: sync starts a few
            // seconds after launch whether or not the app is frontmost.
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.sharedLanesStartDelay) { [weak self] in
                MainActor.assumeIsolated {
                    self?.sharedLanes?.start()
                    // Does nothing unless the open-lane switch is on, there is a hub, and the setting is on.
                    self?.startOpenLaneSync()
                    self?.observeOpenLaneSetting()
                }
            }
        }
        if effectiveHostSessions != nil {
            startHostListing()
            startRemoteStatus()
        } else if hostListingConfiguration != nil {
            // No remote status or lane attaching, only the hub's listing, for the sessions it has running.
            startHostListing()
        }
        startLaneRequests()
        startAttachDeferral()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.hostsMayBeBack(after: 2)
                self?.networkMayBeBack()
            }
        }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            // Terminals ending as the app quits are not the person closing
            // them; the app's own saveRestore() records what was open.
            MainActor.assumeIsolated { self?.freezeRestore() }
        }
        publishRateMonitor.watch(store: objectWillChange, headerEdge: sidebarHeader.objectWillChange)
    }

    /// Counts this store's publishes and the header edge's, and logs counts when either stays high.
    /// See ``PublishRateMonitor``. Held here so it ends with the store.
    let publishRateMonitor = PublishRateMonitor()

    private var terminationObserver: NSObjectProtocol?
    /// Watches for ``LaneRequest``s from other processes.
    var laneRequestObserver: NSObjectProtocol?
    /// Looks at the other apps on this Mac again (``AttachPeers``).
    var attachDeferralTimer: Timer?
    /// When each peer app first listed a session without a terminal on it, by `bundle|row`, for the grace.
    var peerFirstListed: [String: Date] = [:]
    /// Since when a winning peer has shown each attached row's session attached, for the yield debounce.
    var yieldingSince: [AgentLane.ID: Date] = [:]
    /// The clock the grace reads; tests replace it.
    var attachClock: () -> Date = { Date() }
    private var wakeObserver: NSObjectProtocol?

    // MARK: History

    @Published public private(set) var history: [AgentLane.ID] = []
    @Published public private(set) var historyIndex = -1
    private var navigatingHistory = false

    private func recordVisit(_ id: AgentLane.ID) {
        guard !navigatingHistory, history.indices.contains(historyIndex) ? history[historyIndex] != id : true else { return }
        var trail = Array(history.prefix(historyIndex + 1))
        // The lane already showing counts as visited, so the first move away
        // from it (or from one picked another way) can be undone.
        if let current = selectedID, current != id, current != trail.last, sessions[current] != nil { trail.append(current) }
        history = trail + [id]
        if history.count > 100 { history.removeFirst(history.count - 100) }
        historyIndex = history.count - 1
    }

    public var canGoBack: Bool { previousInHistory(by: -1) != nil }
    public var canGoForward: Bool { previousInHistory(by: 1) != nil }

    private func previousInHistory(by step: Int) -> Int? {
        var index = historyIndex + step
        while history.indices.contains(index) {
            if sessions[history[index]] != nil { return index }
            index += step
        }
        return nil
    }

    /// Back to the lane shown before this one, skipping lanes since closed.
    public func goBack() { go(by: -1) }
    public func goForward() { go(by: 1) }

    private func go(by step: Int) {
        guard let index = previousInHistory(by: step) else { return }
        historyIndex = index
        navigatingHistory = true
        open(history[index], origin: .person)
        navigatingHistory = false
    }

    // MARK: Palette

    /// Whether Go to Lane… is showing.
    @Published public var paletteVisible = false
    /// Whether Open Workspace… is showing.
    @Published public var workspacePaletteVisible = false
    /// The lane whose folder's conversations Open Past Session… is listing.
    @Published var resumePickerLane: AgentLane.ID?

    /// The dialogs a lane's menu asks for. One for the store, so the menu bar
    /// and every row's menu ask through the same ones.
    let menus = LaneMenuPresentation()
    /// Bring Session Here: the sheet's state and the Undo it leaves.
    let bringSession = BringSessionFlow()

    /// Lanes matching `query`, best first: every word must appear in the
    /// name, folder, branch, section or summary; a match at the start of the name
    /// ranks first, then recently active lanes.
    public func paletteResults(_ query: String) -> [AgentLane] {
        let words = query.lowercased().split(separator: " ").map(String.init)
        let ordered = displayOrder
        guard !words.isEmpty else { return ordered }
        func haystack(_ lane: AgentLane) -> String {
            let session = sessions[lane.id]
            return [session?.title ?? lane.title, lane.path, session?.rowMetadata.branch ?? "", layout.section(of: lane) ?? "",
                    session?.subtitle ?? "", session?.summary ?? ""]
                .joined(separator: " ").lowercased()
        }
        let hits = ordered.filter { lane in let text = haystack(lane); return words.allSatisfy(text.contains) }
        return hits.sorted { a, b in
            let ta = (sessions[a.id]?.title ?? a.title).lowercased().hasPrefix(words[0])
            let tb = (sessions[b.id]?.title ?? b.title).lowercased().hasPrefix(words[0])
            if ta != tb { return ta }
            return (sessions[a.id]?.lastActivity ?? .distantPast) > (sessions[b.id]?.lastActivity ?? .distantPast)
        }
    }

    // MARK: Attention

    /// The lane Message Agent writes to; the message window's picker
    /// shows and changes it.
    @Published public var messageTarget: AgentLane.ID?
    /// The lane the sidebar's message alert is open for, when the app has
    /// no message window.
    @Published var messageAlertTarget: AgentLane.ID?
    /// Opens a pull request link from the inbox. Nil opens it in the
    /// default browser.
    public var onOpenPullRequest: ((URL) -> Void)?
    /// Answers a link ⌘-clicked in a lane's terminal (an OSC 8 hyperlink
    /// or a plain http or https URL), with the lane it was clicked in.
    /// Returns whether the app handled it; when it returns false or is nil,
    /// http, https and mailto links open in the default app and other
    /// schemes, `file:` among them, are dropped.
    public var onOpenLink: ((URL, AgentLane.ID) -> Bool)?

    var notifier: LaneNotifier?
    /// Which app the person last worked in for each session, when configured.
    var ownership: SessionOwnership?
    /// Set while the store opens a lane the person did not ask for, as at launch.
    var suppressOwnerClaim = false
    /// The agents' usage limits, when the app gave usage sources.
    public private(set) var usage: AgentUsageModel?

    /// The lanes that want the person and that they have not looked at.
    public var unreadLanes: [AgentLane] {
        displayOrder.filter { sessions[$0.id]?.needsAttention == true }
    }

    /// Show the first lane waiting for the person, if any.
    @discardableResult
    public func jumpToUnread() -> Bool {
        guard let lane = unreadLanes.first else { return false }
        open(lane.id, origin: .person)
        return true
    }

    /// Show a lane a notification named. For an app that keeps its own
    /// notification delegate and forwards AgentsMate's responses.
    public func handleNotification(_ response: UNNotificationResponse) {
        if let id = response.notification.request.content.userInfo["agentsmate.lane"] as? String {
            showFromNotification(id, origin: Self.isOwnNotificationClick(identifier: response.notification.request.identifier,
                                                                      action: response.actionIdentifier) ? .person : .system)
        }
    }

    /// Whether a response is the person clicking a notification this app posted (its identifier starts `agentsmate.`),
    /// by the default action, which only the system's click callback produces. A notification arriving is not one.
    nonisolated static func isOwnNotificationClick(identifier: String, action: String) -> Bool {
        identifier.hasPrefix("agentsmate.") && action == UNNotificationDefaultActionIdentifier
    }

    func showFromNotification(_ id: AgentLane.ID, origin: LaneChangeOrigin) {
        NSApp.activate(ignoringOtherApps: true)
        open(id, origin: origin)
        onShowLane?(id)
    }

    /// Called when a notification or Jump to Unread brings a lane forward,
    /// so the app can switch to its lanes (Agents mode, the dock).
    public var onShowLane: ((AgentLane.ID) -> Void)?

    private func laneWantsAttention(_ session: AgentLaneSession) {
        guard configuration.notifies else { return }
        let lookingAtIt = session.isShown && NSApp.isActive
        // A session another app owns is shown and badged nowhere here: the
        // app the person last worked in for it speaks for it.
        if !lookingAtIt, shouldNotify(for: session) { notifier?.post(for: session) }
        updateBadge()
    }

    /// The number the Dock badge shows: the unread rows of the list the
    /// sidebar draws, the same ones its Unread filter counts.
    private(set) var badgeCount = 0

    /// Set the Dock badge from the rows now shown. It runs whenever a row's
    /// unread mark changes and whenever a row goes, so a badge never outlives
    /// the row that asked for it.
    func updateBadge() {
        // From the lanes themselves, not the cached list, which may not have
        // caught up with a change that has just been made.
        let count = sidebarLanes.filter { lane in
            guard let session = sessions[lane.id], session.needsAttention else { return false }
            return ownsSession(session)
        }.count
        badgeCount = count
        guard configuration.notifies, LaneNotifier.isAvailable else { return }
        NSApp.dockTile.badgeLabel = count > 0 ? String(count) : nil
    }

    // MARK: Row metadata

    private var fullSweepTimer: CadenceTimer?
    private var visibleSweepTimer: CadenceTimer?
    private var selectionRefresh: Timer?
    private var pullRequestCache: [String: RowMetadataSchedule.CachedPullRequest] = [:]
    private var sweeps = RowMetadataSweeps()
    private let gh = LaneRowMetadataReader.locateGH()
    private lazy var headWatchers = HeadWatchers { [weak self] head in self?.headChanged(head) }

    private func startRowMetadata() {
        syncHeadWatchers()
        refreshRowMetadata()
        fullSweepTimer = CadenceTimer(interval: RowMetadataSchedule.fullSweep) { [weak self] in
            self?.refreshRowMetadata()
        }
        visibleSweepTimer = CadenceTimer(interval: RowMetadataSchedule.visibleSweep) { [weak self] in
            self?.refreshVisibleRowMetadata()
        }
    }

    /// Read every lane's branch, ports and pull request, off the main
    /// thread. Skipped while the last full read is still going. Branches
    /// also follow each repository's HEAD file as it changes, and the
    /// selected lanes are read more often than the rest.
    public func refreshRowMetadata() {
        // Detached rows are read once someone reattaches or adopts them.
        sweep(.all, lanes: lanes.compactMap { detachedIDs.contains($0.id) && sessions[$0.id]?.isAttached != true ? nil : $0.id })
    }

    /// The lanes the person is looking at: the selected one and the split.
    private var visibleLaneIDs: [AgentLane.ID] {
        [selectedID, splitID].compactMap { $0 }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    private func refreshVisibleRowMetadata() {
        let ids = visibleLaneIDs
        if !ids.isEmpty { sweep(.lanes, lanes: ids) }
    }

    /// The selection moved: read its row soon, once rapid cycling settles.
    private func rowMetadataSelectionChanged() {
        guard configuration.showsRowMetadata else { return }
        selectionRefresh?.invalidate()
        let timer = Timer(timeInterval: 0.4, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshVisibleRowMetadata() }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        selectionRefresh = timer
    }

    private func sweep(_ kind: RowMetadataSweeps.Kind, lanes ids: [AgentLane.ID]) {
        guard configuration.showsRowMetadata, sweeps.begin(kind, lanes: ids) else { return }
        syncHeadWatchers()
        let jobs = ids.compactMap { id -> (String, String, pid_t?)? in
            guard let session = sessions[id] else { return nil }
            return (id, session.isStarted ? session.currentDirectory : session.lane.path, session.shellPID)
        }
        let cache = pullRequestCache, gh = gh, ledger = pullRequestLedger?.state
        // A dispatch queue rather than a task: helpers block while they wait
        // for one of the two process slots.
        DispatchQueue.global(qos: .background).async { [weak self] in
            var results: [String: LaneRowMetadata] = [:]
            var fresh: [String: RowMetadataSchedule.CachedPullRequest] = [:]
            for (id, directory, pid) in jobs {
                var meta = LaneRowMetadata()
                meta.branch = LaneRowMetadataReader.branch(in: directory)
                if let pid { meta.ports = LaneRowMetadataReader.listeningPorts(pids: LaneRowMetadataReader.processTree(pid)) }
                if let branch = meta.branch, let ledger,
                   let known = RowMetadataSchedule.ledgerPullRequest(ledger, lane: id, branch: branch, directory: directory) {
                    // The ledger already tracks this branch's pull request
                    // and rechecks it itself, so `gh` is not asked again.
                    meta.pullRequest = known
                } else if let branch = meta.branch {
                    let key = RowMetadataSchedule.cacheKey(directory: directory, branch: branch)
                    let hit = fresh[key] ?? cache[key]
                    if let hit, !RowMetadataSchedule.needsFetch(hit, now: Date()) {
                        meta.pullRequest = hit.value
                    } else {
                        let value = LaneRowMetadataReader.pullRequest(branch: branch, in: directory, gh: gh)
                        fresh[key] = .init(date: Date(), value: value)
                        meta.pullRequest = value
                    }
                }
                results[id] = meta
            }
            let found = results, cached = fresh
            Task { @MainActor [weak self] in
                guard let self else { return }
                for (id, meta) in found where self.sessions[id]?.rowMetadata != meta { self.sessions[id]?.rowMetadata = meta }
                self.pullRequestCache.merge(cached) { _, new in new }
                let next = self.sweeps.end(kind)
                if !next.isEmpty { self.sweep(.lanes, lanes: next) }
            }
        }
    }

    /// Watch the HEAD file of every lane's repository.
    private func syncHeadWatchers() {
        guard configuration.showsRowMetadata else { return }
        var heads: [AgentLane.ID: URL] = [:]
        for (id, session) in sessions {
            let directory = session.isStarted ? session.currentDirectory : session.lane.path
            heads[id] = LaneRowMetadataReader.headFile(for: directory)
        }
        headWatchers.watch(heads)
    }

    private func laneDirectoryChanged(_ session: AgentLaneSession) {
        guard configuration.showsRowMetadata else { return }
        syncHeadWatchers()
        if let head = headWatchers.head(of: session.id) { headChanged(head) } else { branchChanged(session.id, to: nil) }
    }

    /// A HEAD file changed: update the branch of every lane in that
    /// repository, and look up a pull request for a new branch.
    private func headChanged(_ head: URL) {
        let branch = LaneRowMetadataReader.branch(headFile: head)
        for id in headWatchers.lanes(watching: head) { branchChanged(id, to: branch) }
    }

    private func branchChanged(_ id: AgentLane.ID, to branch: String?) {
        guard let session = sessions[id], session.rowMetadata.branch != branch else { return }
        var meta = session.rowMetadata
        meta.branch = branch
        meta.pullRequest = nil
        var fetch = false
        if let branch {
            let directory = session.isStarted ? session.currentDirectory : session.lane.path
            let hit = pullRequestCache[RowMetadataSchedule.cacheKey(directory: directory, branch: branch)]
            if let hit, !RowMetadataSchedule.needsFetch(hit, now: Date()) { meta.pullRequest = hit.value } else { fetch = true }
        }
        session.rowMetadata = meta
        if fetch { sweep(.lanes, lanes: [id]) }
    }

    /// Add a backend, or replace one with the same id. Lanes already
    /// attached keep running; the new settings apply when each is next
    /// attached.
    public func register(_ backend: any LaneBackend) {
        backends[backend.id] = backend
        for session in sessions.values where session.lane.backendID == backend.id {
            session.update(backend: backend)
        }
        apply(statusFeed?.records ?? [])
        if discoveryTimer != nil { sweepSoon() }
    }

    public func backend(id: String) -> (any LaneBackend)? { backends[id] }

    /// Every registered backend id, the accessory lanes' included.
    var registeredBackendIDs: [String] { Array(backends.keys) }

    /// Every registered backend, the accessory lanes' included.
    var registeredBackends: [any LaneBackend] { Array(backends.values) }

    /// The lanes the list shows: every lane but the accessory lanes.
    public var listedLanes: [AgentLane] { lanes.filter { $0.accessory == nil } }

    /// The lanes the sidebar draws: the listed lanes but those another app
    /// holds. A row whose session another app on this Mac attaches (it would
    /// only say "Open in" that app) is left out of the sidebar, its status
    /// counts, the ⌘1–9 keys and the Dock badge. It stays a lane: nothing is
    /// closed or stopped, the shared list keeps it in its place, and it shows
    /// again as soon as no other app holds it.
    public var sidebarLanes: [AgentLane] {
        heldElsewhereIDs.isEmpty ? listedLanes : listedLanes.filter { !heldElsewhereIDs.contains($0.id) }
    }

    /// Whether another app on this Mac holds the row's session and this app does not attach it.
    public func isHeldElsewhere(_ id: AgentLane.ID) -> Bool { heldElsewhereIDs.contains(id) }

    /// The rows another app holds, kept as each row's mark or terminal changes, so reading the list stays cheap.
    private(set) var heldElsewhereIDs: Set<AgentLane.ID> = []

    /// Note whether `session` is held by another app now; true when that changed.
    @discardableResult
    func noteHeldElsewhere(_ session: AgentLaneSession) -> Bool {
        let held = session.openElsewhere != nil && !session.isAttached && sessions[session.id] === session
        guard held != heldElsewhereIDs.contains(session.id) else { return false }
        if held { heldElsewhereIDs.insert(session.id) } else { heldElsewhereIDs.remove(session.id) }
        objectWillChange.send()
        updateBadge()
        displayedExporter?.changed()
        return true
    }
    /// The lanes reached from a filter-bar button, in the order given.
    public var accessoryLanes: [AgentLane] { lanes.filter { $0.accessory != nil } }

    /// Whether the accessory lane `id` is what the detail pane shows.
    public func isShowingAccessory(_ id: AgentLane.ID) -> Bool { !isHomeShown && selectedID == id }

    public var selected: AgentLaneSession? { selectedID.flatMap { sessions[$0] } }
    public var split: AgentLaneSession? { splitID.flatMap { sessions[$0] } }
    public func session(for lane: AgentLane) -> AgentLaneSession? { sessions[lane.id] }

    /// Replace the app's fixed lanes. Lanes the person opened stay after
    /// them; a fixed lane that disappears is detached; terminals are kept.
    /// A fixed lane the person reopened as another agent keeps that agent.
    public func sync(lanes appLanes: [AgentLane]) {
        syncedRowIDs = Set(appLanes.map(\.id))
        appBackendIDs = Dictionary(appLanes.map { ($0.id, $0.backendID) }, uniquingKeysWith: { a, _ in a })
        let overrides = backendOverrides
        let fixed = appLanes.map { lane -> AgentLane in
            guard let backendID = overrides[lane.id], backends[backendID] != nil else { return lane }
            var lane = lane
            lane.backendID = backendID
            return lane
        }
        let opened = lanes.filter { ($0.isClosable || detachedIDs.contains($0.id)) && !fixed.map(\.id).contains($0.id) }
        let newLanes = fixed + opened
        guard newLanes != lanes else { return }
        let ids = Set(newLanes.map(\.id))
        // An app brings its rows (and with them the folders its scope
        // admits) after launch, so a sweep that ran before they came saw
        // sessions the scope kept out. Sweep again for rows it has not seen.
        let addedRows = !ids.isSubset(of: Set(lanes.map(\.id)))
        for (id, session) in sessions where !ids.contains(id) {
            session.detach()
            sessions.removeValue(forKey: id)
        }
        lanes = newLanes
        for lane in newLanes { makeSession(for: lane) }
        if splitID.map({ !ids.contains($0) }) ?? false { splitID = nil }
        if selectedID.map({ !ids.contains($0) }) ?? true {
            selectedID = (newLanes.first { $0.accessory == nil } ?? newLanes.first)?.id
        }
        apply(statusFeed?.records ?? [])
        reconcileDetached()
        if addedRows, configuration.findsDetachedSessions { sweepSoon() }
    }

    /// Add a lane the person opened, and open it.
    @discardableResult
    public func add(_ lane: AgentLane, focus: Bool = true, open shouldOpen: Bool = true,
                    after anchor: AgentLane.ID? = nil, origin: LaneChangeOrigin, intent: LaneOpenIntent? = nil) -> AgentLaneSession? {
        add(lane, focus: focus, open: shouldOpen, after: anchor, keepingVariant: false, origin: origin, intent: intent)
    }

    /// `keepingVariant` leaves the lane's variant as given: the caller has
    /// already chosen one that no session can have.
    func add(_ lane: AgentLane, focus: Bool, open shouldOpen: Bool, after anchor: AgentLane.ID?,
             keepingVariant: Bool, origin: LaneChangeOrigin, intent: LaneOpenIntent? = nil) -> AgentLaneSession? {
        var lane = lane
        if !keepingVariant, sessions[lane.id] == nil, lane.isClosable, lane.sessionName == nil, lane.agentSessionID == nil,
           sharesBackendSession(of: lane) {
            // A lane in an occupied folder would attach the lane there:
            // it gets the next variant, a session of its own.
            lane.variant = nil
            lane.variant = freeVariant(for: lane)
        }
        if sessions[lane.id] == nil {
            if let anchor, let index = lanes.firstIndex(where: { $0.id == anchor }) {
                lanes.insert(lane, at: index + 1)
                let ordered = layout.orderedIDs(orderedLanes)
                if let at = ordered.firstIndex(of: anchor), at + 1 < ordered.count, ordered[at + 1] != lane.id {
                    layout.moveLane(lane.id, before: ordered[at + 1], lanes: orderedLanes)
                }
            } else {
                lanes.append(lane)
            }
            makeSession(for: lane)
            if !detachedIDs.contains(lane.id) { unhide(lane) }
            syncSessionHolders()
            apply(statusFeed?.records ?? [])
            if !detachedIDs.contains(lane.id) { reconcileDetached() }
        }
        // A lane added without opening waits as a bookmark until first shown.
        // A lane the person adds is started, as they asked. One the app adds by itself is only shown, unless it says otherwise.
        if shouldOpen { open(lane.id, focus: focus, origin: origin, intent: intent ?? (origin == .person ? .resume : .select)) }
        return sessions[lane.id]
    }

    // MARK: Workspaces and restore

    /// The workspaces file as last read; re-read with ``reloadWorkspaces()``.
    @Published public private(set) var workspaces = LaneWorkspaceFile()
    @Published public private(set) var workspaceError: String?

    public func reloadWorkspaces() {
        guard let url = configuration.workspaceFile else { return }
        do {
            workspaces = try LaneWorkspaceFile.load(url)
            workspaceError = nil
        } catch {
            workspaceError = "The workspaces file could not be read: \(error.localizedDescription)"
        }
    }

    /// Every write of the workspaces file goes through this queue, so the
    /// restore snapshot written in the background and a workspace saved from
    /// a menu never overwrite each other's change.
    private let workspaceIO = DispatchQueue(label: "agentsmate.workspaces", qos: .background)

    private func writeWorkspaces(_ change: (inout LaneWorkspaceFile) -> Void) {
        guard let url = configuration.workspaceFile else { return }
        // A read-modify-write that the person is waiting on: run it now,
        // after any snapshot write already queued.
        let result: Result<LaneWorkspaceFile, Error> = workspaceIO.sync {
            Result {
                var file = try LaneWorkspaceFile.load(url)
                change(&file)
                try file.save(url)
                return file
            }
        }
        switch result {
        case .success(let file):
            workspaces = file
            workspaceError = nil
        case .failure(let error):
            workspaceError = "The workspaces file could not be saved: \(error.localizedDescription)"
        }
    }

    /// The lanes the person opened, with the sections, as a workspace.
    public func snapshot(named name: String, onlyAttached: Bool = false) -> LaneWorkspace {
        workspace(named: name, lanes: displayOrder.filter { $0.isClosable && (!onlyAttached || sessions[$0.id]?.isAttached == true) },
                  marksSelection: false)
    }

    private func workspace(named name: String, lanes opened: [AgentLane], marksSelection: Bool) -> LaneWorkspace {
        let lanes = opened.map { lane in
            let wrapper = wrapperCommand(for: lane)
            return LaneWorkspace.Lane(title: layout.names[lane.id],
                                      directory: sessions[lane.id]?.currentDirectory ?? lane.directory?.path,
                                      backendID: lane.backendID,
                                      section: layout.section(of: lane),
                                      pinned: layout.pinned.contains(lane.id) ? true : nil,
                                      variant: lane.variant, sessionName: lane.sessionName,
                                      agentSessionID: lane.agentSessionID,
                                      agentConversationID: lane.agentConversationID,
                                      selected: marksSelection && lane.id == selectedID ? true : nil,
                                      id: lane.id, host: lane.host,
                                      command: wrapper?.command, variantFlag: wrapper?.variantFlag,
                                      madeTitle: Self.madeTitle(of: lane, path: sessions[lane.id]?.currentDirectory ?? lane.directory?.path))
        }
        let used = Set(lanes.compactMap(\.section))
        return LaneWorkspace(name: name, sections: layout.orderedSections(for: orderedLanes).filter { used.contains($0) || layout.sections.contains($0) },
                             lanes: lanes)
    }

    public func saveWorkspace(named name: String) {
        let workspace = snapshot(named: name)
        writeWorkspaces { file in
            file.workspaces.removeAll { $0.name == name }
            file.workspaces.append(workspace)
        }
    }

    public func deleteWorkspace(named name: String) {
        writeWorkspaces { file in
            file.workspaces.removeAll { $0.name == name }
            if file.openAtLaunch == name { file.openAtLaunch = nil }
        }
    }

    public func setOpenAtLaunch(_ name: String?) {
        writeWorkspaces { $0.openAtLaunch = name }
    }

    /// Add a workspace's lanes, each under the id it was saved with, skipping
    /// any whose id is already open; so two lanes in one folder both come
    /// back. A lane saved before ids were kept is skipped when one is open in
    /// the same folder on the same backend, and gets a new id. They wait
    /// until shown, apart from the first.
    public func open(workspace: LaneWorkspace, resume: Bool = false, origin: LaneChangeOrigin) {
        for name in workspace.sections { layout.addSection(name) }
        var first: AgentLane.ID?
        var chosen: AgentLane.ID?
        for saved in workspace.lanes {
            guard let id = addSaved(saved, resume: resume, origin: origin) else { continue }
            if first == nil { first = id }
            if saved.selected == true { chosen = id }
        }
        if let pick = chosen ?? first, selected?.lane.isClosable != true {
            selectedID = pick
            // Opening a workspace from the menu starts the lane it shows; a restore at launch starts nothing.
            if origin == .person { openAction(pick) }
        }
    }

    /// Add one saved lane without showing it, returning its id, or nil when
    /// it is already open.
    @discardableResult
    func addSaved(_ saved: LaneWorkspace.Lane, resume: Bool, origin: LaneChangeOrigin,
                  scoped: Bool = true, unavailable: String? = nil) -> AgentLane.ID? {
        let path = saved.directory.map { ($0 as NSString).expandingTildeInPath }
        if scoped, let scope = configuration.sessionScope, !scope(path, saved.host) { return nil }
        let already: Bool
        if let id = saved.id {
            already = lanes.contains { $0.id == id }
        } else {
            already = lanes.contains { lane in
                guard !detachedIDs.contains(lane.id), lane.backendID == saved.backendID else { return false }
                if let name = saved.sessionName ?? lane.sessionName { return name == lane.sessionName && name == saved.sessionName }
                return lane.variant == saved.variant
                    && path.map { LaneStatusMatch.normalizedPath($0) == LaneStatusMatch.normalizedPath(lane.path) } ?? false
            }
        }
        if already { return nil }
        // Another row already attaches this session: it is the same lane.
        if sharesSession(with: saved, in: path) { return nil }
        var lane = AgentLane(id: saved.id ?? UUID().uuidString,
                             title: saved.madeTitle ?? Self.derivedTitle(sessionName: saved.sessionName, path: path),
                             directory: path.map { URL(fileURLWithPath: $0, isDirectory: true) },
                             backendID: saved.backendID, isClosable: true, section: saved.section)
        lane.variant = saved.variant
        lane.sessionName = saved.sessionName
        lane.agentSessionID = saved.agentSessionID
        lane.agentConversationID = saved.agentConversationID
        // A background row made from a session is that session: a saved id
        // that is another session's is stale, and goes before any attach.
        if let own = DetachedSessions.ownAgentID(ofLaneID: lane.id), lane.agentSessionID != own {
            lane.agentSessionID = own
            lane.agentConversationID = nil
        }
        lane.host = saved.host
        // A session the restore brings back attaches here, so its
        // Detached row (if the sweep already found it) goes.
        if let name = saved.sessionName,
           let row = lanes.first(where: { row in
               guard detachedIDs.contains(row.id), row.backendID == saved.backendID, row.sessionName == name else { return false }
               guard let id = saved.agentSessionID, let held = row.agentSessionID else { return true }
               return DetachedSessions.sameSession(id, held)
           }),
           sessions[row.id]?.isAttached != true {
            removeDetachedRow(row.id)
        }
        add(lane, focus: false, open: false, origin: origin)
        if let unavailable { sessions[lane.id]?.unavailableReason = unavailable }
        if resume, unavailable == nil {
            sessions[lane.id]?.resumeOnStart = true
            restoredPending.insert(lane.id)
        }
        if let title = saved.title { setName(lane.id, to: title) }
        if saved.pinned == true { layout.setPinned(lane.id, true) }
        return lane.id
    }

    /// The wrapper a lane runs, when its backend is a ``CommandLaneBackend``
    /// that passes the folder.
    func wrapperCommand(for lane: AgentLane) -> (command: String, variantFlag: String?)? {
        guard let backend = backends[lane.backendID] as? CommandLaneBackend, backend.passesDirectory else { return nil }
        let command = backend.command.trimmingCharacters(in: .whitespaces)
        return command.isEmpty ? nil : (command, backend.variantFlag)
    }

    /// Record the lanes attached now, to reopen at the next launch. Call when
    /// the app quits.
    ///
    /// The snapshot is also written by itself, about two seconds after the
    /// lanes, the selection or what is attached changes, so a crash or a
    /// reboot keeps it; see ``restoreSnapshot()``.
    public func saveRestore() {
        restoreTimer?.invalidate()
        restoreTimer = nil
        let restore = currentRestore()
        writeWorkspaces { $0.restore = restore }
        if workspaceError == nil { lastWrittenRestore = .some(restore) }
    }

    /// What the restore snapshot records: the lanes the person opened that
    /// are attached here, in list order, and those a restore brought back
    /// that have not been shown yet, since they were open too. The selected
    /// one is marked.
    public func restoreSnapshot() -> LaneWorkspace {
        let open = displayOrder.filter { lane in
            guard lane.isClosable, !detachedIDs.contains(lane.id), let session = sessions[lane.id] else { return false }
            return session.isAttached || (!session.isStarted && restoredPending.contains(lane.id))
        }
        return workspace(named: "Last Session", lanes: open, marksSelection: true)
    }

    private func currentRestore() -> LaneWorkspace? {
        let snapshot = restoreSnapshot()
        return snapshot.lanes.isEmpty ? nil : snapshot
    }

    // MARK: Shared lanes and hosts

    /// The selection the person made here that the hub has not been told of yet.
    var pendingSharedSelection: SharedLaneList.Selection?
    /// The time of the newest shared selection this Mac has written or taken, so an older one is never taken.
    var sharedSelectionHandled = Date.distantPast

    /// How long after launch sharing starts if nothing started it sooner.
    nonisolated(unsafe) static var sharedLanesStartDelay: TimeInterval = 5

    /// The hosts registry (``AgentHosts``), when this Mac has one.
    @Published public private(set) var agentHosts: AgentHosts?
    /// For tests: a hosts registry without files.
    func setAgentHostsForTesting(_ hosts: AgentHosts?) { agentHosts = hosts }
    /// Keeps the lane list in step with the hub's; nil without the registry.
    var sharedLanes: SharedLaneSync?

    /// The hosts Run On offers for a lane: the hub, then every lane host.
    /// Empty without a registry, and for a lane whose backend is not a lane
    /// wrapper that reads the host from its environment.
    public func runOnHosts(for id: AgentLane.ID) -> [AgentHosts.Host] {
        guard let hosts = agentHosts, let lane = lanes.first(where: { $0.id == id }), lane.isClosable,
              !detachedIDs.contains(id), let backend = backends[lane.backendID] as? CommandLaneBackend,
              backend.passesDirectory, backend.tmuxSessions?.host == nil else { return [] }
        return hosts.laneHosts
    }

    /// The host a lane runs on: its own, else the hub.
    public func host(of id: AgentLane.ID) -> String? {
        lanes.first { $0.id == id }?.host ?? agentHosts?.hub?.name
    }

    /// Run a lane on `host` from now on, restarting its terminal when it is
    /// attached so the wrapper starts there. The hub is recorded as no host.
    public func setHost(_ id: AgentLane.ID, to host: String?, reattach shouldReattach: Bool = true) {
        guard let index = lanes.firstIndex(where: { $0.id == id }), lanes[index].isClosable else { return }
        let value = host.flatMap { $0.isEmpty || $0 == agentHosts?.hub?.name ? nil : $0 }
        guard lanes[index].host != value else { return }
        let was = lanes[index]
        lanes[index].host = value
        guard let session = sessions[id] else { return }
        session.update(lane: lanes[index])
        // Moving a row to the place it already runs, by another name for it, is not
        // another session; a move that cannot be confirmed as that is.
        if !samePlace(was, lanes[index]) { rowSessionChanged(id) }
        // Run On is the person's command, so the lane starts on the Mac they chose.
        if shouldReattach, session.isAttached { reattach(id, origin: .system, intent: .resume) }
    }

    /// When this Mac last changed how its lanes are laid out, to the second.
    var layoutEditedAt: Date? { defaults.object(forKey: keys.layoutChanged) as? Date }

    /// The listed rows this Mac has styled or taken a style for, so it can
    /// tell the others when the style is cleared.
    private var styledOverlays: Set<AgentLane.ID> = []

    /// Whether the person gave a row a name, icon, colour, pin or section.
    private func isStyled(_ id: AgentLane.ID) -> Bool {
        layout.names[id] != nil || layout.icons[id] != nil || layout.tints[id] != nil
            || layout.pinned.contains(id) || layout.assignments[id] != nil
    }

    /// Whether a lane the person opened already attaches the session `saved`
    /// would, so it must not become a second row.
    private func sharesSession(with saved: LaneWorkspace.Lane, in path: String?) -> Bool {
        let wrapper = wrapperCommand(for: AgentLane(id: "", title: "", backendID: saved.backendID))
        let candidate = SharedLaneList.Lane(
            id: saved.id ?? "", directory: path, backendID: saved.backendID, command: wrapper?.command,
            variantFlag: wrapper?.variantFlag, variant: saved.variant, host: saved.host,
            sessionName: saved.sessionName, agentSessionID: saved.agentSessionID)
        guard let key = SharedLaneList.sessionKey(of: candidate) else { return false }
        return sharedLaneEntries().contains { $0.id != saved.id && SharedLaneList.sessionKey(of: $0) == key }
    }

    /// Tell the store which rows the app regenerates on every launch (rows it
    /// lists itself), so a duplicate check never closes one: such a row would
    /// only come back. Rows the app hands to ``sync(lanes:)`` count already.
    public var isGeneratedRow: ((AgentLane) -> Bool)?

    /// Tell the store which closable rows the app lists itself, as FleetMate's
    /// Repos rows: a sidebar reset keeps and loads them rather than closing
    /// them. Unlike ``isGeneratedRow``, they stay the person's to close: a
    /// close on one Mac is shared and closes the row on every other Mac.
    public var isAppListedRow: ((AgentLane) -> Bool)?

    private var syncedRowIDs: Set<AgentLane.ID> = []

    /// The rows the app regenerates, which are never collapsed or closed as
    /// duplicates, and win over a lane the person opened with the same session.
    var generatedRowIDs: Set<String> {
        Set(lanes.filter { syncedRowIDs.contains($0.id) || isGeneratedRow?($0) == true }.map(\.id))
    }

    /// Close every row that attaches a session another row attaches, keeping
    /// the oldest, so the sidebar never lists one session twice. The sessions
    /// keep running, and the close reaches the other Macs.
    func collapseDuplicateLanes() {
        let duplicates = SharedLaneList.duplicates(in: sharedLaneEntries(), generated: generatedRowIDs)
        for id in duplicates.keys.sorted() {
            guard let lane = lanes.first(where: { $0.id == id }), lane.isClosable else { continue }
            sharedLanes?.closed(id)
            removeSharedLane(id)
        }
    }

    /// Whether a lane not yet added would attach a session a lane here has.
    private func sharesBackendSession(of lane: AgentLane) -> Bool {
        guard let backend = backends[lane.backendID], backend.keepsRunningWhenDetached,
              let name = backend.sessionName(for: lane) else { return false }
        return lanes.contains { other in
            other.id != lane.id && other.backendID == lane.backendID && other.host == lane.host
                && !detachedIDs.contains(other.id) && backend.sessionName(for: other) == name
        }
    }

    /// Whether the row is tied to its session by id, shown from the row's own
    /// record: its bindings own a session and the record is that one, or its
    /// status is found by a session id and the record's id is exactly that id.
    /// A record merely matched by a prefix, or by folder, proves nothing.
    func isBoundBySession(_ session: AgentLaneSession) -> Bool {
        guard let record = session.record else { return false }
        if let running = ownTerminalSession(of: session, in: statusFeed?.records ?? []) { return record.sessionID == running }
        if let owned = ownedSession(for: session.lane) { return owned.agentID == record.agentID }
        if case .session(let id) = statusMatch(for: session), !id.isEmpty { return record.sessionID == id }
        return false
    }

    /// Which Mac a row's record comes from: this one (a row read here that is
    /// on this Mac), another confirmed by a recent answer from it, or not known.
    enum RecordMac: Equatable { case thisMac, other(String), unknown }

    func recordMac(of session: AgentLaneSession) -> RecordMac {
        if let remote = session.remoteStatus {
            guard remote.known, remote.at != nil else { return .unknown }
            return isThisMac(remote.host) ? .thisMac : .other(remote.host)
        }
        return runPlace(of: session.lane) == .thisMac ? .thisMac : .unknown
    }

    /// Whether another lane resolves to the same backend session as `id`.
    func sharesBackendSession(_ id: AgentLane.ID) -> Bool {
        // Rows that show one Claude session each take no title from it and
        // send none to it, or they would rename it back and forth. Two rows
        // in one folder can both be matched to one record, and neither may
        // take its title, or they would swap names. The exception is a record
        // that exactly one of them is bound to by id, on the same Mac: that
        // row alone reads it, so a row only matched by folder cannot take
        // from it the confirmation of the rename it sent.
        if let record = sessions[id]?.record, let me = sessions[id] {
            func same(_ other: LaneStatus?) -> Bool {
                guard let other else { return false }
                if let short = record.agentID, short == other.agentID { return true }
                if let a = record.sessionID, !a.isEmpty, a == other.sessionID { return true }
                if let a = record.transcriptPath, !a.isEmpty, a == other.transcriptPath { return true }
                return false
            }
            // Rows on two Macs both confirmed are two sessions; a row whose Mac is
            // not known could be either, so it counts as sharing.
            let mine = recordMac(of: me)
            func different(_ a: RecordMac, _ b: RecordMac) -> Bool {
                switch (a, b) {
                case (.thisMac, .other), (.other, .thisMac): true
                case (.other(let x), .other(let y)): x != y
                default: false
                }
            }
            let sharers = sessions.values.filter { other in
                other.id != id && same(other.record) && !different(mine, recordMac(of: other))
            }
            let owner = mine != .unknown && isBoundBySession(me) && sharers.allSatisfy { !isBoundBySession($0) }
            if !sharers.isEmpty, !owner { return true }
        }
        guard let lane = lanes.first(where: { $0.id == id }), let backend = backends[lane.backendID],
              let name = backend.sessionName(for: lane) else { return false }
        return lanes.contains { other in
            other.id != id && other.backendID == lane.backendID && other.host == lane.host
                && backend.sessionName(for: other) == name
        }
    }

    /// The lanes the person opened, as the shared list records them, in
    /// list order, and after them the rows the app lists itself that the
    /// person named, pinned, coloured or filed (`overlay` entries, which
    /// never make a row on another Mac). `updated` is left for the sync.
    /// The list's own entries for the rows kept without their agent on this Mac, so writing the list back
    /// never takes the wrapper command or variant flag away from them.
    private var unavailableEntries: [String: SharedLaneList.Lane] = [:]

    func sharedLaneEntries() -> [SharedLaneList.Lane] {
        var entries: [SharedLaneList.Lane] = []
        let nameTimes = nameChangedAt
        for (order, lane) in displayOrder.enumerated() {
            if lane.isClosable && !detachedIDs.contains(lane.id) {
                let wrapper = wrapperCommand(for: lane)
                entries.append(SharedLaneList.Lane(
                    id: lane.id, title: layout.names[lane.id],
                    directory: lane.directory.map { SharedLaneList.tildePath($0.path) },
                    backendID: lane.backendID, command: wrapper?.command ?? unavailableEntries[lane.id]?.command,
                    variantFlag: wrapper?.variantFlag ?? unavailableEntries[lane.id]?.variantFlag,
                    variant: lane.variant, host: lane.host,
                    section: layout.section(of: lane),
                    pinned: layout.pinned.contains(lane.id) ? true : nil,
                    icon: layout.icons[lane.id], tint: layout.tints[lane.id],
                    sessionName: lane.sessionName, agentSessionID: lane.agentSessionID,
                    titleUpdated: nameTimes[lane.id],
                    madeTitle: Self.madeTitle(of: lane, path: lane.directory?.path),
                    order: order, updated: .distantPast))
            } else if isStyled(lane.id) || styledOverlays.contains(lane.id) || sharedAgent(of: lane.id) != nil {
                // A row this Mac styled and has since cleared still gets an
                // entry, a bare one, so the clearing reaches the other Macs.
                styledOverlays.insert(lane.id)
                entries.append(SharedLaneList.Lane(
                    id: SharedFoundIDs.shared(lane.id, selfName: agentHosts?.selfName),
                    title: layout.names[lane.id], backendID: lane.backendID,
                    section: layout.assignments[lane.id].flatMap { $0.isEmpty ? nil : $0 },
                    pinned: layout.pinned.contains(lane.id) ? true : nil,
                    icon: layout.icons[lane.id], tint: layout.tints[lane.id], overlay: true,
                    titleUpdated: nameTimes[lane.id], agent: sharedAgent(of: lane.id), order: order, updated: .distantPast))
            }
        }
        return entries
    }

    /// The sidebar's filter switches as this Mac has them, by the names the shared list uses.
    func sharedFilterValues() -> [String: Bool] {
        [
            "open": defaults.bool(forKey: keys.filterOpen),
            "running": defaults.bool(forKey: keys.filterRunning),
            "waiting": defaults.bool(forKey: keys.filterWaiting),
            "idle": defaults.bool(forKey: keys.filterIdle),
            "unread": defaults.bool(forKey: keys.filterUnread),
            "pinned": defaults.bool(forKey: keys.filterPinned),
        ].merging(Dictionary(uniqueKeysWithValues: AgentKindFilter.allCases.map {
            ($0.sharedName, defaults.bool(forKey: keys.agentFilter($0)))
        })) { a, _ in a }
    }

    private func filterKey(_ name: String) -> String? {
        switch name {
        case "open": return keys.filterOpen
        case "running": return keys.filterRunning
        case "waiting": return keys.filterWaiting
        case "idle": return keys.filterIdle
        case "unread": return keys.filterUnread
        case "pinned": return keys.filterPinned
        default: return AgentKindFilter.allCases.first { $0.sharedName == name }.map { keys.agentFilter($0) }
        }
    }

    /// Take the filter switches another Mac changed. It only sets what the lane list is narrowed to:
    /// it opens, attaches and starts nothing. A switch changed here since the sync began (`captured`
    /// is what it was) is left alone, and so is any other saved state.
    func applySharedFilters(_ filters: SharedLaneList.Filters?, captured: [String: Bool]) {
        guard let filters, !captured.isEmpty else { return }
        for name in SharedLaneList.Filters.names {
            guard let entry = filters[name], let key = filterKey(name), let was = captured[name],
                  defaults.bool(forKey: key) == was, was != entry.on else { continue }
            defaults.set(entry.on, forKey: key)
        }
    }

    /// The section order and sort as this Mac has them, for the shared list.
    func sharedLayoutValues() -> SharedLaneList.LayoutValues {
        SharedLaneList.LayoutValues(sections: layout.sections, sort: layout.sort.rawValue)
    }

    /// Take the section order and sort another Mac changed. It only sets how the list is arranged: it
    /// opens, attaches and starts nothing, and which sections are folded stays as it is. A setting
    /// changed here since the sync began (`captured` is what it was) is left alone.
    func applySharedLayout(_ settings: SharedLaneList.LayoutSettings?, captured: SharedLaneList.LayoutValues) {
        guard let settings else { return }
        if let entry = settings.sections {
            var seen = Set<String>()
            let names = entry.names.map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !LaneLayout.isReserved($0) && seen.insert($0).inserted }
            if layout.sections == captured.sections, names != layout.sections { layout.sections = names }
        }
        if let entry = settings.sort, let sort = LaneLayout.Sort(rawValue: entry.value),
           layout.sort.rawValue == captured.sort, sort != layout.sort {
            layout.sort = sort
        }
    }

    /// Bring the sidebar in line with a merged list: add the lanes another
    /// Mac opened, take away the ones closed elsewhere (their sessions keep
    /// running), and take names, icons, moves, pins, hosts and order made
    /// elsewhere. It only changes rows and how they are listed: it never
    /// starts, attaches, stops or renames a session. `captured` is what
    /// this Mac had when the sync began; a lane changed here since is left
    /// alone, and so are the `skipping` ids.
    func applyShared(_ list: SharedLaneList, captured: [SharedLaneList.Lane], skipping: Set<String>) {
        // Found rows are known in the list by the Mac their session runs on; here by the ids this Mac holds them under.
        let selfName = agentHosts?.selfName
        var list = list
        let closedList = list.closed
        list.lanes = SharedFoundIDs.localEntries(list.lanes, selfName: selfName, hub: agentHosts?.hub?.name,
                                                 closed: Set(list.closed.map(\.id)))
        let captured = SharedFoundIDs.localEntries(captured, selfName: selfName)
        // A hide undone here that the list has not yet been told of is not applied again from an older copy.
        let reopening = sharedLanes?.pendingReopened ?? []
        // A close written under a found row's id from before the Mac's name was part of it stands for the hub's
        // session, as such an entry does. The hub reads it as its own row either way, so only another Mac changes.
        let hub = agentHosts?.hub?.name
        func local(_ id: String) -> String { SharedFoundIDs.local(SharedFoundIDs.closedID(id, hub: hub), selfName: selfName) }
        let hiddenElsewhere = Set(closedList.filter { SharedFoundIDs.isFound($0.id) && !reopening.contains($0.id) }
            .map { local($0.id) })
        var closedTimes: [String: Date] = [:]
        for close in closedList where SharedFoundIDs.isFound(close.id) {
            let local = local(close.id)
            closedTimes[local] = max(closedTimes[local] ?? .distantPast, close.at)
        }
        let wereClosedAt = sharedHiddenAt
        sharedHiddenAt = closedTimes
        if hiddenElsewhere != sharedHiddenFound {
            forgetHidesReopenedElsewhere(sharedHiddenFound.subtracting(hiddenElsewhere), closedAt: wereClosedAt)
            sharedHiddenFound = hiddenElsewhere
            // Rows not attached here go, or come back; one attached here stays until it is closed.
            reconcileDetached()
        }
        let before = Dictionary(captured.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var current = Dictionary(SharedFoundIDs.localEntries(sharedLaneEntries(), selfName: selfName).map { ($0.id, $0) },
                                 uniquingKeysWith: { a, _ in a })
        let live = Set(list.lanes.map(\.id))
        let generated = generatedRowIDs
        for close in list.closed where !live.contains(close.id) && current[close.id]?.overlay != true && current[close.id] != nil
            && !generated.contains(close.id) {
            removeSharedLane(close.id)
            current.removeValue(forKey: close.id)
        }
        for entry in list.lanes where !skipping.contains(entry.id) {
            if entry.overlay == true {
                applyOverlay(entry, before: before[entry.id], now: current[entry.id])
            } else if let now = current[entry.id], now.overlay != true {
                guard let then = before[entry.id], then.sameContent(as: now), !entry.sameContent(as: now) else { continue }
                applyStyle(entry, now: now)
                if entry.host != now.host { setHost(entry.id, to: entry.host, reattach: false) }
            } else if detachedIDs.contains(entry.id) {
                // Adopted on another Mac: adopt it here, without attaching.
                adopt(entry.id, into: entry.section, attach: false)
                applyStyle(entry, now: nil)
            } else if !lanes.contains(where: { $0.id == entry.id }) {
                // A lane the person opened and the list holds is a row here too. The app's scope is not asked again
                // (the hub's list is already this app's own), and an agent this Mac does not have still gets its
                // row, dimmed and unable to start, so it is never dropped without a word.
                let known = backends[entry.backendID] != nil
                let reason = known ? nil : "This Mac has no agent “\(entry.backendID)”, so this row cannot start here."
                if addSaved(LaneWorkspace.Lane(title: entry.title, directory: entry.directory, backendID: entry.backendID,
                                               section: entry.section, pinned: entry.pinned, variant: entry.variant,
                                               sessionName: entry.sessionName, agentSessionID: entry.agentSessionID,
                                               id: entry.id, host: entry.host, madeTitle: entry.madeTitle),
                            resume: known, origin: .system, scoped: false, unavailable: reason) != nil, !known {
                    unavailableEntries[entry.id] = entry
                }
                applyStyle(entry, now: nil)
            }
        }
        followSharedAgents(list, captured: captured)
        applySharedOrder(list, captured: captured)
        collapseDuplicateLanes()
        // A row the list added is looked at now, not when the next listing happens to arrive.
        reattachOpenLanes()
        shareLocalHides(listRead: true)
    }

    /// The title a lane gets from its session name or folder when it was not made with one of its own.
    static func derivedTitle(sessionName: String?, path: String?) -> String {
        sessionName ?? (path as NSString?)?.lastPathComponent ?? "Lane"
    }

    /// The title a lane was made with, written to the workspace and the shared list so it survives a restart and every
    /// Mac shows it: nil when it is the derived one, which needs no saving.
    static func madeTitle(of lane: AgentLane, path: String?) -> String? {
        let path = path.map { ($0 as NSString).expandingTildeInPath }
        return lane.title == derivedTitle(sessionName: lane.sessionName, path: path) ? nil : lane.title
    }

    /// Show the title another Mac made a row with (or the derived one, when it has none). The row is not renamed:
    /// a name the person gave it still shows over this.
    func takeMadeTitle(_ entry: SharedLaneList.Lane) {
        guard let index = lanes.firstIndex(where: { $0.id == entry.id }) else { return }
        let title = entry.madeTitle ?? Self.derivedTitle(sessionName: lanes[index].sessionName,
                                                         path: lanes[index].directory?.path)
        guard lanes[index].title != title else { return }
        lanes[index].title = title
        sessions[entry.id]?.update(lane: lanes[index])
    }

    /// Take the name another Mac gave a row, with the time it was given. What
    /// the agent's session says now is settled, not a newer change: the row
    /// follows only what the session changes after this.
    func takeName(_ entry: SharedLaneList.Lane) {
        setName(entry.id, to: entry.title, at: entry.titleUpdated)
        guard let session = sessions[entry.id] else { return }
        // A rename of this Mac that is typed, or that a background run is sending now, may
        // still be reported by the agent: it is not a newer change than the one just taken.
        let sending = headlessRuns[entry.id].flatMap { run in
            run.active && run.runKey == session.runKey && run.binding == session.renameBinding ? (name: run.name, run: run.token) : nil
        }
        session.titleSync.nameSetElsewhere(sessionTitle: session.sessionTitle, newName: entry.title, sending: sending)
        session.showRenameNotice(nil)
        // A Codex chat open in a tmux session of this Mac is renamed here, for a name another Mac's row was given;
        // that Mac cannot reach it. A name the app made, or the chat's own title, is not sent.
        if renamesAgentSession, let name = session.customTitle, codexTmuxRows()[entry.id] != nil, isCodexRow(session),
           !isAppMadeName(entry.id), !LaneTitleSync.same(name, session.sessionTitle) {
            session.titleSync.rowRenamed(to: name)
            saveTitleSync(entry.id)
            flushPendingRename(entry.id)
            return
        }
        saveTitleSync(entry.id)
    }

    /// Take the name, icon, colour, section and pin an entry carries,
    /// where they differ from `now` (the row as it stands, nil for none).
    private func applyStyle(_ entry: SharedLaneList.Lane, now: SharedLaneList.Lane?) {
        if entry.title != now?.title, entry.title != nil || now != nil { takeName(entry) }
        if let now, entry.madeTitle != now.madeTitle { takeMadeTitle(entry) }
        if entry.section != now?.section, now != nil { layout.move(entry.id, to: entry.section) }
        if (entry.pinned == true) != (now?.pinned == true) { layout.setPinned(entry.id, entry.pinned == true) }
        if entry.icon != now?.icon || entry.tint != now?.tint {
            setIcon(entry.icon.flatMap(LaneIcon.init), tint: entry.tint, for: entry.id)
        }
    }

    /// An entry that only styles a row this Mac lists itself. A row not
    /// listed here is left for later, and one styled here since the sync
    /// began keeps what it has.
    private func applyOverlay(_ entry: SharedLaneList.Lane, before: SharedLaneList.Lane?, now: SharedLaneList.Lane?) {
        guard lanes.contains(where: { $0.id == entry.id }) else { return }
        let unchanged: Bool
        switch (before, now) {
        case (nil, nil): unchanged = true
        case (let then?, let current?): unchanged = then.sameContent(as: current)
        default: unchanged = false
        }
        guard unchanged, now.map({ !entry.sameContent(as: $0) }) ?? true else { return }
        let had = now ?? SharedLaneList.Lane(id: entry.id, backendID: entry.backendID, overlay: true)
        if entry.title != had.title { takeName(entry) }
        if let section = entry.section, section != had.section { layout.move(entry.id, to: section) }
        if (entry.pinned == true) != (had.pinned == true) { layout.setPinned(entry.id, entry.pinned == true) }
        if entry.icon != had.icon || entry.tint != had.tint {
            setIcon(entry.icon.flatMap(LaneIcon.init), tint: entry.tint, for: entry.id)
        }
    }

    /// Put the lanes this Mac and the list both hold in the list's order,
    /// each into a place one of them already held, unless the order was
    /// changed here since the sync began. A row that came after the sync
    /// began (one this very apply added) is not a change of order, and a
    /// place saved for a row not listed yet is kept.
    private func applySharedOrder(_ list: SharedLaneList, captured: [SharedLaneList.Lane]) {
        // Rows the app lists itself that the list names (pinned, filed or styled ones) take their place from it too,
        // so a row sits at the same position in its group on every Mac.
        func ids(_ entries: [SharedLaneList.Lane]) -> [String] { entries.map(\.id) }
        let local = ids(SharedFoundIDs.localEntries(sharedLaneEntries(), selfName: agentHosts?.selfName))
        let before = ids(captured)
        let seen = Set(before), here = Set(local)
        guard local.filter(seen.contains) == before.filter(here.contains) else { return }
        let held = here
        let wanted = ids(list.lanes).filter(held.contains)
        guard wanted.count == local.count, wanted != local else { return }
        var all = layout.orderedIDs(orderedLanes)
        var next = wanted.makeIterator()
        for index in all.indices where held.contains(all[index]) { all[index] = next.next() ?? all[index] }
        let known = Set(all)
        var queue = all[...]
        var saved: [String] = []
        for id in layout.order {
            if known.contains(id) {
                if let place = queue.popFirst() { saved.append(place) }
            } else {
                saved.append(id)
            }
        }
        saved.append(contentsOf: queue)
        layout.order = saved
    }

    /// Take a lane closed on another Mac out of the sidebar. Only the
    /// terminal here ends; its session is never stopped.
    func removeSharedLane(_ id: AgentLane.ID) {
        guard let index = lanes.firstIndex(where: { $0.id == id }), lanes[index].isClosable else { return }
        restoredPending.remove(id)
        launchReattachPending.remove(id)
        selectionAwaiting.remove(id)
        reattachWaiting.removeValue(forKey: id)
        sessions[id]?.detach()
        sessions.removeValue(forKey: id)
        lanes.remove(at: index)
        if splitID == id { splitID = nil }
        if selectedID == id {
            let neighbour = lanes.indices.contains(index) ? lanes[index] : lanes.last
            selectedID = neighbour?.id
        }
        reconcileDetached()
    }

    // MARK: Restore snapshot

    /// How long after a change the restore snapshot is written, so a burst
    /// of changes (a restore, cycling through lanes) is one write.
    static let restoreDebounce: TimeInterval = 2
    private var restoreTimer: Timer?
    /// Lanes a restore added that have not been started yet.
    private var restoredPending: Set<AgentLane.ID> = []
    /// Off until the app has decided what to reopen at launch, so lanes set
    /// up before that never overwrite the snapshot it is about to read.
    private(set) var restoreSettled = false
    private var restoreFrozen = false
    private var lastWrittenRestore: LaneWorkspace??

    private func scheduleRestoreWrite() {
        guard restoreSettled, !restoreFrozen, configuration.workspaceFile != nil else { return }
        restoreTimer?.invalidate()
        let timer = Timer(timeInterval: Self.restoreDebounce, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.writeRestoreInBackground() }
        }
        timer.tolerance = Self.restoreDebounce * CadenceTimer.toleranceFraction
        RunLoop.main.add(timer, forMode: .common)
        restoreTimer = timer
    }

    /// Write the snapshot now, off the main thread, if it changed.
    func writeRestoreInBackground() {
        restoreTimer = nil
        guard !restoreFrozen, let url = configuration.workspaceFile else { return }
        let restore = currentRestore()
        if let last = lastWrittenRestore, last == restore { return }
        lastWrittenRestore = .some(restore)
        workspaces.restore = restore
        workspaceIO.async {
            // An unreadable file is left alone rather than replaced.
            guard var file = try? LaneWorkspaceFile.load(url) else { return }
            guard file.restore != restore else { return }
            file.restore = restore
            try? file.save(url)
        }
    }

    /// Whether a snapshot write is waiting out its debounce.
    var restoreWritePending: Bool { restoreTimer != nil }

    /// Wait for any snapshot write already queued, for tests.
    func flushWorkspaceWrites() { workspaceIO.sync {} }

    private func freezeRestore() {
        restoreFrozen = true
        restoreTimer?.invalidate()
        restoreTimer = nil
    }

    /// Bring back the lanes open at the last quit, each resuming its last
    /// conversation when started; or, failing that, the workspace marked to
    /// open at launch. Returns whether anything was added.
    @discardableResult
    public func restoreAtLaunch() -> Bool {
        defer {
            restoreSettled = true
            sharedLanes?.start()
            // Shared restore (its own switch, off): the open lanes come back by the coordinator's catch-up, which attaches
            // them with the attach-only line, so it starts now and not after the delay. This restore only brings back
            // rows, never terminals, so the two cannot both open a lane. With the switch off nothing here changes.
            if OpenLaneSync.sharedRestoreEnabled { startOpenLaneSync() }
            reattachOpenLanes()
        }
        reloadWorkspaces()
        if let restore = workspaces.restore, !restore.lanes.isEmpty {
            open(workspace: restore, resume: true, origin: .system)
            if configuration.reattachesOpenLanesAtLaunch, !OpenLaneSync.sharedRestoreEnabled {
                launchReattachPending = restoredPending.filter { id in
                    sessions[id].map { Self.attachesWhenFollowing($0.backend) } ?? false
                }
            }
            return true
        }
        if let launch = workspaces.launchWorkspace {
            open(workspace: launch, origin: .system)
            return true
        }
        return false
    }

    // MARK: Detached sessions

    /// Rows for sessions a backend found running with no row of their own,
    /// each shown under the row whose folder holds it (``detachedOwners``),
    /// else in the Detached group. They are not started until the person
    /// reattaches one, are left out of the restore snapshot and workspaces,
    /// and go when their session does. ``adopt(_:into:)`` makes one a lane
    /// of the person's own.
    @Published public private(set) var detachedIDs: Set<AgentLane.ID> = []

    /// Whether a row is a found session no row of the person's or the
    /// app's attaches, wherever the list shows it.
    public func isDetached(_ id: AgentLane.ID) -> Bool { detachedIDs.contains(id) }

    /// The row each found session is listed under, by the found row's id:
    /// the row whose folder holds the session's
    /// (``DetachedSessions/owner(of:among:backends:normalize:)``). A found
    /// row missing here is in the Detached group.
    @Published public private(set) var detachedOwners: [AgentLane.ID: AgentLane.ID] = [:]
    /// Paths as compared, kept because resolving one reads the disk.
    private var normalizedPaths: [String: String] = [:]
    /// The session ids the status feed showed last, to sweep again soon
    /// after one starts or ends rather than at the next ten-minute ask.
    private var seenStatusSessionIDs: Set<String> = []
    private(set) var lastSweep = Date.distantPast
    /// The first sweep since launch has come back. Later sweeps refresh the
    /// list quietly, so they never put the rows back into a loading state.
    /// The coordinator that shares which lanes are open between Macs; nil unless an app made one, so by default nothing here records.
    public var openLaneCoordinator: OpenLaneCoordinator?
    /// When the person last typed or clicked in a terminal here, for holding a synced selection back while they work.
    var lastUserInteraction: Date?
    var openLaneObservers: [NSObjectProtocol] = []
    var openLaneTimer: CadenceTimer?
    var openLaneSettingObserver: NSObjectProtocol?
    /// The setting as last acted on, so a defaults write that is not a change to it costs one comparison and nothing else.
    var openLaneLastSetting = false
    /// The saved copy is being read off the main thread before the coordinator is built.
    var openLaneStarting = false
    /// A lane's open-lane key, kept until what it was made from changes; see `openLaneKey(forLane:)`.
    struct OpenLaneKeyEntry { var lane: AgentLane; var registry: AgentHosts; var sessionName: String?; var key: OpenLaneKey? }
    var openLaneKeyCache: [AgentLane.ID: OpenLaneKeyEntry] = [:]
    /// How many keys were worked out rather than found held, for tests.
    var openLaneKeyResolutions = 0
    /// The operation that started each lane's current automatic view, so a late close ends only that view.
    var automaticViewOperations: [AgentLane.ID: OpenLaneOperation] = [:]
    /// What is known of each opted-in lane's tmux session and any check in flight; see `AgentLaneStore+EndedSession.swift`.
    var endWatches: [AgentLane.ID: EndWatch] = [:]
    /// Rows whose attach the network cut, waiting for their host (``beginNetworkReattach(_:)``).
    var networkDrops: [AgentLane.ID: NetworkDrop] = [:]
    /// When each row was last reattached after a drop, and at which step of the back-off.
    var lastNetworkReattach: [AgentLane.ID: (attempt: Int, at: Date)] = [:]
    /// How often a row on this Mac was reattached by itself lately, so an attach that keeps failing stops being retried.
    var localReattachRuns: [AgentLane.ID: (count: Int, at: Date)] = [:]
    /// The waits before asking a host again after a drop; the last one repeats while it does not answer.
    var networkRetryDelays: [TimeInterval] = [2, 5, 15, 30]
    var networkPathMonitor: NWPathMonitor?
    /// Stands in for asking a host, in tests.
    var hostListerForTests: ((String) async -> HostSessionListing?)?
    /// How a check of a tmux session is run; a test replaces it with one that runs nothing.
    var makeTmuxEndChecker: (String) -> TmuxEndChecker = { TmuxEndChecker(tmux: $0) }
    @Published private(set) var firstSweepFinished = false
    /// The shortest wait between sweeps the status feed asks for.
    static let liveSweepSpacing: TimeInterval = 20

    /// How often backends are asked for their sessions after launch. Each
    /// ask is at most one helper process per backend, one at a time.
    static let discoveryInterval: TimeInterval = 600
    /// How long after launch (or a backend registering) the first ask
    /// waits, so the app's own lanes and the restore are in first.
    static let firstDiscoveryDelay: TimeInterval = 0.5

    private var discoveryTimer: CadenceTimer?
    var sweepScheduled: Bool { discoveryKick != nil }
    private var discoveryKick: Task<Void, Never>?
    @Published private(set) var sweepingSessions = false
    /// Everything the last sweep found, kept so rows added later can claim
    /// their sessions without asking the backends again.
    private(set) var discovered: [DetachedSessions.Found] = []
    /// The agent session ids each row holds, as of the last status update,
    /// so a session a row attaches leaves Detached whatever it is named.
    private var heldSessionIDs: [AgentLane.ID: [String]] = [:]
    /// The Claude session each row owns by the bindings, by short id
    /// (``ownedSession(for:)``), as of the last status update. An owned
    /// session is the row's own and never also a found row.
    private(set) var ownedSessionIDs: [AgentLane.ID: DetachedSessions.OwnedSession] = [:]
    /// What the ledger files said at the last sweep (``Configuration/sessionLedger``).
    private(set) var ledger = SessionLedger()
    /// The live Claude session each row owns by the ledger, by short id: the
    /// row's own file first, then the file for its session name, then the
    /// one live session started for its lane name. Only sessions the status
    /// list or the last sweep shows running are here, so a row whose ledger
    /// id is stale keeps what it has.
    private(set) var ledgerSessions: [AgentLane.ID: DetachedSessions.OwnedSession] = [:]
    /// What each other Mac's ledger files and job records said at its last answer.
    private(set) var hostLedgers: [String: SessionLedger] = [:]
    /// The hosts whose latest answer could not say which lanes are bound.
    private(set) var bindingsFailing: Set<String> = []
    /// The session the person merged each row into (Merge Into), by short
    /// id. It outranks the bindings and the ledger.
    private(set) var mergedSessions: [AgentLane.ID: String] = [:]
    /// Sessions the person closed that keep running, hidden until they open
    /// one again: `id:<short id>` or `key:<found key>`, oldest first.
    private(set) var hiddenSessions: [String] = []
    /// When each hidden entry was hidden. An entry with no time was hidden long ago.
    private(set) var hiddenAt: [String: Date] = [:]
    /// When another Mac, or this one, closed each found row the shared list holds, by the id this Mac holds it under.
    private(set) var sharedHiddenAt: [String: Date] = [:]
    /// Whether a hidden session's polled status last said it needs the person, by found key. A poll carries the time
    /// it was read, not the time the state began, so only a change seen here counts.
    private var polledNeedsYou: [String: Bool] = [:]
    /// The found rows another Mac (or this one) hid through the shared list, by the ids this Mac holds them
    /// under. Read from the list at each sync and never saved here: when the list stops holding the hide, the
    /// row is listed again. It hides rows only; a session, a saved lane and a generated row are never touched.
    private(set) var sharedHiddenFound: Set<String> = []
    /// The owner each row's session resolved to (``SessionIdentity/resolve(_:)``).
    private(set) var resolvedOwners: [AgentLane.ID: DetachedSessions.OwnedSession] = [:]
    /// Each lane's other live sessions by short id: those started for the same
    /// lane name that the lane does not show first.
    private(set) var laneSiblings: [AgentLane.ID: [DetachedSessions.OwnedSession]] = [:]
    /// The found rows of those sessions, by lane.
    private(set) var siblingRows: [AgentLane.ID: [AgentLane.ID]] = [:]
    /// Lanes whose other sessions are listed under them; the rest are
    /// collapsed into the lane's Other Sessions menu.
    @Published private(set) var expandedSiblings: Set<AgentLane.ID> = []
    /// The rows a found row can be merged into: the Claude rows on this Mac
    /// whose folder holds the found session's. Worked out when found rows
    /// are placed, so a menu never reads the disk.
    private(set) var mergeTargets: [AgentLane.ID: [AgentLane.ID]] = [:]

    private func startDiscovery() {
        // Not stretched while the app is in the background: an app the person is not using is most of the time, and
        // its sweep is what asks the hosts again, so a four-fold back-off left a client's rows waiting up to 40 minutes.
        discoveryTimer = CadenceTimer(interval: Self.discoveryInterval, backoffFactor: 1) { [weak self] in
            self?.sweepForDetachedSessions()
        }
        sweepSoon()
    }

    /// One sweep a moment from now, however many times this is called, and
    /// no sooner than ``liveSweepSpacing`` after the last.
    private func sweepSoon() {
        guard discoveryKick == nil else { return }
        let wait = max(Self.firstDiscoveryDelay, Self.liveSweepSpacing - Date().timeIntervalSince(lastSweep))
        discoveryKick = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self else { return }
            self.discoveryKick = nil
            self.sweepForDetachedSessions()
        }
    }

    /// Ask every backend for its lane sessions now and update the Detached
    /// section. Skipped while the last sweep is still going.
    public func sweepForDetachedSessions() {
        guard configuration.findsDetachedSessions, !sweepingSessions else { return }
        seedFoundFromLiveSnapshot()
        sweepingSessions = true
        lastSweep = Date()
        refreshHostListingSoon()
        let backends = availableBackends
        let ledgerSource = configuration.sessionLedger
        Task { @MainActor [weak self] in
            var found: [DetachedSessions.Found] = []
            // One backend at a time, so the sweep holds at most one helper.
            for backend in backends {
                for session in await backend.discoverSessions() {
                    found.append(.init(backendID: backend.id, session: session))
                }
            }
            // The ledger files are read here, off the main actor, once a sweep.
            var read: SessionLedger?
            if let ledgerSource {
                read = await Task.detached(priority: .utility) { SessionLedger.read(ledgerSource) }.value
            }
            guard let self else { return }
            // A read that found nothing (a folder that could not be read, say)
            // never replaces a ledger that had something in it.
            if let read, !read.isEmpty || self.ledger.isEmpty { self.ledger = read }
            self.sweepingSessions = false
            self.firstSweepFinished = true
            self.lastDiscoveryFinishedAt = Date()
            self.received(found: found)
            self.displayedExporter?.changed()
        }
    }

    /// Take what a sweep found and match it against the rows.
    func received(found: [DetachedSessions.Found]) {
        discovered = found + hubFound
        // What the sweep found says which ledger sessions are running, and
        // the rows then own them before the found rows are matched.
        apply(statusFeed?.records ?? [])
        reconcileDetached()
        reattachOpenLanes()
        retireLiveHints()
        if reconsiderSoleLaneAfterSweep {
            reconsiderSoleLaneAfterSweep = false
            if isHomeShown, soleLane != nil { openSelectedOnShow(focus: false) }
        }
    }

    // MARK: Live snapshot

    /// What the outside watcher last wrote (``Configuration/liveSnapshotFile``),
    /// read at launch; nil once nothing from it is still on show.
    private(set) var liveSnapshot: LiveSessionSnapshot?
    /// The search text the sidebar and All Agents show, told by their views
    /// for the displayed export.
    var displayedSidebarSearch = "" {
        didSet { if displayedSidebarSearch != oldValue { displayedExporter?.changed() } }
    }
    var displayedHomeSearch = "" {
        didSet { if displayedHomeSearch != oldValue { displayedExporter?.changed() } }
    }
    /// When the last sweep for sessions came back.
    var lastDiscoveryFinishedAt: Date?
    var displayedExporter: DisplayedExporter?
    private(set) var liveSnapshotRead = false
    private var liveFoundSeeded = false

    /// The host a lane's session runs on, as the snapshot names hosts: the
    /// lane's session host when the hosts registry is known, else this Mac.
    func liveHost(for lane: AgentLane) -> String? {
        // A row that shows a session found on the hub runs there, whatever its backend.
        hubFoundHost(of: lane.id) ?? sessionHost(for: lane) ?? liveSelfName
    }

    /// This Mac's name in the hosts registry, as the snapshot lists it.
    var liveSelfName: String? { liveSelfNameOverride ?? liveRegistry?.selfName }
    /// The registry the live names come from.
    private var liveRegistry: AgentHosts? {
        listingHosts ?? configuration.hostSessions?.hosts ?? agentHosts ?? AgentHosts.loadCached()
    }
    /// For tests: this Mac's name without a hosts registry.
    var liveSelfNameOverride: String?

    /// Before the first sweep comes back, show the found sessions the
    /// snapshot lists on this Mac, in the app's scope, as the sweep will.
    /// Their rows have the ids the sweep's would, so they stay when it
    /// confirms them and go when it does not.
    private func seedFoundFromLiveSnapshot() {
        guard !liveFoundSeeded, !firstSweepFinished, discovered.isEmpty, let snapshot = liveSnapshot else { return }
        liveFoundSeeded = true
        let found = LiveSnapshotSeed.found(in: snapshot, selfName: liveSelfName,
                                           backends: availableBackends, scope: configuration.sessionScope)
        guard !found.isEmpty else { return }
        discovered = found
        reconcileDetached()
    }

    /// Settle each hint once its host has said what it runs. On this Mac
    /// the first sweep and the status feed take over, so the hint goes. For
    /// another host, its listing decides: a session it still lists keeps its
    /// hint, now current, and one it no longer lists loses it. A host that did
    /// not answer keeps its hints, marked stale, with when it was last seen.
    func retireLiveHints() {
        guard liveSnapshot != nil else { return }
        let selfName = liveSelfName
        var standing = false
        for session in sessions.values {
            guard var hint = session.liveHint else { continue }
            guard let host = hint.host, host != selfName, effectiveHostSessions != nil,
                  let hosts = listingHosts, HostSessions.askedHosts(hosts).contains(where: { $0.name == host }) else {
                if firstSweepFinished { session.liveHint = nil } else { standing = true }
                continue
            }
            if unknownHosts.contains(host) {
                if !hint.isStale { hint.isStale = true; session.liveHint = hint }
                standing = true
            } else if let listing = hostListings[host] {
                if hint.isListed(in: listing) {
                    if hint.isStale { hint.isStale = false; session.liveHint = hint }
                    standing = true
                } else {
                    session.liveHint = nil
                }
            } else {
                standing = true
            }
        }
        if !standing, firstSweepFinished { liveSnapshot = nil }
        objectWillChange.send()
    }

    /// Match the last sweep against the rows: add a Detached row for each
    /// session nothing attaches, and take away rows whose session has gone
    /// or now has a row of its own, unless they are attached here.
    private func reconcileDetached() {
        guard configuration.findsDetachedSessions else { return }
        enterPass()
        defer { leavePass() }
        resurfaceHidden()
        shareLocalHides()
        let rows = lanes.filter { !detachedIDs.contains($0.id) }
        // A session found on the hub is in scope as the hub's or as this Mac's own, as its backend's rule is asked.
        let inScope = configuration.sessionScope.map { scope in
            discovered.filter { found in
                guard hubFound.contains(found), let hub = found.session.host else {
                    return scope(found.session.directory, found.session.host)
                }
                return Self.countsAsHubSession(found.session, hub: hub) { scope($0.directory, $0.host) }
            }
        } ?? discovered
        // A found row for a session a row owns folds into that row, even when
        // it is open here: the row it folds into shows the same session.
        let owners = Dictionary(ownedSessionIDs.map { (($0.value.host ?? "") + "\u{1}" + $0.value.agentID, $0.key) },
                                uniquingKeysWith: { first, _ in first })
        for id in detachedIDs.sorted() {
            if let own = DetachedSessions.ownSession(ofLaneID: id), let owner = owners[(own.host ?? "") + "\u{1}" + own.id], owner != id,
               lanes.contains(where: { $0.id == owner }) {
                fold(foundRow: id, into: owner)
            }
        }
        let holders = rows.filter { !holdsNoBackgroundSession($0) }
        let held = heldSessionIDs.filter { id, _ in holders.contains { $0.id == id } }
        let unheld = DetachedSessions.unclaimed(inScope, lanes: holders, backends: backends, heldSessionIDs: held,
                                                ownedSessionIDs: ownedSessionIDs,
                                                exactHosts: Set(hubFound.compactMap(\.session.host)))
            .filter { !isHidden($0.session) && !sharedHiddenFound.contains(DetachedSessions.laneID($0)) }
        // A session one of another app's own lanes names is that app's: this app lists no found row for it, attached
        // here or not, so it never shows in two apps' sidebars. The other app's filters do not matter.
        // Decided from the apps' scope files, never from which apps are open: the rows an app lists are the same on every
        // Mac, and only the app that holds the terminal follows what runs.
        let heldByOtherApp = Set(discovered.filter { configuration.scopeRegistry?.isHeldByAnotherApp(directory: $0.session.directory) == true }
            .map(DetachedSessions.laneID))
        // One conversation is one row: a found session whose conversation another session that is running holds goes, and the
        // running one stays.
        let sharesRunning = Set(discovered.filter { duplicatesRunningConversation($0) }.map(DetachedSessions.laneID))
        let wanted = unheld.filter { !heldByOtherApp.contains(DetachedSessions.laneID($0)) && !sharesRunning.contains(DetachedSessions.laneID($0)) }
        let wantedIDs = Set(wanted.map(DetachedSessions.laneID))
        // An attached row stays when its session is no longer listed, but a hide another Mac recorded is the person's
        // choice, and applies to a row this Mac attached by itself as well.
        // A found row whose tmux session a row of the person's attaches as well is dropped, whatever its terminal does:
        // one app never holds two terminals on one session. The session keeps running, in the row that stays.
        for id in detachedIDs where !wantedIDs.contains(id)
            && (sessions[id]?.isAttached != true || sharedHiddenFound.contains(id) || duplicatesAttachedRow(id)
                || heldByOtherApp.contains(id) || sharesRunning.contains(id)) {
            removeDetachedRow(id)
        }
        let shared = DetachedSessions.sharedNames(wanted)
        // Until the hosts first say which lane owns which session, a found
        // row is not added: it could be a lane's own, and would go again.
        for found in wanted where backends[found.backendID] != nil
            && (!awaitingBindings(for: found) || lanes.contains { $0.id == DetachedSessions.laneID(found) }) {
            var lane = DetachedSessions.lane(for: found, sharesName: DetachedSessions.sharesName(found, in: shared))
            // A session found on the hub runs there: its row says so, so a stop reaches the hub and not this Mac.
            if hubFound.contains(found) { lane.host = found.session.host }
            if let index = lanes.firstIndex(where: { $0.id == lane.id }) {
                // A name another session took or gave up since the row was made.
                if detachedIDs.contains(lane.id), lanes[index].title != lane.title {
                    lanes[index].title = lane.title
                    sessions[lane.id]?.update(lane: lanes[index])
                }
                continue
            }
            guard !detachedIDs.contains(lane.id) else { continue }
            detachedIDs.insert(lane.id)
            lanes.append(lane)
            makeSession(for: lane)
        }
        placeDetached()
        apply(statusFeed?.records ?? [])
        if let presence = statusFeed?.presence { apply(presence: presence) }
    }

    /// Whether a found Claude background session shares its conversation with another listed session that is running while
    /// it is not: the conversation belongs to the running one's row.
    func duplicatesRunningConversation(_ found: DetachedSessions.Found) -> Bool {
        guard let short = found.session.agentID, found.session.kind != TmuxLaneSessions.kind else { return false }
        // The job records of the Mac the session runs on: this Mac's, or the ledger that Mac sent with its listing.
        let host = found.session.host
        guard let source = host.map({ hostLedgers[$0] }) ?? ledger, let job = source.jobs[short], job.state != "running",
              let key = job.resumeID ?? job.sessionID else { return false }
        return source.jobs.values.contains { other in
            other.short != short && other.state == "running" && (other.resumeID ?? other.sessionID) == key
                && isLive(.init(host: host, agentID: other.short))
        }
    }

    /// Whether one of another app's own lanes names this session: the same agent session id (either form), or the same
    /// tmux session name for a tmux session, on the same host. Never a folder or a title.
    static func namedByAnotherAppsLane(_ session: DiscoveredSession, lanes: [DisplayedExport.Row]) -> Bool {
        guard !lanes.isEmpty else { return false }
        var ids = Set<String>()
        for id in [session.agentID, session.sessionID] {
            if let id, !id.isEmpty { ids.formUnion(AttachIdentity.forms(of: id)) }
        }
        let tmuxName = session.kind == TmuxLaneSessions.kind ? session.name : nil
        return lanes.contains { row in
            guard sameHost(row.host, session.host) else { return false }
            for id in [row.sessionID, row.attachedSessionID] {
                if let id, !id.isEmpty, !ids.isDisjoint(with: AttachIdentity.forms(of: id)) { return true }
            }
            if let tmuxName, let name = row.sessionName, name == tmuxName { return true }
            return false
        }
    }

    /// The tmux session name a row attaches, when its backend or the row itself gives one.
    private func attachedTmuxName(of lane: AgentLane) -> String? {
        guard let backend = backends[lane.backendID], backend.keepsRunningWhenDetached,
              let name = lane.sessionName ?? backend.sessionName(for: lane), !name.isEmpty else { return nil }
        return name
    }

    /// Whether a found row attaches a tmux session that another row here, not found, attaches too: the same name on the
    /// same host.
    private func duplicatesAttachedRow(_ id: AgentLane.ID) -> Bool {
        guard let found = lanes.first(where: { $0.id == id }) else { return false }
        // A found Claude background row beside an attached row that holds the same session by id: one session, one row,
        // and one terminal, whichever Mac's sweep listed it first.
        if let item = discovered.first(where: { DetachedSessions.laneID($0) == id }), let agent = item.session.agentID,
           item.session.kind != TmuxLaneSessions.kind {
            for other in lanes where other.id != id && !detachedIDs.contains(other.id) {
                guard sessions[other.id]?.isAttached == true else { continue }
                if let owned = ownedSession(for: other)?.agentID, DetachedSessions.sameSession(owned, agent) { return true }
                if let saved = other.agentSessionID, DetachedSessions.sameSession(saved, agent) { return true }
            }
            return false
        }
        guard let name = attachedTmuxName(of: found) else { return false }
        // A found row's host is its session's own; the row's `host` is only set for sessions found on the hub.
        let host = discovered.first { DetachedSessions.laneID($0) == id }?.session.host ?? found.host
        // On a client a session found on the hub is the same one a row with no host attaches there, since in the
        // shared list no host is the hub: the row's place is where its session runs, not its saved host.
        let onHub = hubFoundRowIDs.contains(id) ? host : nil
        return lanes.contains { other in
            other.id != id && !detachedIDs.contains(other.id) && sessions[other.id]?.isAttached == true
                && (other.host == host || (onHub != nil && sessionHost(for: other) == onHub))
                && attachedTmuxName(of: other) == name
        }
    }

    /// Work out which row each found session is listed under. A found row
    /// whose session the last sweep no longer lists (one attached here)
    /// keeps the row it had.
    private func placeDetached() {
        guard configuration.placesDetachedSessions, !detachedIDs.isEmpty else {
            if !detachedOwners.isEmpty { detachedOwners = [:] }
            return
        }
        let rows = lanes.filter { !detachedIDs.contains($0.id) }
        var found: [AgentLane.ID: DetachedSessions.Found] = [:]
        for item in discovered { found[DetachedSessions.laneID(item)] = found[DetachedSessions.laneID(item)] ?? item }
        let rowIDs = Set(rows.map(\.id))
        var owners: [AgentLane.ID: AgentLane.ID] = [:]
        for id in detachedIDs {
            if let item = found[id] {
                owners[id] = DetachedSessions.owner(of: item.session, among: rows, backends: backends,
                                                    hub: isClientOfHub ? agentHosts?.hub?.name : nil,
                                                    normalize: normalizedPath)
            } else if let kept = detachedOwners[id], rowIDs.contains(kept) {
                owners[id] = kept
            }
        }
        if owners != detachedOwners { detachedOwners = owners }
        placeMergeTargets(rows: rows)
    }

    /// The rows each found Claude session on this Mac could be merged into.
    private func placeMergeTargets(rows: [AgentLane]) {
        let tooBroad: Set<String> = ["/", normalizedPath(FileManager.default.homeDirectoryForCurrentUser.path)]
        let candidates: [(id: AgentLane.ID, root: String)] = rows.compactMap { lane in
            guard lane.host == nil, let folder = lane.directory, let backend = backends[lane.backendID],
                  DetachedSessions.laneHost(backend) == nil, DetachedSessions.runsClaude(backend) else { return nil }
            let root = normalizedPath(folder.path)
            return tooBroad.contains(root) ? nil : (lane.id, root)
        }
        var targets: [AgentLane.ID: [AgentLane.ID]] = [:]
        for id in detachedIDs {
            guard DetachedSessions.ownSession(ofLaneID: id)?.host == nil, DetachedSessions.ownAgentID(ofLaneID: id) != nil,
                  let folder = lanes.first(where: { $0.id == id })?.directory else { continue }
            let path = normalizedPath(folder.path)
            let ids = candidates.filter { path == $0.root || path.hasPrefix($0.root + "/") }.map(\.id)
            if !ids.isEmpty { targets[id] = ids }
        }
        if targets != mergeTargets { mergeTargets = targets }
        var siblingIDs: [AgentLane.ID: [AgentLane.ID]] = [:]
        for (owner, shorts) in laneSiblings {
            let ids = detachedIDs.filter { id in
                DetachedSessions.ownSession(ofLaneID: id).map { own in shorts.contains { $0.host == own.host && $0.agentID == own.id } } ?? false
            }.sorted()
            if !ids.isEmpty { siblingIDs[owner] = ids }
        }
        if siblingIDs != siblingRows { siblingRows = siblingIDs }
    }

    /// Show or hide a lane's other sessions in the list. Hidden, they are
    /// reached from the lane's Other Sessions menu, and a row that is open
    /// stays in the list.
    func setSiblingsExpanded(_ expanded: Bool, for lane: AgentLane.ID) {
        if expanded { expandedSiblings.insert(lane) } else { expandedSiblings.remove(lane) }
        defaults.set(expandedSiblings.sorted(), forKey: keys.expandedSiblings)
        objectWillChange.send()
    }

    /// The found rows kept out of the list because their lane's other
    /// sessions are collapsed.
    private var collapsedSiblingRows: Set<AgentLane.ID> {
        var hidden = Set<AgentLane.ID>()
        for (owner, ids) in siblingRows where !expandedSiblings.contains(owner) {
            for id in ids where id != selectedID && id != splitID && sessions[id]?.isAttached != true { hidden.insert(id) }
        }
        return hidden
    }

    private func normalizedPath(_ path: String) -> String {
        if let known = normalizedPaths[path] { return known }
        let normalized = LaneStatusMatch.normalizedPath(path)
        normalizedPaths[path] = normalized
        return normalized
    }

    /// Sweep soon when the status feed shows a session no row holds and the
    /// last sweep did not find, or loses one the last sweep found, so a
    /// session started or ended elsewhere shows up or goes within seconds.
    private func noticeStatusSessions(_ records: [LaneStatus]) {
        guard configuration.findsDetachedSessions else { return }
        let ids = Set(records.compactMap(\.sessionID).filter { !$0.isEmpty })
        guard ids != seenStatusSessionIDs else { return }
        let fresh = ids.subtracting(seenStatusSessionIDs), gone = seenStatusSessionIDs.subtracting(ids)
        seenStatusSessionIDs = ids
        let found = discovered.compactMap(\.session.sessionID)
        let held = heldSessionIDs.values.flatMap { $0 }
        func known(_ id: String) -> Bool {
            found.contains { DetachedSessions.sameSession(id, $0) } || held.contains { DetachedSessions.sameSession(id, $0) }
        }
        let started = fresh.contains { !known($0) }
        let ended = gone.contains { id in found.contains { DetachedSessions.sameSession(id, $0) } }
        if started || ended { sweepSoon() }
    }

    /// Drop sessions a lane's row attached from the last sweep, once the
    /// lane has stopped them, so they are not listed again before the next.
    func forgetDiscovered(claimedBy lane: AgentLane, backend: any LaneBackend) {
        discovered.removeAll { $0.backendID == lane.backendID && DetachedSessions.claims(lane, backend: backend, $0.session) }
    }

    // MARK: Sessions a row owns by the ledger

    /// Work out which running Claude session each row owns by the ledger
    /// files (read at the last sweep): the row's own file, then the file
    /// for its session name, then the one running session started for its
    /// lane name. Rows with a binding or a merge keep that. A session two
    /// rows would own goes to the one with the stronger file, and rows that
    /// tie are settled by ``SessionIdentity/resolve(_:)``. Nothing here touches the disk.
    private func refreshLedgerSessions(records: [LaneStatus]) {
        defer { resolveOwners() }
        guard !ledger.isEmpty || !hostLedgers.isEmpty || !ledgerSessions.isEmpty else { return }
        // Running sessions by host (nil is this Mac) and short id.
        var live = Set<String>()
        func key(_ host: String?, _ id: String) -> String { (host ?? "") + "\u{1}" + id }
        for record in records where record.state != .ended { if let id = record.agentID { live.insert(key(nil, id)) } }
        for item in discovered where item.session.kind == ClaudeBackgroundLaneBackend.kind {
            if let id = item.session.agentID { live.insert(key(item.session.host, id)) }
        }
        for (host, listing) in hostListings where host != listingHosts?.selfName {
            for record in listing.claude where record.state != .ended { if let id = record.agentID { live.insert(key(host, id)) } }
        }
        var claims: [String: [(lane: AgentLane.ID, owned: DetachedSessions.OwnedSession, rank: Int)]] = [:]
        var siblings: [AgentLane.ID: [DetachedSessions.OwnedSession]] = [:]
        var next: [AgentLane.ID: DetachedSessions.OwnedSession] = [:]
        for lane in lanes where !detachedIDs.contains(lane.id) && mergedSessions[lane.id] == nil {
            guard let backend = backends[lane.backendID], DetachedSessions.runsClaude(backend),
                  boundSession(for: lane) == nil, let place = ledgerPlace(for: lane, backend: backend) else { continue }
            // A host that has not answered, has sent no ledger, has not yet said
            // which lanes are bound (when the app has a bindings command), or
            // whose running sessions are not known says nothing: the grouping
            // it last gave stands, and nothing moves.
            guard let source = place.host == nil ? ledger : hostLedgers[place.host!],
                  !(place.host.map { unknownHosts.contains($0) } ?? false),
                  bindingsAllowLedger(host: place.host), sessionsKnown(on: place.host, records: records) else {
                if let held = ledgerSessions[lane.id] { next[lane.id] = held }
                if let held = laneSiblings[lane.id] { siblings[lane.id] = held }
                continue
            }
            let name = DetachedSessions.laneName(lane, backend: backend)
            func isLive(_ short: String) -> Bool { live.contains(key(place.host, short)) }
            var pick = source.claim(laneID: lane.id, name: name)
            if pick == nil, let name {
                let shorts = source.jobs(forLaneName: name).map(\.short).filter(isLive)
                if shorts.count == 1 { pick = (shorts[0], .job) }
            }
            guard var pick, isLive(pick.short) else { continue }
            // A lane started more than once has several sessions. It shows
            // the one with the most to show, never an empty one over one with
            // history, and keeps the one it has while it is open here.
            if pick.source != .job, let name {
                let group = Array(Set([pick.short] + source.jobs(forLaneName: name).map(\.short).filter(isLive)))
                if group.count > 1 {
                    var primary = source.primary(of: group) ?? pick.short
                    if sessions[lane.id]?.isAttached == true, let held = ledgerSessions[lane.id], held.host == place.host,
                       group.contains(held.agentID) { primary = held.agentID }
                    siblings[lane.id] = group.filter { $0 != primary }.sorted().map { .init(host: place.host, agentID: $0) }
                    pick.short = primary
                }
            }
            let rank = pick.source == .byLane ? 0 : pick.source == .name ? 1 : 2
            let owned = DetachedSessions.OwnedSession(host: place.host, agentID: pick.short)
            claims[key(place.host, pick.short), default: []].append((lane.id, owned, rank))
        }
        for list in claims.values {
            let best = list.map(\.rank).min() ?? 0
            // Rows that tie both name the session; ``SessionIdentity/resolve(_:)``
            // lets one of them keep it.
            for claim in list where claim.rank == best { next[claim.lane] = claim.owned }
        }
        if next != ledgerSessions { ledgerSessions = next }
        let kept = siblings.filter { next[$0.key] != nil }
        if kept != laneSiblings { laneSiblings = kept }
    }

    /// Whether a ledger may choose an owner on `host` (nil is this Mac): not
    /// while the app has a bindings command and that host's bindings have not
    /// been read successfully, because a lane the bindings would tie to a
    /// session is not yet told from a lane that has none. Hosts with no
    /// bindings command are always allowed.
    func bindingsAllowLedger(host: String?) -> Bool {
        guard let config = effectiveHostSessions, config.bindingsCommand?.isEmpty == false else { return true }
        let key = host ?? (listingHosts?.selfName ?? "")
        return knownBindings[key] != nil && !bindingsFailing.contains(key)
    }

    /// Whether the running sessions on `host` are known: some session of its
    /// is listed. A list that came back empty may be a list that failed (the
    /// ask hides errors), so it never makes a session count as gone.
    private func sessionsKnown(on host: String?, records: [LaneStatus]) -> Bool {
        if let host {
            return hostListings[host]?.claude.contains { $0.state != .ended } == true
        }
        return records.contains(where: \.isPolled) || discovered.contains { $0.session.host == nil && $0.session.kind == ClaudeBackgroundLaneBackend.kind }
    }

    /// The Macs whose last good ledger grouping is being kept because they
    /// have not answered lately.
    var staleLedgerHosts: Set<String> { Set(hostLedgers.keys).intersection(unknownHosts) }

    /// The Mac whose ledger a lane's session is on (nil for this one), when
    /// it can be told: through the hosts registry, else only a lane that
    /// runs here.
    private func ledgerPlace(for lane: AgentLane, backend: any LaneBackend) -> (host: String?, Void)? {
        if let hosts = listingHosts {
            guard let found = sessionHost(for: lane) else { return nil }
            return (found == hosts.selfName ? nil : found, ())
        }
        guard lane.host == nil, DetachedSessions.laneHost(backend) == nil else { return nil }
        return (nil, ())
    }

    /// Fold a found row into the row that owns its session: the owner keeps
    /// its own section, place, pin and name (and takes the found row's name
    /// when it has none), the selection moves to it, and the found row, its
    /// saved style and its entry in the shared list go. Nothing running is
    /// stopped; a terminal open on the found row is closed here, and the
    /// owner shows the same session.
    private func fold(foundRow id: AgentLane.ID, into owner: AgentLane.ID) {
        guard detachedIDs.contains(id), id != owner else { return }
        let queued = sessions[id]?.titleSync.pending
        // The found row's queued name was for the session its own id names, and
        // goes on only to an owner that holds that exact session in the same place.
        let foundShort = DetachedSessions.ownAgentID(ofLaneID: id)
        var sameSession = false
        if let ownerLane = lanes.first(where: { $0.id == owner }), let foundLane = lanes.first(where: { $0.id == id }),
           let foundShort {
            sameSession = (ownerLane.agentSessionID ?? ownedSession(for: ownerLane)?.agentID) == foundShort
                && samePlace(foundLane, ownerLane)
        }
        if let name = layout.names[id], layout.names[owner] == nil {
            setName(owner, to: name)
            // Its queued rename is for the session the owner now shows too.
            if queued == name, sameSession, let ownerSession = sessions[owner] {
                ownerSession.titleSync.rowRenamed(to: name)
                saveTitleSync(owner)
            }
        }
        if queued != nil, !(sameSession && layout.names[owner] == layout.names[id]) {
            sessions[owner]?.showRenameNotice("A rename queued on a row that was folded in was not kept")
        }
        let wasSelected = selectedID == id
        if wasSelected { selectedID = owner }
        if splitID == id { splitID = owner }
        forgetStyle(of: id)
        if wasSelected { open(owner, focus: false, origin: .system) }
        removeDetachedRow(id)
        displayedExporter?.changed()
    }

    /// Take away what the person set on a row that has gone, here and in
    /// the shared list.
    private func forgetStyle(of id: AgentLane.ID) {
        layout.names.removeValue(forKey: id)
        layout.icons.removeValue(forKey: id)
        layout.tints.removeValue(forKey: id)
        layout.pinned.remove(id)
        layout.assignments.removeValue(forKey: id)
        layout.order.removeAll { $0 == id }
        if styledOverlays.remove(id) != nil {
            let shared = SharedFoundIDs.shared(id, selfName: agentHosts?.selfName)
            sharedLanes?.closed(shared)
            // An entry an older build wrote for the same row goes too, so it cannot style the row again.
            if shared != id { sharedLanes?.closed(id) }
        }
    }

    // MARK: Hidden sessions

    private static let hiddenLimit = 500

    /// Whether the person closed this session's row and has not opened it since.
    private func isHidden(_ session: DiscoveredSession) -> Bool {
        guard !hiddenSessions.isEmpty else { return false }
        if hiddenSessions.contains("key:" + session.key) { return true }
        return session.agentID.map { hiddenSessions.contains(Self.hiddenID(host: session.host, id: $0)) } ?? false
    }

    /// A hidden session's entry: its short id on this Mac, and on another
    /// Mac the host as well, so one id on two Macs is two sessions.
    static func hiddenID(host: String?, id: String) -> String {
        "id:" + (host.map { $0 + "\u{1}" } ?? "") + id
    }

    private func hide(_ entries: [String], at time: Date = Date()) {
        var list = hiddenSessions
        for entry in entries {
            if !list.contains(entry) { list.append(entry) }
            hiddenAt[entry] = time
        }
        if list.count > Self.hiddenLimit { list.removeFirst(list.count - Self.hiddenLimit) }
        storeHidden(list)
    }

    /// For tests: set the hidden list and its times, as an older build's defaults would hold them.
    func setHiddenForTests(_ list: [String], times: [String: Date]) {
        hiddenAt = times
        storeHidden(list)
    }

    /// Keep the hidden list, and the times of the entries still on it.
    private func storeHidden(_ list: [String]) {
        let listed = Set(list)
        hiddenAt = hiddenAt.filter { listed.contains($0.key) }
        defaults.set(hiddenAt.mapValues { $0.timeIntervalSince1970 }, forKey: keys.hiddenAt)
        guard list != hiddenSessions else { return }
        hiddenSessions = list
        defaults.set(list, forKey: keys.hiddenSessions)
    }

    /// When a session was last hidden: the newest of its entries' times, or long ago for an entry with none, and
    /// the time of the shared list's close of its found row.
    private func hiddenTime(of item: DetachedSessions.Found) -> Date {
        var entries = ["key:" + item.session.key]
        if let id = item.session.agentID { entries.append(Self.hiddenID(host: item.session.host, id: id)) }
        var time = Date.distantPast
        for entry in entries where hiddenSessions.contains(entry) { time = max(time, hiddenAt[entry] ?? .distantPast) }
        if let closed = sharedHiddenAt[DetachedSessions.laneID(item)], sharedHiddenFound.contains(DetachedSessions.laneID(item)) {
            time = max(time, closed)
        }
        return time
    }

    /// A hidden or closed session whose status turned to needing the person after it was hidden is listed again as
    /// a found row, once, and is off the hidden list. A session that already needed the person when it was hidden
    /// stays hidden until a newer need. Sessions are matched by their exact id (or a tmux session's exact name),
    /// never by a title.
    @discardableResult
    private func resurfaceHidden() -> Bool {
        guard !hiddenSessions.isEmpty || !sharedHiddenFound.isEmpty else { return false }
        var again = false
        for item in discovered {
            let foundID = DetachedSessions.laneID(item)
            let sharedHidden = sharedHiddenFound.contains(foundID)
            guard sharedHidden || isHidden(item.session) else { continue }
            let session = item.session
            let records = session.host.map { hostStatus[$0]?.records ?? [] } ?? (statusFeed?.records ?? [])
            let mine = records.filter { record in
                if let agent = session.agentID, record.agentID == agent { return true }
                if let id = session.sessionID, record.sessionID == id { return true }
                return session.kind == TmuxLaneSessions.kind && record.lane == session.name
            }
            let hook = mine.filter { !$0.isPolled }.max { $0.updatedAt < $1.updatedAt }
            let record = hook ?? mine.max { $0.updatedAt < $1.updatedAt }
            guard let record else { continue }
            let needsYou = record.state == .waitingForInput || record.state == .permissionRequested
            let since = hiddenTime(of: item)
            var turned = false
            if record.isPolled {
                let before = polledNeedsYou[session.key]
                polledNeedsYou[session.key] = needsYou
                turned = needsYou && before == false && Date() > since
            } else {
                turned = needsYou && record.updatedAt > since
            }
            guard turned else { continue }
            polledNeedsYou[session.key] = nil
            showAgain(item)
            again = true
        }
        return again
    }

    /// Found rows another Mac opened again: their close left the list, so this Mac's own hide of the session goes too,
    /// or it would be written back. A close that left only because it grew old is not an opening, and stays.
    private func forgetHidesReopenedElsewhere(_ reopened: Set<String>, closedAt: [String: Date]) {
        guard !reopened.isEmpty, !hiddenSessions.isEmpty else { return }
        let aging = SharedLaneList.now().addingTimeInterval(-(SharedLaneList.foundTombstoneLifetime - 24 * 60 * 60))
        var gone = Set<String>()
        for item in discovered where reopened.contains(DetachedSessions.laneID(item)) {
            if let at = closedAt[DetachedSessions.laneID(item)], at < aging { continue }
            gone.insert("key:" + item.session.key)
            if let id = item.session.agentID { gone.insert(Self.hiddenID(host: item.session.host, id: id)) }
        }
        guard !gone.isEmpty else { return }
        storeHidden(hiddenSessions.filter { !gone.contains($0) })
    }

    /// A found session hidden only on this Mac (by a build from before hides were shared, or by closing the row that
    /// held it) is closed in the shared list as well, so every Mac hides its row. Only once the list has been read, so
    /// a close it already holds is not written again, and never for one this Mac is reopening.
    private func shareLocalHides(listRead: Bool = false) {
        guard !hiddenSessions.isEmpty, let sync = sharedLanes, listRead || sync.appliedOnce else { return }
        let selfName = agentHosts?.selfName
        var wrote = false
        for item in discovered where isHidden(item.session) {
            let foundID = DetachedSessions.laneID(item)
            let shared = SharedFoundIDs.shared(foundID, selfName: selfName)
            guard !sharedHiddenFound.contains(foundID), sync.pendingClosed[shared] == nil,
                  !sync.pendingReopened.contains(shared) else { continue }
            sync.closed(shared)
            wrote = true
        }
        if wrote { sync.localChanged() }
    }

    private func resurfaceAndReconcile() {
        if resurfaceHidden() { reconcileDetached() }
    }

    /// Take a session off the hidden list and the shared list's closes, so its found row is listed.
    private func showAgain(_ item: DetachedSessions.Found) {
        let foundID = DetachedSessions.laneID(item)
        var gone: Set<String> = ["key:" + item.session.key]
        if let id = item.session.agentID { gone.insert(Self.hiddenID(host: item.session.host, id: id)) }
        storeHidden(hiddenSessions.filter { !gone.contains($0) })
        if sharedHiddenFound.remove(foundID) != nil || sharedHiddenAt[foundID] != nil {
            sharedHiddenAt[foundID] = nil
            reopenSharedFound(foundID)
            sharedLanes?.localChanged()
        }
    }

    /// Tell the list a found row's hide is undone. On a client, a row on the hub may also be closed under its id from
    /// before the Mac's name was part of it, which the list is told to forget as well.
    private func reopenSharedFound(_ foundID: String) {
        let shared = SharedFoundIDs.shared(foundID, selfName: agentHosts?.selfName)
        sharedLanes?.reopened(shared)
        if let hub = agentHosts?.hub?.name, hub != agentHosts?.selfName, let legacy = SharedFoundIDs.legacyID(shared, hub: hub) {
            sharedLanes?.reopened(legacy)
        }
    }

    /// The person opened a row on this session: it is no longer hidden, here or, for a found row hidden through
    /// the shared list, on any Mac.
    func unhide(_ lane: AgentLane) {
        guard !hiddenSessions.isEmpty || !sharedHiddenFound.isEmpty else { return }
        var ids = Set<String>()
        if let id = lane.agentSessionID { ids.insert(Self.hiddenID(host: lane.host, id: id)) }
        if let full = lane.agentConversationID { ids.insert(Self.hiddenID(host: lane.host, id: String(full.prefix(8)))) }
        if let own = DetachedSessions.ownSession(ofLaneID: lane.id) { ids.insert(Self.hiddenID(host: own.host, id: own.id)) }
        // The found rows for this session whose hide the list holds: the list is told they are open again.
        for item in discovered {
            let foundID = DetachedSessions.laneID(item)
            guard sharedHiddenFound.contains(foundID) || isHidden(item.session) else { continue }
            let byID = item.session.agentID.map { ids.contains(Self.hiddenID(host: item.session.host, id: $0)) } ?? false
            let byName = lane.sessionName == item.session.name && lane.host == item.session.host
            guard byID || byName else { continue }
            sharedHiddenFound.remove(foundID)
            reopenSharedFound(foundID)
            sharedLanes?.localChanged()
        }
        let kept = hiddenSessions.filter { entry in
            if entry.hasPrefix("id:") { return !ids.contains(entry) }
            let parts = entry.dropFirst(4).split(separator: "\u{1}", omittingEmptySubsequences: false).map(String.init)
            guard let last = parts.last else { return true }
            // A row on another Mac undoes the hide of that Mac's session of the same name, as a local one does here.
            let sameHost = lane.host == nil || (parts.count >= 3 && parts[parts.count - 2] == lane.host)
            return !(lane.sessionName == last && sameHost)
        }
        guard kept != hiddenSessions else { return }
        storeHidden(kept)
    }

    /// Hide the sessions a row closed here attaches, so they do not come
    /// back as found rows while they keep running.
    private func hideSessions(of lane: AgentLane, backend: (any LaneBackend)?) {
        var entries: [String] = []
        if let owned = ownedSession(for: lane) { entries.append(Self.hiddenID(host: owned.host, id: owned.agentID)) }
        if let id = lane.agentSessionID, HostSessions.isValidAgentID(id) { entries.append(Self.hiddenID(host: lane.host, id: id)) }
        entries += attachedSessionEntries(of: lane, backend: backend)
        if let backend {
            // Only the session the row itself attached or was bound to, by id or by its own name and host: a session
            // that merely sits in the row's folder is not the row's, and stays listed.
            for item in discovered where item.backendID == lane.backendID
                && DetachedSessions.claims(lane, backend: backend, item.session, byFolder: false) {
                entries.append("key:" + item.session.key)
                if let id = item.session.agentID { entries.append(Self.hiddenID(host: item.session.host, id: id)) }
            }
        }
        hide(entries)
    }

    /// The entries for the sessions the row's own terminal is attached to, which the row may not have recorded yet: the
    /// Claude session its backend resolves by the exact id it knows or its start printed, the one its own status record
    /// names when that record is bound to it by id, and the tmux session its presence was found under by name. Without
    /// them a row closed before its binding settled would come back as a found row while its session keeps running.
    func attachedSessionEntries(of lane: AgentLane, backend: (any LaneBackend)?) -> [String] {
        var entries: [String] = []
        if let claude = backend as? ClaudeBackgroundLaneBackend, let id = claude.attachID(for: lane) {
            entries.append(Self.hiddenID(host: lane.host, id: id))
        }
        if let session = sessions[lane.id] {
            // What the row's own terminal attached, under whichever backend it was found.
            if let id = session.attachedClaudeID, HostSessions.isValidAgentID(id) { entries.append(Self.hiddenID(host: lane.host, id: id)) }
            if isBoundBySession(session), let id = session.record?.agentID, HostSessions.isValidAgentID(id), session.record?.isPolled == true {
                entries.append(Self.hiddenID(host: lane.host, id: id))
            }
            if let backend, backend.keepsRunningWhenDetached, session.isPresentByName, let name = session.presenceName,
               DetachedSessions.isTmuxLane(backend) {
                entries.append("key:" + [TmuxLaneSessions.kind, DetachedSessions.laneHost(backend) ?? lane.host ?? "", name].joined(separator: "\u{1}"))
            }
        }
        return entries
    }

    /// Close a found row: it is hidden, its terminal here ends, and its
    /// session keeps running, listed again only once the person opens it.
    private func closeFound(_ id: AgentLane.ID) {
        var entries: [String] = []
        if let own = DetachedSessions.ownSession(ofLaneID: id) { entries.append(Self.hiddenID(host: own.host, id: own.id)) }
        if let item = discovered.first(where: { DetachedSessions.laneID($0) == id }) {
            entries.append("key:" + item.session.key)
            if let agent = item.session.agentID { entries.append(Self.hiddenID(host: item.session.host, id: agent)) }
        } else if let name = lanes.first(where: { $0.id == id })?.sessionName {
            entries.append("key:" + ["tmux", "", name].joined(separator: "\u{1}"))
        }
        hide(entries)
        // Every other Mac hides the same row. Only the row: the session keeps running and nothing is stopped.
        sharedLanes?.closed(SharedFoundIDs.shared(id, selfName: agentHosts?.selfName))
        sharedLanes?.localChanged()
        removeDetachedRow(id)
        placeDetached()
        displayedExporter?.changed()
        objectWillChange.send()
    }

    // MARK: Merge Into

    /// Point a saved row at the session of a found row, for the case the
    /// matching could not settle. The found row folds into it; the session
    /// the row had is never stopped, and is listed again (or reached from
    /// Open Past Session…) now that nothing owns it. An open terminal of the
    /// row moves to the new session.
    public func merge(_ foundID: AgentLane.ID, into laneID: AgentLane.ID) {
        guard detachedIDs.contains(foundID), mergeTargets[foundID]?.contains(laneID) == true,
              let short = DetachedSessions.ownAgentID(ofLaneID: foundID),
              let index = lanes.firstIndex(where: { $0.id == laneID }),
              let foundLane = lanes.first(where: { $0.id == foundID }) else { return }
        let full = foundLane.agentConversationID
            ?? discovered.first(where: { DetachedSessions.laneID($0) == foundID })?.session.sessionID
        mergedSessions[laneID] = short
        defaults.set(mergedSessions, forKey: keys.mergedSessions)
        // A record matched by folder proves nothing about which conversation the row
        // had: only the one the row learned for its own id, or a record it is bound
        // to by id on a Mac that is confirmed.
        var oldConversation = lanes[index].agentConversationID
        if oldConversation == nil, let held = sessions[laneID], isBoundBySession(held), recordMac(of: held) != .unknown {
            oldConversation = held.record?.sessionID
        }
        lanes[index].agentSessionID = short
        lanes[index].agentConversationID = full.flatMap { ClaudeBackgroundLaneBackend.isValidConversationID($0) ? $0 : nil }
        sessions[laneID]?.update(lane: lanes[index])
        // The same conversation under a new short id keeps its queued rename;
        // another conversation does not. Either way, before anything reattaches.
        let newConversation = lanes[index].agentConversationID
        rowSessionChanged(laneID, Self.sameConversation(oldConversation, newConversation) ? .sameConversation : .another)
        unhide(lanes[index])
        syncSessionHolders()
        fold(foundRow: foundID, into: laneID)
        if let session = sessions[laneID], session.isAttached { reattach(laneID, origin: .system) }
        apply(statusFeed?.records ?? [])
        reconcileDetached()
        objectWillChange.send()
    }

    private func removeDetachedRow(_ id: AgentLane.ID) {
        guard detachedIDs.remove(id) != nil else { return }
        sessions[id]?.detach()
        sessions.removeValue(forKey: id)
        lanes.removeAll { $0.id == id }
        if splitID == id { splitID = nil }
        if selectedID == id { selectedID = displayOrder.first?.id }
    }

    /// Make a Detached row a lane of the person's own: it moves to `section`
    /// (nil for none), attaches here in the background if it is not already,
    /// and from then on is kept like any lane they opened, so the restore
    /// snapshot and workspaces record it with its session's name.
    public func adopt(_ id: AgentLane.ID, into section: String?, attach: Bool = true) {
        guard detachedIDs.contains(id), let index = lanes.firstIndex(where: { $0.id == id }),
              let session = sessions[id] else { return }
        // Asked while the row is still a found one, whose exact session the sweep names.
        let answer = attach && !session.isAttached ? runAnswer(for: session) : nil
        detachedIDs.remove(id)
        var lane = lanes[index]
        lane.isClosable = true
        lane.section = section
        // A session found on another machine keeps running there; the row
        // records where, so a Mac that shares the row reaches it the same way.
        if lane.host == nil, let found = discovered.first(where: { DetachedSessions.laneID($0) == id }),
           let host = found.session.host, host != agentHosts?.selfName {
            lane.host = host
        }
        lanes[index] = lane
        session.update(lane: lane)
        layout.move(id, to: section)
        if case .running(let launch)? = answer {
            reattachQuietly(id, with: launch)
        } else if answer != nil {
            // Ended since it was found: kept as a stopped row, and saved as one.
            restoredPending.insert(id)
            selectionAwaiting.insert(id)
        }
        objectWillChange.send()
    }

    // MARK: Dock

    /// Whether the bottom dock (``AgentLaneDock``) is open.
    @Published public private(set) var dockVisible = false
    /// The dock fills the window, the app's content hidden behind it.
    @Published public var dockMaximized = false {
        didSet { defaults.set(dockMaximized, forKey: keys.dockMaximized) }
    }
    /// The dock's lane list is hidden, leaving the terminal the whole width.
    @Published public private(set) var dockListHidden = false
    private weak var focusBeforeDock: NSResponder?

    /// Hide or show the dock's lane list, and remember it. Hiding it hands
    /// the keyboard to the terminal, so no key goes to a list nobody sees.
    public func toggleDockList() {
        dockListHidden.toggle()
        defaults.set(dockListHidden, forKey: keys.dockListHidden)
        guard dockListHidden, let view = selectedID.flatMap({ sessions[$0]?.view }), let window = view.window else { return }
        window.makeFirstResponder(view)
    }

    /// Open the dock in the mode it was last in, starting a lane if there
    /// is none, and give the selected terminal the keyboard.
    public func showDock(newLaneDirectory: URL? = nil) {
        if !dockVisible {
            focusBeforeDock = NSApp.keyWindow?.firstResponder
            dockMaximized = defaults.bool(forKey: keys.dockMaximized)
        }
        dockVisible = true
        firstShowPending = false
        launchAttachPending = nil
        if lanes.isEmpty { openNewLane(in: newLaneDirectory, origin: .system) } else if !isHomeShown { openSelected(focus: true, origin: .system) }
    }

    /// Close the dock and hand the keyboard back to whatever had it before.
    public func hideDock() {
        guard dockVisible else { return }
        dockVisible = false
        if let focus = focusBeforeDock, let window = NSApp.keyWindow {
            window.makeFirstResponder(focus)
        }
        focusBeforeDock = nil
    }

    /// Agents mode for an app that shows its lanes in ``AgentLaneDock``: the
    /// dock open and filling the window. Unlike ``showDock(newLaneDirectory:)``
    /// it starts nothing: no new lane, and the terminal area shows the
    /// selected lane only if its session is already running.
    public func enterAgentsMode() {
        if !dockVisible {
            focusBeforeDock = NSApp.keyWindow?.firstResponder
            dockVisible = true
        }
        dockMaximized = true
    }

    /// Until the lanes have been on screen once, showing them starts no
    /// session: launch opens Agents mode without running an agent anyone
    /// did not ask for.
    private(set) var firstShowPending = true
    /// Launch showed the board before the first sweep for found sessions came
    /// back; if that leaves one lane, open it then.
    private var reconsiderSoleLaneAfterSweep = false

    /// Show the selected lane's terminal as the lanes come on screen. The
    /// first time after launch, that is only a lane whose session already
    /// runs: one attached here is shown as it is, and one not attached is
    /// attached only when its backend keeps sessions running detached, a
    /// presence source lists the session under the lane's own tmux name
    /// (never a session that merely shares its folder), and the backend has
    /// an attach-only launch for it (``LaneBackend/attachLaunch(for:shell:)``).
    /// That launch never resumes or starts anything; if the session has gone
    /// the row shows Reattach. Nothing is created, and nothing new is started.
    ///
    /// With Home on and ``Configuration/launchShows`` at its default, the
    /// first show is Home instead (unless there is only one lane, see
    /// ``soleLane``), and nothing is attached until the person
    /// picks a row. While Home is showing, showing the lanes again leaves it.
    public func openSelectedOnShow(focus: Bool = true) {
        // One lane leaves nothing to choose from: Home would be a board of one
        // card. Select it and attach its session if one already runs, local
        // or on another Mac, and start nothing.
        if let only = soleLane, firstShowPending || isHomeShown {
            firstShowPending = false
            if isHomeShown { showingHome = false }
            if selectedID != only.id { selectedID = only.id }
            updateShown()
            if sessions[only.id]?.isAttached != true { attachRunningSelected(focus: focus) }
            else if focus { sessions[only.id]?.wantsFocus = true }
            return
        }
        guard firstShowPending else {
            if isHomeShown { return }
            // Showing the lanes again is not the person working in the selected one.
            let before = suppressOwnerClaim
            suppressOwnerClaim = true
            defer { suppressOwnerClaim = before }
            return openSelected(focus: focus, origin: .system)
        }
        firstShowPending = false
        if configuration.showsHome, configuration.launchShows == .home {
            showingHome = true
            // The sessions found running are not in yet; look again when they are.
            reconsiderSoleLaneAfterSweep = configuration.findsDetachedSessions && !firstSweepFinished
            return
        }
        // Home left showing at quit comes back as it was.
        if isHomeShown { return }
        attachRunningSelected(focus: focus)
    }

    /// The app's only lane, not counting accessories, or nil with none or
    /// several.
    ///
    /// A session found running in a lane's folder is a row of its own, so the
    /// count of rows alone would miss the case of one registry lane and the
    /// background session that actually runs in it. What counts then is what
    /// the board would show: with exactly one card there, that is the lane.
    public var soleLane: AgentLane? {
        let own = lanes.filter { $0.accessory == nil }
        let cards = AgentHome.grouped(own.compactMap { sessions[$0.id].map(Self.homeItem) }).flatMap(\.items)
        if cards.count == 1, let card = own.first(where: { $0.id == cards[0].id }) { return card }
        return own.count == 1 ? own.first : nil
    }

    /// Attach the selected lane when its session already runs, and never
    /// start one.
    func attachRunningSelected(focus: Bool) {
        guard let id = selectedID, let session = sessions[id] else { return }
        if session.isAttached {
            if focus { session.wantsFocus = true }
            updateShown()
        } else if session.backend.keepsRunningWhenDetached, let name = session.presenceName,
                  let attach = session.backend.attachLaunch(for: session.lane, sessionName: name,
                                                            shell: AgentLaneSession.loginShell) {
            attachOnly(id, with: attach, focus: focus)
        } else if case .running(let launch) = runAnswer(for: session) {
            attachOnly(id, with: launch, focus: focus)
        } else {
            // Attached by itself if its session turns out to be running, or starts running later.
            if session.endedSession == nil { selectionAwaiting.insert(id) }
            guard effectiveHostSessions != nil else { return }
            launchAttachPending = id
            attachPendingFromHosts()
        }
    }

    /// The lanes the restore brought back that launch may still reattach
    /// (``Configuration/reattachesOpenLanesAtLaunch``). A lane leaves this
    /// once it is attached, once its session is known not to be running, or
    /// once it can never be attached by itself. Every row joins it when it
    /// first appears, at launch or later, not only those of the restore
    /// snapshot: saved, shared and found rows, and rows on the hub. A row in it
    /// whose session is running counts as active while it waits to attach.
    private(set) var launchReattachPending: Set<AgentLane.ID> = [] {
        didSet {
            for id in oldValue.symmetricDifference(launchReattachPending) {
                sessions[id]?.update(attachPending: launchReattachPending.contains(id))
            }
        }
    }
    /// Rows the reattach let go of because their host had not answered, or answered without their session. They are
    /// put back in the pending set whenever that host's listing arrives, until the row attaches, ends or is closed
    /// by the person. The value is the host the row waits on.
    var reattachWaiting: [AgentLane.ID: String] = [:]
    /// The rows launch has already looked at, so a row the person closes or one that ends is not looked at again.
    var reattachConsidered: Set<AgentLane.ID> = []
    /// Tmux-run rows launch looked at that were not attached then, and have not been started since. One whose bindings
    /// own a Claude background session that is running now is attached by that exact id, as at launch, whenever it
    /// starts running: a session started after the app opened is not left without a terminal until the next launch.
    /// A row leaves it when it starts, ends or closes, so one the person put away is never brought back.
    var reattachAwaiting: Set<AgentLane.ID> = []
    /// The presence sources have answered once since launch, so a lane they do not list is not running here.
    var presenceAnswered = false
    private var presenceAnsweredSubscription: AnyCancellable?

    /// Reattach each pending lane whose exact session is running, and let go of the rest, as the answers come in.
    ///
    /// - Only a tmux lane (it keeps running when detached and has tmux sessions) or a Claude background lane is ever
    ///   attached; any other backend is left alone, so one conversation never gets a second agent process.
    /// - A session on this Mac is attached when a presence source lists it under the lane's own tmux name. A session
    ///   on any host, this Mac included when the app has a hosts registry, is attached only once that host has
    ///   answered and lists the same tmux name or the same Claude session id as running. A host that has not
    ///   answered is waited for; one that never does leaves its lanes inactive.
    /// - The attach is the attach-only launch (``LaneBackend/attachLaunch(for:sessionName:shell:)``,
    ///   ``HostSessions/launch(_:lane:shell:config:)``), started on the terminal alone: nothing is selected, shown,
    ///   focused or claimed, and nothing is resumed, created, stopped or renamed. A session that has ended stays an
    ///   inactive row.
    func reattachOpenLanes() {
        enterPass()
        defer { leavePass() }
        attachAwaitingSelections()
        queueUnconsideredRows()
        guard !launchReattachPending.isEmpty else { return }
        if statusFeed == nil, effectiveHostSessions == nil, listingHosts == nil, discovered.isEmpty {
            launchReattachPending = []
            return
        }
        // A row that has just appeared is matched against what the presence sources last listed, so a session that
        // was already running is attached now and not let go as unlisted.
        let listed = listedPresence
        if !listed.isEmpty { apply(presence: listed) }
        for id in launchReattachPending.sorted() {
            guard let session = sessions[id], lanes.contains(where: { $0.id == id }),
                  !session.isStarted, !session.isAttached, session.endedSession == nil, !session.terminalEnded,
                  session.unavailableReason == nil, Self.attachesWhenFollowing(session.backend) else {
                launchReattachPending.remove(id)
                continue
            }
            // A found row that shows a session on the hub: exactly that session over ssh, once the hub lists it.
            if hubFoundRowIDs.contains(id) {
                if let launch = hubFoundLaunch(for: session.lane) {
                    reattachQuietly(id, with: launch)
                } else if let host = hubFoundHost(of: id), hostIsSettled(host) {
                    launchReattachPending.remove(id)
                    reattachWaiting[id] = host
                }
                continue
            }
            // A found row for a tmux session this Mac's own sweep just listed as running: attached by that exact name.
            if detachedIDs.contains(id), session.backend.keepsRunningWhenDetached,
               let found = discovered.first(where: { DetachedSessions.laneID($0) == id }),
               found.session.host == nil, found.session.kind == TmuxLaneSessions.kind,
               let attach = session.backend.attachLaunch(for: session.lane, sessionName: found.session.name, shell: AgentLaneSession.loginShell) {
                reattachQuietly(id, with: attach)
                continue
            }
            if session.backend.keepsRunningWhenDetached, let name = session.presenceName,
               let attach = session.backend.attachLaunch(for: session.lane, sessionName: name, shell: AgentLaneSession.loginShell) {
                reattachQuietly(id, with: attach)
                continue
            }
            // A row whose backend names its tmux session after the folder (and a second lane's `-<number>`) while the
            // app gave the backend no variant status name is matched to its status by folder, so it holds no session
            // name. The session it would be named is still the one running under that exact name.
            if let attach = derivedNameAttach(for: session, presence: listed) {
                reattachQuietly(id, with: attach)
                continue
            }
            // A Claude background session on this Mac, by the exact id the row owns or is named by, listed as running.
            if let launch = exactClaudeAttach(for: session) {
                reattachQuietly(id, with: launch)
                continue
            }
            guard let config = effectiveHostSessions else {
                if presenceAnswered { launchReattachPending.remove(id) }
                continue
            }
            guard let host = sessionHost(for: session.lane) else {
                launchReattachPending.remove(id)
                continue
            }
            guard let listing = hostListings[host] else {
                if hostIsSettled(host) {
                    launchReattachPending.remove(id)
                    reattachWaiting[id] = host
                }
                continue
            }
            launchReattachPending.remove(id)
            let remote = host == listingHosts?.selfName ? nil : host
            guard let target = HostSessions.target(for: session.lane, backend: session.backend, listing: listing,
                                                   config: config, remoteHost: remote),
                  let launch = HostSessions.launch(target, lane: session.lane, shell: AgentLaneSession.loginShell,
                                                   config: config) else {
                // Not in this listing: a later one may have it.
                reattachWaiting[id] = host
                continue
            }
            reattachQuietly(id, with: launch)
        }
    }

    /// The attach of a tmux row whose session name is the one its backend derives for it (the folder's name and its
    /// prefix, with the variant), when this Mac's presence lists exactly that name with an agent running in it.
    /// Nothing that matches by folder: another session in the same folder is not this row's.
    func derivedNameAttach(for session: AgentLaneSession, presence: [LanePresence]) -> TerminalLaunch? {
        guard session.backend.keepsRunningWhenDetached, session.lane.host == nil,
              let name = session.backend.sessionName(for: session.lane), TmuxLaneSessions.isValidSessionName(name),
              presence.contains(where: { $0.name == name && $0.hasAgent != false }) else { return nil }
        return session.backend.attachLaunch(for: session.lane, sessionName: name, shell: AgentLaneSession.loginShell)
    }

    /// Whether a host will not answer for now: it was asked and failed, or it is never asked.
    func hostIsSettled(_ host: String) -> Bool {
        let asked = listingHosts.map { HostSessions.askedHosts($0).contains { $0.name == host } } ?? false
        return unknownHosts.contains(host) || !asked
    }

    /// Put the rows waiting on `host` back in the pending set. A row that attached, started, ended, was closed by the
    /// person or left the sidebar is dropped instead.
    private func requeueWaitingRows(on host: String) {
        guard configuration.reattachesOpenLanesAtLaunch, !OpenLaneSync.sharedRestoreEnabled else { return }
        // A row is also put back when its session now resolves to this host: a host-less Claude background lane on a
        // client is read as this Mac's until the hub lists its session, so it may have been left waiting on this Mac.
        for (id, waitHost) in reattachWaiting
        where waitHost == host || lanes.first(where: { $0.id == id }).flatMap(sessionHost(for:)) == host {
            guard let session = sessions[id], lanes.contains(where: { $0.id == id }),
                  !session.isStarted, !session.isAttached, session.endedSession == nil, !session.terminalEnded else {
                reattachWaiting.removeValue(forKey: id)
                continue
            }
            launchReattachPending.insert(id)
        }
    }

    /// The network may be back (after wake, or once a host answers after failing): ask the hosts again now, not
    /// when ``hostAskSpacing`` is up, after a short wait for the network to settle.
    func hostsMayBeBack(after delay: TimeInterval = 0) {
        guard hostListingConfiguration != nil else { return }
        let ask = { [weak self] in
            guard let self else { return }
            for name in self.unknownHosts.sorted() { self.retryHost(name) }
            self.startHostListing()
        }
        if delay <= 0 { ask(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(ask) }
    }

    /// Put every row that has appeared since launch in the set the reattach works through.
    /// A row is looked at once: one the person closes, or one whose session ends, is not put back.
    private func queueUnconsideredRows() {
        guard configuration.reattachesOpenLanesAtLaunch, !OpenLaneSync.sharedRestoreEnabled else { return }
        for lane in lanes where !reattachConsidered.contains(lane.id) {
            // A row with no session yet, or one that cannot start for now, is looked at again on a later pass,
            // not used up: only a row that was queued, is open already or never attaches counts as considered.
            guard let session = sessions[lane.id], session.unavailableReason == nil else { continue }
            reattachConsidered.insert(lane.id)
            guard !session.isStarted, Self.attachesWhenFollowing(session.backend) else { continue }
            launchReattachPending.insert(lane.id)
            if session.backend is CommandLaneBackend { reattachAwaiting.insert(lane.id) }
        }
        queueAwaitingRowsWithRunningSession()
    }

    /// Put back in the pending set a row launch looked at whose bound Claude background session is running now.
    private func queueAwaitingRowsWithRunningSession() {
        for id in reattachAwaiting.sorted() {
            guard let session = sessions[id], lanes.contains(where: { $0.id == id }), !session.isStarted, !session.isAttached,
                  session.endedSession == nil, !session.terminalEnded else {
                reattachAwaiting.remove(id)
                continue
            }
            // Another app holds the session: the deferral frees the row when that changes.
            guard !launchReattachPending.contains(id), session.openElsewhere == nil, session.unavailableReason == nil,
                  boundSessionLaunch(for: session) != nil else { continue }
            launchReattachPending.insert(id)
        }
    }

    /// The attach of a Claude background session by the exact id a row owns (a binding, a merge, the ledger or a found
    /// row's own id), when the list of running sessions has it running here. Nothing that matches by name or folder.
    func exactClaudeAttach(for session: AgentLaneSession) -> TerminalLaunch? {
        if let launch = boundSessionLaunch(for: session) { return launch }
        // A saved row holds the exact short id of the session it was last attached to. Where the app has no bindings
        // to say so again, that id is still exact: attached when listed running here and no other row owns it.
        if !detachedIDs.contains(session.id), session.backend is ClaudeBackgroundLaneBackend, session.lane.host == nil,
           let saved = session.lane.agentSessionID, HostSessions.isValidAgentID(saved) {
            let place = claudeSessionHost(for: session.lane)
            guard !resolvedOwners.contains(where: { $0.key != session.id && $0.value.host == place && $0.value.agentID == saved }),
                  isLive(.init(host: place, agentID: saved)) else { return nil }
            return HostSessions.launch(.claude(id: saved, host: place), lane: session.lane, shell: AgentLaneSession.loginShell,
                                       config: configuration.hostSessions ?? HostSessionsConfiguration())
        }
        guard detachedIDs.contains(session.id), let own = DetachedSessions.ownSession(ofLaneID: session.id), own.host == nil,
              isLive(.init(host: nil, agentID: own.id)) else { return nil }
        return HostSessions.launch(.claude(id: own.id, host: nil), lane: session.lane, shell: AgentLaneSession.loginShell,
                                   config: configuration.hostSessions ?? HostSessionsConfiguration())
    }

    /// Start the terminal on an attach-only launch and nothing else: no selection, no view, no focus, no ownership claim.
    func reattachQuietly(_ id: AgentLane.ID, with launch: TerminalLaunch) {
        launchReattachPending.remove(id)
        reattachWaiting.removeValue(forKey: id)
        guard let session = sessions[id] else { return }
        // Another app on this Mac holds this session's terminal: this row shows it running and attaches nothing.
        if deferAttach(session) { return }
        session.resumeOnStart = false
        session.startsIfNotRunning = false
        session.attachOnlyLaunch = launch
        session.start(configuration: configuration, font: font)
    }

    private func attachOnly(_ id: AgentLane.ID, with launch: TerminalLaunch, focus: Bool) {
        guard let session = sessions[id] else { return }
        if deferAttach(session) { return }
        // Reattaching what was open at launch is not the person working in it.
        let before = suppressOwnerClaim
        suppressOwnerClaim = true
        showAttaching(id, with: launch, focus: focus, origin: .system)
        suppressOwnerClaim = before
    }

    /// Show a lane, attaching it with `launch`, which only attaches a session known to be running.
    func showAttaching(_ id: AgentLane.ID, with launch: TerminalLaunch, focus: Bool, origin: LaneChangeOrigin) {
        guard let session = sessions[id] else { return }
        let starting = !session.isAttached
        if starting, session.endedSession == nil, !deferAttach(session) {
            session.resumeOnStart = false
            session.startsIfNotRunning = false
            session.attachOnlyLaunch = launch
            session.start(configuration: configuration, font: font)
        }
        open(id, focus: focus, origin: origin)
        if starting, session.isAttached, !detachedIDs.contains(id) { claimAfterAttach() }
    }

    // MARK: Sessions found on the hub

    /// Sessions found running on the hub, listed on a Mac that is not the hub. They come from the hub's own
    /// answer to the host listing (``hostListings``), the one that already keeps remote status current, and
    /// are filtered by each backend's own rule for what counts as its session. The hub itself lists what its
    /// backends find, so this is always empty there.
    private(set) var hubFound: [DetachedSessions.Found] = []

    /// The ids of the found rows that show a session on the hub.
    var hubFoundRowIDs: Set<AgentLane.ID> {
        Set(hubFound.map(DetachedSessions.laneID)).intersection(detachedIDs)
    }

    /// What the hub's last answer lists for this Mac's backends. When the hub has not answered, or its
    /// bindings are not known, what was last listed stays, so nothing is added or taken away on a guess.
    private func hubFoundSessions() -> [DetachedSessions.Found] {
        guard configuration.findsDetachedSessions, let hosts = listingHosts, let hub = hosts.hub?.name, hub != hosts.selfName,
              AgentHosts.isValidName(hub), let listing = hostListings[hub], listing.bindingsKnown else { return hubFound }
        // A backend's rule and the app's scope read a folder as this Mac's own, so the hub's folder is
        // read as the same place under this Mac's home: the hub's home need not be spelled as this one.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        func here(_ folder: String?) -> String? { HostSessions.folder(folder, onHostWithHome: listing.home, as: home) }
        let live = listing.claude.filter { $0.state != .ended }.map { record -> LaneStatus in
            var record = record
            record.directory = here(record.directory)
            return record
        }
        // A backend's rule is asked about the session as the hub's first, then as this Mac's own (its folder read
        // under this Mac's home, no host): an app whose folders are registered on the hub counts them only for
        // sessions reported from there, and an app whose folders name no Mac counts them only as this Mac's.
        var out: [DetachedSessions.Found] = []
        for backend in availableBackends {
            if let claude = backend as? ClaudeBackgroundLaneBackend, claude.discoversSessions {
                let relevant = claude.isRelevant.map { rule in { @Sendable (session: DiscoveredSession) in
                    Self.countsAsHubSession(session, hub: hub, by: rule)
                } }
                for var session in ClaudeBackgroundLaneBackend.sessions(from: live, isLaneSession: claude.isLaneSession,
                                                                        isRelevant: relevant) {
                    session.host = hub
                    out.append(.init(backendID: claude.id, session: session))
                }
            } else if let tmux = (backend as? CommandLaneBackend)?.tmuxSessions, tmux.host == nil, tmux.discovers {
                for name in listing.tmux where TmuxLaneSessions.isValidSessionName(name) {
                    var session = DiscoveredSession(kind: TmuxLaneSessions.kind, name: name,
                                                    directory: here(listing.tmuxFolders[name]))
                    guard Self.countsAsHubSession(session, hub: hub, by: tmux.isLaneSession) else { continue }
                    session.host = hub
                    out.append(.init(backendID: backend.id, session: session))
                }
            }
        }
        return out
    }

    /// Whether a rule (a backend's, or the app's scope) counts a session found on the hub: asked with the hub as its
    /// host, else as this Mac's own, with no host. The session's folder is already read under this Mac's home.
    nonisolated static func countsAsHubSession(_ session: DiscoveredSession, hub: String,
                                               by rule: (DiscoveredSession) -> Bool) -> Bool {
        var onHub = session
        onHub.host = hub
        var here = session
        here.host = nil
        return rule(onHub) || rule(here)
    }

    /// The Mac a found row's session runs on, for a row that shows a session on the hub.
    func hubFoundHost(of id: AgentLane.ID) -> String? {
        hubFound.first { DetachedSessions.laneID($0) == id }?.session.host
    }

    /// Take the hub's latest listing into the found sessions.
    private func refreshHubFound() {
        let fresh = hubFoundSessions()
        guard fresh != hubFound else { return }
        discovered = discovered.filter { !hubFound.contains($0) } + fresh
        hubFound = fresh
    }

    /// The attach for a found row that shows a session on the hub: exactly that session, by its short id or
    /// its whole tmux name, over ssh, and nothing else. Nil when the hub no longer lists it.
    func hubFoundLaunch(for lane: AgentLane) -> TerminalLaunch? {
        guard let found = hubFound.first(where: { DetachedSessions.laneID($0) == lane.id }), let host = found.session.host,
              let listing = hostListings[host] else { return nil }
        let target: HostAttachTarget
        if found.session.kind == ClaudeBackgroundLaneBackend.kind, let id = found.session.agentID,
           listing.claude.contains(where: { $0.agentID == id && $0.isAttachable }) {
            target = .claude(id: id, host: host)
        } else if found.session.kind == TmuxLaneSessions.kind, listing.tmux.contains(found.session.name) {
            target = .tmux(name: found.session.name, host: host)
        } else {
            return nil
        }
        return HostSessions.launch(target, lane: lane, shell: AgentLaneSession.loginShell,
                                   config: configuration.hostSessions ?? HostSessionsConfiguration())
    }

    // MARK: Lane hosts

    /// What each lane host had running when asked at launch, by host name.
    @Published public private(set) var hostListings: [String: HostSessionListing] = [:]
    /// Lane hosts that did not answer: their sessions are unknown, not gone.
    @Published public private(set) var unknownHosts: Set<String> = []
    /// Which agents each other Mac has, by host name, for the Start With menus (``startMenu(for:)``).
    @Published public internal(set) var agentAvailability: [String: HostAgentAvailability] = [:]
    /// Hosts whose agents are being looked for now.
    var agentProbesGoing: Set<String> = []
    /// Looks for the programs on one host; tests replace it. Nil means the host did not answer.
    var agentProbe: @Sendable (_ host: String, _ programs: [String], _ localLauncher: String?,
                               _ config: HostSessionsConfiguration) async -> AgentProbe.Answer?
        = { await AgentProbe.run(host: $0, programs: $1, localLauncher: $2, config: $3) }
    /// Agents a session can start with besides Claude and Codex, such as an agent on a model that runs on the Mac. Each
    /// names the backend the app registered for it. The Start With menus list them after Claude and Codex.
    public var localStartAgents: [StartAgent] = [] { didSet { objectWillChange.send() } }
    /// The local models loaded for this Mac, as its launcher lists them (see LocalModels.swift); unknown until asked.
    /// Another Mac's are in ``agentAvailability``, listed by that Mac's own launcher.
    @Published public internal(set) var localModels: LocalModelsState = .unknown
    var localModelsAsking = false
    var localModelsCheckedAt = Date.distantPast
    /// Lists this Mac's loaded models with the launcher; tests replace it.
    var localModelList: @Sendable (_ launcher: String, _ shell: String) async -> LocalModelsState
        = { await LocalModels.list(launcher: $0, shell: $1) }
    /// The lane launch shows, waiting for its host to answer so its session
    /// can be attached. Cleared when anything else opens a lane.
    @Published private(set) var launchAttachPending: AgentLane.ID?
    /// Rows shown without being attached, because their session was not known to be running. Each attaches by itself, and
    /// only attaches, once its exact session is seen running. A row leaves when it attaches, ends or is put away.
    var selectionAwaiting: Set<AgentLane.ID> = []
    private(set) var listingHosts: AgentHosts?

    /// What this Mac had running, when the app gives no hosts registry: the
    /// bindings command run here, for the lanes that run here.
    private(set) var localListing: HostSessionListing?
    /// Hosts asked and not yet answered, by name ("" is this Mac with no
    /// registry), so an ask still going is not started again.
    private var hostAsksGoing: Set<String> = []
    /// True from the first ask until every host asked has answered or timed
    /// out once. Until then a sweep adds no found rows, so a session a lane
    /// turns out to own is never shown apart and then taken away.
    private(set) var awaitingFirstBindings = false
    private var lastHostAsk = Date.distantPast
    /// The shortest wait between asks after the first, so a busy status
    /// feed does not run the listing on every host each sweep.
    static let hostAskSpacing: TimeInterval = 60
    /// The last bindings each host gave that were known, by host name ("" is
    /// this Mac with no registry). Kept when a later ask fails, so a lane's
    /// ownership does not come and go with one host's answer.
    private var knownBindings: [String: [String: String]] = [:]

    /// How the hosts are asked what they have running, and how a lane on another host is attached: the app's own
    /// setting, else, for an app that shares its lanes but gave none, the plain default, so it still lists the hub's
    /// sessions and reattaches its own rows there. The default has no bindings command. An app with neither never
    /// gets remote status or attaches lanes on another Mac.
    var effectiveHostSessions: HostSessionsConfiguration? {
        if let own = configuration.hostSessions { return own }
        guard configuration.sharedLanes != nil else { return nil }
        if !loggedHostSessionsFallback {
            loggedHostSessionsFallback = true
            Logger(subsystem: "AgentsMate", category: "HostSessions")
                .notice("Shared lanes are set and no host sessions setting is given: using the default host sessions configuration.")
        }
        return Self.fallbackHostSessions
    }
    /// What an app with shared lanes and no setting of its own uses; tests replace it with inert commands.
    nonisolated(unsafe) static var fallbackHostSessions = HostSessionsConfiguration()
    private var loggedHostSessionsFallback = false
    var hostListingConfiguration: HostSessionsConfiguration? { effectiveHostSessions }

    /// Ask every hub and lane host in the registry what it has running, or
    /// only this Mac when there is no registry.
    private func startHostListing() {
        guard let config = hostListingConfiguration else { return }
        lastHostAsk = Date()
        guard let hosts = config.hosts ?? agentHosts ?? AgentHosts.loadCached() else {
            guard config.bindingsCommand?.isEmpty == false, hostAsksGoing.insert("").inserted else { return }
            if localListing == nil { awaitingFirstBindings = true }
            Task { @MainActor [weak self] in
                let listing = await HostSessions.list(host: nil, config: config)
                self?.receivedLocal(listing)
            }
            return
        }
        listingHosts = hosts
        let asked = HostSessions.askedHosts(hosts).filter { hostAsksGoing.insert($0.name).inserted }
        if !asked.isEmpty, hostListings.isEmpty, unknownHosts.isEmpty { awaitingFirstBindings = true }
        for host in asked {
            let name = host.name, local = name == hosts.selfName
            Task { @MainActor [weak self] in
                let listing = await HostSessions.list(host: local ? nil : name, config: config, quick: host.role == .client)
                self?.received(listing, from: name)
            }
        }
    }

    /// Whether a found session's host has yet to say which lane owns it. Only
    /// that host holds its rows back, so a slow or offline Mac delays no other.
    private func awaitingBindings(for found: DetachedSessions.Found) -> Bool {
        guard awaitingFirstBindings else { return false }
        guard let hosts = listingHosts else { return true }
        return hostAsksGoing.contains(found.session.host ?? hosts.selfName)
    }

    /// Ask one host again, after it did not answer. Its rows go back to
    /// checking until it does.
    public func retryHost(_ name: String) {
        guard let config = hostListingConfiguration, let hosts = listingHosts,
              HostSessions.askedHosts(hosts).contains(where: { $0.name == name }),
              hostAsksGoing.insert(name).inserted else { return }
        unknownHosts.remove(name)
        let local = name == hosts.selfName
        let quick = hosts.hosts.first { $0.name == name }?.role == .client
        Task { @MainActor [weak self] in
            let listing = await HostSessions.list(host: local ? nil : name, config: config, quick: quick)
            self?.received(listing, from: name)
        }
    }

    /// Ask the hosts again, when the last ask is ``hostAskSpacing`` old, so
    /// bindings made since launch are seen.
    private func refreshHostListingSoon() {
        guard hostListingConfiguration != nil, Date().timeIntervalSince(lastHostAsk) >= Self.hostAskSpacing else { return }
        startHostListing()
    }

    // MARK: Status of lanes on other Macs

    /// What another Mac said its sessions were doing, and when.
    public struct HostStatusReading: Equatable, Sendable {
        /// Claude's session list there, and its lane status files.
        public var records: [LaneStatus]
        /// The names of the tmux sessions there.
        public var tmux: [String]
        public var at: Date
        /// What that Mac's agents call their sessions, as last read: not as of `at`,
        /// for a status answer without titles leaves them as they were.
        public var titles: RemoteTitles
        /// When each Claude session's title, and Codex's names, were read.
        public var titleTimes: [String: Date]
        public var codexAt: Date?

        public init(records: [LaneStatus], tmux: [String] = [], at: Date, titles: RemoteTitles = RemoteTitles(),
                    titleTimes: [String: Date]? = nil, codexAt: Date? = nil) {
            self.records = records
            self.tmux = tmux
            self.at = at
            self.titles = titles
            // A title given with no time of its own was read when the answer was.
            self.titleTimes = titleTimes ?? Dictionary(uniqueKeysWithValues: titles.claude.keys.map { ($0, at) })
            self.codexAt = codexAt ?? (titles.codex.isEmpty ? nil : at)
        }

        /// The title read for one session and when it was read.
        func title(sessionID: String, agent: String?) -> (title: String, at: Date)? {
            switch agent?.lowercased() {
            case "claude": titles.claude[sessionID].flatMap { title in titleTimes[sessionID].map { (title, $0) } }
            case "codex": titles.codex[sessionID].flatMap { title in codexAt.map { (title, $0) } }
            default: nil
            }
        }

        /// This reading after a newer answer: the newer records and time, and the titles
        /// that answer read, over the ones already held. A host that was asked for a
        /// session's title and gave none has none now.
        func updated(by listing: HostSessionListing, at now: Date) -> HostStatusReading {
            var next = HostStatusReading(records: listing.claude + listing.records, tmux: listing.tmux, at: now,
                                         titles: titles, titleTimes: titleTimes, codexAt: codexAt)
            for id in listing.titlesAskedFor where listing.titles.claude[id] == nil {
                next.titles.claude[id] = nil
                next.titleTimes[id] = nil
            }
            for (id, title) in listing.titles.claude {
                next.titles.claude[id] = title
                next.titleTimes[id] = now
            }
            if listing.codexTitlesAsked || !listing.titles.codex.isEmpty {
                next.titles.codex = listing.titles.codex
                next.codexAt = listing.titles.codex.isEmpty ? nil : now
            }
            // What is too old to be believed is not kept.
            let cutoff = now.addingTimeInterval(-AgentLaneStore.remoteTitleKeep)
            for (id, read) in next.titleTimes where read < cutoff {
                next.titles.claude[id] = nil
                next.titleTimes[id] = nil
            }
            if let read = next.codexAt, read < cutoff { next.titles.codex = [:]; next.codexAt = nil }
            return next
        }
    }

    /// The last reading of each other Mac, by host name.
    @Published public private(set) var hostStatus: [String: HostStatusReading] = [:]
    /// How old a reading may be and still say what a session is doing.
    static let remoteStatusMaxAge: TimeInterval = 120
    /// How often the other Macs are read again.
    static let remoteStatusInterval: TimeInterval = 30
    /// How often one Mac is asked for titles, at most: its status is read twice
    /// as often without them.
    static let remoteTitleInterval: TimeInterval = 60
    /// How old a title read may be and still be believed, and how long one is kept.
    static let remoteTitleMaxAge: TimeInterval = 120
    nonisolated static let remoteTitleKeep: TimeInterval = 300
    /// When each Mac was last asked for titles, and where in the list of its
    /// rows' sessions the next ask starts, so that every row gets a turn.
    var lastTitleAsk: [String: Date] = [:]
    var titleRotation: [String: Int] = [:]
    private var statusAsksGoing: Set<String> = []
    private var remoteStatusTimer: CadenceTimer?

    /// Start reading the other Macs' status on a timer: Claude's session
    /// list and lane status files over `ssh` in batch mode, off the main thread.
    private func startRemoteStatus() {
        guard effectiveHostSessions != nil, remoteStatusTimer == nil else { return }
        remoteStatusTimer = CadenceTimer(interval: Self.remoteStatusInterval) { [weak self] in self?.refreshRemoteStatus() }
    }

    func refreshRemoteStatus() {
        guard let config = effectiveHostSessions, let hosts = listingHosts else { return }
        for host in HostSessions.askedHosts(hosts) where host.name != hosts.selfName && statusAsksGoing.insert(host.name).inserted {
            let name = host.name
            let titles = nextTitleRequest(for: name)
            Task { @MainActor [weak self] in
                let listing = await HostSessions.list(host: name, config: config, statusOnly: true, titles: titles)
                self?.receivedStatus(listing, from: name)
            }
        }
        // Readings age: a host that has gone quiet stops being believed.
        apply(statusFeed?.records ?? [])
    }

    /// The titles to ask one Mac for in this status ask: the full session ids of
    /// the rows shown on it, a turn of at most ``HostSessions/TitleRequest/maximumIDs``
    /// of them, and Codex's names when a row there needs them. Nil when the Mac was
    /// asked less than ``remoteTitleInterval`` ago or no row needs a title. With more
    /// rows than one turn takes, the next ask starts where this one stopped.
    func nextTitleRequest(for host: String, now: Date = Date()) -> HostSessions.TitleRequest? {
        if let last = lastTitleAsk[host], now.timeIntervalSince(last) < Self.remoteTitleInterval { return nil }
        var ids = Set<String>()
        var codex = false
        for session in sessions.values where remoteStatusHost(for: session.lane) == host {
            guard let record = session.record else { continue }
            switch record.agent.lowercased() {
            case "claude": if let id = record.sessionID, HostSessions.isValidSessionID(id) { ids.insert(id) }
            case "codex": codex = true
            default: break
            }
        }
        let sorted = ids.sorted()
        var turn: [String] = []
        if !sorted.isEmpty {
            let start = (titleRotation[host] ?? 0) % sorted.count
            let count = min(HostSessions.TitleRequest.maximumIDs, sorted.count)
            turn = (0..<count).map { sorted[(start + $0) % sorted.count] }
            titleRotation[host] = (start + count) % sorted.count
        }
        let request = HostSessions.TitleRequest(claudeIDs: turn, codex: codex)
        guard !request.isEmpty else { return nil }
        lastTitleAsk[host] = now
        return request
    }

    /// Take one Mac's reading, nil when it did not answer. The last good
    /// reading is kept, and believed only until it is too old.
    func receivedStatus(_ listing: HostSessionListing?, from host: String, now: Date = Date()) {
        statusAsksGoing.remove(host)
        if let listing {
            hostStatus[host] = (hostStatus[host] ?? HostStatusReading(records: [], at: now)).updated(by: listing, at: now)
            unknownHosts.remove(host)
        } else if hostStatus[host] == nil {
            unknownHosts.insert(host)
        }
        apply(statusFeed?.records ?? [])
        resurfaceAndReconcile()
    }

    /// The Mac a lane's status comes from, when it is not this one and is
    /// one the app reads: nil for a lane that runs here.
    func remoteStatusHost(for lane: AgentLane) -> String? {
        guard effectiveHostSessions != nil, let hosts = listingHosts, let host = sessionHost(for: lane),
              host != hosts.selfName, HostSessions.askedHosts(hosts).contains(where: { $0.name == host }) else { return nil }
        return host
    }

    /// The status of a lane whose session runs on `host`: that Mac's own
    /// record while its reading is recent, this Mac's hook record only when
    /// it is newer than the reading, and nothing known when the Mac has not
    /// answered lately.
    func remoteView(of session: AgentLaneSession, on host: String, match: LaneStatusMatch, local: LaneStatus?,
                    localPolled: LaneStatus?, now: Date) -> (LaneStatus?, LaneStatus?, AgentLaneSession.RemoteStatus?) {
        guard let reading = hostStatus[host] else {
            // Never read: until the first answer the local record stands; a
            // host that did not answer is unknown.
            guard unknownHosts.contains(host) else { return (local, localPolled, nil) }
            return (nil, nil, .init(host: host, at: nil, known: false, alive: false))
        }
        let fresh = now.timeIntervalSince(reading.at) <= Self.remoteStatusMaxAge
        func newer(_ record: LaneStatus?) -> LaneStatus? {
            guard let record, record.updatedAt > reading.at else { return nil }
            return record
        }
        guard fresh else {
            let held = newer(local)
            return (held, held?.isPolled == true ? held : newer(localPolled),
                    .init(host: host, at: reading.at, known: held != nil, alive: false))
        }
        let polledRecords = reading.records.filter(\.isPolled)
        let theirs: LaneStatus?
        if let own = ownedSession(for: session.lane), own.host != nil {
            theirs = reading.records.filter { $0.agentID == own.agentID }.max { $0.updatedAt < $1.updatedAt }
        } else {
            theirs = match.find(in: reading.records)
        }
        var chosen = theirs
        if let held = newer(local), held.updatedAt > (theirs?.updatedAt ?? .distantPast) { chosen = held }
        let polled = chosen?.isPolled == true ? chosen : match.find(in: polledRecords)
        var alive = chosen.map { $0.state != .ended } ?? false
        if chosen == nil, let config = effectiveHostSessions {
            let listing = HostSessionListing(claude: polledRecords, tmux: reading.tmux,
                                             bindings: knownBindings[host] ?? [:], bindingsKnown: knownBindings[host] != nil)
            alive = HostSessions.target(for: session.lane, backend: session.backend, listing: listing,
                                        config: config, remoteHost: host) != nil
        }
        return (chosen, polled, .init(host: host, at: reading.at, known: true, alive: alive))
    }

    /// Record one host's answer, nil when it did not give one.
    func received(_ listing: HostSessionListing?, from host: String, hosts: AgentHosts? = nil) {
        if let hosts { listingHosts = hosts }
        hostAsksGoing.remove(host)
        let recovered = listing != nil && (unknownHosts.contains(host) || hostListings[host] == nil)
        if let listing {
            if host != listingHosts?.selfName {
                hostStatus[host] = (hostStatus[host] ?? HostStatusReading(records: [], at: Date())).updated(by: listing, at: Date())
            }
            hostListings[host] = listing
            if host != listingHosts?.selfName, let ledger = listing.ledger { hostLedgers[host] = ledger }
            unknownHosts.remove(host)
            if listing.bindingsKnown { knownBindings[host] = listing.bindings; bindingsFailing.remove(host) } else { bindingsFailing.insert(host) }
            clearEndedSessions(listedRunningBy: host, listing: listing)
        } else {
            // A client that does not answer is asleep or away, not gone: the hub keeps what that client last said, so a row
            // placed on it stays there, and marks it unknown so nothing is attached or ended on its word.
            let away = listingHosts?.hosts.first { $0.name == host }?.role == .client
                && listingHosts?.hub?.name == listingHosts?.selfName
            if !(away && hostListings[host] != nil) { hostListings[host] = nil }
            unknownHosts.insert(host)
        }
        if listing != nil { requeueWaitingRows(on: host) }
        attachPendingFromHosts()
        reattachOpenLanes()
        bindingsChanged()
        retireLiveHints()
        // Another host that is still unknown may be reachable now too.
        if recovered, !unknownHosts.isEmpty { hostsMayBeBack() }
    }

    /// Record this Mac's answer when there is no hosts registry.
    func receivedLocal(_ listing: HostSessionListing?) {
        hostAsksGoing.remove("")
        localListing = listing ?? localListing
        if let listing, listing.bindingsKnown { knownBindings[""] = listing.bindings; bindingsFailing.remove("") }
        else if listing != nil { bindingsFailing.insert("") }
        bindingsChanged()
    }

    /// Match status and found sessions again with what the hosts said.
    private func bindingsChanged() {
        if awaitingFirstBindings, hostAsksGoing.isEmpty { awaitingFirstBindings = false }
        refreshHubFound()
        apply(statusFeed?.records ?? [])
        reconcileDetached()
    }

    /// The Claude background session a lane owns by the bindings
    /// (``HostSessionsConfiguration/bindingsCommand``): its exact short id,
    /// on the host its session runs on (nil for this Mac). With no hosts
    /// registry, only a lane that runs here, on this Mac. Nil when the lane
    /// has no binding, or when its host's bindings have never been known.
    func ownedSession(for lane: AgentLane) -> DetachedSessions.OwnedSession? {
        guard !detachedIDs.contains(lane.id) else { return nil }
        return resolvedOwners[lane.id]
    }

    /// What each row claims before two rows that name one session are
    /// settled (``SessionIdentity/resolve(_:)``).
    private func resolveOwners() {
        var claims: [SessionIdentity.Claim] = []
        for lane in lanes where !detachedIDs.contains(lane.id) {
            if holdsNoBackgroundSession(lane) { continue }
            let owned: DetachedSessions.OwnedSession
            let source: SessionIdentity.Source
            if let merged = mergedSessions[lane.id] {
                owned = .init(host: nil, agentID: merged)
                source = .merged
            } else if let bound = boundSession(for: lane) {
                owned = bound
                source = lane.agentSessionID == bound.agentID ? .saved : .bound
            } else if let id = ledgerSessions[lane.id] {
                owned = id
                source = lane.agentSessionID == id.agentID ? .saved : .ledger
            } else {
                continue
            }
            claims.append(.init(lane: lane.id, owned: owned, source: source,
                                agent: backends[lane.backendID].flatMap(SessionIdentity.agentName(of:)),
                                isClosable: lane.isClosable))
        }
        let resolved = SessionIdentity.resolve(claims)
        if resolved != resolvedOwners { resolvedOwners = resolved }
    }

    /// The session the hosts' bindings tie a lane to.
    private func boundSession(for lane: AgentLane) -> DetachedSessions.OwnedSession? {
        guard let config = effectiveHostSessions, config.bindingsCommand?.isEmpty == false else { return nil }
        let host: String
        if let hosts = listingHosts {
            guard let found = sessionHost(for: lane) else { return nil }
            host = found
            guard let id = knownBindings[host]?[config.bindingKey(lane)], HostSessions.isValidAgentID(id) else { return nil }
            return .init(host: host == hosts.selfName ? nil : host, agentID: id)
        } else {
            guard lane.host == nil, let backend = backends[lane.backendID], DetachedSessions.laneHost(backend) == nil
            else { return nil }
            host = ""
        }
        guard let id = knownBindings[host]?[config.bindingKey(lane)], HostSessions.isValidAgentID(id) else { return nil }
        return .init(host: nil, agentID: id)
    }

    /// The host a lane's session runs on, as its backend runs it: a tmux
    /// lane backend's own host, which must be in the registry; for a lane
    /// wrapper that takes a lane's host (what Run On offers), the lane's
    /// host, else the hub; for any other backend, this Mac.
    func sessionHost(for lane: AgentLane) -> String? {
        guard let hosts = listingHosts, let backend = backends[lane.backendID] else { return nil }
        let known = Set(hosts.hosts.map(\.name))
        if let command = backend as? CommandLaneBackend {
            if let host = command.tmuxSessions?.host { return known.contains(host) ? host : nil }
            if command.passesDirectory {
                guard let host = lane.host ?? hosts.hub?.name else { return nil }
                return known.contains(host) ? host : nil
            }
        }
        // In the shared list a null host is the hub. A Claude background lane
        // started on the hub reaches a client with no host, and read as this
        // Mac's own it looked for its session here, never found it, and showed
        // as not attached or not at all. It stays this Mac's when this Mac's own
        // sessions or ledger hold it, as a lane started here does.
        if backend is ClaudeBackgroundLaneBackend, lane.host == nil, let hub = hosts.hub?.name, hub != hosts.selfName,
           known.contains(hub), claudeLaneRunsOnHub(lane, backend: backend, hub: hub) {
            return hub
        }
        // The same on every Mac: a lane whose saved session runs on another Mac than this one is that Mac's, whether or not
        // the lane names a host (the backend ignores it), so a row saved with a host and one saved without agree.
        if let other = otherHostRunningSaved(lane, selfName: hosts.selfName), known.contains(other) {
            return other
        }
        // A row whose saved session runs on no Mac keeps showing, not running, and its host is the same on every Mac: the
        // host the shared list records for it, else the hub. Only once every Mac that is asked has answered, so a Mac that is
        // slow or asleep never makes a running session look like one that runs nowhere.
        // Only the Macs a lane can have been made on count: this one, the hub and the clients. A lane host that is slow or
        // down cannot make a session on those look like one that runs nowhere.
        let lanePlaces = HostSessions.askedHosts(hosts).filter { $0.role != .lane }.map(\.name)
        // A client is not asked for its own sessions: it reads them from Claude's own list (the status feed), which counts
        // as its answer, and a saved session that list shows running is this Mac's.
        let ownKnown = localListing != nil || hostListings[hosts.selfName] != nil || statusFeed != nil
        if let saved = lane.agentSessionID, HostSessions.isValidAgentID(saved),
           statusFeed?.records.contains(where: { $0.agentID == saved && $0.state != .ended }) != true,
           ownKnown,
           lanePlaces.allSatisfy({ hostListings[$0] != nil }), lanePlaces.allSatisfy({ !unknownHosts.contains($0) }) {
            if let host = lane.host, known.contains(host) { return host }
            if let hub = hosts.hub?.name, known.contains(hub) { return hub }
        }
        return hosts.selfName
    }

    /// Whether a host-less Claude background lane's session is the hub's rather than this Mac's: its saved session is
    /// listed running on the hub and not here, or, with none saved or listed, only the hub's ledger names it.
    private func claudeLaneRunsOnHub(_ lane: AgentLane, backend: any LaneBackend, hub: String) -> Bool {
        if let saved = lane.agentSessionID, HostSessions.isValidAgentID(saved) {
            func running(_ records: [LaneStatus]?) -> Bool {
                records?.contains { $0.agentID == saved && $0.state != .ended } ?? false
            }
            if running(localListing?.claude) || running(statusFeed?.records) { return false }
            if running(hostListings[hub]?.claude) { return true }
        }
        // The hub's bindings tie this lane to a session the hub runs and this Mac does not: the lane is the hub's, as it is
        // on the hub, whatever the ledgers say.
        if let config = effectiveHostSessions, let bound = hostListings[hub]?.bindings[config.bindingKey(lane)],
           HostSessions.isValidAgentID(bound), hostListings[hub]?.claude.contains(where: { $0.agentID == bound && $0.state != .ended }) == true,
           !isLive(.init(host: nil, agentID: bound)) {
            return true
        }
        let name = DetachedSessions.laneName(lane, backend: backend)
        if ledger.claim(laneID: lane.id, name: name) != nil { return false }
        return hostLedgers[hub]?.claim(laneID: lane.id, name: name) != nil
    }

    /// Another Mac than this one that lists a host-less Claude lane's saved session running while this Mac does not: the
    /// lane was made on that Mac and the shared list carries no host for it, so the Mac it runs on is read from the sessions
    /// the hosts list. Nil when this Mac runs it, when none lists it, or when more than one does.
    private func otherHostRunningSaved(_ lane: AgentLane, selfName: String) -> String? {
        func running(_ records: [LaneStatus]?, _ matches: (LaneStatus) -> Bool) -> Bool {
            records?.contains { $0.state != .ended && matches($0) } ?? false
        }
        let matches: (LaneStatus) -> Bool
        if let saved = lane.agentSessionID, HostSessions.isValidAgentID(saved) {
            matches = { $0.agentID == saved }
        } else if let path = lane.directory?.path {
            // A row that knows no session id (one an app lists for a folder) is the one running session in its folder.
            let folder = LaneStatusMatch.normalizedPath(path)
            matches = { $0.directory.map(LaneStatusMatch.normalizedPath) == folder }
        } else {
            return nil
        }
        if running(localListing?.claude, matches) || running(statusFeed?.records, matches)
            || running(hostListings[selfName]?.claude, matches) { return nil }
        let hosts = hostListings.filter { $0.key != selfName && running($0.value.claude, matches) }.map(\.key)
        return hosts.count == 1 ? hosts[0] : nil
    }

    /// The Mac a host-less Claude background lane's session runs on: nil for this Mac, else the hub's name.
    private func claudeSessionHost(for lane: AgentLane) -> String? {
        guard let hosts = listingHosts, let found = sessionHost(for: lane), found != hosts.selfName else { return nil }
        return found
    }

    /// Attach the lane launch is waiting on, once its host has answered and
    /// lists the lane's own session exactly. An unknown host or a lane with
    /// no exact session attaches nothing.
    private func attachPendingFromHosts() {
        guard let id = launchAttachPending else { return }
        guard selectedID == id, let session = sessions[id], !session.isAttached,
              let config = effectiveHostSessions, let host = sessionHost(for: session.lane) else {
            launchAttachPending = nil
            return
        }
        guard let listing = hostListings[host] else {
            // A host that is never asked (not a Mac) or did not answer leaves
            // the lane to be attached by hand.
            let asked = listingHosts.map { HostSessions.askedHosts($0).contains { $0.name == host } } ?? false
            if unknownHosts.contains(host) || !asked { launchAttachPending = nil }
            return
        }
        launchAttachPending = nil
        let remote = host == listingHosts?.selfName ? nil : host
        guard let target = HostSessions.target(for: session.lane, backend: session.backend, listing: listing,
                                               config: config, remoteHost: remote),
              let launch = HostSessions.launch(target, lane: session.lane, shell: AgentLaneSession.loginShell,
                                               config: config) else { return }
        attachOnly(id, with: launch, focus: isShowing)
    }

    public func toggleDock(newLaneDirectory: URL? = nil) {
        if dockVisible { hideDock() } else { showDock(newLaneDirectory: newLaneDirectory) }
    }

    // MARK: Sending text

    /// Type `text` into a lane's agent without switching to it. When no
    /// program there takes a paste, the text goes on the clipboard instead
    /// and the result says so.
    public enum SendResult: Equatable, Sendable { case sent, copied }

    @discardableResult
    public func send(_ text: String, to id: AgentLane.ID? = nil, submit: Bool = false) -> SendResult {
        if let session = (id ?? selectedID).flatMap({ sessions[$0] }), session.send(text, submit: submit) {
            claimOwnership(of: session)
            return .sent
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        return .copied
    }

    // MARK: Naming, duplicating, switching agent

    /// Give a row a name of the person's own; nil returns to the automatic name.
    /// A new name also renames the agent's own session, when its backend has
    /// a ``LaneBackend/renameCommand`` and ``renamesAgentSession`` is on;
    /// see ``renameAgentSession(_:to:)``.
    public func rename(_ id: AgentLane.ID, to name: String?) {
        let before = sessions[id]?.customTitle
        setName(id, to: name)
        guard let session = sessions[id] else { return }
        if let value = session.customTitle {
            guard value != before else { return }
            session.titleSync.rowRenamed(to: value)
            saveTitleSync(id)
            flushPendingRename(id)
        } else {
            session.titleSync.rowReset(sessionTitle: session.sessionTitle)
            saveTitleSync(id)
            session.showRenameNotice(nil)
        }
    }

    /// When each row's name last changed, here or on another Mac, as the
    /// shared list records it.
    var nameChangedAt: [AgentLane.ID: Date] {
        get {
            (defaults.dictionary(forKey: keys.nameTimes) as? [String: Double] ?? [:]).mapValues { Date(timeIntervalSince1970: $0) }
        }
        set {
            defaults.set(newValue.mapValues(\.timeIntervalSince1970), forKey: keys.nameTimes)
        }
    }

    /// The row's name only, as a restored or duplicated lane takes it. `at`
    /// is when the name was changed, for one taken from another Mac.
    func setName(_ id: AgentLane.ID, to name: String?, at changed: Date? = nil) {
        let name = name?.trimmingCharacters(in: .whitespaces)
        let value = name?.isEmpty == false ? name : nil
        if value != layout.names[id] {
            var times = nameChangedAt
            times[id] = changed ?? Date()
            nameChangedAt = times
        }
        sessions[id]?.customTitle = value
        if let value { layout.names[id] = value } else { layout.names.removeValue(forKey: id) }
        // Any other name (the person's, another Mac's, the agent's title) is not the one the app made.
        if let made = appMadeNames[id], made != value { appMadeNames[id] = nil }
    }

    /// Row names the app made, by lane id, as long as the row has that name.
    var appMadeNames: [AgentLane.ID: String] {
        get { defaults.dictionary(forKey: keys.appMadeNames) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: keys.appMadeNames) }
    }

    /// Give a row a name the app made up for it: it shows until the agent's own title replaces it, and is never
    /// sent to the agent.
    func setAppMadeName(_ id: AgentLane.ID, to name: String) {
        setName(id, to: name)
        if let value = sessions[id]?.customTitle { appMadeNames[id] = value }
    }

    /// Whether the row's name is one the app made, which the agent's title replaces. A copy made before such names
    /// were recorded is known by its form, "<name> <n>", with no rename of the person's waiting, sent or settled.
    func isAppMadeName(_ id: AgentLane.ID) -> Bool {
        guard let session = sessions[id], let name = session.customTitle else { return false }
        if let made = appMadeNames[id] { return made == name }
        let sync = session.titleSync
        return Self.looksNumbered(name) && !sync.hasPending && !sync.isAwaiting && sync.acknowledged == nil
    }

    /// "<name> <n>" with n of 2 or more: the form a copy's name takes.
    static func looksNumbered(_ name: String) -> Bool {
        let parts = name.trimmingCharacters(in: .whitespaces).split(separator: " ")
        guard parts.count >= 2, let last = parts.last, let n = Int(last), n >= 2, String(n) == last else { return false }
        return true
    }

    /// Type the backend's rename command into the lane's agent, so its own
    /// session takes the name too. It is typed only when the lane is attached
    /// here, the agent has the terminal, is not running a turn or asking
    /// permission, and its input line reads as empty; otherwise nothing is
    /// typed, and the row says why for a moment when that is worth knowing.
    @discardableResult
    public func renameAgentSession(_ id: AgentLane.ID, to name: String) -> AgentRenameOutcome {
        guard let session = sessions[id] else { return .notAttached }
        let command = session.backend.renameCommand.flatMap { LaneRename.command(format: $0, name: name) }
        let outcome = AgentRenameOutcome.decide(command: command, enabled: renamesAgentSession,
                                                attached: session.isAttached, agentInForeground: session.acceptsText,
                                                state: session.record?.state,
                                                runsWhileBusy: runsRenameWhileBusy(session),
                                                input: { session.readInputLine() })
        if outcome == .sent, let command { session.typeCommand(command) }
        session.showRenameNotice(outcome.notice)
        return outcome
    }

    /// An attached Codex lane in a tmux session of this Mac, confirmed as Codex by its own status or by
    /// the thread its session was matched to. Only the row's message depends on it.
    func isTmuxCodexAttached(_ session: AgentLaneSession) -> Bool {
        guard session.isAttached, isThisMac(session.lane.host), SessionIdentity.agentName(of: session.backend) == "codex",
              let command = session.backend as? CommandLaneBackend, let tmux = command.tmuxSessions, tmux.host == nil,
              session.lane.sessionName != nil || session.isPresentByName else { return false }
        return session.record?.agent == "codex" || codexBindings[session.id] != nil
    }

    /// Type a queued rename into the lane's agent if it can take it now. A
    /// lane that is busy, asking permission, has text typed, or whose agent
    /// is not in front keeps the rename queued for the next sweep; one that
    /// cannot rename at all drops it.
    ///
    /// A Codex row is never typed into: its name is written to the thread itself (``flushCodexRename(_:name:now:)``).
    func flushPendingRename(_ id: AgentLane.ID, now: Date = Date()) {
        guard let session = sessions[id], let name = session.titleSync.pending else { return }
        // A name being written to a Codex chat is settled by the end of that write, never by a sweep reading it
        // back first: the write's end holds the name and gives it to the open chat (``flushCodexRename(_:name:now:)``).
        if codexRenamesGoing[id] != nil { return }
        // The agent already has the name (it was given there, or sent before): nothing to send, nothing to say.
        if session.titleSync.settled(by: session.sessionTitle) {
            saveTitleSync(id)
            session.showRenameNotice(nil)
            return
        }
        if renamesAgentSession, isCodexRow(session) {
            flushCodexRename(id, name: name, now: now)
            return
        }
        let command = session.backend.renameCommand.flatMap { LaneRename.command(format: $0, name: name) }
        let outcome = AgentRenameOutcome.decide(command: command, enabled: renamesAgentSession,
                                                attached: session.isAttached, agentInForeground: session.acceptsText,
                                                state: session.record?.state,
                                                runsWhileBusy: runsRenameWhileBusy(session),
                                                notInFront: isTmuxCodexAttached(session) ? .cannotSendThroughTmux : .agentNotInForeground,
                                                input: { session.readInputLine() })
        switch outcome {
        case .sent:
            if let command { session.typeCommand(command) }
            session.titleSync.typed()
            saveTitleSync(id)
            session.showRenameNotice(nil)
        case .notSupported, .disabled:
            session.titleSync.rowReset(sessionTitle: session.sessionTitle)
            saveTitleSync(id)
            session.showRenameNotice(nil)
        case .notAttached, .agentNotInForeground, .cannotSendThroughTmux, .busy, .askingPermission, .inputNotEmpty, .inputUnknown:
            if let command, startHeadlessRename(id, command: command, name: name) {
                // One is under way, so nothing is said until it fails.
                session.clearRenameNotice(kind: .waiting)
                return
            }
            // A rename that has not gone through stays on the row, so it
            // never just fails to arrive without anyone seeing.
            session.showRenameNotice(outcome.notice, for: nil, kind: .waiting)
        }
    }

    /// A Codex row: by its own status when it has one, else by its backend.
    func isCodexRow(_ session: AgentLaneSession) -> Bool {
        (session.record?.agent ?? session.polledRecord?.agent ?? SessionIdentity.agentName(of: session.backend)) == "codex"
    }

    /// Send a Codex row's waiting name to its own conversation, with no keystrokes, busy or not: through Codex's
    /// daemon when one runs, so the open chat shows it at once, else into its name index. The thread is the one
    /// the row's pane was just seen holding (a look is asked for when the last one is not recent), or for a row
    /// not in tmux the one its own status record names exactly. A record's thread is never enough for a tmux
    /// row, and nothing is sent for a session on another Mac: this Mac cannot name the thread there.
    func flushCodexRename(_ id: AgentLane.ID, name: String, now: Date = Date()) {
        guard let session = sessions[id], codexRenamesGoing[id] == nil else { return }
        if let retry = codexRenameRetryAt[id], now < retry { return }
        let thread: String
        var pane: (session: String, pid: Int32)?
        if let row = codexTmuxRows()[id] {
            if let binding = codexBindings[id], !binding.fromScreen, binding.session == row.ask.session,
               now.timeIntervalSince(binding.confirmedAt) <= Self.codexRenameFreshness {
                thread = binding.thread
                pane = binding.panePID.map { (row.ask.session, $0) }
            } else if let daemon = codexDaemonPanes[id], daemon.session == row.ask.session,
                      now.timeIntervalSince(daemon.seenAt) <= Self.codexRenameFreshness {
                // A client of Codex's daemon: which thread it shows is not known, so nothing is written for it.
                // Codex's own /rename typed into its pane names whatever chat that pane shows, and Codex saves it.
                // The name stays pending, also over a restart, until it was typed.
                let want = codexPaneWants[id]
                if want?.name != name || want?.session != daemon.session || want?.panePID != daemon.panePID || want?.thread != nil {
                    codexPaneWants[id] = CodexPaneWant(name: name, session: daemon.session, panePID: daemon.panePID, thread: nil)
                }
                deliverCodexPaneRename(id, now: now)
                return
            } else {
                codexLookWanted = true
                startCodexThreadBinding(now: now)
                return
            }
        } else if session.remoteStatus != nil || remoteStatusHost(for: session.lane) != nil || !isThisMac(session.lane.host) {
            // The Mac the chat runs on takes the name from the shared list and gives it to the chat there.
            session.showRenameNotice("Rename queued: the Mac this Codex chat runs on gives it the name", for: nil, kind: .waiting)
            return
        } else if let record = session.record, record.agent == "codex", session.recordMatchIsExact,
                  let named = record.sessionID, SessionTitle.isThreadID(named) {
            thread = named
        } else {
            session.showRenameNotice("Rename queued: it applies once this row’s Codex chat is known", for: nil, kind: .waiting)
            return
        }
        // The chat may already have the name (it was given there, or sent before the app last quit): settled, nothing sent.
        let index = SessionTitle.codexIndex(environment: transcripts.environment)
        let names = SessionTitle.codexNames(in: index)
        let prior = names[thread] ?? names[thread.lowercased()]
        if LaneTitleSync.same(prior, name), session.titleSync.settled(by: name) {
            saveTitleSync(id)
            session.showRenameNotice(nil)
            return
        }
        codexRenamesGoing[id] = name
        let runKey = session.runKey
        let renamer = codexRenamer()
        backgroundWork["codexRename.\(id)"] = Task { [weak self] in
            let outcome = await renamer(thread, name)
            guard let self else { return }
            self.codexRenamesGoing[id] = nil
            guard let session = self.sessions[id], session.runKey == runKey, session.titleSync.pending == name else { return }
            switch outcome {
            case .live, .indexOnly:
                self.codexRenameRetryAt[id] = nil
                // Only a chat with no name yet may still get a title Codex makes up in its first turn.
                session.titleSync.typed(holding: prior == nil ? Self.codexNameHold : nil)
                self.saveTitleSync(id)
                session.showRenameNotice(nil)
                // Written where Codex reads it, but the Codex open in the pane holds the thread itself and keeps
                // showing the old name, also when Codex's daemon took the write: it is typed there too.
                if let pane {
                    self.codexPaneWants[id] = CodexPaneWant(name: name, session: pane.session, panePID: pane.pid, thread: thread)
                    self.deliverCodexPaneRename(id)
                }
            case .failed:
                self.codexRenameRetryAt[id] = Date().addingTimeInterval(Self.codexRecheckInterval * 3)
                session.showRenameNotice("Rename queued: Codex did not take the name, trying again", for: nil, kind: .waiting)
            }
        }
    }

    /// Type a name that was written to a Codex chat into the Codex open in the row's pane, as
    /// ``CodexPaneRename`` allows: only when the row is open here, the pane is still the one a look confirmed
    /// in the last ``codexPaneFreshness`` seconds, and no turn is running by the pane or by the row's status. A
    /// newer name for the row drops it; one that cannot be typed now stays queued, the row says what for, and it is
    /// tried again, less often after each paste that could not be submitted (``codexPaneRetry(after:)``).
    func deliverCodexPaneRename(_ id: AgentLane.ID, now: Date = Date()) {
        guard let want = codexPaneWants[id], !codexPaneGoing.contains(id), let session = sessions[id] else { return }
        guard LaneTitleSync.same(session.customTitle, want.name) else {
            codexPaneWants[id] = nil
            return
        }
        if let retry = want.retryAt, now < retry { return }
        guard session.isAttached else {
            session.showRenameNotice(want.thread == nil ? "Rename queued: the open Codex chat gets the name once this row is open here"
                                     : "Codex chat renamed; the open chat shows the name once this row is open here", for: nil, kind: .waiting)
            return
        }
        guard codexPaneWantIsFresh(id, now: now), let tmux = codexTmuxRows()[id]?.tmux else {
            codexLookWanted = true
            startCodexThreadBinding(now: now)
            return
        }
        codexPaneGoing.insert(id)
        let typedBefore = codexPaneTypedAt
        codexPaneTypedAt = Date()
        let run = codexPaneTmux
        let pause = codexPanePause
        let runKey = session.runKey
        // The row's own status counts as well as the pane: either showing a turn or a question means wait.
        let busy: @Sendable () async -> Bool = { [weak self] in
            await MainActor.run { [LaneState.running, .permissionRequested].contains(self?.sessions[id]?.record?.state) }
        }
        backgroundWork["codexPane.\(id)"] = Task { [weak self] in
            let outcome = await CodexPaneRename.deliver(name: want.name, session: want.session, panePID: want.panePID,
                                                        pastedBefore: want.tries > 0, busy: busy,
                                                        tmux: tmux, run: run, pause: pause)
            guard let self else { return }
            self.codexPaneGoing.remove(id)
            // Only looked at: a rename Codex records now is the person's.
            if case .waiting = outcome { self.codexPaneTypedAt = typedBefore }
            guard self.codexPaneWants[id] == want, let session = self.sessions[id], session.runKey == runKey else { return }
            switch outcome {
            case .sent:
                self.codexPaneWants[id] = nil
                if want.thread == nil {
                    session.titleSync.typed()
                    self.saveTitleSync(id)
                }
                self.codexPaneTypedAt = Date()
                session.clearRenameNotice(kind: .waiting)
            case .waiting(let wait), .held(let wait):
                let saved = want.thread != nil
                session.showRenameNotice(saved ? wait.notice : wait.unsavedNotice, for: nil, kind: .waiting)
                if case .held = outcome {
                    self.codexPaneTypedAt = Date()
                    let tries = want.tries + 1
                    self.codexPaneWants[id]?.tries = tries
                    self.codexPaneWants[id]?.retryAt = Date().addingTimeInterval(Self.codexPaneRetry(after: tries) * self.codexPaneRetryScale)
                }
                // A name that can't be typed there is looked at again only once a minute: the pane may widen.
                if wait == .cannotType { self.codexPaneWants[id]?.retryAt = Date().addingTimeInterval(60) }
                if wait == .paneChanged { self.codexLookWanted = true }
            }
        }
    }

    /// Whether the pane a waiting name is for is still the one a look confirmed in the last ``codexPaneFreshness``
    /// seconds, with the same thread (or, for a client of Codex's daemon, still such a client).
    func codexPaneWantIsFresh(_ id: AgentLane.ID, now: Date = Date()) -> Bool {
        guard let want = codexPaneWants[id] else { return false }
        if let thread = want.thread {
            return codexBindings[id].map {
                $0.session == want.session && $0.thread == thread && $0.panePID == want.panePID
                    && now.timeIntervalSince($0.confirmedAt) <= Self.codexPaneFreshness
            } ?? false
        }
        return codexDaemonPanes[id].map {
            $0.session == want.session && $0.panePID == want.panePID && now.timeIntervalSince($0.seenAt) <= Self.codexPaneFreshness
        } ?? false
    }

    /// Whether the person typed a rename into some Codex just now: Codex records each slash command typed in it,
    /// and this app's own typing is left out. Used only to end a hold (``LaneTitleSync/endHold()``) early.
    func codexRenameWasTyped(since start: Date, now: Date = Date()) -> Bool {
        let home = transcripts.environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".codex")
        let file = (home as NSString).appendingPathComponent("slash_command_usage.json")
        guard let changed = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date,
              changed >= start, now.timeIntervalSince(changed) <= 30 else { return false }
        if let ours = codexPaneTypedAt, abs(changed.timeIntervalSince(ours)) <= 3 { return false }
        guard let data = FileManager.default.contents(atPath: file),
              let used = try? JSONSerialization.jsonObject(with: data) as? [String] else { return false }
        return used.contains("rename")
    }

    /// Whether the lane's agent runs a rename at once while a turn is under
    /// way: Claude Code does, whether it runs in a tmux lane or in a
    /// background session.
    func runsRenameWhileBusy(_ session: AgentLaneSession) -> Bool {
        if session.backend is ClaudeBackgroundLaneBackend { return true }
        if let command = session.backend as? CommandLaneBackend, command.statusAgent?.lowercased() == "claude" { return true }
        return session.record?.agent == "claude"
    }

    /// How long a lane waits to try a rename through its own attach again
    /// after one failed.
    static let headlessRetryDelay: TimeInterval = 60

    /// The attach a rename without a terminal runs, for a lane whose Claude
    /// session the daemon lists as running (here or on the Mac it runs on):
    /// nil when the lane's own terminal can take the rename, the session is
    /// asking permission or a question (its screen would take Return as the answer), or it is stopped, since attaching would start it.
    func headlessRenameLaunch(for session: AgentLaneSession) -> TerminalLaunch? {
        guard !session.isAttached,
              ![.permissionRequested, .waitingForInput].contains(session.record?.state),
              ![.permissionRequested, .waitingForInput].contains(session.polledRecord?.state),
              let listed = session.polledRecord, listed.event == ClaudeAgentsList.event, listed.state != .ended, listed.workerRunning == true,
              let agentID = listed.agentID, HostSessions.isValidAgentID(agentID) else { return nil }
        let host = remoteStatusHost(for: session.lane)
        return HostSessions.launch(.claude(id: agentID, host: host), lane: session.lane, shell: AgentLaneSession.loginShell,
                                   config: configuration.hostSessions ?? HostSessionsConfiguration())
    }

    /// One background attach in flight or waiting to be tried again, by row.
    /// `token` is its own, `runKey` the session object and `binding` the rename
    /// binding it was started for. While `active` it blocks every other run for the row, whatever happens
    /// to the row's session; once it has ended without renaming, `until` only
    /// delays another run for the same session object.
    struct HeadlessRun {
        var token: UUID
        var runKey: UUID
        var binding: Int
        var name: String
        var until: Date
        var active: Bool
    }
    var headlessRuns: [AgentLane.ID: HeadlessRun] = [:]
    /// The answer each row last took a remote title from.
    var remoteTitleReadAt: [AgentLane.ID: Date] = [:]

    /// The attach that types a rename; replaced in tests.
    var headlessRun: @Sendable (TerminalLaunch, String, [String: String]) async -> Bool = { launch, command, environment in
        await HeadlessAgentRename.run(launch, command: command, environment: environment)
    }

    /// How a row's session changed: it now shows another conversation, or the
    /// same one under a new short id (a merge or a resume).
    enum SessionChange { case another, sameConversation }

    /// Whether two full conversation ids, both known and valid, are one.
    static func sameConversation(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b, ClaudeBackgroundLaneBackend.isValidConversationID(a),
              ClaudeBackgroundLaneBackend.isValidConversationID(b) else { return false }
        return a.lowercased() == b.lowercased()
    }

    /// The row now shows another session (the person brought another one
    /// here, moved the row to another Mac, merged it into a different
    /// conversation, or reopened it as another agent): what was queued,
    /// settled or said about the old one no longer applies, and nothing
    /// started for it can touch the new one. The same conversation under a
    /// new short id keeps its state but still ends anything started for the old
    /// id. A refresh of the row, or a row learning its own id or name, is not
    /// this. Nothing is queued for the new session: only a rename made after
    /// the change is. Everything is saved here, before anything can attach.
    func rowSessionChanged(_ id: AgentLane.ID, _ change: SessionChange = .another) {
        guard let session = sessions[id] else { return }
        session.renameBinding += 1
        if change == .another {
            session.titleSync.sessionChanged()
            session.showRenameNotice(nil)
        }
        saveTitleSync(id)
    }

    /// Rename the lane's Claude session through an attach of its own, off
    /// the main thread. True when one is under way; the rename stays queued
    /// until the agent's title shows it, so a failed one is tried again.
    private func startHeadlessRename(_ id: AgentLane.ID, command: String, name: String) -> Bool {
        guard let session = sessions[id], let launch = headlessRenameLaunch(for: session) else { return false }
        if let run = headlessRuns[id], run.active || (run.runKey == session.runKey && run.until > Date()) { return true }
        let token = UUID()
        headlessRuns[id] = HeadlessRun(token: token, runKey: session.runKey, binding: session.renameBinding, name: name,
                                           until: .distantFuture, active: true)
        var environment = AgentLaneSession.scrubbed(ProcessInfo.processInfo.environment)
        environment.removeValue(forKey: "AGENTSMATE_LANE")
        let generation = session.renameBinding
        let run = headlessRun
        Task { [weak self] in
            let renamed = await run(launch, command, environment)
            await MainActor.run {
                guard let self else { return }
                // A result only ever settles its own run: it ends that entry and
                // no other, and only changes the row when the same session
                // object, the same binding and the same run are still the ones
                // it was started for. A run that ends for a row whose session
                // has changed leaves nothing behind, so the row can send again.
                let own = self.headlessRuns[id]?.token == token
                if own, let current = self.headlessRuns[id] {
                    let sameSession = self.sessions[id].map { $0.runKey == current.runKey && $0.renameBinding == current.binding } == true
                    // The limit on a late title starts only when the run with this token ends, and only for
                    // the row object it ran for, even if the row's short id changed meanwhile. The binding
                    // check above still guards everything else here; this looser check does nothing more.
                    if self.sessions[id]?.runKey == current.runKey { self.sessions[id]?.titleSync.sendEnded(run: token) }
                    if renamed || !sameSession {
                        self.headlessRuns[id] = nil
                    } else {
                        self.headlessRuns[id] = HeadlessRun(token: token, runKey: current.runKey, binding: current.binding, name: current.name,
                                                            until: Date().addingTimeInterval(Self.headlessRetryDelay), active: false)
                    }
                }
                guard own, let session = self.sessions[id], session.renameBinding == generation,
                      session.titleSync.pending == name else { return }
                guard renamed else {
                    session.showRenameNotice("Rename queued: couldn’t confirm the session took it, trying again later", for: nil, kind: .waiting)
                    return
                }
                session.titleSync.typed()
                self.saveTitleSync(id)
                session.clearRenameNotice(kind: .waiting)
            }
        }
        return true
    }

    private var placeholderTitlingStore: Set<AgentLane.ID> = []
    private var placeholderTitleGeneratorStore: (@Sendable (String?, String) async -> String?)?

    /// Rows already given a name for being placeholders, by lane id. Each is named once, ever.
    private var placeholderNamed: Set<AgentLane.ID> {
        get { Set(defaults.stringArray(forKey: keys.placeholderNamed) ?? []) }
        set { defaults.set(newValue.sorted(), forKey: keys.placeholderNamed) }
    }

    /// Name a row once when what it shows is a placeholder (see ``PlaceholderName``): a folder name with or without a
    /// counter or id, a bare tmux name. The name is derived from the person's own first request in the session, with no
    /// model call, in the form "Area · Short Task Title", and goes through ``rename(_:to:)``, the path a rename by the
    /// person takes, so the session and the row get it together, the same way, on every Mac. Only a placeholder is ever
    /// named: a name the person gave, a title the agent has, or any real name is never touched. Once named, a row is
    /// never named again, so it does not change as the summary does, and a rename by the person is just another name.
    func namePlaceholderRows() {
        var done = placeholderNamed
        for (id, session) in sessions where !done.contains(id) && !placeholderTitling.contains(id) {
            guard session.customTitle == nil, session.isAlive, session.recordMatchIsExact, session.lane.isClosable || detachedIDs.contains(id),
                  PlaceholderName.isPlaceholder(session.title, folder: session.lane.path, sessionName: session.lane.sessionName),
                  PlaceholderName.isPlaceholder(session.sessionTitle ?? "", folder: session.lane.path, sessionName: session.lane.sessionName)
                    || session.sessionTitle == nil,
                  let prompt = session.recentPrompts.first(where: { PlaceholderName.title(fromPrompt: $0) != nil }),
                  let cut = PlaceholderName.title(fromPrompt: prompt) else { continue }
            let area = session.lane.section
            let fallback = PlaceholderName.compose(area: area, title: cut)
            guard configuration.titlesPlaceholdersWithModel else {
                done.insert(id)
                rename(id, to: fallback)
                continue
            }
            // One call per session, never a second while it runs; the answer is applied only if the row is still a
            // placeholder with no name of the person's when it comes back.
            placeholderTitling.insert(id)
            let request = (session.summary?.isEmpty == false ? session.summary : nil) ?? prompt
            let generate = placeholderTitleGenerator
            Task { [weak self] in
                let made = await generate(area, request)
                await MainActor.run {
                    guard let self else { return }
                    self.placeholderTitling.remove(id)
                    guard let session = self.sessions[id], session.customTitle == nil,
                          PlaceholderName.isPlaceholder(session.title, folder: session.lane.path, sessionName: session.lane.sessionName),
                          !self.placeholderNamed.contains(id) else { return }
                    self.placeholderNamed = self.placeholderNamed.union([id])
                    self.rename(id, to: made ?? fallback)
                }
            }
        }
        if done != placeholderNamed { placeholderNamed = done.union(placeholderNamed) }
    }

    /// Rows whose title is being made now, so no second call starts for them.
    private var placeholderTitling: Set<AgentLane.ID> {
        get { placeholderTitlingStore }
        set { placeholderTitlingStore = newValue }
    }

    /// Makes the one-time title; replaced in tests.
    var placeholderTitleGenerator: @Sendable (String?, String) async -> String? {
        get { placeholderTitleGeneratorStore ?? PlaceholderTitler.generator(command: configuration.placeholderTitleCommand) }
        set { placeholderTitleGeneratorStore = newValue }
    }

    /// Retry every queued rename.
    func flushPendingRenames() {
        for (id, session) in sessions where session.titleSync.hasPending { flushPendingRename(id) }
    }

    /// A lane with no conversation file to read here (a background session,
    /// or one on another Mac) takes its title from the name the daemon lists
    /// its session under, which is its `/rename` title. The others read their file.
    func adoptDaemonTitle(of session: AgentLaneSession) {
        // A found row is that session: it takes the name the daemon lists it under as soon as the list says it
        // changed, not at the next sweep.
        if detachedIDs.contains(session.id), let name = session.polledName,
           let own = DetachedSessions.ownAgentID(ofLaneID: session.id), session.polledRecord?.agentID == own,
           let index = lanes.firstIndex(where: { $0.id == session.id }), !lanes[index].title.hasPrefix(name) {
            lanes[index].title = name
            session.update(lane: lanes[index])
        }
        guard let name = session.polledName,
              LaneTranscriptCache.Source(session.record).flatMap({ transcripts.path(for: $0) }) == nil else { return }
        adopt(sessionTitle: name, for: session.id)
    }

    /// The title of a session that runs on another Mac, as that Mac's last
    /// answer gave it for exactly that session. A missing, failed or old answer
    /// gives nothing, and the row's name is left alone.
    func adoptRemoteTitles(now: Date = Date()) {
        for (id, session) in sessions {
            guard let host = session.remoteStatus?.host, let reading = hostStatus[host],
                  now.timeIntervalSince(reading.at) <= Self.remoteStatusMaxAge,
                  // The record the row shows must be one that answer itself gave: this Mac's
                  // own record of a session with the same id is not what that Mac saw.
                  let record = session.record, reading.records.contains(record),
                  let sessionID = record.sessionID, !sessionID.isEmpty,
                  let read = reading.title(sessionID: sessionID, agent: record.agent),
                  now.timeIntervalSince(read.at) <= Self.remoteTitleMaxAge,
                  // One title read is one read, however often the rows are swept, and
                  // a newer status answer that brought none does not make it a new one.
                  remoteTitleReadAt[id] != read.at else { continue }
            remoteTitleReadAt[id] = read.at
            adopt(sessionTitle: read.title, for: id)
        }
    }

    /// Take a session title read from the agent: the row follows it when it
    /// is a change the row has not already made or sent.
    func adopt(sessionTitle title: String?, for id: AgentLane.ID, now: Date = Date(),
               mayTake: ((String) -> Bool)? = nil) {
        guard let session = sessions[id] else { return }
        session.update(sessionTitle: title)
        guard renamesAgentSession else { return }
        let before = session.titleSync
        // Rows on one session cannot each take its title: it would paint
        // them all alike, so each keeps its own name.
        if sharesBackendSession(id) { return }
        // The name a Codex write is still sending, read back before the write is known to be done: left for the
        // write's end, which holds it and types it into the open chat. Settled here first, the write's end would
        // find nothing waiting and do neither. The next sweep reads it again.
        if let going = codexRenamesGoing[id], let title, LaneTitleSync.same(title, going) { return }
        // A held name gives way at once to one the person typed into Codex: only a title Codex made up is held off.
        if let held = session.titleSync.holdStarted, let title, !LaneTitleSync.same(title, session.titleSync.heldName),
           isCodexRow(session), codexRenameWasTyped(since: held, now: now) {
            session.titleSync.endHold()
        }
        if let name = session.titleSync.observe(title: title, rowName: session.customTitle, now: now), mayTake?(name) ?? true {
            setName(id, to: name)
        }
        if session.titleSync != before { saveTitleSync(id) }
        if before.hasPending, !session.titleSync.hasPending { session.clearRenameNotice(kind: .waiting) }
    }

    /// After a row's rename state was put back from a copy: a remembered late name that has no
    /// end must have the run now going for this row object to end it, or it gets its full limit now.
    func limitLateTitlesWithoutARun(_ id: AgentLane.ID, now: Date = Date()) {
        guard let session = sessions[id] else { return }
        let run = headlessRuns[id].flatMap { $0.active && $0.runKey == session.runKey ? $0.token : nil }
        session.titleSync.limitEntriesWithoutARun(active: run, now: now)
    }

    func saveTitleSync(_ id: AgentLane.ID) {
        var all = defaults.dictionary(forKey: keys.titleSync) as? [String: String] ?? [:]
        all[id] = sessions[id]?.titleSync.acknowledged
        defaults.set(all, forKey: keys.titleSync)
        // A rename not yet delivered outlives the app: the row keeps its name,
        // and the agent is told at the next chance.
        var waiting = defaults.dictionary(forKey: keys.titlePending) as? [String: String] ?? [:]
        waiting[id] = sessions[id]?.titleSync.pending
        defaults.set(waiting, forKey: keys.titlePending)
    }

    /// The person's switch for renaming the agent's session with its lane,
    /// saved under ``AgentsModeKeys/renameAgentSession``; on unless they
    /// turn it off.
    public var renamesAgentSession: Bool {
        get { defaults.object(forKey: keys.renameAgentSession) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: keys.renameAgentSession)
            objectWillChange.send()
        }
    }

    /// Whether any registered backend can rename its agent's session, so
    /// Settings shows the switch.
    public var agentRenameAvailable: Bool { backends.values.contains { $0.renameCommand != nil } }

    /// Told when the person picks an icon or colour for a lane, with the new
    /// choice (nil for each means back to the app's own), so an app can keep
    /// it in its own model too.
    public var onIconChange: ((AgentLane, LaneIcon?, String?) -> Void)?

    /// Give a lane an icon and colour of the person's choosing; nil for both
    /// returns it to the app's own. Kept in ``layout``, so it survives
    /// relaunch and an app that syncs its lanes again.
    public func setIcon(_ icon: LaneIcon?, tint: String?, for id: AgentLane.ID) {
        layout.setIcon(icon, tint: tint, for: id)
        if let session = sessions[id] { applyIconOverride(to: session) }
        if let lane = lanes.first(where: { $0.id == id }) { onIconChange?(lane, icon, layout.tints[id]) }
    }

    private func applyIconOverride(to session: AgentLaneSession) {
        session.customIcon = layout.icons[session.id].flatMap(LaneIcon.init)
        session.customTintHex = layout.tints[session.id]
    }

    /// Backends whose command is installed on this Mac (others always count).
    public var installedBackends: [any LaneBackend] {
        availableBackends.filter { $0.id != Self.customBackendID && (($0 as? CommandLaneBackend)?.isInstalled ?? true) }
    }

    /// The app's own default for a new session, when the person has chosen
    /// neither a New Sessions agent nor a Runs backend in Settings; nil, or
    /// an id with no backend, keeps the first installed one. Set it to the
    /// backend the app starts new sessions on, so the New Session menus
    /// name the same agent.
    public var defaultNewSessionBackendID: (() -> String?)?

    /// The id of the backend built from the person's own command in Settings.
    public static let customBackendID = "agentsmate.custom"

    /// What a new lane runs: ``newSessionPlan(preferring:switchingOnUsage:usages:)``
    /// for what Settings says, so the person's New Sessions agent and the
    /// usage switch apply.
    public var newLaneBackendID: String { newSessionPlan().backendID }

    /// What Settings › Runs says a new lane runs, else the first installed
    /// backend, before the New Sessions agent or usage have a say.
    public var configuredNewLaneBackendID: String {
        let saved = defaults.string(forKey: keys.newLaneBackend) ?? ""
        if saved == Self.customBackendID {
            let command = defaults.string(forKey: keys.newLaneCommand)?.trimmingCharacters(in: .whitespaces) ?? ""
            if !command.isEmpty {
                register(CommandLaneBackend(id: Self.customBackendID, displayName: command.split(separator: " ").first.map(String.init) ?? command,
                                            command: command, returnsToShell: true))
                return Self.customBackendID
            }
        }
        if backends[saved] != nil { return saved }
        if let id = defaultNewSessionBackendID?(), backends[id] != nil { return id }
        return installedBackends.first?.id ?? CommandLaneBackend.shell.id
    }

    /// Open a lane the person can close, in `directory`, running what
    /// Settings says a new lane runs. `backendID` is the app's default for
    /// a new session: the person's New Sessions agent and the usage switch
    /// win over it (``newSessionPlan(preferring:switchingOnUsage:usages:)``)
    /// unless `followsAgentChoice` is false. `separate` makes it a session of
    /// its own with a name or variant nothing else has; it is off by default,
    /// so an automatic open keeps the folder's own name.
    @discardableResult
    public func openNewLane(in directory: URL? = nil, backendID: String? = nil, focus: Bool = true,
                            open shouldOpen: Bool = true, section: String? = nil,
                            followsAgentChoice: Bool = true, separate: Bool = false, origin: LaneChangeOrigin,
                            intent: LaneOpenIntent? = nil) -> AgentLaneSession? {
        let directory = directory.map(Self.canonicalFolder)
        let id = followsAgentChoice ? newSessionPlan(preferring: backendID, in: directory).backendID
            : backendID ?? configuredNewLaneBackendID
        if backends[id] == nil, id == CommandLaneBackend.shell.id { register(CommandLaneBackend.shell) }
        let name = backends[id]?.displayName ?? "Lane"
        var lane = AgentLane(id: UUID().uuidString, title: directory.map { "\(name) · \($0.lastPathComponent)" } ?? name,
                             directory: directory, backendID: id, isClosable: true, section: section)
        // `separate` is for a lane the person starts as new: a session of its own, never
        // the folder's plain name. Off, as it is for the automatic opens at launch and
        // for an empty list, the lane is the folder's own and reaches its own session.
        var keepsVariant = false
        if separate {
            let outcome = makeSeparateSession(&lane, host: .unset)
            guard outcome == .separate else {
                reportStartFailure(outcome, folder: lane.path, origin: origin)
                return nil
            }
            keepsVariant = true
        }
        return add(lane, focus: focus, open: shouldOpen, after: nil, keepingVariant: keepsVariant, origin: origin, intent: intent)
    }

    /// What happens at launch, as Settings says: reopen the lanes open at
    /// quit (or the launch workspace), else open one new lane in the
    /// background, else nothing.
    public func performLaunchBehavior(newLaneDirectory: URL? = nil) {
        defer {
            restoreSettled = true
            sharedLanes?.start()
        }
        let reopen = defaults.object(forKey: keys.reopenLast) as? Bool ?? true
        if reopen, configuration.workspaceFile != nil, restoreAtLaunch() { return }
        if defaults.bool(forKey: keys.openAtLaunch), !lanes.contains(where: \.isClosable) {
            openNewLane(in: newLaneDirectory, focus: false, open: false, origin: .system)
        }
    }

    /// Every backend a lane can run on, by name. The backend of an accessory lane is left out: it runs that lane and
    /// nothing else, so no menu offers it for a new, duplicated or switched lane.
    public var availableBackends: [any LaneBackend] {
        let hidden = Set(accessoryLanes.map(\.backendID)).subtracting(listedLanes.map(\.backendID))
        return backends.values.filter { !hidden.contains($0.id) }.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    /// A new lane like this one, in the same folder and section, just after
    /// it, named "<name> 2" (or the next free number), running `backendID`
    /// or else what a new lane in that folder starts on.
    ///
    /// The copy starts a session of its own, the way a brand-new lane does,
    /// and never attaches one that is already running.
    @discardableResult
    public func duplicate(_ id: AgentLane.ID, backendID: String? = nil, focus: Bool = true,
                          origin: LaneChangeOrigin) -> AgentLaneSession? {
        guard canDuplicate(id, backendID: backendID) else { return nil }
        guard let source = lanes.first(where: { $0.id == id }), let session = sessions[id] else {
            // The menu offered this and the row has nothing to copy from: say so when the person chose it. A call
            // the menu would never offer stays quiet.
            if origin == .person {
                presentStartFailure("This row has no session to copy, so nothing was started.")
            }
            return nil
        }
        var lane = source
        lane.id = UUID().uuidString
        lane.isClosable = true
        if source.directory == nil { lane.directory = URL(fileURLWithPath: session.currentDirectory) }
        lane.backendID = backendID ?? duplicateBackendID(for: source, in: lane.directory)
        // A row on another Mac (the hub, from a client) is copied there by the app's wrapper, which starts the session
        // on that Mac; this Mac's own `claude` cannot.
        if backendID == nil, let wrapper = remoteDuplicateBackendID(for: source) { lane.backendID = wrapper }
        // A Claude background session is started by this Mac's own `claude`,
        // so a copy that will run one is a lane on this Mac, whatever name
        // the registry gave this Mac in the source row.
        if backends[lane.backendID] is ClaudeBackgroundLaneBackend { lane.host = nil }
        lane.section = layout.section(of: source)
        // The copy is a lane of its own, not another view of the same session:
        // the one naming rule gives it a name or variant nothing else has.
        let base = SessionNameKeys.cleanBase(session.title, fallback: source.title)
        // The host is settled by now (a Claude background copy starts here, a wrapper copy stays where its
        // source runs), so the names are gathered once, for the Mac the session will run on, and the row's name
        // and the session's name come from the same set.
        let taken = takenSessionNames(host: lane.host)
        let name = taken.firstFree(base: base)
        let outcome = makeSeparateSession(&lane, base: base, host: .keep, taken: taken)
        guard outcome == .separate else {
            reportStartFailure(outcome, folder: lane.path, origin: origin)
            return nil
        }
        if backends[lane.backendID]?.keepsRunningWhenDetached == true { lane.startsNewSession = true }
        // The copy sits where its source does: the same section, recorded as the person's own placement, and
        // pinned when the source is.
        layout.move(lane.id, to: lane.section)
        if layout.pinned.contains(source.id) { layout.setPinned(lane.id, true) }
        let added = add(lane, focus: focus, open: true, after: id, keepingVariant: true, origin: origin)
        // The app made this name up: the copy's own agent title replaces it, and it is never sent to the agent.
        setAppMadeName(lane.id, to: name)
        if let added { claimOwnership(of: added, created: true) }
        return added
    }

    /// Whether `host` names this Mac: nil, one of its own names, or the name
    /// the hosts registry gives it.
    func isThisMac(_ host: String?) -> Bool {
        guard let host, !host.isEmpty else { return true }
        let registry = liveRegistry
        let registryNames = liveSelfNameOverride.map { [$0] } ?? registry?.selfNames ?? []
        return AgentHosts.namesThisMac(host, names: AgentHosts.localNames(registry: registry).union(registryNames),
                                       registryNames: registryNames)
    }

    /// Whether a duplicate of a lane can work. A Claude background session
    /// is started by `claude` on this Mac, so a lane on another host cannot
    /// be copied onto it; the menu leaves that choice off rather than start
    /// something that only prints a refusal.
    public func canDuplicate(_ id: AgentLane.ID, backendID: String? = nil) -> Bool {
        guard let source = lanes.first(where: { $0.id == id }) else { return false }
        if backendID == nil, remoteDuplicateBackendID(for: source) != nil { return true }
        let target = backendID ?? duplicateBackendID(for: source, in: source.directory)
        guard canStartSeparately(backendID: target, folder: source.directory) else { return false }
        guard backends[target] is ClaudeBackgroundLaneBackend else { return true }
        return isThisMac(source.host)
    }

    /// The wrapper backend a copy of a row on another Mac runs on, when the copy would otherwise be a Claude
    /// background session this Mac cannot start there: the same wrapper a new session in that workspace uses. Nil for
    /// a row on this Mac, or one whose copy keeps its own backend.
    func remoteDuplicateBackendID(for source: AgentLane) -> String? {
        guard !isThisMac(source.host), let folder = source.directory,
              backends[duplicateBackendID(for: source, in: folder)] is ClaudeBackgroundLaneBackend else { return nil }
        return remoteWrapperBackendID(for: .init(id: "", name: folder.lastPathComponent, folder: folder,
                                                 host: Self.normalizedHost(source.host)))
    }

    /// What a "Same Agent" duplicate of `source` runs. A Claude background lane starts the way a new lane in its
    /// folder does (the app's new-lane start command, folder rules and all), but only while that is still Claude:
    /// the person's New Sessions choice for another agent does not apply, and neither does the usage switch. Any
    /// other lane keeps its own backend.
    func duplicateBackendID(for source: AgentLane, in folder: URL?) -> String {
        guard backends[source.backendID] is ClaudeBackgroundLaneBackend else { return source.backendID }
        let plan = newSessionPlan(in: folder, switchingOnUsage: false).backendID
        guard backends[plan] != nil else { return source.backendID }
        if let agent = agentKind(ofBackend: plan)?.agent, agent != "claude" { return source.backendID }
        return plan
    }

    /// The variant a new lane needs so it is a session of its own: nil when
    /// its backend's sessions end with their terminal or no lane of that
    /// backend uses its folder, else the next free number from 2.
    func freeVariant(for lane: AgentLane) -> String? {
        guard let backend = backends[lane.backendID], backend.keepsRunningWhenDetached else { return nil }
        let path = normalizedPath(lane.path)
        let sharing = lanes.filter { $0.backendID == lane.backendID && normalizedPath($0.path) == path }
        guard !sharing.isEmpty else { return nil }
        let used = Set(sharing.map { $0.variant ?? "1" })
        func name(_ variant: String) -> String? {
            var candidate = lane
            candidate.variant = variant
            return backend.sessionName(for: candidate)
        }
        // Some backends give every variant the same session name: a Claude
        // background lane is named after its folder. A session with that name
        // then says nothing about which variant is free. Checking it made
        // every number look taken, and the search never ended.
        let named = name("2") != name("3")
        // A variant whose session still runs with no row would attach it.
        let running = named ? Set(discovered.filter { $0.backendID == lane.backendID }.map(\.session.name)) : []
        let retired = Set(retiredVariants(backendID: lane.backendID, path: path))
        func isTaken(_ variant: String) -> Bool {
            if used.contains(variant) || retired.contains(variant) { return true }
            guard named, let session = name(variant) else { return false }
            return running.contains(session) || configuration.variantOccupied?(lane.backendID, session, lane.host) ?? false
        }
        if let free = (2...Self.maximumVariant).lazy.map(String.init).first(where: { !isTaken($0) }) { return free }
        // Everything in range is taken, or the app's check says yes to every
        // name. Take a number far outside it instead of searching on: this
        // runs on the main thread, from a menu. It skips the app's check, which
        // may never say no, but not the rows, closed lanes and sessions here.
        var fallback: String
        repeat { fallback = String(Int.random(in: 1_000_000...999_999_999)) }
        while used.contains(fallback) || retired.contains(fallback) || name(fallback).map(running.contains) == true
        return fallback
    }

    /// The variant for a separate new session on a wrapper: a large random number, never the
    /// next small one, because a wrapper attaches whatever session already has the name and
    /// the lists can miss one. It skips every number used in the folder by a row on any
    /// backend, every number a closed row on any backend had there, and every number whose
    /// session name (or "<folder> <number>" display name) is in `taken`. Only a few numbers
    /// reach the app's occupancy check, which can run a shell or ssh on the main thread.
    /// Nil, so that nothing starts, when the check says each one is taken, or when the
    /// backend's session name for a number cannot be worked out and so cannot be checked.
    func separateVariant(for lane: AgentLane, taken: SessionNameKeys) -> String? {
        guard let backend = backends[lane.backendID], backend.keepsRunningWhenDetached else { return nil }
        let path = normalizedPath(lane.path)
        let folderName = (lane.path as NSString).lastPathComponent
        var used = Set(lanes.filter { normalizedPath($0.path) == path }.map { $0.variant ?? "1" })
        for id in registeredBackendIDs { used.formUnion(retiredVariants(backendID: id, path: path)) }
        func name(_ variant: String) -> String? {
            var candidate = lane
            candidate.variant = variant
            return backend.sessionName(for: candidate)
        }
        guard let first = name("2"), let second = name("3"), first != second else { return nil }
        let running = Set(discovered.map(\.session.name))
        var outsideChecks = 0
        for _ in 0..<1000 {
            let candidate = String(variantNumberSource())
            if used.contains(candidate) || taken.contains("\(folderName) \(candidate)") { continue }
            guard let session = name(candidate) else { return nil }
            if taken.contains(session) || running.contains(session) { continue }
            guard let occupied = configuration.variantOccupied else { return candidate }
            outsideChecks += 1
            if !occupied(lane.backendID, session, lane.host) { return candidate }
            if outsideChecks >= Self.separateOutsideChecks { break }
        }
        return nil
    }

    /// The highest number ``freeVariant(for:)`` tries in order.
    static let maximumVariant = 500

    /// How many numbers a separate session may put to the app's occupancy check,
    /// which can run a shell or ssh with a timeout on the main thread.
    static let separateOutsideChecks = 3

    // MARK: Variants of closed lanes

    private func retiredKey(_ backendID: String, _ path: String) -> String { backendID + "|" + path }

    /// The variants lanes in a folder had when they were closed. A closed
    /// lane's session or resume entry can outlive its row, and a new lane
    /// that reused its variant would attach or resume it.
    func retiredVariants(backendID: String, path: String) -> [String] {
        (defaults.dictionary(forKey: keys.retiredVariants) as? [String: [String]])?[retiredKey(backendID, path)] ?? []
    }

    func retireVariant(of lane: AgentLane) {
        guard let variant = lane.variant, let backend = backends[lane.backendID], backend.keepsRunningWhenDetached else { return }
        var all = defaults.dictionary(forKey: keys.retiredVariants) as? [String: [String]] ?? [:]
        let key = retiredKey(lane.backendID, normalizedPath(lane.path))
        guard !(all[key] ?? []).contains(variant) else { return }
        all[key, default: []].append(variant)
        defaults.set(all, forKey: keys.retiredVariants)
    }

    // MARK: New lane in a section

    /// An `NSOpenPanel` for one folder, as a sheet on the key window when
    /// there is one. The default ``Configuration/chooseFolder``.
    public static func chooseFolderWithOpenPanel(startingAt folder: URL?) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        panel.message = "Choose the folder the new lane works in."
        panel.directoryURL = folder
        let response: NSApplication.ModalResponse
        if let window = NSApp.keyWindow {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = panel.runModal()
        }
        return response == .OK ? panel.url : nil
    }

    /// The group a lane is shown in.
    public func group(containing id: AgentLane.ID) -> LaneGroup? {
        groups.first { $0.lanes.contains { $0.id == id } }
    }

    /// Whether a group's + can start a lane in it: every group but Detached.
    public func canAddLane(to group: LaneGroup) -> Bool { !group.isDetached }

    /// Where the folder chooser opens for a new lane in `group`: the
    /// selected lane's folder when it is in the group, else the first
    /// lane's, else nil.
    public func startingFolder(for group: LaneGroup) -> URL? {
        let member = group.lanes.first { $0.id == selectedID } ?? group.lanes.first
        guard let member else { return nil }
        if let directory = member.directory { return directory }
        return sessions[member.id].map { URL(fileURLWithPath: $0.currentDirectory, isDirectory: true) }
    }

    /// Ask for a folder with ``Configuration/chooseFolder``, then open a
    /// lane running `backendID` there, in `group`'s section (pinned when
    /// `group` is Pinned), and select it. Cancelling changes nothing. A
    /// folder another lane of that backend already uses gets a session of
    /// its own (``AgentLane/variant``).
    @discardableResult
    public func newLane(in group: LaneGroup, backendID: String, focus: Bool = true,
                        origin: LaneChangeOrigin) async -> AgentLaneSession? {
        await newLane(in: group, backendID: backendID, focus: focus, folder: nil, origin: origin)
    }

    private func newLane(in group: LaneGroup, backendID: String, focus: Bool, folder chosen: URL?,
                         origin: LaneChangeOrigin) async -> AgentLaneSession? {
        guard canAddLane(to: group), backends[backendID] != nil else { return nil }
        var picked = chosen
        if picked == nil { picked = await configuration.chooseFolder(startingFolder(for: group)) }
        guard let folder = picked else { return nil }
        let section = group.isPinned ? nil : group.section
        let name = backends[backendID]?.displayName ?? "Lane"
        var lane = AgentLane(id: UUID().uuidString, title: "\(name) · \(folder.lastPathComponent)",
                             directory: folder, backendID: backendID, isClosable: true, section: section)
        // A wrapper that cannot name a second session would attach the folder's own: not offered.
        let outcome = makeSeparateSession(&lane, host: .unset)
        guard outcome == .separate else {
            reportStartFailure(outcome, folder: lane.path, origin: origin)
            return nil
        }
        // A person's move wins over a lane's own section, so record this
        // one as theirs: the lane stays where its + was pressed.
        layout.move(lane.id, to: section)
        if group.isPinned { layout.setPinned(lane.id, true) }
        let added = add(lane, focus: focus, open: true, after: nil, keepingVariant: true, origin: origin)
        if let added { claimOwnership(of: added, created: true) }
        return added
    }

    /// Say why a separate session was not started, in the window's own alert.
    ///
    /// Only the person's own action is told. A start that anything automatic reaches (`.system`, which is also what
    /// the deprecated calls without an origin count as) fails quietly: an automatic failure never shows an alert.
    func reportStartFailure(_ outcome: SeparateOutcome, folder: String, origin: LaneChangeOrigin) {
        guard origin == .person, let text = outcome.failureText(folder: (folder as NSString).lastPathComponent) else { return }
        presentStartFailure(text)
    }

    /// An alert on the key window (or its own, with none), shown the moment the person's action fails, whichever
    /// view is on screen, and never kept to appear later.
    nonisolated static func showStartFailureAlert(_ text: String) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
            // Only a running app shows an alert: a modal one would block a process that has no window to answer it.
            guard NSApp?.isRunning == true else { return }
            let alert = NSAlert()
            alert.messageText = "Can't Start a Session"
            alert.informativeText = text
            alert.addButton(withTitle: "OK")
            // A sheet on a window, never a modal alert of its own: with no window to answer it, it would block.
            // Any window of the app will do, even one that is not key (a command from the Dock or a menu can come with
            // none key). No window is opened and focus is not taken. With no window at all there is nowhere to
            // show it: the app beeps and logs a line with no folder, session or path in it.
            if let window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: \.isVisible)
                ?? NSApp.windows.first(where: { $0.canBecomeMain }) {
                alert.beginSheetModal(for: window) { _ in }
            } else {
                NSSound.beep()
                Logger(subsystem: "AgentsMate", category: "NewSession").notice("A new session was not started, and no window was open to say why.")
            }
            }
        }
    }

    /// Ask for a folder, then open a lane in `group` there on the agent a
    /// new session starts on for that folder
    /// (``newSessionPlan(preferring:in:switchingOnUsage:usages:)``).
    @discardableResult
    public func newSessionLane(in group: LaneGroup, focus: Bool = true,
                               origin: LaneChangeOrigin) async -> AgentLaneSession? {
        guard canAddLane(to: group) else { return nil }
        guard let chosen = await configuration.chooseFolder(startingFolder(for: group)) else { return nil }
        // One resolved folder for the check, the plan and the lane itself.
        let folder = Self.canonicalFolder(chosen)
        return await newLane(in: group, backendID: newSessionPlan(in: folder).backendID, focus: focus,
                             folder: folder, origin: origin)
    }

    /// Run a lane the person opened on another backend, keeping its name,
    /// section and place. Its terminal restarts.
    /// Fixed lanes the person reopened as another agent, by lane id.
    private var backendOverrides: [AgentLane.ID: String] {
        get { (defaults.dictionary(forKey: keys.backendOverrides) as? [String: String]) ?? [:] }
        set { defaults.set(newValue, forKey: keys.backendOverrides) }
    }

    /// The backend each row the app lists itself has from the app, before any reopen.
    private var appBackendIDs: [AgentLane.ID: String] = [:]

    /// Whether this Mac reaches the lanes through a hub that is another Mac.
    var isClientOfHub: Bool {
        guard let hosts = agentHosts, let hub = hosts.hub?.name else { return false }
        return hub != hosts.selfName
    }

    /// The agent a row the app lists itself was reopened as, as this Mac
    /// writes it into the shared list. A client writes none until it has
    /// once taken the list's: a choice it made before the list carried
    /// them never replaces the hub's.
    private func sharedAgent(of id: AgentLane.ID) -> String? {
        guard syncedRowIDs.contains(id), !detachedIDs.contains(id),
              !isClientOfHub || defaults.bool(forKey: keys.sharedAgentsTaken) else { return nil }
        return backendOverrides[id]
    }

    /// Run each row the app lists itself on the agent the shared list holds
    /// for it, so every Mac runs it on the same one. A row reopened here
    /// since the sync began keeps its new agent, which the next sync writes.
    /// The hub's list already holds the hub's own choices, so on the hub
    /// nothing changes unless another Mac reopened the row.
    private func followSharedAgents(_ list: SharedLaneList, captured: [SharedLaneList.Lane]) {
        let selfName = agentHosts?.selfName
        var listed: [String: String] = [:]
        for entry in list.lanes where entry.overlay == true { listed[entry.id] = entry.agent }
        var wrote: [String: String] = [:]
        for entry in SharedFoundIDs.localEntries(captured, selfName: selfName) where entry.overlay == true {
            wrote[entry.id] = entry.agent
        }
        for lane in lanes where syncedRowIDs.contains(lane.id) && !lane.isClosable && !detachedIDs.contains(lane.id) {
            guard wrote[lane.id] == sharedAgent(of: lane.id) else { continue }
            let theirs = listed[lane.id]
            guard theirs != backendOverrides[lane.id] else { continue }
            followAgent(lane.id, theirs)
        }
        if isClientOfHub { defaults.set(true, forKey: keys.sharedAgentsTaken) }
    }

    /// Run the row `id` on `agent`, or on the app's own agent for nil. A row
    /// that was running here attaches again to what its new agent already
    /// runs, as at launch; nothing new is started for it.
    private func followAgent(_ id: AgentLane.ID, _ agent: String?) {
        guard let target = agent ?? appBackendIDs[id], let backend = backends[target] else { return }
        var overrides = backendOverrides
        overrides[id] = agent
        backendOverrides = overrides
        guard let index = lanes.firstIndex(where: { $0.id == id }), lanes[index].backendID != target,
              let session = sessions[id] else { return }
        let wasRunning = session.isAttached || session.isStarted
        clearEndedSession(session)
        session.detach()
        lanes[index].backendID = target
        session.update(lane: lanes[index])
        session.update(backend: backend)
        rowSessionChanged(id)
        apply(statusFeed?.records ?? [])
        if wasRunning { launchReattachPending.insert(id) }
    }

    /// Reopen a lane running another agent: the row keeps its place, name and
    /// folder, and attaches with `backendID` from now on. The session it was
    /// attached to keeps running, so its conversation can be reopened later.
    public func reopen(_ id: AgentLane.ID, as backendID: String) {
        guard let index = lanes.firstIndex(where: { $0.id == id }), let backend = backends[backendID],
              let session = sessions[id] else { return }
        if lanes[index].backendID != backendID {
            if !lanes[index].isClosable { backendOverrides[id] = backendID }
            // The person chose another agent for the row: it is no longer waiting on the session that ended.
            clearEndedSession(session)
            session.detach()
            lanes[index].backendID = backendID
            // Another agent than Claude holds no Claude session, so the row's saved one goes with the switch.
            if !DetachedSessions.runsClaude(backend), backend.keepsRunningWhenDetached {
                lanes[index].agentSessionID = nil
                lanes[index].agentConversationID = nil
            }
            session.update(lane: lanes[index])
            session.update(backend: backend)
            rowSessionChanged(id)
            apply(statusFeed?.records ?? [])
        }
        open(id, origin: .person, intent: .resume)
    }

    /// Reopen the selected lane as the `index`th choice (zero-based).
    public func reopenSelected(choice index: Int) {
        guard let id = selectedID, configuration.reopenChoices.indices.contains(index) else { return }
        reopen(id, choice: configuration.reopenChoices[index])
    }

    /// Reopen a lane as `choice`: on its backend, or for
    /// ``LaneReopenChoice/Kind/sameAgent`` on the backend it has now, in a
    /// fresh terminal.
    public func reopen(_ id: AgentLane.ID, choice: LaneReopenChoice) {
        if choice.kind == .sameAgent { reattach(id, origin: .person) } else { reopen(id, as: choice.backendID) }
    }

    /// The first Reopen As choice of `kind`, if the app offers one.
    public func reopenChoice(_ kind: LaneReopenChoice.Kind) -> LaneReopenChoice? {
        configuration.reopenChoices.first { $0.kind == kind }
    }

    /// Reopen a lane as the app's choice of `kind`. False when the app
    /// offers none, or there is no such lane.
    @discardableResult
    public func reopen(_ id: AgentLane.ID, kind: LaneReopenChoice.Kind) -> Bool {
        guard sessions[id] != nil, let choice = reopenChoice(kind) else { return false }
        reopen(id, choice: choice)
        return true
    }

    /// Reopen the selected lane as the app's choice of `kind`.
    @discardableResult
    public func reopenSelected(kind: LaneReopenChoice.Kind) -> Bool {
        guard let id = selectedID else { return false }
        return reopen(id, kind: kind)
    }

    public func switchBackend(_ id: AgentLane.ID, to backendID: String) {
        guard let index = lanes.firstIndex(where: { $0.id == id }), lanes[index].isClosable,
              lanes[index].backendID != backendID, let backend = backends[backendID],
              let session = sessions[id] else { return }
        let wasAttached = session.isAttached
        clearEndedSession(session)
        lanes[index].backendID = backendID
        session.update(lane: lanes[index])
        session.update(backend: backend)
        rowSessionChanged(id)
        if wasAttached { reattach(id, origin: .system, intent: .resume) }
        apply(statusFeed?.records ?? [])
    }

    #if DEBUG
    /// For tests: given to every session as it is made, so a row that attaches itself the moment it appears is seen
    /// and nothing runs. Told the row's id and the attach-only launch.
    var sessionStartProbeForTests: ((AgentLane.ID, TerminalLaunch?) -> Void)?
    #endif
    /// What `claude agents --json --all` printed, for a test; the real one runs when nil. Release builds read it too,
    /// so it is declared in every configuration and simply stays nil outside tests.
    var claudeListForTests: (@Sendable (String) -> Data?)?
    /// Where Claude keeps its conversations' transcripts, for Open Session by ID; a test points it elsewhere.
    var claudeProjectsFolder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects", isDirectory: true)
    /// Rows whose open is waiting for the agent's own list.
    var claudeOpensPending: Set<AgentLane.ID> = []

    private func makeSession(for lane: AgentLane) {
        if let existing = sessions[lane.id] {
            existing.update(lane: lane)
            applyIconOverride(to: existing)
            return
        }
        guard let backend = backends[lane.backendID] ?? backends["shell"] ?? Optional(CommandLaneBackend.shell) else { return }
        let session = AgentLaneSession(lane: lane, backend: backend)
        let id = lane.id
        #if DEBUG
        if let probe = sessionStartProbeForTests { session.startProbeForTests = { probe(id, $0) } }
        #endif
        session.watchesCodexLock = agentKind(ofBackend: lane.backendID)?.agent == "codex"
        session.onWantsAttention = { [weak self] session in self?.laneWantsAttention(session) }
        session.onAttentionChange = { [weak self] _ in self?.updateBadge() }
        session.onUserInteraction = { [weak self] session in
            self?.lastUserInteraction = Date()
            self?.claimOwnership(of: session)
        }
        session.customTitle = layout.names[id]
        session.titleSync = LaneTitleSync(acknowledged: (defaults.dictionary(forKey: keys.titleSync) as? [String: String])?[id],
                                          pending: session.customTitle.flatMap { name in
                                              (defaults.dictionary(forKey: keys.titlePending) as? [String: String])?[id]
                                                  .flatMap { $0 == name ? $0 : nil }
                                          })
        session.onShortcut = { [weak self] shortcut in self?.handle(shortcut, from: id) ?? false }
        session.shortcutResolver = { [weak self] event in self?.shortcuts.terminalShortcut(for: event) }
        session.onOpenLink = { [weak self] url in self?.onOpenLink?(url, id) ?? false }
        session.onBackgroundSessionRefusal = { [weak self] sessionID in
            self?.openRunningSession(sessionID, near: id, origin: .system)
        }
        session.onSectionFromAgent = { [weak self] section in
            guard let self, self.layout.assignments[id] == nil, self.layout.section(of: lane) != section else { return }
            self.layout.move(id, to: section)
        }
        session.onDirectoryChange = { [weak self] session in self?.laneDirectoryChanged(session) }
        session.onTerminalOutput = { [weak self] session in self?.endedSessionOutput(session) }
        session.onTerminalEnded = { [weak self] session in self?.endedSessionTerminalEnded(session) }
        session.onClaudeAttached = { [weak self] _ in self?.recordBackgroundSessionIDs(self?.statusFeed?.records ?? []) }
        if configuration.closesLaneWhenSessionEnds != nil, defaults.stringArray(forKey: keys.endedSessions)?.contains(id) == true {
            if Self.keepsEndedSessionAcrossLaunch(backend) {
                session.endedSession = .unconfirmed
            } else {
                // Left by an earlier version for a Claude row: forgotten, so the row attaches its own session again.
                forgetEndedSession(id)
            }
        }
        session.onAttachmentChange = { [weak self] session in
            guard let self else { return }
            if session.isStarted {
                self.restoredPending.remove(session.id)
                self.reattachAwaiting.remove(session.id)
            }
            self.scheduleRestoreWrite()
            self.noteHeldElsewhere(session)
        }
        session.onOpenElsewhereChange = { [weak self] session in self?.noteHeldElsewhere(session) }
        applyIconOverride(to: session)
        if summariesEnabled { session.summary = summaries?.summary(for: id) }
        session.pullRequests = pullRequestLedger?.pullRequests(for: id) ?? []
        if let snapshot = liveSnapshot {
            session.liveHint = LiveSnapshotSeed.hint(for: lane, backend: backend, host: liveHost(for: lane), in: snapshot)
        }
        sessions[lane.id] = session
        noteHeldElsewhere(session)
        session.isSelected = id == selectedID || id == splitID
        session.isShown = isShowing && !isHomeShown && multiSelection.count < 2 && session.isSelected
            || besideTabsShown.contains(id)
    }

    /// Show a lane. With `.select`, the default, its session is attached only when that exact session is known to be
    /// running: one that is stopped, was never started or is not known yet is shown as it is, and attaches by itself once it
    /// is seen running. With `.resume` a lane that is not attached is started. Opening an attached lane only shows it.
    ///
    /// A button or command that opens a session calls ``openAction(_:focus:)``, which also asks the agent itself first.
    public func open(_ id: AgentLane.ID, focus: Bool = true, origin: LaneChangeOrigin, intent: LaneOpenIntent = .select) {
        guard let session = sessions[id] else { return }
        launchAttachPending = nil
        showingHome = false
        recordVisit(id)
        if id == splitID { splitID = selectedID == id ? nil : selectedID }
        selectedID = id
        // One terminal per session per Mac: a running session another app holds is not attached a second time here.
        // The person's open brings that app forward at this row; anything else only selects the row.
        if !session.isAttached, deferAttach(session) {
            if origin == .person {
                openInOwner(session)
                noteSharedSelectionChange()
                automaticViewOperations.removeValue(forKey: id)
                openLaneCoordinator?.personSelected(id)
            }
            updateShown()
            return
        }
        let starting = !session.isAttached
        if !suppressOwnerClaim { claimOwnership(of: session) }
        start(session, intent: intent)
        if focus { session.wantsFocus = true }
        updateShown()
        if starting, session.isAttached, !detachedIDs.contains(id) { claimAfterAttach() }
        if origin == .person {
            cancelNetworkReattach(id)
            noteSharedSelectionChange()
            // The person has taken the view: an earlier automatic attach no longer has a say in closing it.
            automaticViewOperations.removeValue(forKey: id)
            if session.isAttached { openLaneCoordinator?.personOpened(id) }
            openLaneCoordinator?.personSelected(id)
        }
    }

    /// Show Home in place of the terminal (``AgentHomeView``), keeping the
    /// selection so opening it again goes back to the same lane.
    public func showHome() {
        guard configuration.showsHome else { return }
        launchAttachPending = nil
        firstShowPending = false
        showingHome = true
        noteSharedSelectionChange()
    }

    /// How long after a row attaches its wrapper is given to record the
    /// session it picked up, before the row is matched against Detached again.
    static let claimDelay: TimeInterval = 3
    private var claimTask: Task<Void, Never>?

    /// A row just attached: match its session against Detached once now and
    /// once its wrapper has had time to record the session id, so a
    /// Detached row for the same session goes at once rather than at the
    /// next sweep. Reads no more than the status match already does.
    private func claimAfterAttach() {
        guard configuration.findsDetachedSessions, !discovered.isEmpty else { return }
        apply(statusFeed?.records ?? [])
        claimTask?.cancel()
        claimTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.claimDelay))
            guard !Task.isCancelled, let self else { return }
            self.claimTask = nil
            self.apply(self.statusFeed?.records ?? [])
        }
    }

    public func openSelected(focus: Bool = true, origin: LaneChangeOrigin) {
        guard let id = selectedID ?? lanes.first?.id else { return }
        open(id, focus: focus, origin: origin)
    }

    /// The lanes as the list shows them, grouped.
    public var groups: [LaneGroup] { listSnapshot.groups }

    // MARK: Sidebar width

    /// The least width the lane list takes, before its controls are measured.
    public static let sidebarBaseMinimumWidth: CGFloat = 360

    /// How wide the lane list must be for its filter bar: the status chips
    /// (sized for two-digit counts) and the controls beside them, the gap
    /// between, the bar's padding and some room, and never under
    /// ``sidebarBaseMinimumWidth``.
    static func sidebarMinimumWidth(chips: CGFloat, controls: CGFloat) -> CGFloat {
        let padding: CGFloat = 20, gap: CGFloat = 4, room: CGFloat = 16
        return max(sidebarBaseMinimumWidth, (chips + controls + gap + padding + room).rounded(.up))
    }

    /// The width the lane list needs, measured from its filter bar. A split
    /// view or dock showing the list keeps it at least this wide.
    /// Where the sidebar's header (the search field and the count row) ends,
    /// as a y in the window, while the sidebar is on screen.
    /// All Agents' header is made as tall as it takes to end at the same
    /// line, so the two dividers meet across the window.
    ///
    /// Held in an object of its own and never published by the store. The
    /// sidebar measures this during layout, so publishing it from the store
    /// redrew the sidebar that had just reported it, and everything else
    /// watching the store, and that layout could report it again.
    let sidebarHeader = SidebarHeaderEdge()
    @Published public internal(set) var sidebarMinimumWidth: CGFloat = AgentLaneStore.sidebarBaseMinimumWidth

    // MARK: List snapshot

    /// The list as the sidebar draws it. Worked out once for each change of
    /// what it depends on (lanes, layout, the app's order, found sessions and,
    /// for the recency sorts, each lane's last activity), so drawing the list
    /// reads it rather than grouping and sorting again for every header and row.
    public struct ListSnapshot: Equatable, Sendable {
        /// The lanes in the app's default order (``defaultRepositoryOrder``).
        public let orderedLanes: [AgentLane]
        public let groups: [LaneGroup]
        /// The rows ⌘1–⌘9 go to; see ``AgentLaneStore/numberedLanes``.
        public let numberedLanes: [AgentLane]
        /// The ⌘ number of each of ``numberedLanes``.
        public let shortcutNumbers: [AgentLane.ID: Int]
        /// Every section a lane can be moved to.
        public let sectionNames: [String]
        /// The ``LaneGroup/collapseKey`` of every group.
        public let collapseKeys: Set<String>
        /// How many groups are neither Pinned nor Detached.
        public let regularGroupCount: Int
    }

    private struct ListSnapshotKey: Equatable {
        var lanes: [AgentLane]
        var layout: LaneLayout
        var repositoryOrder: [String]
        var detached: Set<AgentLane.ID>
        var owners: [AgentLane.ID: AgentLane.ID]
        var collapsed: Set<AgentLane.ID>
        var placesDetached: Bool
        var activity: [Date?]
        var heldElsewhere: Set<AgentLane.ID>
    }

    private var cachedListSnapshot: (key: ListSnapshotKey, value: ListSnapshot)?
    /// How many times the snapshot has been worked out, for tests.
    private(set) var listSnapshotBuilds = 0

    /// The list as it stands; see ``ListSnapshot``.
    public var listSnapshot: ListSnapshot {
        let key = ListSnapshotKey(lanes: lanes, layout: layout, repositoryOrder: defaultRepositoryOrder,
                                  detached: detachedIDs, owners: detachedOwners, collapsed: collapsedSiblingRows,
                                  placesDetached: configuration.placesDetachedSessions,
                                  activity: layout.sort == .manual ? [] : lanes.map { sessions[$0.id]?.lastActivity },
                                  heldElsewhere: heldElsewhereIDs)
        if let cached = cachedListSnapshot, cached.key == key { return cached.value }
        let value = buildListSnapshot()
        cachedListSnapshot = (key, value)
        listSnapshotBuilds += 1
        return value
    }

    /// The snapshot worked out from scratch, ignoring the cache.
    func buildListSnapshot() -> ListSnapshot {
        let ordered = computeOrderedLanes()
        let groups = computeGroups(ordered)
        let detached = detachedIDs
        // A found session listed under a pinned row is not pinned itself.
        // A row another app holds is not drawn, so it has no number and the rows after it move up.
        let numbered = Array((groups.first(where: \.isPinned)?.lanes ?? [])
            .filter { !detached.contains($0.id) && !heldElsewhereIDs.contains($0.id) }.prefix(9))
        return ListSnapshot(orderedLanes: ordered, groups: groups, numberedLanes: numbered,
                            shortcutNumbers: Dictionary(numbered.enumerated().map { ($1.id, $0 + 1) },
                                                        uniquingKeysWith: { first, _ in first }),
                            sectionNames: layout.orderedSections(for: ordered),
                            collapseKeys: Set(groups.map(\.collapseKey)),
                            regularGroupCount: groups.filter { !$0.isPinned && !$0.isDetached }.count)
    }

    private func computeGroups(_ orderedLanes: [AgentLane]) -> [LaneGroup] {
        let detached = detachedIDs
        let collapsed = collapsedSiblingRows
        var groups = layout.groups(for: orderedLanes.filter { !detached.contains($0.id) }) { [sessions] lane in
            sessions[lane.id]?.lastActivity
        }
        guard !detached.isEmpty else { return groups }
        // Each found session goes just under the row whose folder holds it,
        // after any found before it; the rest make the Detached group.
        var loose: [AgentLane] = []
        for lane in lanes where detached.contains(lane.id) && !collapsed.contains(lane.id) {
            guard configuration.placesDetachedSessions, let owner = detachedOwners[lane.id],
                  let g = groups.firstIndex(where: { $0.lanes.contains { $0.id == owner } }),
                  let index = groups[g].lanes.firstIndex(where: { $0.id == owner }) else {
                loose.append(lane)
                continue
            }
            var at = index + 1
            while at < groups[g].lanes.count, detached.contains(groups[g].lanes[at].id) { at += 1 }
            groups[g].lanes.insert(lane, at: at)
        }
        if !loose.isEmpty {
            groups.append(LaneGroup(section: LaneLayout.detachedSection, lanes: loose, isDetached: true))
        }
        return groups
    }

    /// The lanes in the order the list shows them; cycling follows it.
    public var displayOrder: [AgentLane] {
        groups.flatMap(\.lanes)
    }

    /// The rows ⌘1–⌘9 go to: the pinned ones, in the order the list shows
    /// them. A row that is not pinned has no number, so pinning is how a
    /// person chooses which rows the keys reach.
    public var numberedLanes: [AgentLane] { listSnapshot.numberedLanes }

    /// Open the pinned row ⌘ and `index + 1` goes to.
    public func open(index: Int) {
        let numbered = numberedLanes
        guard numbered.indices.contains(index) else { return }
        open(numbered[index].id, origin: .person)
    }

    // MARK: Layout

    public func addSection(_ name: String) { layout.addSection(name) }
    public func renameSection(_ old: String, to new: String) { layout.renameSection(old, to: new, lanes: orderedLanes) }
    public func removeSection(_ name: String) { layout.removeSection(name, lanes: lanes) }
    public func moveSection(_ name: String, by offset: Int) { layout.moveSection(name, by: offset, lanes: orderedLanes) }
    /// Put a section before another, or last when `target` is nil.
    public func moveSection(_ name: String, before target: String?) {
        layout.moveSection(name, before: target, lanes: orderedLanes)
    }
    public func move(_ id: AgentLane.ID, to section: String?) { layout.move(id, to: section) }
    public func setPinned(_ id: AgentLane.ID, _ pinned: Bool) { layout.setPinned(id, pinned) }
    public func moveLane(_ id: AgentLane.ID, before target: AgentLane.ID?) {
        layout.moveLane(id, before: target, lanes: orderedLanes)
    }
    public func setSort(_ sort: LaneLayout.Sort) { layout.sort = sort }

    public func toggleCollapsed(_ section: String) {
        if layout.collapsed.contains(section) { layout.collapsed.remove(section) } else { layout.collapsed.insert(section) }
    }

    public func setAllCollapsed(_ collapsed: Bool) {
        layout.collapsed = collapsed
            ? Set(layout.orderedSections(for: orderedLanes) + [LaneLayout.pinnedSection, LaneLayout.detachedSection,
                                                        LaneLayout.unsectionedKey]) : []
    }

    /// Fold every group but `group`, and open it.
    public func collapseOtherSections(than group: LaneGroup) {
        layout.collapseOthers(than: group.collapseKey, groups: groups)
    }

    /// Fold every group but the one the selected lane is in.
    public func collapseOtherSectionsThanSelected() {
        guard let id = selectedID, let group = group(containing: id) else { return }
        collapseOtherSections(than: group)
    }

    /// Whether folding the others would change anything.
    public func canCollapseOtherSections(than group: LaneGroup) -> Bool {
        let snapshot = listSnapshot
        return snapshot.groups.count > 1
            && snapshot.collapseKeys.subtracting([group.collapseKey]) != layout.collapsed
    }

    // MARK: Repository order

    /// The app's order for its lanes, as folder paths; see
    /// ``Configuration/defaultRepositoryOrder``. Set it again when the app's
    /// list changes.
    @Published public var defaultRepositoryOrder: [String] = []

    /// The lanes in the app's default order (``defaultRepositoryOrder``),
    /// the rest after them as given. What the layout orders.
    var orderedLanes: [AgentLane] { listSnapshot.orderedLanes }

    private func computeOrderedLanes() -> [AgentLane] {
        let lanes = listedLanes
        guard !defaultRepositoryOrder.isEmpty else { return lanes }
        var rank: [String: Int] = [:]
        for (index, path) in defaultRepositoryOrder.enumerated() {
            let key = repositoryKey(path)
            if rank[key] == nil { rank[key] = index }
        }
        // Each lane's rank is looked up once, before the sort, so the
        // comparator never normalizes a path.
        let ranked = lanes.enumerated().map { (offset: $0.offset, rank: rank[repositoryKey($0.element.path)] ?? Int.max,
                                               lane: $0.element) }
        return ranked.sorted { a, b in a.rank != b.rank ? a.rank < b.rank : a.offset < b.offset }.map(\.lane)
    }

    /// ``LaneLayout/repositoryKey(_:)``, kept per path because resolving
    /// one reads the disk.
    func repositoryKey(_ path: String) -> String { normalizedPath(path) }

    /// The rows the person can order, pinned ones in their place, in list
    /// order: sections in order, then lanes within each.
    private var orderableRows: [AgentLane] {
        var unpinned = layout
        unpinned.pinned = []
        unpinned.sort = .manual
        return unpinned.groups(for: orderedLanes.filter { !detachedIDs.contains($0.id) }) { _ in nil }.flatMap(\.lanes)
    }

    /// Every folder the rows work in (``LaneLayout/repositoryKey(_:)``), in
    /// list order: by section, then within each section.
    public var repositoryOrder: [String] {
        var seen = Set<String>()
        return orderableRows.map { repositoryKey($0.path) }.filter { seen.insert($0).inserted }
    }

    /// The section each folder's row is in, by ``LaneLayout/repositoryKey(_:)``.
    public func section(ofRepository path: String) -> String? {
        let key = repositoryKey(path)
        return orderableRows.first { repositoryKey($0.path) == key }.flatMap { layout.section(of: $0) }
    }

    /// Whether the person has an order of their own for sections or rows,
    /// which Reset to Default Order clears.
    public var hasCustomRepositoryOrder: Bool {
        !layout.order.isEmpty || layout.sections.contains { name in lanes.contains { layout.section(of: $0) == name } }
    }

    /// `paths` in the list's order, for any list of repositories an app
    /// shows; paths it does not know keep their order after the rest.
    public func orderedRepositories(_ paths: [String]) -> [String] {
        var rank: [String: Int] = [:]
        for (index, key) in repositoryOrder.enumerated() { rank[key] = index }
        for (index, path) in defaultRepositoryOrder.enumerated() where rank[repositoryKey(path)] == nil {
            rank[repositoryKey(path)] = rank.count + index
        }
        return paths.enumerated().sorted { a, b in
            let ra = rank[repositoryKey(a.element)] ?? Int.max
            let rb = rank[repositoryKey(b.element)] ?? Int.max
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }

    /// Put the rows of `paths` in that order, each where one of them was,
    /// as dragging a settings list does; every other row keeps its place.
    public func setRepositoryOrder(_ paths: [String]) {
        let current = layout.orderedIDs(orderedLanes)
        var byKey: [String: [AgentLane.ID]] = [:]
        for lane in orderedLanes where !detachedIDs.contains(lane.id) {
            byKey[repositoryKey(lane.path), default: []].append(lane.id)
        }
        let wanted = paths.flatMap { byKey[repositoryKey($0)] ?? [] }
        let moving = Set(wanted)
        guard !moving.isEmpty else { return }
        var queue = wanted[...]
        layout.order = current.map { id in moving.contains(id) ? queue.popFirst() ?? id : id }
        if layout.sort != .manual { layout.sort = .manual }
    }

    /// Put the sections in this order; sections it leaves out follow.
    public func setSectionOrder(_ names: [String]) {
        var seen = Set<String>()
        layout.sections = (names + layout.orderedSections(for: orderedLanes)).filter { seen.insert($0).inserted }
    }

    /// Go back to the app's order for sections and rows. Sections the
    /// person made that hold no lane stay.
    public func resetRepositoryOrder() {
        layout.order = []
        layout.sections = layout.sections.filter { name in !lanes.contains { layout.section(of: $0) == name } }
    }

    /// Every section a lane can be moved to.
    public var sectionNames: [String] { listSnapshot.sectionNames }

    public func detach(_ id: AgentLane.ID, origin: LaneChangeOrigin) {
        guard let session = sessions[id], session.isAttached else { return }
        automaticViewOperations.removeValue(forKey: id)
        selectionAwaiting.remove(id)
        session.detach()
        if origin == .person {
            openLaneCoordinator?.personClosed(id)
            reattachWaiting.removeValue(forKey: id)
            cancelNetworkReattach(id)
        }
        // Detaching leaves the pane as it was on a row that is not on show, so
        // the row says what happened.
        session.showRenameNotice(session.backend.keepsRunningWhenDetached
            ? "Detached. The session keeps running; Reattach brings it back."
            : "Detached. This lane's agent ended with its terminal.")
        objectWillChange.send()
    }

    /// The person's Reattach: attach the lane's session again, continuing it when it is stopped. Any other caller only
    /// attaches a running session, unless it passes `.resume` for something the person asked for.
    public func reattach(_ id: AgentLane.ID, origin: LaneChangeOrigin, intent: LaneOpenIntent? = nil) {
        guard let session = sessions[id] else { return }
        if session.endedSession != nil { return reattachEnded(session, origin: origin) }
        // One action for a Claude background row: its running session is attached, and its stopped one resumes by the same
        // exact id. Only the person's command resumes; nothing automatic wakes a stopped session.
        let intent = intent ?? (origin == .person ? .resume : .select)
        if origin == .person, session.attachOnlyLaunch == nil, canResumeBackground(id) {
            return openClaudeRow(id, focus: true, restart: true)
        }
        session.detach()
        open(id, origin: origin, intent: intent)
    }

    /// End the lane's session, not just the terminal here. Its conversation
    /// is kept, so opening the lane again resumes it.
    /// A Detached row goes with its session.
    public func stop(_ id: AgentLane.ID) {
        cancelNetworkReattach(id)
        // A Claude row stops exactly the session its terminal attached, by its id, whatever backend runs it. A wrapper's own
        // stop command works from a folder name, may run on the wrong Mac and reports success whatever happened.
        if let session = sessions[id], let exact = exactStopID(session) {
            openLaneCoordinator?.personClosed(id)
            session.detach()
            let claude = claudeCommand(for: session), title = session.title
            let backend = claudeBackend(for: session)
            let run = stopRunner
            let stopping = Task.detached { [weak self] in
                let outcome = await run(exact, claude)
                if outcome.stopped { backend?.forgetInList(exact) }
                await MainActor.run {
                    self?.stopsInFlight.removeValue(forKey: id)
                    // Said in the sidebar's note, never in a dialog that stops everything else.
                    if !outcome.stopped { self?.reportStopNotConfirmed(title, outcome.message) }
                }
            }
            stopsInFlight[id] = stopping
            if detachedIDs.contains(id) {
                discovered.removeAll { DetachedSessions.laneID($0) == id }
                removeDetachedRow(id)
            }
            statusFeed?.reload()
            return
        }
        guard let session = sessions[id], session.backend.canStop(session.lane), !hasNothingToStop(session) else { return }
        // Stop Agent ends the session, which is not this feature's business; what the open set records is that
        // the lane is no longer open here, so the other Mac closes its view and does not try to connect.
        openLaneCoordinator?.personClosed(id)
        session.detach()
        session.backend.stop(session.lane)
        if detachedIDs.contains(id) {
            discovered.removeAll { DetachedSessions.laneID($0) == id }
            removeDetachedRow(id)
        } else {
            forgetDiscovered(claimedBy: session.lane, backend: session.backend)
        }
        statusFeed?.reload()
    }

    /// Whether the lane's session can be stopped from here.
    public func canStop(_ id: AgentLane.ID) -> Bool {
        guard let session = sessions[id] else { return false }
        return exactStopID(session) != nil || (session.backend.canStop(session.lane) && !hasNothingToStop(session))
    }

    /// A Claude row run by a tmux wrapper that has no id of its session and no tmux session listed under its name: its
    /// background session cannot be named, and a tmux kill by name would find nothing yet report that it succeeded.
    func hasNothingToStop(_ session: AgentLaneSession) -> Bool {
        session.backend is CommandLaneBackend && SessionIdentity.agentName(of: session.backend) == "claude"
            && session.lane.host == nil && claudeRowID(session) == nil && !session.isPresent && !session.isPresentByName
            && !hasStatusRecordByName(session)
    }

    private func hasStatusRecordByName(_ session: AgentLaneSession) -> Bool {
        guard let command = session.backend as? CommandLaneBackend, let name = command.sessionName(for: session.lane) else { return false }
        return LaneStatusMatch.lane(name).find(in: statusFeed?.records ?? []) != nil
    }

    /// The exact id a Stop on this row ends: a local Claude row whose terminal attached a session, or that recorded one.
    func exactStopID(_ session: AgentLaneSession) -> String? {
        guard session.lane.host == nil, SessionIdentity.agentName(of: session.backend) == "claude",
              !holdsNoBackgroundSession(session.lane), let id = claudeRowID(session),
              AgentSessionStop.isValidClaudeID(id) else { return nil }
        return id
    }

    /// Hide a row and end its terminal here. Never ends the agent's
    /// session: a session that outlives its terminal (tmux, a Claude
    /// background session) keeps running, and stays hidden, across refreshes,
    /// until the person opens it again (Open Past Session…, Open Session by ID).
    /// ``stop(_:)`` is what ends it. A found row is hidden; a lane the person
    /// opened is taken away; a lane the app lists stays, its terminal ended.
    public func close(_ id: AgentLane.ID, origin: LaneChangeOrigin) {
        cancelNetworkReattach(id)
        automaticViewOperations.removeValue(forKey: id)
        if origin == .person { openLaneCoordinator?.personClosed(id) }
        if detachedIDs.contains(id) { return closeFound(id) }
        guard let index = lanes.firstIndex(where: { $0.id == id }) else { return }
        guard lanes[index].isClosable else {
            // A row the app lists stays, with its terminal gone and no error bar; opening it brings it back.
            collapse(id)
            return
        }
        let decision = willCloseLane?(lanes[index], sessions[id]?.isAttached == true) ?? .remove
        if decision == .keepRow {
            // The row stays, its terminal ended, ready to start again.
            sessions[id]?.detach()
            sessions.removeValue(forKey: id)
            makeSession(for: lanes[index])
            apply(statusFeed?.records ?? [])
            didCloseLane?(lanes[index], .keepRow)
            return
        }
        removeClosedLane(lanes[index], at: index, hidingSessions: true)
    }

    /// Put a row the app lists away without removing it: its terminal ends, the session keeps running, and the row is an
    /// unattached one again, with nothing to say about an ended terminal.
    func collapse(_ id: AgentLane.ID) {
        guard let index = lanes.firstIndex(where: { $0.id == id }) else { return }
        sessions[id]?.detach()
        sessions.removeValue(forKey: id)
        forgetEndedSession(id)
        reattachAwaiting.remove(id)
        selectionAwaiting.remove(id)
        makeSession(for: lanes[index])
        apply(statusFeed?.records ?? [])
        objectWillChange.send()
    }

    /// Take a closed lane's row away: its names and variant are retired as for any close, and the session it attached is
    /// hidden from Detached when it was left running (`hidingSessions`), not when it is known to have ended.
    func removeClosedLane(_ closed: AgentLane, at index: Int, hidingSessions: Bool) {
        let id = closed.id
        retireVariant(of: closed)
        retireNames(of: closed, sessionTitle: sessions[id]?.title)
        if hidingSessions { hideSessions(of: closed, backend: backends[closed.backendID]) }
        restoredPending.remove(id)
        launchReattachPending.remove(id)
        selectionAwaiting.remove(id)
        reattachWaiting.removeValue(forKey: id)
        forgetEndedSession(id)
        if !detachedIDs.contains(id) { sharedLanes?.closed(id) }
        defer {
            // A session left running shows in Detached again.
            reconcileDetached()
            didCloseLane?(closed, .remove)
        }
        sessions[id]?.detach()
        sessions.removeValue(forKey: id)
        lanes.remove(at: index)
        if splitID == id { splitID = nil }
        if selectedID == id {
            let neighbour = lanes.indices.contains(index) ? lanes[index] : lanes.last
            selectedID = neighbour?.id == splitID ? lanes.first { $0.id != splitID }?.id : neighbour?.id
            selected?.wantsFocus = true
        }
    }

    public func cycle(by offset: Int) {
        var ordered = displayOrder
        if configuration.cycleSkipsUnstarted {
            let started = ordered.filter { sessions[$0.id]?.isStarted == true || $0.id == selectedID }
            if !started.isEmpty { ordered = started }
        }
        guard !ordered.isEmpty else { return }
        let index = ordered.firstIndex { $0.id == selectedID } ?? 0
        open(ordered[(index + offset + ordered.count) % ordered.count].id, origin: .person)
    }

    /// Show a second lane beside the selected one, or stop showing it. The
    /// app chooses what a new split runs through `onNewLane`; with no
    /// handler the next lane in the list is used.
    public func toggleSplit() {
        if splitID != nil {
            splitID = nil
            return
        }
        let current = selectedID
        if let onNewLane {
            onNewLane()
            let added = selectedID
            selectedID = current
            splitID = added == current ? nil : added
        } else if let current, let index = lanes.firstIndex(where: { $0.id == current }), lanes.count > 1 {
            let other = lanes[(index + 1) % lanes.count].id
            if let other = sessions[other] { start(other) }
            splitID = other
        }
        updateShown()
    }

    public func clearSelected() { selected?.view.clearScreen() }

    // MARK: Text size

    /// How far above the app's ``Configuration/baseFontSize`` a terminal
    /// starts: one ⌘+ step, so the default reads larger in every app. Zoom
    /// adds to it and ⌘0 returns to it.
    public static let defaultFontStep: CGFloat = 1

    /// The size terminals start at and ⌘0 returns to.
    public var defaultFontSize: CGFloat { configuration.baseFontSize + Self.defaultFontStep }

    public var fontSize: CGFloat {
        min(max(defaultFontSize + fontOffset, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
    }

    public var font: NSFont { .monospacedSystemFont(ofSize: fontSize, weight: .regular) }

    public func adjustFont(by points: CGFloat) {
        let target = min(max(fontSize + points, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
        setFontOffset(target - defaultFontSize)
    }

    /// Back to the default size.
    public func resetFont() { setFontOffset(0) }

    private func setFontOffset(_ offset: CGFloat) {
        guard offset != fontOffset else { return }
        fontOffset = offset
        defaults.set(Double(offset), forKey: keys.fontOffset)
        applyFont()
    }

    private func applyFont() {
        let font = self.font
        for session in sessions.values where session.isStarted { session.view.setLaneFont(font) }
    }

    public func detachAll() { sessions.values.forEach { $0.detach() } }

    /// Whether the selected lane has a terminal running here.
    public var selectedIsAttached: Bool { selected?.isAttached == true }

    @discardableResult
    func handle(_ shortcut: TerminalShortcut, from id: AgentLane.ID) -> Bool {
        guard configuration.shortcuts.contains(shortcut.member) else { return false }
        switch shortcut {
        case .newLane:
            guard let onNewLane else { return false }
            onNewLane()
        case .closeLane:
            // Command-W is the lane's, never the window's, so a row the app lists is put away too.
            guard lanes.contains(where: { $0.id == id }) else { return false }
            close(id, origin: .person)
        case .split: toggleSplit()
        case .clear: sessions[id]?.view.clearScreen()
        case .next: cycle(by: 1)
        case .previous: cycle(by: -1)
        case .back:
            guard canGoBack else { return false }
            goBack()
        case .forward:
            guard canGoForward else { return false }
            goForward()
        case .select(let n): open(index: n)
        case .maximize:
            guard dockVisible else { return false }
            dockMaximized.toggle()
        case .togglePanel:
            guard dockVisible else { return false }
            hideDock()
        case .biggerFont: adjustFont(by: 1)
        case .smallerFont: adjustFont(by: -1)
        case .resetFont: resetFont()
        case .reopen(let kind):
            // ⇧⌘C and ⇧⌘X switch agents in every app, whether or not it lists
            // Reopen As choices; the rest of the kinds are the app's choices.
            if kind == .claudeRemote || kind == .codexRemote, let agent = kind.agentKind {
                return switchAgent(id, to: agent)
            }
            return reopen(id, kind: kind)
        }
        return true
    }

    /// How a lane's status is found. A lane that owns a session on this
    /// Mac by the bindings shows that session and no other: the record
    /// whose short id is exactly the bound one, by its full session id (so
    /// hook events for it count too), and nothing while none is listed.
    /// Otherwise as the lane or its backend says.
    ///
    /// Before any of that comes what runs in the row's own terminal (``ownTerminalSession(of:in:)``): saved bindings say
    /// which session a row had, and the person may since have started or resumed another one there.
    func statusMatch(for session: AgentLaneSession, records: [LaneStatus]? = nil) -> LaneStatusMatch {
        if let running = ownTerminalSession(of: session, in: records ?? statusFeed?.records ?? []) { return .session(running) }
        if let owned = ownedSession(for: session.lane), owned.host == nil {
            let records = records ?? statusFeed?.records ?? []
            guard let id = records.first(where: { $0.agentID == owned.agentID })?.sessionID, !id.isEmpty else { return .none }
            return .session(id)
        }
        var own = session.lane.statusMatch ?? session.backend.statusMatch(for: session.lane)
        // A wrapper that keys a lane's status by the app's lane id (``LaneStatus/appLaneKey(_:)``) reports it under
        // that name, whatever the tmux session is called; a record under it is this row's and no other's, and it is
        // the current one, since a wrapper that uses it no longer writes the tmux name.
        if session.lane.statusMatch == nil, own != .none, let command = session.backend as? CommandLaneBackend, command.tmuxSessions != nil,
           SessionIdentity.agentName(of: command) == "codex" {
            own = .firstOf([.lane(LaneStatus.appLaneKey(session.lane.id)), own])
            // A chat in Codex's shared daemon reports under its own id and no lane: the row whose pane shows it has it.
            if let thread = codexOwnThread(session.lane.id) { own = .firstOf([.session(thread), own]) }
        }
        // The session the row's terminal attached, by its exact short id, and the conversation the list says it is in now:
        // after a resume that is not the one a name or an old id points at.
        if let attached = session.attachedClaudeID, session.lane.host == nil,
           let full = (records ?? statusFeed?.records ?? []).first(where: { $0.agentID == attached })?.sessionID, !full.isEmpty {
            return .firstOf([.session(full), own])
        }
        return own
    }

    /// The Claude conversation running in the row's own terminal, by its full session id, when Claude runs there directly:
    /// a hook's record under the row's own lane id (`$AGENTSMATE_LANE`, which only that terminal's processes have),
    /// written since the terminal started and not ended. Nil when the terminal is not running, shows a session it attached
    /// or one on another Mac, or when the record is about a background session, whose own row and bindings speak for it.
    func ownTerminalSession(of session: AgentLaneSession, in records: [LaneStatus]) -> String? {
        guard session.isAttached, session.attachedClaudeID == nil, let started = session.terminalStartedAt,
              !detachedIDs.contains(session.id), isThisMac(session.lane.host),
              SessionIdentity.agentName(of: session.backend) == "claude", remoteStatusHost(for: session.lane) == nil else { return nil }
        // Records carry whole seconds, so one from the second the terminal started in may read as just before it.
        let own = records.filter { $0.lane == session.id && $0.agent == "claude" && !$0.isPolled
            && $0.updatedAt >= started.addingTimeInterval(-1) }.max { $0.updatedAt < $1.updatedAt }
        guard let own, own.state != .ended, let id = own.sessionID, LaneTranscriptCache.isSessionID(id),
              !records.contains(where: { $0.isBackgroundSession && $0.sessionID == id && $0.state != .ended }) else { return nil }
        return id
    }

    private func apply(_ records: [LaneStatus]) {
        enterPass()
        defer { leavePass() }
        refreshLedgerSessions(records: records)
        recordBackgroundSessionIDs(records)
        var held: [AgentLane.ID: [String]] = [:]
        var owned: [AgentLane.ID: DetachedSessions.OwnedSession] = [:]
        let listed = records.filter(\.isPolled)
        let now = Date()
        // The Claude sessions rows own on this Mac, by short id.
        var ownerOfShort: [String: AgentLane.ID] = [:]
        for (id, own) in resolvedOwners where own.host == nil { ownerOfShort[own.agentID] = id }
        // Rows whose session has just started running while a rename of the person's waits for it.
        var startedRunning: [AgentLane.ID] = []
        let listedLive = backends.values.firstResult { ($0 as? ClaudeBackgroundLaneBackend)?.listedLive() }
        let codexRows = codexTmuxRows()
        for session in sessions.values {
            let match = statusMatch(for: session, records: records)
            var record = match.find(in: records)
            var polled = record?.isPolled == true ? record : match.find(in: listed)
            var remote: AgentLaneSession.RemoteStatus?
            let exact = match.isExact || ownedSession(for: session.lane) != nil
            if let host = detachedIDs.contains(session.id) ? hubFoundHost(of: session.id) : remoteStatusHost(for: session.lane) {
                (record, polled, remote) = remoteView(of: session, on: host, match: match, local: record,
                                                      localPolled: polled, now: now)
            }
            if !detachedIDs.contains(session.id) {
                // A status record never colours a row of the other agent, and a
                // row that does not own a session never takes one another row owns.
                let agent = SessionIdentity.agentName(of: session.backend)
                func allowed(_ r: LaneStatus?) -> LaneStatus? {
                    guard let r else { return nil }
                    guard SessionIdentity.accepts(rowAgent: agent, recordAgent: r.agent) else { return nil }
                    // A background session that merely shares a running tmux row's name or folder is not that row's.
                    if r.isBackgroundSession, holdsNoBackgroundSession(session.lane) { return nil }
                    if let short = r.agentID, let owner = ownerOfShort[short], owner != session.id { return nil }
                    return r
                }
                record = allowed(record)
                polled = allowed(polled)
                // A Codex row in a tmux session: what its record names is only a hint that the pane may hold another
                // thread now. A record about another thread than the one the pane holds (a run the agent started as a
                // tool, or one from before a /new) says nothing about this row.
                if codexRows[session.id] != nil, let named = record, named.agent == "codex",
                   let thread = named.sessionID, !thread.isEmpty {
                    if codexRecordThreads[session.id]?.thread != thread || codexRecordThreads[session.id]?.at != named.updatedAt {
                        codexRecordThreads[session.id] = (thread, named.updatedAt)
                    }
                    if let own = codexOwnThread(session.id, now: now), own.lowercased() != thread.lowercased() { record = nil }
                }
                // The list is asked about the session a row saved, which says nothing about another one in its terminal.
                if exact, ownTerminalSession(of: session, in: records) == nil { record = Self.endedIfUnlisted(record, lane: session.lane, backend: session.backend, list: listedLive, short: session.attachedClaudeID) }
            }
            let wasRunning = session.isAlive
            session.update(record: record, polled: polled, remote: remote, exact: exact)
            if !wasRunning, session.isAlive, session.titleSync.hasPending { startedRunning.append(session.id) }
            adoptDaemonTitle(of: session)
            guard !detachedIDs.contains(session.id) else { continue }
            if let own = ownedSession(for: session.lane) {
                owned[session.id] = own
                // A bound id is matched by host and exactly, below; it never
                // joins the ids held on every host, so the same id on another
                // Mac is another session.
                continue
            }
            let ids = DetachedSessions.heldSessionIDs(match: match, record: record)
            if !ids.isEmpty { held[session.id] = ids }
        }
        objectWillChange.send()
        defer {
            noticeStatusSessions(records)
            // Rows and sessions appear and answer as the status feed does; launch's reattach follows them for a while.
            requestFollowUp(reattach: true)
        }
        // A queued rename is applied as soon as its session runs, not at the next sweep.
        for id in startedRunning { flushPendingRename(id) }
        // A row that has just picked up a session (its wrapper wrote the id,
        // or a hook reported it) takes it out of Detached now, not at the
        // next sweep. Nothing runs here: the last sweep is matched again.
        if held != heldSessionIDs || owned != ownedSessionIDs {
            heldSessionIDs = held
            ownedSessionIDs = owned
            if !discovered.isEmpty { requestFollowUp(reconcile: true) }
        }
    }

    /// A hook's record of a Claude background session that Claude's own list no longer shows. A session stopped with
    /// `claude stop` fires no hook that says so, so its last record would say running for ever; the list is the agent's own
    /// word, and it wins over a record older than it. A record newer than the list is a hook that fired since, and stands.
    static func endedIfUnlisted(_ record: LaneStatus?, lane: AgentLane, backend: any LaneBackend,
                                list: ClaudeBackgroundLaneBackend.ListedLive?, short attached: String? = nil) -> LaneStatus? {
        guard var record, !record.isPolled, record.state != .ended, let list, SessionIdentity.agentName(of: backend) == "claude",
              lane.host == nil, let short = attached ?? lane.agentSessionID, HostSessions.isValidAgentID(short),
              !list.ids.contains(short), record.updatedAt <= list.readAt else { return record }
        record.state = .ended
        return record
    }

    /// Give each attached Claude background row on this Mac the short id of
    /// its session once the list shows exactly one with its name in its
    /// folder, so it is attached and restored by that id from then on. A
    /// name that several sessions share, or an id another row holds, is
    /// left alone.
    func recordBackgroundSessionIDs(_ records: [LaneStatus]) {
        defer { syncSessionHolders() }
        let listed = records.filter { $0.event == ClaudeAgentsList.event }
        // A row made from a session holds that session's id and no other.
        for index in lanes.indices {
            guard let own = DetachedSessions.ownAgentID(ofLaneID: lanes[index].id),
                  lanes[index].agentSessionID != own else { continue }
            let had = lanes[index].agentSessionID
            let oldConversation = lanes[index].agentConversationID
            lanes[index].agentSessionID = own
            lanes[index].agentConversationID = nil
            sessions[lanes[index].id]?.update(lane: lanes[index])
            // A different id than the row held is a different session, unless its
            // full conversation id is the one the row held; learning the id it
            // had none of is not a change.
            if had != nil {
                let now = listed.first(where: { $0.agentID == own })?.sessionID
                rowSessionChanged(lanes[index].id, Self.sameConversation(oldConversation, now) ? .sameConversation : .another)
            }
        }
        // A row whose agent is not Claude holds no Claude session: an id it kept from before it was reopened as
        // another agent is dropped, so nothing attaches that session into it and the shared list stops carrying it.
        for index in lanes.indices where lanes[index].agentSessionID != nil || lanes[index].agentConversationID != nil {
            guard !detachedIDs.contains(lanes[index].id), let backend = backends[lanes[index].backendID],
                  !DetachedSessions.runsClaude(backend), backend.keepsRunningWhenDetached else { continue }
            lanes[index].agentSessionID = nil
            lanes[index].agentConversationID = nil
            sessions[lanes[index].id]?.update(lane: lanes[index])
            sharedLanes?.localChanged()
        }
        var holding = Set(lanes.compactMap(\.agentSessionID))
        // A row that resumed its session follows it to the id its resume printed, the same conversation under a new id.
        for index in lanes.indices {
            guard let had = lanes[index].agentSessionID, lanes[index].host == nil, !detachedIDs.contains(lanes[index].id),
                  let backend = backends[lanes[index].backendID] as? ClaudeBackgroundLaneBackend,
                  let printed = backend.startedID(for: lanes[index]) else { continue }
            let file = backend.startedIDFile(for: lanes[index])
            if printed != had, !holding.contains(printed) {
                lanes[index].agentSessionID = printed
                lanes[index].agentConversationID = nil
                holding.insert(printed)
                sessions[lanes[index].id]?.update(lane: lanes[index])
                rowSessionChanged(lanes[index].id, .sameConversation)
            }
            if printed == lanes[index].agentSessionID { try? FileManager.default.removeItem(at: file) }
        }
        // A row that holds a short id learns the full session id behind it
        // from that id's own record, never from a name or folder.
        for index in lanes.indices {
            guard let id = lanes[index].agentSessionID, lanes[index].host == nil,
                  backends[lanes[index].backendID] is ClaudeBackgroundLaneBackend,
                  let full = listed.first(where: { $0.agentID == id })?.sessionID,
                  ClaudeBackgroundLaneBackend.isValidConversationID(full),
                  lanes[index].agentConversationID != full else { continue }
            lanes[index].agentConversationID = full
            sessions[lanes[index].id]?.update(lane: lanes[index])
        }
        // Whatever backend runs a Claude row, it follows the session its own terminal attached: the id the pane's process
        // printed, never one found by name or folder. It is saved on the row, so it outlives the pane and a relaunch.
        for index in lanes.indices {
            let lane = lanes[index]
            guard lane.host == nil, !detachedIDs.contains(lane.id), let session = sessions[lane.id],
                  let attached = session.attachedClaudeID, HostSessions.isValidAgentID(attached),
                  attached != lane.agentSessionID, !holding.contains(attached),
                  SessionIdentity.agentName(of: session.backend) == "claude", !holdsNoBackgroundSession(lane) else { continue }
            let had = lane.agentSessionID
            let oldConversation = lane.agentConversationID
            lanes[index].agentSessionID = attached
            lanes[index].agentConversationID = nil
            holding.insert(attached)
            session.update(lane: lanes[index])
            if had != nil {
                let now = listed.first(where: { $0.agentID == attached })?.sessionID
                rowSessionChanged(lane.id, Self.sameConversation(oldConversation, now) ? .sameConversation : .another)
            }
        }
        for index in lanes.indices {
            let lane = lanes[index]
            guard lane.agentSessionID == nil, lane.host == nil, !detachedIDs.contains(lane.id),
                  DetachedSessions.ownAgentID(ofLaneID: lane.id) == nil,
                  let backend = backends[lane.backendID] as? ClaudeBackgroundLaneBackend,
                  let session = sessions[lane.id] else { continue }
            // The id its own start printed binds first, and is the only one
            // a row that must start a new session ever takes.
            if let id = backend.startedID(for: lane) {
                lanes[index].agentSessionID = id
                lanes[index].startsNewSession = false
                holding.insert(id)
                session.update(lane: lanes[index])
                try? FileManager.default.removeItem(at: backend.startedIDFile(for: lane))
                continue
            }
            guard !lane.startsNewSession, session.isAttached, !listed.isEmpty,
                  let name = backend.sessionName(for: lane),
                  case .one(let id) = ClaudeBackgroundLaneBackend.resolve(name: name, in: lane.path, records: listed),
                  !holding.contains(id) else { continue }
            lanes[index].agentSessionID = id
            holding.insert(id)
            session.update(lane: lanes[index])
        }
    }

    /// The Claude backend that knows how to resume and list sessions for a row: the row's own, else the first registered by
    /// id, so which one is used never depends on dictionary order.
    func claudeBackend(for session: AgentLaneSession) -> ClaudeBackgroundLaneBackend? {
        if let own = session.backend as? ClaudeBackgroundLaneBackend { return own }
        return backends.keys.sorted().lazy.compactMap { self.backends[$0] as? ClaudeBackgroundLaneBackend }.first
    }

    /// The exact short id of the Claude session a row follows: the one its terminal's own process attached, else the one the
    /// row recorded, else the one its start printed. Never found by name or folder.
    func claudeRowID(_ session: AgentLaneSession) -> String? {
        if let id = session.attachedClaudeID, HostSessions.isValidAgentID(id) { return id }
        if let id = session.lane.agentSessionID, HostSessions.isValidAgentID(id) { return id }
        if let id = claudeBackend(for: session)?.startedID(for: session.lane) { return id }
        return nil
    }

    /// Whether a Claude row, whatever backend runs it (a wrapper, a background backend, a bound or found row), is a session
    /// this Mac can resume in its own pane: it is local, runs Claude, holds no tmux-only session, and its exact id is known.
    public func canResumeBackground(_ id: AgentLane.ID) -> Bool {
        guard let session = sessions[id], session.lane.host == nil, SessionIdentity.agentName(of: session.backend) == "claude",
              !holdsNoBackgroundSession(session.lane), claudeBackend(for: session) != nil else { return false }
        return claudeRowID(session) != nil
    }

    /// Whether the row's background session is running, per the daemon's
    /// list. Unknown counts as running, so nothing is resumed over it.
    public func isBackgroundLive(_ id: AgentLane.ID) -> Bool {
        guard let session = sessions[id], let backend = claudeBackend(for: session), let short = claudeRowID(session) else { return false }
        return backend.liveness(of: short) != .stopped
    }

    /// Continue the row's conversation as a background session in its own pane, and attach it. With `stoppingBackground`,
    /// `claude stop <id>` runs first and finishes before it. Never starts a new conversation. `forced` skips the cached
    /// list's opinion, for a caller that has just asked the agent itself.
    public func resumeBackground(_ id: AgentLane.ID, stoppingBackground: Bool, forced: Bool = false) {
        guard canResumeBackground(id), let session = sessions[id], let backend = claudeBackend(for: session),
              let short = claudeRowID(session) else {
            resumeConversationOrReport(id)
            return
        }
        if !stoppingBackground, !forced, isBackgroundLive(id) {
            // Running after all: attach it rather than do nothing.
            open(id, origin: .person, intent: .resume)
            return
        }
        let launch = backend.resumeLaunch(for: session.lane, shortID: short, shell: AgentLaneSession.loginShell,
                                          stoppingBackground: stoppingBackground)
        session.detach()
        session.resumeOnStart = false
        session.attachOnlyLaunch = launch
        // The person's own command may start a row whose pane ended; nothing automatic may.
        session.permitsGuardedStart = true
        open(id, origin: .person, intent: .resume)
        session.permitsGuardedStart = false
        if session.isAttached, session.endedSession != nil { setEndedSession(nil, on: session) }
    }

    /// For a Claude row with no background session id to follow: continue its conversation with `claude --resume <id>` in
    /// its folder, the conversation id being the row's own or the one its session id names, and the folder the row's or the
    /// one the transcript records. When that cannot be done, say so: an open never returns without a pane or an alert.
    func resumeConversationOrReport(_ id: AgentLane.ID) {
        guard let session = sessions[id] else {
            presentStartFailure("This row is gone, so nothing was opened.")
            return
        }
        let lane = session.lane
        let conversation = [lane.agentConversationID, lane.agentSessionID]
            .compactMap { $0 }.first { ClaudeConversation.isValidID($0) }
        guard lane.host == nil, SessionIdentity.agentName(of: session.backend) == "claude" else {
            presentStartFailure("“\(lane.title)” cannot be resumed here: it does not run Claude on this Mac.")
            return
        }
        guard let conversation, let backend = claudeBackend(for: session) else {
            presentStartFailure("“\(lane.title)” has no conversation id to resume, so nothing was opened.")
            return
        }
        guard let folder = lane.directory?.path ?? ClaudeConversation.folder(forSession: conversation, projects: claudeProjectsFolder) else {
            presentStartFailure("“\(lane.title)” has no folder to resume its conversation in, so nothing was opened.")
            return
        }
        let choice = ResumableSession(id: conversation.lowercased(), shortID: nil, name: lane.title, directory: folder,
                                      isRunning: false, startedAt: nil)
        var resumed = lane
        resumed.directory = URL(fileURLWithPath: folder, isDirectory: true)
        let launch = Self.resumeLaunch(for: choice, lane: resumed, host: nil, backend: backend,
                                       config: configuration.hostSessions ?? HostSessionsConfiguration())
        session.detach()
        session.resumeOnStart = false
        session.attachOnlyLaunch = launch
        session.permitsGuardedStart = true
        open(id, origin: .person, intent: .resume)
        session.permitsGuardedStart = false
        if session.isAttached, session.endedSession != nil { setEndedSession(nil, on: session) }
    }

    /// What opening a Claude row does, from the agent's own list read now (`claude agents --json --all`) and, when that
    /// could not be read, the shared list.
    enum ClaudeOpenPlan: Equatable, Sendable { case attach, resume }

    nonisolated static func openPlan(verdict: ClaudeSessionEnd.Verdict, cached: ClaudeBackgroundLaneBackend.Liveness) -> ClaudeOpenPlan {
        switch verdict {
        case .ended: return .resume
        case .running: return .attach
        case .unconfirmed: return cached == .stopped ? .resume : .attach
        }
    }

    /// The one open for a Claude row: attach if a worker runs, else continue the conversation in the background by the same
    /// exact id. `restart` ends the pane first, as Reattach does. Asks the agent off the main actor, once at a time.
    private func openClaudeRow(_ id: AgentLane.ID, focus: Bool, restart: Bool) {
        // An open already waiting on the agent's list will show the row or an alert itself.
        if claudeOpensPending.contains(id) { return }
        guard let session = sessions[id], let backend = claudeBackend(for: session), let short = claudeRowID(session) else {
            resumeConversationOrReport(id)
            return
        }
        claudeOpensPending.insert(id)
        let object = ObjectIdentifier(session), claude = claudeCommand(for: session), cached = backend.liveness(of: short)
        let fetch = claudeListForTests
        Task.detached { [weak self] in
            let data = fetch.map { $0(claude) } ?? ClaudeSessionEnd.fetch(claude: claude)
            let plan = Self.openPlan(verdict: ClaudeSessionEnd.judge(data, id: short), cached: cached)
            await MainActor.run { self?.finishClaudeOpen(id, object: object, short: short, focus: focus, restart: restart, plan) }
        }
    }

    private func finishClaudeOpen(_ id: AgentLane.ID, object: ObjectIdentifier, short: String, focus: Bool, restart: Bool,
                                  _ plan: ClaudeOpenPlan) {
        claudeOpensPending.remove(id)
        guard let session = sessions[id], ObjectIdentifier(session) == object, claudeRowID(session) == short else { return }
        switch plan {
        case .resume:
            resumeBackground(id, stoppingBackground: false, forced: true)
        case .attach:
            if restart { session.detach() }
            open(id, focus: focus, origin: .person, intent: .resume)
        }
    }

    /// The one open action, for a button, a menu command, a double-click or Return: shows the row, attaching its running
    /// session, or continuing its conversation in the background by the same exact id when that session is stopped. Selecting
    /// a row does neither for a stopped session; only this does.
    public func openAction(_ id: AgentLane.ID, focus: Bool = true) {
        guard let session = sessions[id] else { return }
        // A session another app on this Mac holds is neither attached nor resumed here: open brings that app forward.
        if !session.isAttached, deferAttach(session) { return open(id, focus: focus, origin: .person) }
        if session.endedSession != nil, !session.isAttached { return reattach(id, origin: .person) }
        if !session.isAttached, session.attachOnlyLaunch == nil, canResumeBackground(id) {
            return openClaudeRow(id, focus: focus, restart: false)
        }
        open(id, focus: focus, origin: .person, intent: .resume)
    }

    /// Tell each Claude background backend which row holds which id.
    func syncSessionHolders() {
        var byID: [String: String] = [:]
        for lane in lanes { if let id = lane.agentSessionID { byID[id] = lane.id } }
        for backend in backends.values { (backend as? ClaudeBackgroundLaneBackend)?.holders.set(byID) }
    }

    /// A note is found by the lane's id, or by the tmux session its status
    /// matches by name.
    private func apply(notes: [String: LaneNote]) {
        for session in sessions.values {
            var note = notes[session.id]
            if note == nil, case .lane(let name)? = session.lane.statusMatch ?? Optional(session.backend.statusMatch(for: session.lane)) {
                note = notes[name]
            }
            if note == nil, let lane = session.record?.lane { note = notes[lane] }
            if session.note != note { session.note = note }
        }
    }

    /// How many running rows share the "nothing attached" warning when it holds for all of them; 0 when it does not.
    @Published public private(set) var orphanSummaryCount = 0

    var lastPresence: [LanePresence]?

    /// A row running in tmux, as the presence sources list it: its session is a tmux session, so a Claude background
    /// session that shares its name or folder is a session of its own, never this row's, whatever the row saved.
    private func holdsNoBackgroundSession(_ lane: AgentLane) -> Bool {
        guard let backend = backends[lane.backendID], DetachedSessions.isTmuxLane(backend),
              (backend as? CommandLaneBackend)?.statusAgent == "claude" else { return false }
        return tmuxHolders.contains(lane.id) || (!tmuxHoldersKnown && sessions[lane.id]?.isPresent == true)
    }

    /// The rows whose own tmux session the presence sources list with an agent running in it, as of the last
    /// ``apply(presence:)``.
    private var tmuxHolders: Set<AgentLane.ID> = [] { didSet { tmuxHoldersKnown = true } }
    private var tmuxHoldersKnown = false

    // MARK: One pass at a time

    /// How many of reconcile, apply and reattach are running, one inside another.
    private var passDepth = 0
    /// The most it has been, for tests.
    private(set) var passDepthHighWater = 0
    var followUpReconcile = false
    var followUpReattach = false
    private var drainingFollowUps = false
    /// How many follow-up passes may run one after another before the state is called non-converging.
    static let followUpLimit = 5
    /// How many times that limit was reached, for tests.
    private(set) var followUpLimitHits = 0

    /// For tests: told before each follow-up pass.
    var followUpHookForTests: (() -> Void)?

    private func enterPass() {
        passDepth += 1
        passDepthHighWater = max(passDepthHighWater, passDepth)
    }

    private func leavePass() {
        passDepth -= 1
        if passDepth == 0 { drainFollowUps() }
    }

    /// Ask for a reconcile or a reattach from inside apply. Called by itself (the caller is the only pass
    /// running) it runs now; called inside another pass it is noted and runs once, after that pass ends, so
    /// the passes never call each other recursively.
    private func requestFollowUp(reconcile: Bool = false, reattach: Bool = false) {
        guard passDepth > 1 else {
            if reconcile { reconcileDetached() }
            if reattach { reattachOpenLanes() }
            return
        }
        followUpReconcile = followUpReconcile || reconcile
        followUpReattach = followUpReattach || reattach
    }

    /// Run the follow-ups the last pass asked for, one coalesced pass at a time, up to ``followUpLimit`` in a row.
    private func drainFollowUps() {
        guard !drainingFollowUps, followUpReconcile || followUpReattach else { return }
        drainingFollowUps = true
        defer { drainingFollowUps = false }
        var passes = 0
        while followUpReconcile || followUpReattach {
            guard passes < Self.followUpLimit else {
                followUpLimitHits += 1
                followUpReconcile = false
                followUpReattach = false
                Logger(subsystem: "AgentsMate", category: "Reconcile")
                    .error("Rows did not settle after \(Self.followUpLimit, privacy: .public) passes in a row; stopped until the next change.")
                return
            }
            passes += 1
            followUpHookForTests?()
            let reconcile = followUpReconcile, reattach = followUpReattach
            followUpReconcile = false
            followUpReattach = false
            if reconcile { reconcileDetached() }
            if reattach { reattachOpenLanes() }
        }
    }

    func apply(presence: [LanePresence]) {
        enterPass()
        defer { leavePass() }
        lastPresence = presence
        let runningBefore = Set(lanes.filter(holdsNoBackgroundSession).map(\.id))
        var holding: Set<AgentLane.ID> = []
        defer {
            tmuxHolders = holding
            if Set(lanes.filter(holdsNoBackgroundSession).map(\.id)) != runningBefore {
                resolveOwners()
                requestFollowUp(reconcile: true)
            }
        }
        for session in sessions.values {
            // Whether the row's own tmux session runs is read by the row's own match, never by the match it
            // takes once it owns a background session (``statusMatch(for:records:)``): owning one changes that
            // match to the folder, which finds some other tmux session there, and that flipped the ownership
            // and the presence back and forth without end.
            if presence.locate(for: session.lane, match: session.lane.statusMatch ?? session.backend.statusMatch(for: session.lane)).map({ $0.presence.hasAgent != false }) == true {
                holding.insert(session.id)
            }
            let match = statusMatch(for: session)
            var found = presence.locate(for: session.lane, match: match)
            // A pane with no Claude or Codex process is not a running agent.
            if found?.presence.hasAgent == false { found = nil }
            // A background session's row is its own session, never a tmux
            // session that merely works in the same folder.
            if session.backend is ClaudeBackgroundLaneBackend, found?.byName != true { found = nil }
            session.update(orphan: configuration.highlightsOrphans && found?.presence.attachedClients == 0 && !session.isAttached)
            session.update(present: found != nil, byName: found?.byName ?? false, name: found?.presence.name)
        }
        // A warning that holds for every running row is one line at the top, not a mark on each.
        let running = sessions.values.filter(\.isAlive)
        let orphans = running.filter(\.isOrphan)
        let summarised = orphans.count >= 2 && orphans.count == running.count
        for session in sessions.values { session.update(orphanSummarised: summarised) }
        let count = summarised ? orphans.count : 0
        if count != orphanSummaryCount { orphanSummaryCount = count }
        objectWillChange.send()
    }

    // MARK: Transcripts

    private var transcriptTimer: CadenceTimer?
    var transcripts = LaneTranscriptCache()
    private var readingTranscripts = false
    /// The latest read or write of each kind that runs off the main actor.
    private var backgroundWork: [String: Task<Void, Never>] = [:]
    /// Waits for those running now and any they start. The reads run at background priority, which a busy Mac
    /// may not schedule for seconds, so a caller that needs their outcome waits for them rather than for a time.
    func finishBackgroundWork() async {
        var finished: Set<Task<Void, Never>> = []
        while let task = backgroundWork.values.first(where: { !finished.contains($0) }) {
            await task.value
            finished.insert(task)
        }
    }

    private func startTranscripts() {
        transcriptTimer = CadenceTimer(interval: TranscriptSchedule.interval(showing: isShowing)) { [weak self] in
            self?.refreshTranscripts()
        }
    }

    /// Read what each lane's conversation file gained, off the main actor,
    /// for files whose size or modification time changed. Skipped while the
    /// last read is still going.
    func refreshTranscripts(now: Date = Date()) {
        adoptRemoteTitles()
        flushPendingRenames()
        let tmuxRows = startCodexThreadBinding(now: now)
        guard !readingTranscripts else { return }
        var wanted: [AgentLane.ID: LaneTranscriptCache.Source] = [:]
        var records: [AgentLane.ID: LaneStatus] = [:]
        // A session on another Mac gets its title from that Mac's own answer,
        // never from a file of the same path here, which could be an old copy.
        let remote = Set(sessions.filter { $0.value.remoteStatus != nil }.keys)
        for (id, session) in sessions {
            // A Codex row in a tmux session reads the thread its pane holds, never one its record merely names:
            // that may be a run its agent started, whose title and words are not the row's.
            if tmuxRows.contains(id), session.record?.agent == "codex",
               session.record?.sessionID?.lowercased() != codexOwnThread(id, now: now)?.lowercased() { continue }
            if let source = LaneTranscriptCache.Source(session.record) { wanted[id] = source; records[id] = session.record }
        }
        // A Codex row in a tmux session with no thread id from its own status takes the name of the
        // thread its session was matched to (``startCodexThreadBinding(now:)``), while that match is current.
        var bound: [AgentLane.ID: CodexBinding] = [:]
        for id in tmuxRows where wanted[id] == nil {
            if let binding = codexBindings[id], now.timeIntervalSince(binding.confirmedAt) <= Self.codexBindingMaxAge { bound[id] = binding }
        }
        guard !wanted.isEmpty || !bound.isEmpty else { return }
        readingTranscripts = true
        let cache = transcripts
        backgroundWork["transcripts"] = Task.detached(priority: .background) {
            var cache = cache
            let changed = cache.read(Set(wanted.values))
            var titles: [AgentLane.ID: String?] = [:]
            for (id, source) in wanted where !remote.contains(id) { titles[id] = cache.title(source: source, record: records[id]) }
            var boundTitles: [AgentLane.ID: String?] = [:]
            for (id, binding) in bound { boundTitles[id] = cache.codexTitle(thread: binding.thread) }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.readingTranscripts = false
                self.transcripts = cache
                var selectedChanged = false
                // A session's own file gives its title; one with no file here (a
                // background session, or one on another Mac) gives the name the
                // daemon lists it under, which is the same title.
                for (id, title) in titles { self.adopt(sessionTitle: title ?? self.sessions[id]?.polledName, for: id) }
                for (id, title) in boundTitles { self.adoptBoundTitle(id, binding: bound[id]!, title: title, now: now) }
                self.adoptRemoteTitles()
                self.flushPendingRenames()
                self.namePlaceholderRows()
                for (id, source) in wanted {
                    guard let path = cache.path(for: source), let transcript = changed[path] else { continue }
                    self.sessions[id]?.update(transcript: transcript)
                    self.pullRequestLedger?.record(transcript.pullRequestLinks, lane: id)
                    self.summarize(id, transcript: transcript, path: path)
                    if id == self.selectedID { selectedChanged = true }
                }
                // The menu bar's Copy Last Prompt follows the selected lane.
                if selectedChanged { self.objectWillChange.send() }
                self.summaries?.tick()
            }
        }
    }

    // MARK: Codex threads of tmux rows

    /// The thread a Codex row in a tmux session of this Mac was matched to, the session it was matched
    /// for, when the last look confirmed it, and which match it is (a new one for any change).
    struct CodexBinding: Equatable {
        var session: String
        var thread: String
        var confirmedAt: Date
        var generation: Int
        /// The process of the pane the thread was found in.
        var panePID: Int32? = nil
        /// Read from the pane's screen, not from what it holds open: good for following the chat's name, never
        /// for writing one to the thread. A name for it is typed into the pane, which names what it really shows.
        var fromScreen = false
    }

    /// A name to type into the Codex open in a row's pane (``CodexPaneRename``), so the chat on screen shows it.
    /// `thread` is the conversation the name was written to, nil for a Codex that is a client of Codex's daemon.
    struct CodexPaneWant: Equatable {
        var name: String
        var session: String
        var panePID: Int32
        var thread: String?
        /// How many times it was pasted and could not be submitted, and when it may be pasted again.
        var tries = 0
        var retryAt: Date?
    }

    /// A pane whose Codex is a client of Codex's daemon, as a look last saw it.
    struct CodexDaemonPane: Equatable {
        var session: String
        var panePID: Int32
        var seenAt: Date
    }

    /// What a look was asked about: the row's session name and which row object and placement it was.
    struct CodexAsk: Equatable {
        var session: String
        var runKey: UUID
        var placeChanges: Int
    }

    var codexBindings: [AgentLane.ID: CodexBinding] = [:]
    /// The thread each eligible row's own status record last named, and when: a cheap sign that the pane may
    /// hold another thread now (a /new or a resume), so it is looked at again soon. Never used as the row's thread.
    var codexRecordThreads: [AgentLane.ID: (thread: String, at: Date)] = [:]
    /// A look was asked for ahead of its interval: a rename waits for it.
    private var codexLookWanted = false
    /// The fewest seconds between two looks asked for ahead of their interval.
    static let codexRecheckInterval: TimeInterval = 5
    /// How recently a look must have confirmed a row's thread for a name to be written to it: a match can end
    /// between two looks (a /new in the pane), so a rename is never sent on an old one.
    static let codexRenameFreshness: TimeInterval = 20
    /// The same for typing into a pane, which names whatever chat the pane shows: shorter, as looks go on every few
    /// seconds while a name waits.
    static let codexPaneFreshness: TimeInterval = 7
    /// How long after its `tries`-th paste that could not be submitted a name is pasted again: 5 s, then twice as
    /// long each time up to a minute, so a pane is not typed into at every sweep.
    /// Stretches ``codexPaneRetry(after:)``; tests set it.
    var codexPaneRetryScale: Double = 1
    static func codexPaneRetry(after tries: Int) -> TimeInterval { min(60, 5 * pow(2, Double(min(max(tries, 1), 5) - 1))) }
    /// How long a name written to Codex is held once Codex shows it; see ``LaneTitleSync/typed(now:holding:)``.
    static let codexNameHold: TimeInterval = LaneTitleSync.defaultHold
    /// Renames being written to Codex now, by row.
    var codexRenamesGoing: [AgentLane.ID: String] = [:]
    /// Names still to be typed into the Codex open in a row's pane, by row.
    var codexPaneWants: [AgentLane.ID: CodexPaneWant] = [:]
    /// Rows whose pane is being typed into now.
    var codexPaneGoing: Set<AgentLane.ID> = []
    /// When this app last typed a rename into a Codex pane: Codex records that as a typed command too.
    var codexPaneTypedAt: Date?
    /// Panes whose Codex is a client of Codex's daemon, by row.
    var codexDaemonPanes: [AgentLane.ID: CodexDaemonPane] = [:]
    /// Runs tmux for typing into a Codex pane; tests replace it. Under tests nothing reaches a real tmux.
    var codexPaneTmux: CodexPaneRename.Run = AgentLaneStore.runsUnderTests ? CodexPaneRename.runNothing : CodexPaneRename.runTmux
    /// Waits between the steps of typing into a pane; tests replace it.
    var codexPanePause: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1e9)) }
    /// When a failed write to Codex may be tried again, by row.
    var codexRenameRetryAt: [AgentLane.ID: Date] = [:]
    /// Writes a name to a Codex thread, in the Codex home the transcripts are read from; tests replace it.
    var codexThreadRenamer: (@Sendable (String, String) async -> CodexThreadRename.Outcome)?
    private func codexRenamer() -> @Sendable (String, String) async -> CodexThreadRename.Outcome {
        if let codexThreadRenamer { return codexThreadRenamer }
        let environment = transcripts.environment
        // A test that named no Codex home of its own never writes to the real one.
        if Self.runsUnderTests, environment == ProcessInfo.processInfo.environment { return { _, _ in .failed } }
        return { thread, name in
            await Task.detached(priority: .userInitiated) { CodexThreadRename.rename(thread: thread, to: name, environment: environment) }.value
        }
    }
    static let runsUnderTests = Bundle.allBundles.contains { $0.bundlePath.hasSuffix(".xctest") }
    private var codexBindingGeneration = 0
    private var codexLookAt: Date?
    private var findingCodexThreads = false
    /// The fewest seconds between two looks while some row has no match yet, and while every one has.
    static let codexUnmatchedInterval: TimeInterval = 60
    static let codexMatchedInterval: TimeInterval = 120
    /// How long a match may be used after a look last confirmed it: one slow look (the light look
    /// stops after fifteen seconds) after a matched interval, and not a second one.
    static let codexBindingMaxAge: TimeInterval = 200
    /// Reads this Mac's holders for a tmux program. Tests replace it.
    var codexHolderReader: @Sendable (String) async -> CodexHostSnapshot? = { await CodexHolders.fetchLight(tmux: $0) }

    /// The rows that may be matched: a Codex lane in a tmux session of this Mac, named by the row (a session
    /// it was found by) or by its backend (a folder or a variant). A thread id in the row's status record does
    /// not exempt it: a Codex run the lane's agent starts as a tool reports under the lane too, with its own
    /// thread, so only what the pane itself holds open says which conversation is the row's.
    /// The tmux session must be named by exactly one row of any kind (its own name,
    /// or the one its backend would give it), and all of them must use one tmux program: with more than
    /// one program nothing is matched, since each could talk to another server. The default tmux
    /// server is the only one the app's lanes ever attach, which is why one look per program is enough.
    func codexTmuxRows() -> [AgentLane.ID: (ask: CodexAsk, tmux: String)] {
        var count: [String: Int] = [:]
        for session in sessions.values {
            for name in Set([session.lane.sessionName, session.backend.sessionName(for: session.lane)].compactMap { $0 }) {
                count[name, default: 0] += 1
            }
        }
        // A lane list may give a row this Mac's own name as its host: that row runs here as much as one with none.
        var here: [String: Bool] = [:]
        func isHere(_ host: String?) -> Bool {
            guard let host else { return true }
            if let known = here[host] { return known }
            let answer = isThisMac(host)
            here[host] = answer
            return answer
        }
        var rows: [AgentLane.ID: (ask: CodexAsk, tmux: String)] = [:]
        for (id, session) in sessions {
            guard isHere(session.lane.host), SessionIdentity.agentName(of: session.backend) == "codex",
                  session.record?.agent ?? "codex" == "codex",
                  let command = session.backend as? CommandLaneBackend, let tmux = command.tmuxSessions, tmux.host == nil,
                  let name = session.lane.sessionName ?? command.sessionName(for: session.lane),
                  CodexHolders.isPlainSessionName(name), count[name] == 1 else { continue }
            rows[id] = (CodexAsk(session: name, runKey: session.runKey, placeChanges: session.placeChanges), tmux.tmux)
        }
        return Set(rows.values.map(\.tmux)).count > 1 ? [:] : rows
    }

    /// The conversation a Codex row in a tmux session of this Mac holds open, as the last look found it, while that
    /// look is recent enough to be believed. Nil for any other row.
    func codexOwnThread(_ id: AgentLane.ID, now: Date = Date()) -> String? {
        guard let binding = codexBindings[id], now.timeIntervalSince(binding.confirmedAt) <= Self.codexBindingMaxAge else { return nil }
        return binding.thread
    }

    private func dropCodexBinding(_ id: AgentLane.ID) {
        guard codexBindings.removeValue(forKey: id) != nil else { return }
        codexBindingGeneration += 1
    }

    /// Looks at what this Mac's tmux panes hold open, off the main thread, never more often than every
    /// minute while a row has no match and every two while all have one, and returns the rows eligible.
    /// A match no look has confirmed for ``codexBindingMaxAge`` is dropped, and so is one whose row has
    /// changed. A name waiting to be typed into a pane already confirmed is tried here too.
    @discardableResult
    func startCodexThreadBinding(now: Date = Date()) -> Set<AgentLane.ID> {
        let rows = codexTmuxRows()
        // A name waiting for an open Codex's input box to empty is tried at every sweep while its pane is known.
        for id in codexPaneWants.keys where rows[id] != nil && sessions[id]?.isAttached == true && codexPaneWantIsFresh(id, now: now) {
            deliverCodexPaneRename(id, now: now)
        }
        for (id, binding) in codexBindings
        where rows[id]?.ask.session != binding.session || now.timeIntervalSince(binding.confirmedAt) > Self.codexBindingMaxAge {
            dropCodexBinding(id)
        }
        guard !rows.isEmpty else { return [] }
        var interval = rows.keys.allSatisfy { codexBindings[$0] != nil } ? Self.codexMatchedInterval : Self.codexUnmatchedInterval
        // A record naming another thread than the match, newer than the last look, says the pane may have moved on.
        let moved = rows.keys.contains { id in
            guard let named = codexRecordThreads[id], named.at > (codexLookAt ?? .distantPast) else { return false }
            return codexBindings[id]?.thread.lowercased() != named.thread.lowercased()
        }
        let typing = codexPaneWants.contains { id, want in
            rows[id] != nil && sessions[id]?.isAttached == true && (want.retryAt ?? .distantPast) <= now
        }
        if moved || codexLookWanted || typing { interval = min(interval, Self.codexRecheckInterval) }
        guard !findingCodexThreads, now.timeIntervalSince(codexLookAt ?? .distantPast) >= interval else { return Set(rows.keys) }
        codexLookWanted = false
        findingCodexThreads = true
        codexLookAt = now
        let reader = codexHolderReader
        let tmux = rows.values.first?.tmux ?? "tmux"
        let asked = rows.mapValues(\.ask)
        backgroundWork["codexLook"] = Task { [weak self] in
            let snapshot = await reader(tmux)
            self?.finishCodexThreadBinding(asked: asked, snapshot: snapshot, now: now)
        }
        return Set(rows.keys)
    }

    /// A look's answer. A failed look (nil) changes nothing and confirms nothing. An answer counts for a
    /// row only if the row is still the same object, in the same place, with the same session.
    func finishCodexThreadBinding(asked: [AgentLane.ID: CodexAsk], snapshot: CodexHostSnapshot?, now: Date = Date()) {
        findingCodexThreads = false
        let current = codexTmuxRows()
        guard let snapshot else {
            for (id, ask) in asked where current[id]?.ask == ask && sessions[id]?.titleSync.hasPending == true {
                sessions[id]?.showRenameNotice("Rename queued: couldn’t see which Codex chat this row holds, trying again",
                                               for: nil, kind: .waiting)
            }
            return
        }
        // The locks come first; where they cannot say (a client of Codex's daemon, several threads), the screen does.
        let locked = CodexHolders.threads(ofSessions: Set(asked.values.map(\.session)), in: snapshot)
        let found = locked.merging(snapshot.shownThreads) { held, _ in held }
        // A thread the status of a row that is not looked at names is that row's, and two rows never share one.
        // A looked-at row's record proves nothing (a nested run writes it too); its pane decides.
        // Nor does any record prove who has a thread of Codex's daemon: all its chats report under one lane.
        let owned = Set(sessions.filter { current[$0.key] == nil }.compactMap { $0.value.record?.sessionID?.lowercased() })
            .subtracting(CodexHolders.daemonThreads(in: snapshot).map { $0.lowercased() })
        var claims: [String: Int] = [:]
        for (id, ask) in asked where current[id]?.ask == ask { if let t = found[ask.session] { claims[t, default: 0] += 1 } }
        for (id, ask) in asked {
            guard current[id]?.ask == ask else { continue }
            guard let thread = found[ask.session], claims[thread] == 1, !owned.contains(thread.lowercased()) else {
                dropCodexBinding(id)
                continue
            }
            let fromScreen = locked[ask.session] == nil
            let pane = CodexHolders.panePID(holding: thread, session: ask.session, in: snapshot)
            if var same = codexBindings[id], same.session == ask.session, same.thread == thread, same.fromScreen == fromScreen {
                same.confirmedAt = now
                same.panePID = pane
                codexBindings[id] = same
                continue
            }
            let changed = codexBindings[id].map { $0.session != ask.session || $0.thread != thread } ?? false
            codexBindingGeneration += 1
            codexBindings[id] = CodexBinding(session: ask.session, thread: thread, confirmedAt: now, generation: codexBindingGeneration,
                                             panePID: pane, fromScreen: fromScreen)
            if let session = sessions[id] {
                let before = session.titleSync
                session.titleSync.matchedToThread(changed: changed, rowName: session.customTitle,
                                                  replacesTmuxName: nameIsOnlyTheTmuxName(id, session: ask.session) || isAppMadeName(id)
                                                      || nameIsOlderThanThread(id, thread: thread))
                if session.titleSync != before { saveTitleSync(id) }
            }
        }
        for (id, ask) in asked where current[id]?.ask == ask {
            // A name for a chat known only from its screen is typed into the pane, as for one not known at all.
            let shown = codexBindings[id]?.fromScreen == true ? snapshot.panes.first { $0.session == ask.session }?.pid : nil
            if codexBindings[id].map(\.fromScreen) ?? true,
               let pane = shown ?? CodexHolders.daemonClientPane(session: ask.session, in: snapshot) {
                codexDaemonPanes[id] = CodexDaemonPane(session: ask.session, panePID: pane, seenAt: now)
            } else {
                codexDaemonPanes[id] = nil
            }
        }
        // A row whose record names another thread than the one just bound drops that record now, not at the next
        // status change.
        let disagreeing = asked.keys.contains { id in
            guard let bound = codexBindings[id], bound.confirmedAt == now, let named = sessions[id]?.record?.sessionID else { return false }
            return named.lowercased() != bound.thread.lowercased()
        }
        if disagreeing, let records = statusFeed?.records { apply(records) }
        // A rename waiting for this look goes now, to the thread the look has just confirmed; one whose row has
        // no thread says so.
        for (id, ask) in asked where current[id]?.ask == ask && sessions[id]?.titleSync.hasPending == true {
            if codexBindings[id]?.confirmedAt == now || codexDaemonPanes[id]?.seenAt == now {
                flushPendingRename(id, now: now)
            } else if Self.paneRunsCodexHoldingNothing(ask.session, in: snapshot) {
                // Several Codex panes in the session, each a client of Codex's daemon: which shows this row is not known.
                sessions[id]?.showRenameNotice("Rename queued: this row’s tmux session has more than one Codex open",
                                               for: nil, kind: .waiting)
            } else {
                sessions[id]?.showRenameNotice("Rename queued: no Codex chat is open in this row’s tmux session yet", for: nil, kind: .waiting)
            }
        }
        for id in codexPaneWants.keys where current[id] != nil { deliverCodexPaneRename(id, now: now) }
        refreshTranscripts(now: now)
    }

    /// Whether a pane of the session runs an interactive Codex that holds no thread of its own.
    static func paneRunsCodexHoldingNothing(_ name: String, in snapshot: CodexHostSnapshot) -> Bool {
        let holders = Set(snapshot.holders.values.flatMap { $0 })
        return snapshot.panes.filter { $0.session == name }.contains { pane in
            let below = [snapshot.processes[pane.pid]].compactMap { $0 } + CodexHolders.descendants(of: pane.pid, in: snapshot)
            return below.contains { CodexHolders.isInteractiveCodex($0.command) && !holders.contains($0.pid) }
        }
    }

    /// Every title the shared list of lanes, as last loaded here, holds for the row.
    func sharedListTitles(for id: AgentLane.ID) -> [String] {
        (sharedLanes?.base.lanes ?? []).filter { $0.id == id }.compactMap { $0.title?.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// Whether the row's name is exactly its own tmux session name (trimmed, same letters, no prefix or
    /// close match), so that Codex's title may replace it by the normal rules. The shared list may hold
    /// that same name, since this Mac can write it there itself; but if it holds any other title for the row
    /// that may be a name from another Mac, which is kept.
    func nameIsOnlyTheTmuxName(_ id: AgentLane.ID, session name: String) -> Bool {
        guard let session = sessions[id], (session.lane.sessionName ?? session.backend.sessionName(for: session.lane)) == name,
              session.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines) == name else { return false }
        return sharedListTitles(for: id).allSatisfy { $0 == name }
    }

    /// Whether the row was last named before this chat began: the name was for an earlier chat in the row, so the
    /// chat's own title takes it. Not known, and so false, for a name with no time or a thread id that holds none.
    func nameIsOlderThanThread(_ id: AgentLane.ID, thread: String) -> Bool {
        guard let named = nameChangedAt[id], let began = CodexHolders.began(thread) else { return false }
        return named < began
    }

    /// A title read for a matched thread is taken only while that exact match is current, was confirmed
    /// recently, and the row is the one it was made for.
    func adoptBoundTitle(_ id: AgentLane.ID, binding: CodexBinding, title: String?, now: Date = Date()) {
        guard codexBindings[id] == binding, now.timeIntervalSince(binding.confirmedAt) <= Self.codexBindingMaxAge,
              codexTmuxRows()[id]?.ask.session == binding.session else { return }
        // Only the matched thread's own title: another record's name is never taken through a match.
        // Checked again as the name is about to change: a row that still has only its tmux name keeps
        // it if the shared list has by now been loaded with any other title for the row.
        adopt(sessionTitle: title, for: id, now: now) { [self] _ in
            guard let session = sessions[id], session.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines) == binding.session
            else { return true }
            return sharedListTitles(for: id).allSatisfy { $0 == binding.session }
        }
    }

    // MARK: Summaries

    private var summaries: LaneSummaries?

    /// Whether the app turned summaries on (``Configuration/summaryModel``).
    public var summariesAvailable: Bool { configuration.summaryModel != nil }

    /// The person's switch for summaries, saved under
    /// ``AgentsModeKeys/summarizeSessions``; on unless they turn it off.
    /// Off stops new summaries and hides the ones already written.
    public var summariesEnabled: Bool {
        get { summariesAvailable && (defaults.object(forKey: keys.summarizeSessions) as? Bool ?? true) }
        set {
            defaults.set(newValue, forKey: keys.summarizeSessions)
            objectWillChange.send()
            for (id, session) in sessions {
                let summary = newValue ? summaries?.summary(for: id) : nil
                if session.summary != summary { session.summary = summary }
            }
            if newValue { refreshTranscripts() }
        }
    }

    private func startSummaries() {
        guard let model = configuration.summaryModel else { return }
        var all: [any LaneSummarizing] = [ClaudeLaneSummarizer(model: model),
                                          CodexLaneSummarizer(model: configuration.codexSummaryModel)]
        all += configuration.summarizers
        let summaries = LaneSummaries(summarizers: all, cache: configuration.summaryCacheFile.map(LaneSummaryCache.init(url:)))
        summaries.onSummary = { [weak self] id, summary in
            guard let self, self.summariesEnabled, let session = self.sessions[id], session.summary != summary else { return }
            session.summary = summary
            self.objectWillChange.send()
        }
        self.summaries = summaries
    }

    private func summarize(_ id: AgentLane.ID, transcript: LaneTranscript, path: String) {
        guard let summaries, summariesEnabled, let agent = sessions[id]?.record?.agent,
              let digest = TranscriptDigest(transcript) else { return }
        summaries.retain(Set(sessions.keys))
        summaries.consider(id, agent: agent, source: path, digest: digest)
    }

    // MARK: Pull requests

    private var pullRequestLedger: PullRequestLedger?

    private func startPullRequestLedger() {
        let resolvers = configuration.pullRequestResolvers + [GitHubPullRequestResolver()]
        let ledger = PullRequestLedger(resolvers: resolvers,
                                       cache: configuration.pullRequestLedgerFile.map(PullRequestLedgerCache.init(url:)),
                                       seedFile: configuration.pullRequestSeedFile)
        ledger.onChange = { [weak self] ids in
            guard let self else { return }
            for id in ids {
                guard let session = self.sessions[id] else { continue }
                let found = ledger.pullRequests(for: id)
                if session.pullRequests != found { session.pullRequests = found }
            }
        }
        pullRequestLedger = ledger
        ledger.tick()
    }

    /// Add pull request links to a lane's ledger as if its agent had posted
    /// them, for an app that learns of them another way. Untrusted links
    /// are dropped.
    public func recordPullRequests(_ urls: [URL], for id: AgentLane.ID) {
        pullRequestLedger?.record(urls, lane: id)
    }

    /// Open one of a lane's pull requests. The agent's links go through
    /// ``openPullRequest(_:)``; the branch's, which `gh` reported, open in
    /// the browser when they are not on a trusted host.
    @discardableResult
    public func open(_ pullRequest: LanePullRequest) -> Bool {
        if openPullRequest(pullRequest.url) { return true }
        guard pullRequest.source == .branch, pullRequest.url.scheme == "https" else { return false }
        AgentsMateRouting.open(pullRequest.url)
        return true
    }

    /// Put the lane's summary on the pasteboard. False when it has none.
    @discardableResult
    public func copySummary(of id: AgentLane.ID) -> Bool {
        guard let summary = sessions[id]?.summary, !summary.isEmpty else { return false }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(summary, forType: .string)
        return true
    }

    /// Put the person's last prompt in the lane on the pasteboard. False
    /// when its conversation has none yet.
    @discardableResult
    public func copyLastPrompt(of id: AgentLane.ID) -> Bool {
        guard let prompt = sessions[id]?.recentPrompts.last, !prompt.isEmpty else { return false }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        return true
    }

    func updateShown() {
        for (id, session) in sessions {
            session.isSelected = id == selectedID || id == splitID
            // With several rows selected the detail pane shows how many, not a terminal.
            session.isShown = isShowing && !isHomeShown && multiSelection.count < 2 && session.isSelected
                || besideTabsShown.contains(id)
            if session.isShown { notifier?.clear(id) }
        }
    }
}

/// Who made a change to which lanes are open here. The open-lane coordinator records only the person's.
///
/// `person` is an explicit command of the person's: a click or key on a row, a menu or shortcut, the palette, the
/// dashboard, Bring Session Here, Open Past Session, Duplicate, New Lane, a notification he opened. `system` is
/// everything else: restore at launch, a sync from another Mac, the single-lane auto-open, adopting a found
/// session, folding or merging rows, filters, teardown, quit, an update, recovery after a crash, a process
/// exiting, an app opening or closing rows for its own reasons. Every caller chooses; there is no default.
public enum LaneChangeOrigin: Sendable { case person, system }

/// The UserDefaults keys Agents mode saves its state under.
public struct AgentsModeKeys: Sendable {
    public let prefix: String
    public init(prefix: String) { self.prefix = prefix }
    public var selectedLane: String { prefix + "selectedLane" }
    public var filterOpen: String { prefix + "filterOpen" }
    public var filterRunning: String { prefix + "filterRunning" }
    public var filterWaiting: String { prefix + "filterWaiting" }
    public var filterIdle: String { prefix + "filterIdle" }
    public var filterUnread: String { prefix + "filterUnread" }
    public var filterPinned: String { prefix + "filterPinned" }
    public var fontOffset: String { prefix + "fontOffset" }
    public var layout: String { prefix + "layout" }
    var layoutChanged: String { prefix + "layoutChanged" }
    public var shortcuts: String { prefix + "shortcuts" }
    public var newLaneBackend: String { prefix + "newLaneBackend" }
    public var newLaneCommand: String { prefix + "newLaneCommand" }
    public var openAtLaunch: String { prefix + "openAtLaunch" }
    public var reopenLast: String { prefix + "reopenLast" }
    /// "Keep open lanes in sync between Macs": off until turned on, and a missing value is off.
    public var syncOpenLanes: String { prefix + "syncOpenLanes" }
    var openLaneInstallID: String { prefix + "openLaneInstallID" }
    public var dockHeight: String { prefix + "dockHeight" }
    public var dockMaximized: String { prefix + "dockMaximized" }
    public var dockListWidth: String { prefix + "dockListWidth" }
    public var dockListHidden: String { prefix + "dockListHidden" }
    public var backendOverrides: String { prefix + "backendOverrides" }
    /// Set once a client has run the app's rows on the agents the shared list holds.
    public var sharedAgentsTaken: String { prefix + "sharedAgentsTaken" }
    /// The person's switch for one-line lane summaries.
    public var summarizeSessions: String { prefix + "summarizeSessions" }
    /// The person's switch for renaming the agent's session with its lane.
    public var renameAgentSession: String { prefix + "renameAgentSession" }
    /// The agent session title each row has already settled with, by lane.
    public var titleSync: String { prefix + "titleSync" }
    public var placeholderNamed: String { prefix + "placeholderNamed" }
    public var nameTimes: String { prefix + "nameTimes" }
    public var retiredVariants: String { prefix + "retiredVariants" }
    /// The names of rows closed earlier, so a new session never takes one.
    public var retiredNames: String { prefix + "retiredNames" }
    /// Row names the agent's session has not been told yet.
    public var titlePending: String { prefix + "titlePending" }
    /// Row names the app made rather than the person (a copy's "<name> 2"), by lane id, while the row still has it.
    public var appMadeNames: String { prefix + "appMadeNames" }
    /// Sessions the person closed while they kept running: found rows and
    /// the rows of saved lanes, by short id or found key. They stay hidden
    /// until the person opens one again.
    public var hiddenSessions: String { prefix + "hiddenSessions" }
    /// When each hidden entry was hidden, by entry, in seconds since 1970.
    public var hiddenAt: String { prefix + "hiddenAt" }
    /// The session each saved lane was merged into, by lane id.
    public var mergedSessions: String { prefix + "mergedSessions" }
    /// The lanes whose tmux session ended or was not confirmed running when their terminal ended, for an app that asked to
    /// close such lanes. Nothing starts such a lane by itself, before or after a relaunch.
    var endedSessions: String { prefix + "endedSessions" }
    /// The lanes whose other sessions the person left expanded in the list.
    public var expandedSiblings: String { prefix + "expandedSiblings" }
    /// The person's sidebar shape, over the app's defaults
    /// (``AgentSidebarSettingsSection``).
    public var showsSectionHeadings: String { prefix + "showsSectionHeadings" }
    public var showsLaneIcons: String { prefix + "showsLaneIcons" }
    public var showsPullRequestPills: String { prefix + "showsPullRequestPills" }
    public var parallelSessions: String { prefix + "parallelSessions" }
    /// The agent new sessions start on, as a ``LaneReopenChoice/Kind`` raw
    /// value (`claudeRemote`, `codexRemote`, `claudeDirect`, `codexDirect`);
    /// absent follows the app's default.
    public var newSessionAgent: String { prefix + "newSessionAgent" }
    /// How a new Claude or Codex session is hosted, as a ``LaneHosting`` raw
    /// value; absent is automatic.
    public var newSessionHosting: String { prefix + "newSessionHosting" }
    /// Whether a new session starts on the other agent when the chosen one
    /// is near its usage limit. On when absent.
    public var switchesAgentNearLimit: String { prefix + "switchesAgentNearLimit" }
    /// The usage, in percent, at which that switch happens. 90 when absent.
    public var agentSwitchThreshold: String { prefix + "agentSwitchThreshold" }
}

// MARK: Following the selection from another Mac

extension AgentLaneStore {
    /// The person chose a lane, or Home, here: remember it to tell the hub. Never called for a change the app made
    /// itself (a restore, a close that moves the selection, or taking another Mac's), so only the person's own
    /// choices are shared.
    func noteSharedSelectionChange() {
        guard configuration.followsSelectionAcrossMacs, let sync = sharedLanes else { return }
        let laneID: String?
        if isHomeShown {
            laneID = nil
        } else {
            guard let id = selectedID, lanes.contains(where: { $0.id == id && $0.accessory == nil }) else { return }
            laneID = SharedFoundIDs.shared(id, selfName: agentHosts?.selfName)
        }
        let now = SharedLaneList.now()
        pendingSharedSelection = SharedLaneList.Selection(laneID: laneID, updated: now)
        sharedSelectionHandled = max(sharedSelectionHandled, now)
        sync.localChanged()
    }

    /// A sync wrote `sent` to the hub. A choice made while it ran stays pending for the next one.
    func sharedSelectionWritten(_ sent: SharedLaneList.Selection?) {
        if let sent, pendingSharedSelection == sent { pendingSharedSelection = nil }
    }

    /// Whether a lane may attach its session when the selection is taken from another Mac. Only a backend whose
    /// attach adds no second agent process for the same conversation: a tmux session (a second client of the same
    /// session) or a Claude background session (a second view of the same session). Any other backend is selected only.
    static func attachesWhenFollowing(_ backend: any LaneBackend) -> Bool {
        if backend is ClaudeBackgroundLaneBackend { return true }
        if let command = backend as? CommandLaneBackend { return command.keepsRunningWhenDetached && command.tmuxSessions != nil }
        return false
    }

    /// Take the selection another Mac wrote. Called only when the person arrives at this Mac (see ``SharedLaneSync``),
    /// never in the background. It does what the person clicking the row would, except that it never starts anything:
    /// - Home is shown, or the lane is selected, and nothing is focused.
    /// - A lane that is not on this Mac, or a found row hidden here, is left alone.
    /// - A lane whose session ended shows its ended state, and one already attached is only shown.
    /// - Otherwise a tmux or Claude background lane attaches the exact session it already holds, only if it runs
    ///   (the same attach as at launch); any other lane is only selected.
    /// A choice made here that the hub has not heard yet, or one no newer than what this Mac last handled, is left alone.
    func followSharedSelection(_ selection: SharedLaneList.Selection?) {
        guard configuration.followsSelectionAcrossMacs, let selection, pendingSharedSelection == nil,
              selection.updated > sharedSelectionHandled else { return }
        sharedSelectionHandled = selection.updated
        guard let shared = selection.laneID else {
            guard configuration.showsHome, !isHomeShown else { return }
            launchAttachPending = nil
            firstShowPending = false
            showingHome = true
            return
        }
        let id = SharedFoundIDs.local(shared, selfName: agentHosts?.selfName)
        guard lanes.contains(where: { $0.id == id && $0.accessory == nil }), let session = sessions[id],
              !sharedHiddenFound.contains(id) else { return }
        launchAttachPending = nil
        if showingHome { showingHome = false }
        if selectedID != id {
            recordVisit(id)
            if id == splitID { splitID = selectedID == id ? nil : selectedID }
            selectedID = id
        }
        updateShown()
        guard Self.attachesWhenFollowing(session.backend), !session.isAttached, session.endedSession == nil,
              !session.terminalEnded else { return }
        let before = suppressOwnerClaim
        suppressOwnerClaim = true
        defer { suppressOwnerClaim = before }
        attachRunningSelected(focus: false)
    }
}
