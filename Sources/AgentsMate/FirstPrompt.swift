import Foundation

/// Why a new lane did not take its first prompt. Nothing is ever put on the clipboard instead.
public enum FirstPromptError: LocalizedError, Equatable {
    /// The prompt has no text. Nothing was started.
    case emptyPrompt
    /// The backend runs no agent that takes a prompt, such as a plain shell. Nothing was started.
    case takesNoPrompt(backend: String)
    /// No session of its own could be started in the folder. For the person's own action the store has already
    /// said why in an alert.
    case notStarted
    /// The lane's terminal ended, or the lane was closed, before its agent took the prompt.
    case ended(lane: AgentLane.ID)
    /// The agent's empty prompt was not seen in time: it may be asking something first, such as whether to trust the
    /// folder. Nothing was typed.
    case notReady(lane: AgentLane.ID)
    /// The prompt was typed, and the agent was not seen to take it. It may still be in the input box.
    case notSubmitted(lane: AgentLane.ID)

    /// The new lane, when one was made: it stays open for the person to look at.
    public var lane: AgentLane.ID? {
        switch self {
        case .emptyPrompt, .takesNoPrompt, .notStarted: nil
        case .ended(let lane), .notReady(let lane), .notSubmitted(let lane): lane
        }
    }

    public var errorDescription: String? {
        switch self {
        case .emptyPrompt: "There is no prompt to start with, so nothing was started."
        case .takesNoPrompt(let backend): "\(backend) can't be started with a prompt, so nothing was started."
        case .notStarted: "The session could not be started."
        case .ended: "The session ended before it took the prompt."
        case .notReady: "The session is open, but it was not ready for the prompt in time. Nothing was typed. It may be asking something first."
        case .notSubmitted: "The prompt was typed, but the session was not seen to start on it. Look at it before sending again."
        }
    }
}

/// Types one prompt into an agent that has just started, and sees that it was taken.
///
/// It types only at an input line that reads as empty, so never into a question the agent asks as it starts, and
/// presses Return only while the prompt itself is seen at the cursor, so never at a question that came up meanwhile.
@MainActor
struct FirstPromptTyping {
    enum Outcome: Equatable { case sent, ended, notReady, notSubmitted }

    /// The agent's input line now; nil when nothing in the terminal takes a paste.
    var input: () -> AgentPromptLine.Reading?
    /// Whether the prompt is what stands typed in the input line now.
    var holdsPrompt: () -> Bool
    var isOpen: () -> Bool
    var paste: () -> Void
    var pressReturn: () -> Void
    var step: Duration = .milliseconds(100)
    /// How long the empty prompt has to stand before anything is typed, as an agent redraws while it starts.
    var settle: Duration = .milliseconds(600)
    /// How long the typed text and the emptied line each have to show.
    var react: Duration = .seconds(10)

    func run(timeout: Duration) async -> Outcome {
        switch await wait(timeout, standing: settle, { $0 == .empty }) {
        case .ended: return .ended
        case .timedOut: return .notReady
        case .seen: break
        }
        paste()
        switch await wait(react, standing: step * 2, { _ in holdsPrompt() }) {
        case .ended: return .ended
        case .timedOut: return .notSubmitted
        case .seen: break
        }
        pressReturn()
        switch await wait(react, standing: .zero, { $0 == .empty }) {
        case .ended: return .ended
        case .timedOut: return .notSubmitted
        case .seen: return .sent
        }
    }

    private enum Waited { case seen, timedOut, ended }

    private func wait(_ limit: Duration, standing: Duration, _ holds: (AgentPromptLine.Reading?) -> Bool) async -> Waited {
        let clock = ContinuousClock(), deadline = clock.now + limit
        var since: ContinuousClock.Instant?
        while clock.now < deadline {
            guard isOpen(), !Task.isCancelled else { return .ended }
            if holds(input()) {
                let start = since ?? clock.now
                since = start
                if clock.now - start >= standing { return .seen }
            } else {
                since = nil
            }
            try? await Task.sleep(for: step)
        }
        return .timedOut
    }
}

extension AgentLaneStore {
    /// How long a new session has to start and show its prompt.
    public nonisolated static let firstPromptTimeout: Duration = .seconds(60)

    /// Open a new lane in `directory` with a session of its own and start its agent on `firstPrompt`, sent as if the
    /// person typed it and pressed Return. Returns the lane once the agent has taken it.
    ///
    /// The prompt belongs to this one call: it is stored nowhere, so attaching the lane again, a restore after a
    /// restart, Resume and the lane's other Macs never send it, and a lane that already existed never gets it. It
    /// works the same for an agent run directly and through a wrapper, on this Mac or another.
    ///
    /// Call it only from the person's own action. Which agent runs is chosen as in
    /// ``openNewLane(in:backendID:focus:open:section:followsAgentChoice:separate:origin:intent:)``.
    @discardableResult
    public func openNewLane(in directory: URL, firstPrompt: String, backendID: String? = nil, focus: Bool = true,
                            section: String? = nil, followsAgentChoice: Bool = true,
                            timeout: Duration = AgentLaneStore.firstPromptTimeout) async throws(FirstPromptError) -> AgentLaneSession {
        let prompt = firstPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { throw .emptyPrompt }
        let folder = Self.canonicalFolder(directory)
        let id = followsAgentChoice ? newSessionPlan(preferring: backendID, in: folder).backendID
            : backendID ?? configuredNewLaneBackendID
        guard let backend = backend(id: id) else { throw .notStarted }
        guard let agent = SessionIdentity.agentName(of: backend), ["claude", "codex"].contains(agent) else {
            throw .takesNoPrompt(backend: backend.displayName)
        }
        var lane = AgentLane(id: UUID().uuidString, title: "\(backend.displayName) · \(folder.lastPathComponent)",
                             directory: folder, backendID: id, isClosable: true, section: section)
        let separate = makeSeparateSession(&lane, host: .unset)
        guard separate == .separate else {
            reportStartFailure(separate, folder: lane.path, origin: .person)
            throw .notStarted
        }
        if lane.variant != nil, isClientOfHub { lane.variant = Self.firstPromptVariant(at: Date()) }
        guard let session = add(lane, focus: focus, open: true, after: nil, keepingVariant: true, origin: .person,
                                intent: .resume) else { throw .notStarted }
        claimOwnership(of: session, created: true)
        let outcome = await FirstPromptTyping(
            input: { session.view.acceptsBracketedPaste ? session.readInputLine(requiringAgent: true) : nil },
            holdsPrompt: {
                session.record?.state != .permissionRequested
                    && AgentPromptLine.holds(prompt, in: session.view.getTerminal())
            },
            isOpen: { [weak self] in self?.sessions[lane.id] === session && !session.hasExited },
            paste: { session.view.pasteText(prompt) },
            pressReturn: { session.view.send(txt: "\r") }
        ).run(timeout: timeout)
        switch outcome {
        case .sent: return session
        case .ended: throw .ended(lane: lane.id)
        case .notReady: throw .notReady(lane: lane.id)
        case .notSubmitted: throw .notSubmitted(lane: lane.id)
        }
    }

    /// The variant of a wrapper lane whose session starts on another Mac, where this Mac cannot see which numbers are
    /// taken and a taken one would attach the session there: the time, which no earlier session has.
    nonisolated static func firstPromptVariant(at date: Date, in zone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let now = calendar.dateComponents([.month, .day, .hour, .minute, .second], from: date)
        return String(format: "%02d%02d-%02d%02d%02d", now.month!, now.day!, now.hour!, now.minute!, now.second!)
    }
}
