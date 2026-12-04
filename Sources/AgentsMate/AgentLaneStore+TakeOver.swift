import Foundation
import AgentsMateStatus

extension AgentLaneStore {
    /// Whether Take Over Here is offered: a Codex lane whose terminal shows the lock screen, as for
    /// Bring Session Here. It always takes a click.
    func canTakeOver(_ id: AgentLane.ID) -> Bool { canBringSession(id) }

    private var takeOverIsWorking: Bool {
        if case .working(_)? = bringSession.takeOver?.phase { return true }
        return false
    }

    private func takeOverStopped(_ id: AgentLane.ID, _ text: String) {
        bringSession.takeOver = .init(laneID: id, phase: .stopped(text))
    }

    /// The click. Looks at this Mac once, works out which conversation the lane's own Codex wants and who has
    /// it open, and does the one thing ``CodexTakeOver/plan(thread:snapshot:ownSession:reportedBusy:)``
    /// allows, or says why it did nothing. There is no dialog: the click is the confirmation.
    func takeOverHere(_ id: AgentLane.ID) {
        guard canTakeOver(id), let session = sessions[id], !takeOverIsWorking else { return }
        let flow = bringSession
        guard let binding = bindHost(for: session) else {
            takeOverStopped(id, "Which Mac this lane runs on is not certain, so nothing was checked or changed.")
            return
        }
        guard binding.host == nil else {
            takeOverStopped(id, "This lane runs on another Mac. Take Over Here works on this Mac only. Nothing was changed.")
            return
        }
        flow.takeOver = .init(laneID: id, phase: .working(CodexTakeOver.workingText))
        Task { await runTakeOver(id, binding: binding) }
    }

    /// The pids of this lane's own Codex: the pane of its own tmux session, and its terminal's shell.
    private func ownRoots(of session: AgentLaneSession, in snapshot: CodexHostSnapshot) -> (roots: [Int32], name: String?) {
        let name = session.backend.sessionName(for: session.lane)
        var roots: [Int32] = []
        if let name {
            let panes = snapshot.panes.filter { $0.session == name }
            roots += Set(panes.map(\.pid)).sorted()
        }
        if let shell = session.shellPID { roots.append(shell) }
        return (roots, name)
    }

    private func decide(for session: AgentLaneSession, snapshot: CodexHostSnapshot)
        -> (thread: String, plan: CodexTakeOver.Plan)? {
        let (roots, name) = ownRoots(of: session, in: snapshot)
        let records = codexRecords(host: nil)
        let reported = records.first { $0.lane == name && name != nil }?.sessionID.flatMap(CodexThreadID.normalized)
        switch CodexTakeOver.ownThread(roots: roots, snapshot: snapshot, reported: reported) {
        case .unknown(let why):
            takeOverStopped(session.id, why + " Nothing was changed.")
            return nil
        case .thread(let thread):
            return (thread, CodexTakeOver.plan(thread: thread, snapshot: snapshot, ownSession: name,
                                               reportedBusy: CodexTakeOver.reportsBusy(records, thread: thread)))
        }
    }

    private func runTakeOver(_ id: AgentLane.ID, binding: BringHostBinding) async {
        guard let session = sessions[id] else { return }
        guard let snapshot = await snapshot(for: session, host: nil) else {
            takeOverStopped(id, "This Mac could not be read, so nothing was changed.")
            return
        }
        guard bindHost(for: session) == binding, canTakeOver(id), let (thread, plan) = decide(for: session, snapshot: snapshot) else {
            if bringSession.takeOver?.laneID == id, takeOverIsWorking { takeOverStopped(id, "Nothing was changed.") }
            return
        }
        switch plan {
        case .message(let text):
            takeOverStopped(id, text)
        case .resumeHere:
            continueHere(thread, in: id)
        case .attach(let name, let detach):
            await attachTakingOver(id, session: name, detachOthers: detach, snapshot: snapshot)
        case .end(let identity):
            await endAndContinue(identity, thread: thread, in: id)
        }
    }

    private func continueHere(_ thread: String, in id: AgentLane.ID) {
        guard let launch = resumeLaunch(thread: thread, in: id, host: nil) else {
            takeOverStopped(id, "No launch that resumes it here could be built. Nothing was changed.")
            return
        }
        bringSession.takeOver = nil
        resumeThread(launch, in: id)
    }

    /// Detach the clients of the session that has the conversation, then show that session in this row. The
    /// session and its Codex are never ended. A detach that fails is said, and the row still attaches.
    private func attachTakingOver(_ id: AgentLane.ID, session name: String, detachOthers: Bool,
                                  snapshot: CodexHostSnapshot) async {
        guard let session = sessions[id] else { return }
        guard AgentSessionStop.isValidTmuxName(name) else {
            takeOverStopped(id, "The session name cannot be passed on safely. Nothing was changed.")
            return
        }
        var detached: Bool?
        if detachOthers, let command = CodexTakeOver.detachCommand(tmux: tmuxBinary(for: session, host: nil), session: name) {
            bringSession.takeOver = .init(laneID: id, phase: .working("Detaching the other terminals from “\(name)”…"))
            detached = await Task.detached(priority: .userInitiated) {
                CodexHolders.runLight(command, timeout: 10)?.status == 0
            }.value
        }
        guard sessions[id] === session, let undo = attachRow(id, toTmuxSession: name, host: nil) else {
            takeOverStopped(id, "Could not show “\(name)” here. Nothing more was changed.")
            return
        }
        bringSession.undo = undo
        bringSession.notice = "\(sessionLabel(for: id)) now shows “\(name)”."
            + (detached == false ? " Its other terminals could not be detached." : "")
        bringSession.takeOver = nil
    }

    /// Ask the one idle Codex that has only this conversation open to exit, and continue the conversation
    /// here once its lock is released. The process is looked at again first, and signalled only while it is
    /// still the same process and the same plan.
    private func endAndContinue(_ identity: CodexProcessIdentity, thread: String, in id: AgentLane.ID) async {
        guard let session = sessions[id], let launch = resumeLaunch(thread: thread, in: id, host: nil) else {
            takeOverStopped(id, "It could not be continued here afterwards, so nothing was ended.")
            return
        }
        bringSession.takeOver = .init(laneID: id, phase: .working("Asking process \(identity.pid) to exit…"))
        guard let fresh = await snapshot(for: session, host: nil), let (again, plan) = decide(for: session, snapshot: fresh),
              again == thread, plan == .end(identity) else {
            if takeOverIsWorking { takeOverStopped(id, "It changed while it was being checked. Nothing was ended.") }
            return
        }
        let status = await Self.run(AgentSessionStop.command(script: CodexHolders.terminateScript(identity), host: nil))
        guard status == 0 else {
            takeOverStopped(id, status == 3 ? "That process is no longer the one that was checked. Nothing was ended."
                                : "The process could not be asked to exit. Nothing was changed.")
            return
        }
        bringSession.takeOver = .init(laneID: id, phase: .working("Waiting for it to let go of the conversation…"))
        for _ in 0..<15 {
            try? await Task.sleep(for: .seconds(1))
            guard sessions[id] === session else { return }
            guard let next = await snapshot(for: session, host: nil) else { continue }
            if let holder = CodexHolders.holder(of: thread, in: next) {
                if holder.pids != [identity.pid] {
                    takeOverStopped(id, "Another process has the conversation now. Nothing more was ended.")
                    return
                }
            } else {
                bringSession.takeOver = nil
                resumeThread(launch, in: id)
                return
            }
        }
        takeOverStopped(id, "Process \(identity.pid) was asked to exit and has not let go of the conversation. Nothing stronger was tried.")
    }
}
