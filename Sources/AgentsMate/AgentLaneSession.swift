import AppKit
import Combine
import SwiftTerm
import AgentsMateStatus

/// What a lane row shows: the agent's own report when its hooks have one,
/// otherwise whether the terminal here is attached.
public enum LaneDisplayStatus: Equatable, Sendable {
    case notOpened, attached, running, waitingForInput, permissionRequested, done, idle, detached
    /// The session runs on another Mac that has not answered lately.
    case unknown

    public var title: String {
        switch self {
        case .notOpened: "Not attached"
        case .attached: "Attached"
        case .running: "Running"
        case .waitingForInput: "Waiting for you"
        case .permissionRequested: "Asking permission"
        case .done: "Done"
        case .idle: "Idle"
        case .detached: "Detached"
        case .unknown: "Status unknown"
        }
    }
}

/// The terminal for one lane: a pseudo-terminal running the backend's
/// process, and the view that draws it. The view lives as long as the
/// session, so switching rows or hiding the lanes never ends it.
@MainActor
public final class AgentLaneSession: NSObject, ObservableObject, Identifiable, AgentProcessTerminalViewDelegate {
    public private(set) var lane: AgentLane
    public private(set) var backend: any LaneBackend
    public nonisolated let id: String

    /// Replaced on reattach, so a fresh process gets a fresh screen.
    @Published public private(set) var view: AgentTerminalView
    @Published public private(set) var isStarted = false {
        didSet { if isStarted != oldValue { onAttachmentChange?(self) } }
    }
    @Published public private(set) var hasExited = false {
        didSet {
            guard hasExited != oldValue else { return }
            terminalEndedAt = hasExited ? Date() : nil
            onAttachmentChange?(self)
        }
    }
    /// When the terminal here ended, nil while it runs or was never started. The app's own fact about its own
    /// process, never read from what the terminal printed.
    public private(set) var terminalEndedAt: Date?
    /// The terminal here has ended and the row waits for the person to reattach.
    public var terminalEnded: Bool { isStarted && hasExited }
    /// Whether the record came from a match that names this row's own session (its tmux name or its session id) and
    /// not only a folder, which any session of the agent could be working in.
    private(set) var recordMatchIsExact = true
    /// What the program calls itself: Claude's session name, or the shell's title.
    @Published public private(set) var programTitle: String?
    /// The shell's working directory, followed as it changes.
    @Published public private(set) var currentDirectory: String {
        didSet { if currentDirectory != oldValue { onDirectoryChange?(self) } }
    }
    /// The latest record from the status feed for this lane.
    @Published public private(set) var record: LaneStatus?
    /// Set when a record that wants a person arrives while the lane is out of sight.
    @Published public private(set) var needsAttention = false {
        didSet { if needsAttention != oldValue { onAttentionChange?(self) } }
    }
    /// Called whenever the unread mark is set or cleared, so the Dock badge
    /// follows the mark however it changed.
    var onAttentionChange: ((AgentLaneSession) -> Void)?
    /// When the terminal last printed, for the recency sorts. Not a status:
    /// the status comes from the agent's own reports.
    @Published public private(set) var lastOutputAt: Date?

    /// The latest of the last output here and the last status report, or
    /// what the live snapshot said while there is neither.
    public var lastActivity: Date? {
        switch (lastOutputAt, record?.updatedAt) {
        case let (output?, report?): max(output, report)
        case let (output, report): output ?? report ?? liveHint?.lastActivity
        }
    }

    /// What the live snapshot said about this lane's session, until the
    /// status feed, presence or the lane's host says. Nil once they have.
    @Published public internal(set) var liveHint: LiveSessionHint?

    /// The hint, while nothing more current is known about the lane.
    var standingHint: LiveSessionHint? {
        guard let liveHint, !isStarted, !isPresent, record == nil || record?.state == .ended else { return nil }
        return liveHint
    }

    /// The title the person gave the agent's session (`/rename`, a Codex
    /// thread name), as the agent wrote it.
    @Published public internal(set) var sessionTitle: String?

    /// The session title as the row shows it under the row's name: without a
    /// leading "<row name> · ", and nil when it adds nothing.
    public var subtitle: String? { SessionTitle.subtitle(sessionTitle, rowName: title) }

    /// What is settled between this row's name and the agent's session title.
    var titleSync = LaneTitleSync()

    func update(sessionTitle title: String?) {
        if title != sessionTitle { sessionTitle = title }
    }

    /// One line on what the agent is working on, when summaries are on.
    @Published public internal(set) var summary: String?
    /// The person's last few prompts in this lane, from its conversation file.
    @Published public internal(set) var recentPrompts: [String] = []
    /// Where the session has been working, from its conversation on this Mac.
    @Published public internal(set) var workTrail = SessionWorkTrail()
    /// The agent's last reply, from its conversation file.
    @Published public internal(set) var lastReply: String?
    /// Pull request links the agent posted in its replies, oldest first.
    @Published public internal(set) var pullRequestLinks: [URL] = []
    /// Every pull request the agent has posted in this lane, oldest first,
    /// with its state once a resolver has looked it up. Kept across
    /// conversations and relaunches.
    @Published public internal(set) var pullRequests: [LanePullRequest] = []
    /// Background shells the agent started that have not finished.
    @Published public internal(set) var openBackgroundTasks: [LaneTranscript.BackgroundTask] = []
    /// What a script in the lane last said about its work.
    @Published public internal(set) var note: LaneNote?
    /// Branch, pull request and ports, when the store reads them.
    @Published public internal(set) var rowMetadata = LaneRowMetadata()

    /// The pull requests the row, its hover and its menu show: the agent's,
    /// then the one for the folder's branch when the agent has not posted it.
    public var displayedPullRequests: [LanePullRequest] {
        let branch = rowMetadata.pullRequest.flatMap { pr in
            pr.url.map { LanePullRequest(url: $0, details: .init(number: pr.number, state: pr.state,
                                                                 repository: PullRequestKey.repository(of: $0)),
                                         source: .branch) }
        }
        return PullRequestKey.merge(agent: pullRequests, branch: branch)
    }

    /// The icon and colour the person chose, which win over the lane's own.
    @Published public internal(set) var customIcon: LaneIcon?
    @Published public internal(set) var customTintHex: String?

    /// The icon to draw: the person's choice, else the app's.
    public var icon: LaneIcon { customIcon ?? lane.resolvedIcon }
    /// The colour to draw as `#RRGGBB`; nil is the accent colour.
    public var tintHex: String? { customTintHex ?? lane.tintHex }

    /// The shell's process id, while attached.
    public var shellPID: pid_t? {
        guard isAttached, let pid = view.process?.shellPid, pid > 0 else { return nil }
        return pid
    }

    /// The lane's session runs with no terminal attached anywhere.
    @Published public private(set) var isOrphan = false
    /// Every running row has nothing attached, so the sidebar says it once at the top and the row carries no mark.
    @Published public private(set) var orphanSummarised = false
    func update(orphanSummarised summarised: Bool) { if summarised != orphanSummarised { orphanSummarised = summarised } }
    /// Whether the row draws the "running, nothing attached" mark.
    public var showsOrphanMark: Bool { isOrphan && !orphanSummarised && openElsewhere == nil }
    /// A presence source lists the lane's session as running.
    @Published public private(set) var isPresent = false
    /// The presence source found the session by its tmux name, so it is
    /// this lane's own and not just a session in the same folder.
    public private(set) var isPresentByName = false
    /// The tmux name the presence source found the session under, when it
    /// matched by name. Launch attaches exactly this session.
    public private(set) var presenceName: String?

    /// The lane's session is running somewhere: a presence source or a
    /// daemon's session list has it, whether or not it is attached here.
    public var isAlive: Bool {
        // Once the terminal has ended, only the agent's own report for this exact session says it still runs:
        // a tmux listing, an old hint or a record from before the terminal ended does not.
        if terminalEnded {
            return (speakingRecord.map { $0.state != .ended } ?? false) || (speakingPolled.map { $0.state != .ended } ?? false)
        }
        return isPresent || (record.map { $0.isPolled && $0.state != .ended } ?? false)
            || (polledRecord.map { $0.state != .ended } ?? false) || standingHint?.isAlive == true
    }

    /// Launch is attaching this row's running session right now: it has been queued to reattach and has not been
    /// attached or let go yet.
    @Published public private(set) var isAttachPending = false

    func update(attachPending pending: Bool) {
        if pending != isAttachPending { isAttachPending = pending }
    }

    /// Another app on this Mac has this row's running session in its terminal, so this row attaches nothing and
    /// offers to open that app instead (``AgentLaneStore/attachDeferral(for:)``).
    @Published public private(set) var openElsewhere: OpenElsewhere?

    func update(openElsewhere other: OpenElsewhere?) {
        guard other != openElsewhere else { return }
        let held = openElsewhere != nil
        openElsewhere = other
        if held != (other != nil) { onOpenElsewhereChange?(self) }
    }

    /// Another app started or stopped holding this row's session: the row leaves or rejoins the sidebar.
    var onOpenElsewhereChange: ((AgentLaneSession) -> Void)?

    /// Attached here, or being attached now: what the Active filter shows. A session that runs with nothing attached
    /// here does not count, since launch attaches every running session it can and a row left over is either one that
    /// cannot be attached by itself (a Codex session that is not in tmux) or one the person closed.
    /// The filter itself also lets through a row that waits for the person (``AgentLaneSidebar/filterState(_:pinned:)``).
    public var isActive: Bool {
        isAttached || (isAttachPending && isAlive) || (openElsewhere != nil && isRunningAnywhere)
            || (terminalEnded && hostListsRunning)
    }

    /// The agent's own session list, or the Mac that hosts the session, says it runs. Read afresh on every poll, so it
    /// holds after this row's terminal ended or never started.
    var hostListsRunning: Bool {
        if agentSaysSessionEnded { return false }
        if recordMatchIsExact, let polled = polledRecord, polled.state != .ended { return true }
        return remoteStatus.map { $0.known && $0.alive } ?? false
    }

    /// The session runs on this Mac or elsewhere, from any source the row trusts, even when this row's own terminal
    /// ended (it yielded to another app) or never started (another app holds the session). ``isAlive`` stays the
    /// narrower question of whether this row can attach it. A session the agent has reported over is not running.
    public var isRunningAnywhere: Bool {
        if agentSaysSessionEnded { return false }
        return isAlive || openElsewhere != nil || hostListsRunning
    }
    /// Bumped on every start, so SwiftUI re-hosts the new view.
    @Published public private(set) var generation = 0
    @Published public var wantsFocus = false

    var onShortcut: ((TerminalShortcut) -> Bool)?
    var shortcutResolver: ((NSEvent) -> TerminalShortcut?)?
    var onOpenLink: ((URL) -> Bool)?
    /// The terminal shows Claude Code refusing to resume a conversation that
    /// runs in the background, with that session's id.
    var onBackgroundSessionRefusal: ((String) -> Void)?
    /// Whether to read the screen for Codex's lock screen. Set for Codex lanes.
    var watchesCodexLock = false
    /// The terminal shows Codex's lock screen: the conversation is open in
    /// another app. Bring Session Here is offered while it does.
    @Published public internal(set) var showsCodexLock = false
    private var poll: CadenceTimer?

    /// Whether the row is on screen.
    var isShown = false {
        didSet {
            if isShown { needsAttention = false }
            if isShown != oldValue { visibilityChanged() }
        }
    }
    /// Whether the row is the selected one, on screen or not.
    var isSelected = false {
        didSet { if isSelected != oldValue { visibilityChanged() } }
    }
    /// The shell reports its directory itself (OSC 7), so the kernel need
    /// not be asked.
    private(set) var directoryFromShell = false
    /// Called when the working directory changes, however it was learned.
    var onDirectoryChange: ((AgentLaneSession) -> Void)?
    /// Called when the lane's terminal starts or ends.
    var onAttachmentChange: ((AgentLaneSession) -> Void)?

    init(lane: AgentLane, backend: any LaneBackend) {
        self.lane = lane
        self.backend = backend
        self.id = lane.id
        self.currentDirectory = lane.path
        self.view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
        super.init()
    }

    public var isAttached: Bool { isStarted && !hasExited }

    #if DEBUG
    /// For tests: read as open here without starting anything.
    func markStartedForTests() { isStarted = true }
    /// For tests: replaces starting a process. Told the attach-only launch the start would have used, nil for the backend's own.
    var startProbeForTests: ((TerminalLaunch?) -> Void)?
    var ttyForTests: String?
    #endif

    /// Start by resuming the agent's last conversation, once. Set for lanes
    /// brought back at launch.
    public var resumeOnStart = false
    /// What the next start runs in place of the backend's launch: one that
    /// only attaches a running session. If it fails, the terminal ends and
    /// the row shows Reattach, and nothing else runs.
    var attachOnlyLaunch: TerminalLaunch?

    /// Set from the moment the terminal of a lane an app asked to close when its tmux session ends has itself ended, until the
    /// person reattaches. While it is set ``start(configuration:font:)`` starts nothing unless ``permitsGuardedStart`` says
    /// the person chose it and an attach-only launch is ready, so no automatic path can run the lane's wrapper (which would
    /// start a new session) or attach another session of the same name.
    @Published var endedSession: EndedSessionState?
    var permitsGuardedStart = false
    /// What is known about the row's session while it is not attached here, for the pane to say. Nil until it was looked at.
    @Published var runState: LaneRunState?
    /// The route of the launch this terminal started with, so a Claude pane that only printed a refusal is told from an attach.
    var launchedRoute: PasteRoute?
    /// The launch looks whether its session runs before it attaches.
    var launchChecksRunning = false
    /// The person asked to continue the lane, so when that look finds its session over, the backend's own launch runs.
    var startsIfNotRunning = false
    /// The Claude background session id this row's ended pane was attached to, kept for Reattach.
    var claudeEndedID: String?
    /// The person detached from the session inside this terminal (`/exit`, the left arrow): the terminal's watcher ended the
    /// sessions screen Claude Code shows then. Cleared at every start. Detaching leaves the session running.
    var leftClaudeSession = false
    /// How the terminal's process ended the last time it ended by itself: what tells a dropped network from an ending.
    var lastExit: TerminalExit = .unknown
    /// Called on the main queue when the terminal's process told which session it attached.
    var onClaudeAttached: ((AgentLaneSession) -> Void)?
    /// The id of the `claude attach` the pane's process tree ran, as the watcher read it from the process. The exact session
    /// this terminal shows, whatever backend started it. Cleared at every start.
    var attachedClaudeID: String?
    /// When this terminal's process was last started. A status record under the row's own id from before it is about an
    /// earlier terminal.
    private(set) var terminalStartedAt: Date?
    /// Called when the terminal's process ends by itself (not when the app ended it), and, at most every few seconds, when
    /// the terminal prints.
    var onTerminalEnded: ((AgentLaneSession) -> Void)?
    var onTerminalOutput: ((AgentLaneSession) -> Void)?

    /// The name of this terminal's pseudo terminal, which tmux reports as its client's terminal.
    var terminalTTY: String? {
        #if DEBUG
        if let ttyForTests { return isAttached ? ttyForTests : nil }
        #endif
        guard isAttached, let process = view.process, process.childfd >= 0, let name = ptsname(process.childfd) else { return nil }
        return String(cString: name)
    }

    /// The person's login shell, which runs every lane's command.
    nonisolated static var loginShell: String {
        ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
    }

    /// Whether a program other than the shell has the terminal: the
    /// foreground process group of the pseudo-terminal is not the shell's.
    public var programIsForeground: Bool {
        guard isAttached, let process = view.process, process.childfd >= 0 else { return false }
        let group = tcgetpgrp(process.childfd)
        guard group > 0 else { return false }
        // A launch line that ends in `exec <agent>` makes the agent the
        // terminal's own process, so the front group is the child's own. That
        // counts only when the child is a known agent; anything else in that
        // place (a shell, a relay, an editor) counts as no program.
        return group != process.shellPid || Self.isAgent(pid: process.shellPid)
    }

    /// Whether `pid` runs a known agent, read from its executable's name. A
    /// name that cannot be read is not one, so nothing is typed.
    nonisolated static func isAgent(pid: pid_t) -> Bool {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        return isAgent(executable: String(cString: buffer))
    }

    nonisolated static func isAgent(executable path: String) -> Bool {
        ["claude", "codex"].contains((path as NSString).lastPathComponent)
    }

    /// Type `text` into the lane's program as a paste. With `submit`, Return
    /// follows. Returns false, typing nothing, when no program is in the
    /// foreground or it does not take bracketed paste, so text never lands
    /// at a bare shell prompt.
    @discardableResult
    public func send(_ text: String, submit: Bool = false) -> Bool {
        guard programIsForeground, view.acceptsBracketedPaste else { return false }
        view.pasteText(text)
        if submit { view.send(txt: "\r") }
        return true
    }

    /// Read the agent's input line off the screen, under the cursor. A
    /// screen scrolled back into its history reads as unknown, since the
    /// cursor's row is then not the one on show.
    func readInputLine(requiringAgent: Bool = false) -> AgentPromptLine.Reading {
        guard isAttached else { return .unknown }
        if view.canScroll, view.scrollPosition < 1 { return .unknown }
        return AgentPromptLine.read(view.getTerminal(), requiringAgent: requiringAgent)
    }

    /// A short line the row shows for a while after a rename that did not
    /// reach the agent, saying why.
    @Published public internal(set) var renameNotice: String?
    private var renameNoticeClear: DispatchWorkItem?

    /// Which standing notice the row shows, so that ending one never hides
    /// a newer one.
    enum RenameNoticeKind { case waiting }
    private(set) var renameNoticeKind: RenameNoticeKind?

    /// End the standing notice of `kind`, and no other.
    func clearRenameNotice(kind: RenameNoticeKind) {
        guard renameNoticeKind == kind else { return }
        showRenameNotice(nil)
    }

    /// Shown for `seconds`, or until replaced or cleared when that is nil,
    /// which is how a rename still waiting to be sent stays on the row.
    func showRenameNotice(_ text: String?, for seconds: TimeInterval? = 8, kind: RenameNoticeKind? = nil) {
        renameNoticeClear?.cancel()
        if renameNotice != text { renameNotice = text }
        renameNoticeKind = text == nil ? nil : kind
        guard text != nil, let seconds else { return }
        let clear = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.renameNotice = nil }
        }
        renameNoticeClear = clear
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: clear)
    }

    /// Type `command` into the agent, then Return in a write of its own a
    /// moment later, since a remote pane drops a Return sent with the text.
    func typeCommand(_ command: String) {
        let target = ObjectIdentifier(view)
        view.send(txt: command)
        DispatchQueue.main.asyncAfter(deadline: .now() + LaneRename.returnDelay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isAttached, ObjectIdentifier(self.view) == target else { return }
                self.view.send(txt: "\r")
            }
        }
    }

    /// Clear the row's unread mark without showing it.
    func markRead() {
        if needsAttention { needsAttention = false }
    }

    /// Whether text typed in now reaches a program that takes a paste.
    var acceptsText: Bool { programIsForeground && view.acceptsBracketedPaste }

    /// Whether a record may still speak for the row. While its terminal runs every record does. After the terminal
    /// ended, only one that names this row's exact session and was written after the terminal ended, or that is
    /// the agent's own list (read afresh on every poll). A Codex `notify` record from before it ended is stale.
    func speaks(_ record: LaneStatus) -> Bool {
        guard terminalEnded else { return true }
        guard recordMatchIsExact else { return false }
        if record.isPolled { return true }
        guard let ended = terminalEndedAt else { return true }
        return record.updatedAt > ended
    }
    var speakingRecord: LaneStatus? { record.flatMap { speaks($0) ? $0 : nil } }
    var speakingPolled: LaneStatus? { polledRecord.flatMap { speaks($0) ? $0 : nil } }

    /// The agent's own latest report for this exact session says the session is over. A Claude `SessionEnd` fires just
    /// before its terminal's process exits, so this is not held to the time the terminal ended.
    var agentSaysSessionEnded: Bool {
        terminalEnded && recordMatchIsExact && record?.state == .ended
    }

    /// The agent, or tmux, has confirmed the session still runs although its terminal ended.
    var sessionConfirmedRunning: Bool {
        isAlive || (isPresentByName && !agentSaysSessionEnded)
    }

    public var status: LaneDisplayStatus {
        // A row whose terminal ended is dark until its agent reports again for this exact session.
        if terminalEnded, speakingRecord.map({ $0.state == .ended }) ?? true { return .detached }
        if let record = speakingRecord, record.state != .ended {
            switch record.state {
            case .running: return .running
            case .waitingForInput: return .waitingForInput
            case .permissionRequested: return .permissionRequested
            case .done: return record.isPolled ? .idle : .done
            case .ended: break
            }
        }
        // A session on another Mac is what that Mac says, never what this
        // Mac's terminal does: attached here is a separate mark.
        if let remote = remoteStatus {
            if !remote.known { return .unknown }
            return remote.alive ? .idle : .notOpened
        }
        if let hint = standingHint { return hint.displayStatus }
        if !isStarted { return .notOpened }
        return hasExited ? .detached : .attached
    }

    /// The row's title: the app's name for the lane, or for a lane the
    /// person opened, what the program running in it calls itself.
    public var title: String {
        if let customTitle, !customTitle.isEmpty { return customTitle }
        guard lane.isClosable else {
            // A found Codex session is named by its thread, which is the session's own name; its tmux name is only
            // how it is attached. A found Claude session is already listed under its `/rename` title.
            if SessionIdentity.agentName(of: backend) == "codex", let own = sessionTitle.map(LaneRename.cleanName), !own.isEmpty {
                return own
            }
            return lane.title
        }
        if let title = metadata?.title { return title }
        if let task = programTitle.flatMap(TerminalTitle.task(from:)) { return task }
        return lane.title
    }

    /// The task the agent's terminal title names, for a lane whose row keeps
    /// the app's name.
    public var task: String? {
        metadata?.title ?? programTitle.flatMap(TerminalTitle.task(from:))
    }

    /// The name the person gave the row; it wins over every other name.
    @Published public internal(set) var customTitle: String?
    /// Why this row can never start on this Mac (its agent is not one this Mac has), or nil. A row
    /// with a reason is shown dimmed, keeps its place in the shared list, and starts nothing.
    @Published public internal(set) var unavailableReason: String?
    /// What the agent wrote to its session file.
    @Published public private(set) var metadata: LaneSessionMetadata?
    /// Called when the agent changes into a state that wants a person.
    var onWantsAttention: ((AgentLaneSession) -> Void)?
    /// The person clicked in this lane's terminal, typed into it or pasted into it.
    var onUserInteraction: ((AgentLaneSession) -> Void)?
    /// Called when the agent's session file names a section for the lane.
    var onSectionFromAgent: ((String) -> Void)?
    private var metadataURL: URL?
    private var metadataModified: Date?

    /// The working directory with the home folder as ~.
    public var shortDirectory: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return currentDirectory.hasPrefix(home) ? "~" + currentDirectory.dropFirst(home.count) : currentDirectory
    }

    /// Counts the times the row's tmux session, host or backend changed, so that an answer
    /// asked about one of them cannot be used after the row changed and changed back.
    private(set) var placeChanges = 0

    func update(lane new: AgentLane) {
        if new.sessionName != lane.sessionName || new.host != lane.host || new.backendID != lane.backendID { placeChanges += 1 }
        lane = new
    }

    /// Counts the times the row has been pointed at another session, so that
    /// something started for the old one can tell it no longer applies.
    var renameBinding = 0
    /// Names this session object, so a background attach started for a row that
    /// has since closed cannot be taken for one started for its successor.
    let runKey = UUID()

    func update(orphan: Bool) {
        if orphan != isOrphan { isOrphan = orphan }
    }

    func update(present: Bool, byName: Bool = false, name: String? = nil) {
        if present != isPresent { isPresent = present }
        isPresentByName = present && byName
        presenceName = isPresentByName ? name : nil
    }

    /// Take what the conversation file says.
    func update(transcript: LaneTranscript) {
        let prompts = Array(transcript.prompts.suffix(3))
        if prompts != recentPrompts { recentPrompts = prompts }
        if transcript.lastReply != lastReply { lastReply = transcript.lastReply }
        if transcript.pullRequestLinks != pullRequestLinks { pullRequestLinks = transcript.pullRequestLinks }
        if transcript.openBackgroundTasks != openBackgroundTasks { openBackgroundTasks = transcript.openBackgroundTasks }
        if transcript.workTrail != workTrail { workTrail = transcript.workTrail }
    }

    /// Takes effect the next time the lane is attached.
    func update(backend: any LaneBackend) {
        self.backend = backend
    }

    /// The daemon's own listing of this lane's session, kept apart from
    /// ``record``: a hook's record of a question or a finished turn is shown
    /// in place of the poll's (`laneStatusPick()`), but the session is still
    /// listed, so it is still running.
    private(set) var polledRecord: LaneStatus?

    /// The name Claude's daemon lists the lane's session under, which is its
    /// `/rename` title: what a Claude background session on this Mac or
    /// another one says when there is no conversation file to read it from.
    var polledName: String? {
        guard let record = polledRecord, record.event == ClaudeAgentsList.event else { return nil }
        let name = record.lane?.trimmingCharacters(in: .whitespacesAndNewlines)
        return name?.isEmpty == false ? name : nil
    }

    /// What this Mac knows about a session that runs on another Mac, when
    /// the lane's status comes from that Mac.
    struct RemoteStatus: Equatable, Sendable {
        /// The Mac the session runs on.
        var host: String
        /// When that Mac was last read, nil if it never was.
        var at: Date?
        /// False when the Mac has not answered lately and nothing newer is known.
        var known: Bool
        /// Its session list shows the lane's session running.
        var alive: Bool
    }
    @Published private(set) var remoteStatus: RemoteStatus?

    func update(record new: LaneStatus?, polled: LaneStatus?, remote: RemoteStatus? = nil, exact: Bool = true) {
        recordMatchIsExact = exact
        polledRecord = polled
        if remote != remoteStatus { remoteStatus = remote }
        update(record: new)
    }

    func update(record new: LaneStatus?) {
        guard new != record else { return }
        // Only a change into a state that wants a person flags the row: the
        // first record a lane gets describes what was already so, and a poll
        // repeating the same state is not news.
        let changed = record != nil && new?.state != record?.state
        record = new
        if changed, new?.state.wantsAttention == true {
            if !isShown { needsAttention = true }
            onWantsAttention?(self)
        }
        if new?.state.wantsAttention != true { needsAttention = false }
        // A hook just fired: the moment an agent is likely to have labelled
        // its row, so look even when the row is out of sight.
        readMetadata()
    }

    /// Start the backend's process, or start it again after it ended. A
    /// running session is left alone: it is already attached.
    func start(configuration: AgentLaneStore.Configuration, font: NSFont) {
        if isAttached || unavailableReason != nil { return }
        if endedSession != nil {
            // Nothing but the person's Reattach, with the exact attach it prepared, may start this terminal.
            guard permitsGuardedStart, attachOnlyLaunch != nil else {
                attachOnlyLaunch = nil
                return
            }
            permitsGuardedStart = false
        }
        #if DEBUG
        if let probe = startProbeForTests {
            // A test sees what would have run, and nothing runs.
            probe(attachOnlyLaunch)
            attachOnlyLaunch = nil
            terminalStartedAt = Date()
            isStarted = true
            hasExited = false
            generation += 1
            return
        }
        #endif
        var scaleHint: CGFloat?
        if isStarted {
            view.cancelPaste()
            view.removeInputHandling()
            view.shutDown()
            scaleHint = view.window?.backingScaleFactor ?? view.scaleHint
            view = AgentTerminalView(frame: view.frame)
        }
        terminalStartedAt = Date()
        isStarted = true
        hasExited = false
        generation += 1
        let view = self.view
        view.processDelegate = self
        // The font goes on before the process starts, on a view no program
        // has used, so setting it cannot reset a running one.
        view.scaleHint = scaleHint
        view.setLaneFont(font)
        view.followAppearance()
        view.installInputHandling()
        view.setScrollbackLimit(configuration.scrollback)
        view.scrollSensitivity = configuration.scrollSensitivity
        view.registerForDraggedTypes(AgentTerminalView.droppedTypes)
        view.remoteHost = backend.remoteHost(for: lane)
        view.terminalGeneration = generation
        view.onShortcut = { [weak self] shortcut in self?.onShortcut?(shortcut) ?? false }
        view.onUserInteraction = { [weak self] in if let self { self.onUserInteraction?(self) } }
        view.shortcutResolver = { [weak self] event in self?.shortcutResolver?(event) }
        view.onOpenLink = { [weak self] url in self?.onOpenLink?(url) ?? false }
        view.onBackgroundSessionRefusal = { [weak self] id in self?.onBackgroundSessionRefusal?(id) }
        showsCodexLock = false
        if watchesCodexLock {
            view.onCodexLockChange = { [weak self] shown in self?.showsCodexLock = shown }
        }
        view.onOutput = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // At most every few seconds: a busy agent prints many times a second.
                let now = Date()
                if self.lastOutputAt.map({ now.timeIntervalSince($0) > 3 }) ?? true {
                    self.lastOutputAt = now
                    self.onTerminalOutput?(self)
                }
            }
        }
        startProcess(configuration: configuration)
        directoryFromShell = false
        updatePoll()
    }

    /// How often an attached lane looks at its directory and session file.
    enum PollCadence {
        /// On screen or selected: the session file is read this often.
        static let visible: TimeInterval = 5
        /// Out of sight, and the shell does not report its directory.
        static let hidden: TimeInterval = 30
    }

    /// The poll interval a lane needs, or nil for none: a lane out of sight
    /// whose shell reports its own directory has nothing to poll for.
    nonisolated static func pollInterval(attached: Bool, visible: Bool, directoryFromShell: Bool) -> TimeInterval? {
        guard attached else { return nil }
        if visible { return PollCadence.visible }
        return directoryFromShell ? nil : PollCadence.hidden
    }

    private var isVisible: Bool { isShown || isSelected }

    /// Set for a view an automatic attach started as an `ignore-size` client: run once, the first time the row is on screen
    /// or selected, so the client then sizes its tmux window instead of staying at another client's size.
    var sizeRelease: (executable: String, arguments: [String])? {
        didSet { if isVisible { runSizeRelease() } }
    }

    /// Delays, in seconds, at which the release is tried: the client may not have attached yet (over ssh it takes a
    /// moment), and a try before that finds nothing to release and does no harm.
    static let sizeReleaseDelays: [TimeInterval] = [0, 2, 6]

    func runSizeRelease() {
        guard let command = sizeRelease else { return }
        sizeRelease = nil
        for delay in Self.sizeReleaseDelays {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: command.executable)
                process.arguments = command.arguments
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                guard (try? process.run()) != nil else { return }
                // A remote Mac that does not answer must not leave this waiting.
                let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: killer)
                process.waitUntilExit()
                killer.cancel()
            }
        }
    }

    private func visibilityChanged() {
        if isVisible { readMetadata(); runSizeRelease() }
        updatePoll()
    }

    private func updatePoll() {
        guard let interval = Self.pollInterval(attached: isAttached, visible: isVisible,
                                               directoryFromShell: directoryFromShell) else {
            poll?.invalidate()
            poll = nil
            return
        }
        if let poll, poll.isValid {
            poll.setInterval(interval)
            return
        }
        poll = CadenceTimer(interval: interval) { [weak self] in
            guard let self else { return }
            if !self.directoryFromShell { self.followDirectory() }
            if self.isVisible { self.readMetadata() }
        }
    }

    /// What every lane's process is told about the lane: its permanent id, and
    /// for a lane that must start a session of its own, that it is fresh, so a
    /// wrapper does not adopt the old conversation or ledger entry its session
    /// name had.
    static func laneEnvironment(for lane: AgentLane) -> [String: String] {
        var env = ["AGENTSMATE_LANE": lane.id]
        if lane.startsNewSession { env["AGENTSMATE_LANE_FRESH"] = "1" }
        return env
    }

    private func startProcess(configuration: AgentLaneStore.Configuration) {
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        let attachOnly = attachOnlyLaunch
        attachOnlyLaunch = nil
        let launch: TerminalLaunch
        if let attachOnly {
            launch = attachOnly
        } else {
            launch = (resumeOnStart ? backend.resumeLaunch(for: lane, shell: shell) : nil)
                ?? backend.launch(for: lane, shell: shell)
        }
        resumeOnStart = false
        launchedRoute = launch.route
        launchChecksRunning = launch.arguments.last?.contains(ClaudeAttachGuard.checkProgram) ?? false
        var env = Self.scrubbed(ProcessInfo.processInfo.environment)
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["TERM_PROGRAM"] = configuration.termProgram
        env["COLORFGBG"] = (view.colorScheme ?? .light).colorFgBg
        for (key, value) in Self.laneEnvironment(for: lane) { env[key] = value }
        if let url = configuration.sessionFileDirectory?.appendingPathComponent(Self.fileName(lane.id) + ".json") {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            metadataURL = url
            env["AGENTSMATE_SESSION"] = url.path
        }
        for (key, value) in configuration.environment { env[key] = value }
        for (key, value) in launch.environment { env[key] = value }
        for (key, value) in Self.hostEnvironment(for: lane) { env[key] = value }
        for (key, value) in lane.environment { env[key] = value }
        // Where an image paste is configured to go, from this launch and the
        // environment the process really gets, saved with this generation.
        view.pasteConfiguration = PasteTargets.resolve(route: launch.route, environment: env, command: launch.command,
                                                       state: AgentHosts.state(), generation: generation)
        let ended = ObjectIdentifier(view)
        leftClaudeSession = false
        attachedClaudeID = nil
        view.onClaudeAttached = { [weak self] id in
            guard let self, ObjectIdentifier(self.view) == ended else { return }
            self.attachedClaudeID = id
            self.onClaudeAttached?(self)
        }
        view.onSessionsScreenEnded = { [weak self] in
            guard let self, ObjectIdentifier(self.view) == ended else { return }
            self.leftClaudeSession = true
        }
        view.onChildExit = { [weak self] in
            guard let self else { return }
            if ObjectIdentifier(self.view) == ended { self.lastExit = self.view.lastExit }
            self.processEnded(ofView: ended)
        }
        view.startWatchedProcess(executable: launch.executable, args: launch.arguments,
                                 environment: env.map { "\($0.key)=\($0.value)" },
                                 execName: nil, currentDirectory: launch.directory,
                                 watchesClaudeAttach: launch.watchesClaudeAttach || watchesAnyClaudePane(launch))
    }

    /// Whether the terminal watches this launch's process tree for a `claude attach`: any pane of a Claude row that is not
    /// the app's own ssh to another Mac, whether a wrapper or the app's own line started it. Another Mac's sessions screen is
    /// that Mac's process, not one here.
    private func watchesAnyClaudePane(_ launch: TerminalLaunch) -> Bool {
        guard SessionIdentity.agentName(of: backend) == "claude" else { return false }
        if case .ssh = launch.route { return false }
        return true
    }

    /// What tells the lane wrappers which host to run a lane on: nothing
    /// when ``AgentLane/host`` is nil, so they keep their own default.
    nonisolated static func hostEnvironment(for lane: AgentLane) -> [String: String] {
        guard let host = lane.host, !host.isEmpty else { return [:] }
        return ["CLAUDE_REMOTE_HOST": host, "CODEX_REMOTE_HOST": host]
    }

    /// An app started from inside another terminal or agent inherits its
    /// identity; a lane must not believe it is that pane. That includes the
    /// lane wrappers' own switches: an app opened by a script that runs the
    /// wrappers detached (`CLAUDE_BG_LANE_MODE=detached`) would otherwise
    /// make every lane print its id and exit instead of attaching. What a
    /// lane needs is set again after this, from the lane and the app.
    nonisolated static func scrubbed(_ environment: [String: String]) -> [String: String] {
        var env = environment
        for key in env.keys where key.hasPrefix("CMUX_") || key.hasPrefix("CLAUDE_CODE_")
            || key.hasPrefix("CLAUDE_BG_LANE_") || key.hasPrefix("AGENTSMATE_LANE")
            || ["TMUX", "TMUX_PANE", "CLAUDECODE", "TERM_SESSION_ID", "ITERM_SESSION_ID", "CODEX_LANE_KEY",
                "CLAUDE_JOB_DIR"].contains(key) {
            env.removeValue(forKey: key)
        }
        return env
    }

    static func fileName(_ id: String) -> String {
        String(id.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" }.prefix(100))
    }

    private func readMetadata() {
        guard let url = metadataURL,
              let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
              modified != metadataModified else { return }
        metadataModified = modified
        let read = LaneSessionMetadata.read(url)
        if read != metadata { metadata = read }
        if let section = read?.section { onSectionFromAgent?(section) }
    }

    private func followDirectory() {
        guard isAttached, let pid = view.process?.shellPid, pid > 0,
              let cwd = Self.workingDirectory(of: pid), cwd != currentDirectory else { return }
        currentDirectory = cwd
    }

    /// A process's current directory, from the kernel.
    static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    /// End the local terminal. A backend that keeps running carries on, and
    /// opening the row attaches it again.
    func detach() {
        poll?.invalidate()
        poll = nil
        view.cancelPaste()
        view.shutDown()
        view.removeInputHandling()
        if isStarted { hasExited = true }
        showsCodexLock = false
    }

    /// Make the row one that was never attached here, with a terminal nothing has run in.
    func putBack() {
        detach()
        view = AgentTerminalView(frame: view.frame)
        isStarted = false
        hasExited = false
        generation += 1
    }

    // MARK: AgentProcessTerminalViewDelegate

    public nonisolated func sizeChanged(source: AgentProcessTerminalView, newCols: Int, newRows: Int) {}

    public nonisolated func setTerminalTitle(source: AgentProcessTerminalView, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        Task { @MainActor in self.programTitle = trimmed }
    }

    public nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let directory, let url = URL(string: directory), url.isFileURL else { return }
        let path = url.path
        Task { @MainActor in
            self.currentDirectory = path
            if !self.directoryFromShell {
                self.directoryFromShell = true
                self.updatePoll()
            }
        }
    }

    public nonisolated func processTerminated(source: TerminalView, exitCode: Int32?) {
        let ended = ObjectIdentifier(source)
        Task { @MainActor in
            // SwiftTerm reaped it first: its code is all there is. Nil there means it did not exit normally.
            if ended == ObjectIdentifier(self.view), !self.hasExited, self.view.lastExit == .unknown {
                self.lastExit = exitCode.map { .exited($0) } ?? .signaled
            }
            self.processEnded(ofView: ended)
        }
    }

    func processEnded(ofView ended: ObjectIdentifier) {
        // A late notice from a view already replaced is not this one's.
        guard ended == ObjectIdentifier(view) else { return }
        // A terminal the app ended itself (a detach, a close, a stop) was marked exited first: only one that ended on its own is news.
        let endedByItself = !hasExited
        hasExited = true
        showsCodexLock = false
        poll?.invalidate()
        poll = nil
        if endedByItself { onTerminalEnded?(self) }
    }
}
