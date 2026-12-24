import SwiftUI
import AgentsMateStatus

/// The pane of a row that is not attached: its last conversation, read only, what is known about its session, and one button
/// that continues it. Showing it starts nothing; only the button does.
struct LaneStoppedPane: View {
    @ObservedObject var session: AgentLaneSession
    @ObservedObject var store: AgentLaneStore
    /// What was read of the conversation; nil until the read is done.
    @State private var conversation: StoppedConversation?
    /// Nothing has said for a while whether the session runs, so the pane stops saying it is checking.
    @State private var gaveUpChecking = false
    @FocusState private var hasFocus: Bool

    /// How long the pane says it is checking.
    static let checkingLimit: Duration = .seconds(10)

    init(session: AgentLaneSession, store: AgentLaneStore, conversation: StoppedConversation? = nil) {
        self.session = session
        self.store = store
        _conversation = State(initialValue: conversation)
    }

    private var entries: [StoppedConversation.Line] { conversation?.lines ?? [] }
    private var lastActive: Date? { session.lastActivity ?? conversation?.modified }
    private var phase: Phase {
        Phase(state: session.runState, attaching: store.launchAttachPending == session.id, gaveUp: gaveUpChecking,
              hadSession: store.hasHadSession(session) || !entries.isEmpty)
    }

    /// What the pane says.
    enum Phase: Equatable {
        case checking, notKnown, running, stopped, neverStarted

        init(state: LaneRunState?, attaching: Bool, gaveUp: Bool, hadSession: Bool) {
            switch state {
            case .running: self = .running
            case .stopped: self = hadSession ? .stopped : .neverStarted
            case .unknown, nil: self = gaveUp && !attaching ? .notKnown : .checking
            }
        }

        var buttonTitle: String { self == .neverStarted ? "Start Session" : "Resume" }

        func text(lastActive: Date?, now: Date = Date()) -> String {
            switch self {
            case .checking: return "Checking whether this session is running…"
            case .notKnown: return "Whether this session is running could not be checked."
            case .running: return "Running, and not attached here."
            case .neverStarted: return "No session has been started here yet."
            case .stopped:
                guard let lastActive else { return "This session is stopped." }
                let when = RelativeDateTimeFormatter()
                when.unitsStyle = .full
                return "This session is stopped. Last active \(when.localizedString(for: min(lastActive, now), relativeTo: now))."
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if entries.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "terminal")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(session.title).font(.title3).multilineTextAlignment(.center)
                    // A row whose terminal ended says the rest, and reattaches, in its own bar below.
                    if session.endedSession == nil {
                        statusLine.multilineTextAlignment(.center)
                        buttons.controlSize(.large)
                    } else {
                        Text("Not attached").foregroundStyle(.secondary)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                transcript
                if session.endedSession == nil {
                    Divider()
                    HStack(spacing: 10) {
                        Image(systemName: "pause.circle").foregroundStyle(.secondary).accessibilityHidden(true)
                        statusLine
                        Spacer()
                        buttons
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.bar)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .focusable()
        .focusEffectDisabled()
        .focused($hasFocus)
        .onChange(of: session.wantsFocus, initial: true) { _, wants in
            // A click hands the keyboard to the pane, as it does to a terminal; the arrow keys leave it in the list.
            guard wants else { return }
            session.wantsFocus = false
            hasFocus = true
        }
        .task(id: session.id) {
            if session.runState == nil { store.noteRunState(of: session) }
            store.refreshAgentAvailability()
        }
        .task(id: store.conversationSource(for: session)) { await read() }
        .task(id: session.runState) {
            gaveUpChecking = false
            guard session.runState != .running, session.runState != .stopped else { return }
            try? await Task.sleep(for: Self.checkingLimit)
            if !Task.isCancelled { gaveUpChecking = true }
        }
    }

    private var statusLine: some View {
        HStack(spacing: 6) {
            if phase == .checking { ProgressView().controlSize(.small) }
            Text(phase.text(lastActive: lastActive)).font(.callout).foregroundStyle(.secondary)
        }
    }

    /// The one-click default, and beside it the pull-down that picks the agent and the Mac.
    private var buttons: some View {
        HStack(spacing: 8) {
            resumeButton
            startWithMenu
        }
        .fixedSize()
    }

    /// Start With: each agent on each Mac. Resume above keeps the row's own agent; a different one is a new session in
    /// the same folder.
    private var startWithMenu: some View {
        Menu {
            LaneStartWithItems(store: store, id: session.id)
        } label: {
            Text(phase == .neverStarted ? "Start With" : "New Session")
        }
        .menuStyle(.button)
        .menuIndicator(.visible)
        .fixedSize()
        .help(phase == .neverStarted ? "Choose the agent and the Mac this row starts with"
              : "Start a new session in this folder with another agent or on another Mac")
        .accessibilityLabel(phase == .neverStarted ? "Start With" : "New Session")
    }

    private var resumeButton: some View {
        Button(phase.buttonTitle) { store.openAction(session.id) }
            .buttonStyle(.borderedProminent)
            // Return runs it only while the pane has the keyboard, never from the list or another column.
            .keyboardShortcut(hasFocus ? .defaultAction : nil)
            .help(phase == .neverStarted ? "Start a session for this row" : "Continue this session, or attach it if it is running")
    }

    private var transcript: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(entries) { line in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(line.speaker == .person ? "You" : agentName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(line.text)
                            .textSelection(.enabled)
                            .help(StoppedConversation.destinations(in: line.text))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding(16)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.bottom)
        .environment(\.openURL, OpenURLAction { url in
            StoppedConversation.openLink(url)
            return .handled
        })
        .accessibilityLabel("Last conversation")
    }

    private var agentName: String {
        switch SessionIdentity.agentName(of: session.backend) {
        case "claude": "Claude"
        case "codex": "Codex"
        default: "Agent"
        }
    }

    private func read() async {
        guard let source = store.conversationSource(for: session) else { return }
        let found = await StoppedConversation.read(source)
        if !Task.isCancelled { conversation = found }
    }
}

/// The end of a conversation, ready to draw.
struct StoppedConversation: Equatable, Sendable {
    struct Line: Identifiable, Equatable, Sendable {
        var id: Int
        var speaker: LaneTranscript.Entry.Speaker
        var text: AttributedString
    }

    /// Where to read it, for the row as it is now.
    struct Source: Hashable, Sendable {
        var transcript: LaneTranscriptCache.Source?
        /// A Claude row's short id, for the conversation its job record names when nothing else does.
        var shortID: String?
        var lane: AgentLane
        var backend: ClaudeBackgroundLaneBackend?
        var environment: [String: String]

        static func == (a: Source, b: Source) -> Bool {
            a.transcript == b.transcript && a.shortID == b.shortID && a.lane.id == b.lane.id
        }
        func hash(into hasher: inout Hasher) {
            hasher.combine(transcript)
            hasher.combine(shortID)
            hasher.combine(lane.id)
        }
    }

    /// The most read from the end of the file.
    static let window: UInt64 = 512 * 1024

    var lines: [Line] = []
    var modified: Date?

    /// Read the end of the conversation, off the main thread.
    static func read(_ source: Source) async -> StoppedConversation {
        await Task.detached(priority: .userInitiated) {
            guard let path = path(of: source),
                  let tail = LaneTranscript.tail(path: path, bytes: window, keepsConversation: true) else { return StoppedConversation() }
            let lines = tail.conversation.enumerated().map { index, entry in
                Line(id: index, speaker: entry.speaker,
                     text: entry.speaker == .agent ? formatted(entry.text) : AttributedString(entry.text))
            }
            let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
            return StoppedConversation(lines: lines, modified: modified)
        }.value
    }

    /// An agent's Markdown as text to draw. What a conversation holds is not trusted: only emphasis and code survive, and a
    /// link only when ``TerminalLinks/opensInSystem(_:)`` lets the terminal open it too. An image keeps its words alone.
    static func formatted(_ markdown: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard let parsed = try? AttributedString(markdown: markdown, options: options) else { return AttributedString(markdown) }
        var text = AttributedString()
        for run in parsed.runs {
            var kept = AttributeContainer()
            kept.inlinePresentationIntent = run.inlinePresentationIntent
            if let link = run.link, TerminalLinks.opensInSystem(link) { kept.link = link }
            text += AttributedString(String(parsed[run.range].characters), attributes: kept)
        }
        return text
    }

    /// Where the links whose words are not their address go, one per line; empty when there are none.
    static func destinations(in text: AttributedString) -> String {
        text.runs[\.link].compactMap { link, range in
            guard let link else { return nil }
            let label = String(text[range].characters)
            return label == link.absoluteString ? nil : "\(label): \(link.absoluteString)"
        }.joined(separator: "\n")
    }

    /// Open a link of a conversation as the terminal opens one, or nothing when it may not be opened.
    @MainActor
    static func openLink(_ url: URL, open: (URL) -> Void = { AgentsMateRouting.open($0) }) {
        guard TerminalLinks.opensInSystem(url) else { return }
        open(url)
    }

    private static func path(of source: Source) -> String? {
        func file(_ source: LaneTranscriptCache.Source, _ environment: [String: String]) -> String? {
            switch source {
            case .path(let path): path
            case .codexThread(let thread): LaneTranscript.codexSessionFile(threadID: thread, environment: environment)?.path
            case .claudeSession(let id, let directory):
                LaneTranscriptCache.claudeSessionFile(id: id, directory: directory, environment: environment)
            }
        }
        if let transcript = source.transcript { return file(transcript, source.environment) }
        guard let short = source.shortID, let id = source.backend?.conversationID(for: source.lane, shortID: short) else { return nil }
        return file(.claudeSession(id: id, directory: source.lane.directory?.path), source.environment)
    }
}

extension AgentLaneStore {
    /// Whether a row has had a session, as far as what it carries shows.
    func hasHadSession(_ session: AgentLaneSession) -> Bool {
        session.lastActivity != nil || rowHasHadSession(session, lane: session.lane) || claudeRowID(session) != nil
    }

    /// Where a row's conversation is on this Mac. Nil for a session on another Mac: a file of the same path here could be an
    /// old copy.
    func conversationSource(for session: AgentLaneSession) -> StoppedConversation.Source? {
        guard session.remoteStatus == nil, !hubFoundRowIDs.contains(session.id) else { return nil }
        if let host = sessionHost(for: session.lane), !isThisMac(host) { return nil }
        let claude = SessionIdentity.agentName(of: session.backend) == "claude"
        var transcript = LaneTranscriptCache.Source(session.record)
        if transcript == nil, claude, let id = session.lane.agentConversationID, LaneTranscriptCache.isSessionID(id) {
            transcript = .claudeSession(id: id, directory: session.lane.directory?.path)
        }
        let short = claude ? claudeRowID(session) : nil
        guard transcript != nil || short != nil else { return nil }
        return .init(transcript: transcript, shortID: short, lane: session.lane, backend: claude ? claudeBackend(for: session) : nil,
                     environment: transcripts.environment)
    }
}
