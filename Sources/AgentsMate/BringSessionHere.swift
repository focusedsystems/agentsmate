import SwiftUI
import AppKit
import AgentsMateStatus

/// What Undo needs to put the rows back as they were before a lane was
/// pointed at another tmux session.
struct BringUndo: Equatable {
    struct Folded: Equatable {
        var lane: AgentLane
        var section: String?
        /// The row that was above it, so it comes back in the same place.
        var after: AgentLane.ID?
        var name: String?
        var pinned: Bool
        /// A session found running with no row of the person's own, which
        /// closing hides rather than removes.
        var wasDetached = false
    }
    var rowID: AgentLane.ID
    var previousLane: AgentLane
    var previousName: String?
    var folded: [Folded]
    var sessionName: String
    /// The row's rename state as it was before the move, and what it was
    /// right after, so Undo can tell whether anything changed since.
    var renameState: LaneTitleSync?
    var bindingAfter = 0
    var nameAfter: String?
    /// The session object the row had, so closing and reopening the same row id
    /// cannot make an old Undo apply to the new one.
    var rowKey: UUID?
}

/// The Mac a Bring Session Here runs on: nil is this Mac, else an ssh host
/// that passed validation.
struct BringHostBinding: Equatable, Sendable {
    var host: String?
}

/// The state of Bring Session Here: which lane asked, where the question has
/// got to, and the Undo it leaves behind.
@MainActor
final class BringSessionFlow: ObservableObject {
    struct EndConfirmation: Equatable {
        var threadID: String
        var title: String
        var identity: CodexProcessIdentity
        var tty: String
        var machine: String
    }

    struct Message: Equatable {
        var title: String
        var text: String
        /// A thread to check again, so the sheet can offer Retry.
        var retryThread: String?
        /// Open the conversation in the app that has it.
        var openThere: URL?
    }

    /// Where a Take Over Here click on a lane has got to.
    struct TakeOverState: Equatable {
        enum Phase: Equatable {
            case working(String)
            /// Nothing was changed, or only what the text says.
            case stopped(String)
        }
        var laneID: AgentLane.ID
        var phase: Phase
    }

    enum Phase: Equatable {
        case scanning
        case choosing([CodexHolders.Candidate], machine: String)
        case confirming(EndConfirmation)
        case working(String)
        case message(Message)
    }

    /// The lane the sheet is for; the sheet is open while this is set.
    @Published var laneID: AgentLane.ID?
    @Published var phase: Phase = .scanning
    @Published var undo: BringUndo?
    /// Said after a row was pointed at another session, beside Undo.
    @Published var notice: String?
    /// Take Over Here, while it works or after it stopped with a reason. Nil otherwise.
    @Published var takeOver: TakeOverState?
    /// The Mac the open sheet asked, to name in messages.
    var machine = "this Mac"
    /// The one Mac this operation runs on, fixed when the sheet opens. Every
    /// look, signal, lock check, attach and resume uses it; it is never worked
    /// out again from the lane partway through.
    var bound: BringHostBinding?
    /// Tests turn this off so a row is pointed at a session without a terminal starting.
    var startsTerminals = true
}

extension CommandLaneBackend {
    /// The launch that continues Codex thread `id` through this backend's own
    /// command, so the launcher's flags (hook trust included) apply as they do
    /// to any lane. It runs on `host` (nil for this Mac): over ssh with the
    /// package's quoting for another Mac. Nil for an id that is not a UUID, a
    /// backend with no command, a host that cannot be passed to ssh, or a
    /// backend that belongs to a different Mac than `host`; it never falls
    /// back to running on this Mac.
    func threadResumeLaunch(threadID id: String, lane: AgentLane, shell: String, host: String? = nil,
                            config: HostSessionsConfiguration = HostSessionsConfiguration()) -> TerminalLaunch? {
        guard let thread = CodexThreadID.normalized(id) else { return nil }
        let trimmed = command.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if let own = tmuxSessions?.host?.trimmingCharacters(in: .whitespaces), !own.isEmpty {
            guard let host, let valid = tmuxSessions?.validHost, LaneRunsOn.bare(valid) == LaneRunsOn.bare(host) else { return nil }
        }
        var copy = self
        copy.passesDirectory = false
        copy.tmuxSessions = nil
        copy.variantFlag = nil
        copy.command = trimmed + " resume " + ShellQuote.quote(thread)
        let local = copy.launch(for: lane, shell: shell)
        guard let host else { return local }
        guard AgentHosts.isValidName(host), local.arguments.count == 4, local.arguments[0] == "-l",
              local.arguments[1] == "-i", local.arguments[2] == "-c" else { return nil }
        let remote = ShellQuote.quote(config.shell) + " -lc " + ShellQuote.quote(local.arguments[3])
        let line = "exec " + ShellQuote.quote(config.ssh) + " -t -o " + ShellQuote.quote("ConnectTimeout=\(config.connectTimeout)")
            + " -- " + ShellQuote.quote(host) + " " + ShellQuote.quote(remote)
        return TerminalLaunch(executable: shell, arguments: ["-l", "-i", "-c", line],
                              directory: FileManager.default.homeDirectoryForCurrentUser.path)
    }
}

extension AgentLaneStore {
    // MARK: Whether it is offered

    func isCodexLane(_ id: AgentLane.ID) -> Bool {
        agentKind(ofBackend: lanes.first { $0.id == id }?.backendID ?? "")?.agent == "codex"
    }

    /// Whether Bring Session Here is offered: a Codex lane whose terminal is
    /// on the lock screen. Never started by itself; it always takes a click.
    func canBringSession(_ id: AgentLane.ID) -> Bool {
        guard let session = sessions[id] else { return false }
        return session.showsCodexLock && isCodexLane(id)
    }

    func startBringSession(_ id: AgentLane.ID) {
        guard canBringSession(id) || (sessions[id] != nil && isCodexLane(id)) else { return }
        bringSession.laneID = id
        bringSession.phase = .scanning
        Task { await scanForLock(in: id) }
    }

    func cancelBringSession() {
        bringSession.laneID = nil
        bringSession.phase = .scanning
    }

    // MARK: Asking the Mac

    func tmuxBinary(for session: AgentLaneSession, host: String?) -> String {
        guard let tmux = (session.backend as? CommandLaneBackend)?.tmuxSessions else { return "tmux" }
        return host == nil ? tmux.tmux : tmux.remoteTmux
    }

    func machineName(_ host: String?) -> String {
        host.map(LaneRunsOn.bare) ?? liveSelfName ?? "this Mac"
    }

    /// The status records the agent wrote, from this Mac or the lane's host.
    func codexRecords(host: String?) -> [LaneStatus] {
        let records = host.flatMap { hostListings[$0]?.records } ?? statusFeed?.records ?? []
        return records.filter { $0.agent == "codex" }
    }

    /// The one Mac this lane's agent runs on, or nil when that cannot be told
    /// for certain: a host that is named but cannot be passed to ssh, or one
    /// the lane and its backend disagree about. Nothing is done then.
    func bindHost(for session: AgentLaneSession) -> BringHostBinding? {
        let lane = session.lane
        let resolved = remoteAgentHost(for: session)
        let named: String?
        if listingHosts != nil, let found = sessionHost(for: lane) {
            named = isThisMac(found) || found == listingHosts?.selfName ? nil : found
        } else {
            named = session.backend.remoteHost(for: lane)
        }
        if named != nil, resolved == nil { return nil }
        if let laneHost = lane.host, !laneHost.isEmpty {
            guard let resolved else { return isThisMac(laneHost) ? BringHostBinding(host: nil) : nil }
            guard LaneRunsOn.bare(laneHost) == LaneRunsOn.bare(resolved) else { return nil }
        }
        return BringHostBinding(host: resolved)
    }

    /// The launch that continues `thread` in this lane on `host`, built
    /// before anything is signalled so a failure leaves nothing closed.
    func resumeLaunch(thread: String, in id: AgentLane.ID, host: String?) -> TerminalLaunch? {
        guard let session = sessions[id], let backend = session.backend as? CommandLaneBackend else { return nil }
        return backend.threadResumeLaunch(threadID: thread, lane: session.lane, shell: AgentLaneSession.loginShell,
                                          host: host, config: configuration.hostSessions ?? HostSessionsConfiguration())
    }

    private func refuseUnknownHost(_ flow: BringSessionFlow, retry: String? = nil) {
        flow.phase = .message(.init(title: "Which Mac this lane runs on is not certain",
                                    text: "The lane's host changed or cannot be told for sure, so nothing was checked, ended or started.",
                                    retryThread: nil, openThere: nil))
    }

    func snapshot(for session: AgentLaneSession, host: String?) async -> CodexHostSnapshot? {
        await CodexHolders.fetch(host: host, tmux: tmuxBinary(for: session, host: host))
    }

    private func scanForLock(in id: AgentLane.ID) async {
        guard let session = sessions[id] else { return }
        let flow = bringSession
        guard let binding = bindHost(for: session) else {
            flow.bound = nil
            refuseUnknownHost(flow)
            return
        }
        flow.bound = binding
        let host = binding.host
        flow.machine = machineName(host)
        guard let snapshot = await snapshot(for: session, host: host) else {
            flow.phase = .message(.init(title: "\(flow.machine) did not answer",
                                        text: "Which conversation has it open could not be read, so nothing was changed.",
                                        retryThread: nil, openThere: nil))
            return
        }
        guard flow.laneID == id else { return }
        let own = session.backend.sessionName(for: session.lane)
        let reported = codexRecords(host: host).first { $0.lane == own && own != nil }?.sessionID.flatMap(CodexThreadID.normalized)
        let found = CodexHolders.candidates(inFolder: session.lane.path, snapshot: snapshot, ownSession: own, reported: reported)
        if found.isEmpty {
            flow.phase = .message(.init(title: "Nothing else has a conversation open",
                                        text: "No other Codex on \(flow.machine) holds a conversation, so the lock may have been released. Press R in the terminal to retry.",
                                        retryThread: nil, openThere: nil))
        } else {
            flow.phase = .choosing(found, machine: flow.machine)
        }
    }

    // MARK: Acting

    /// The person chose a thread. Looks again, decides, and either does what
    /// needs no confirmation, asks, or says why nothing was done.
    func bringThread(_ thread: String, to id: AgentLane.ID) {
        guard CodexThreadID.isValid(thread), let session = sessions[id] else { return }
        let flow = bringSession
        flow.phase = .working("Checking who has it open…")
        guard let binding = flow.bound, bindHost(for: session) == binding else {
            refuseUnknownHost(flow)
            return
        }
        let host = binding.host
        Task {
            guard let snapshot = await snapshot(for: session, host: host) else {
                flow.phase = .message(.init(title: "\(machineName(host)) did not answer",
                                            text: "Nothing was changed.", retryThread: thread, openThere: nil))
                return
            }
            let plan = CodexHolders.plan(thread: thread, snapshot: snapshot, locallyEndable: host == nil,
                                         idleEvidence: idleEvidence(for: thread, host: host))
            await carry(out: plan, thread: thread, laneID: id, host: host, snapshot: snapshot)
        }
    }

    private func idleEvidence(for thread: String, host: String?) -> Bool {
        codexRecords(host: host).contains { $0.sessionID.flatMap(CodexThreadID.normalized) == thread && $0.state == .done }
    }

    private func carry(out plan: CodexHolders.Plan, thread: String, laneID id: AgentLane.ID, host: String?,
                       snapshot: CodexHostSnapshot) async {
        let flow = bringSession
        let machine = machineName(host)
        let title = snapshot.threads[thread]?.title ?? "that conversation"
        switch plan {
        case .resumeHere:
            guard let launch = resumeLaunch(thread: thread, in: id, host: host) else {
                flow.phase = .message(.init(title: "Could not continue it here",
                                            text: "No launch that resumes it on \(machine) could be built. Nothing was changed. Press R in the terminal.",
                                            retryThread: nil, openThere: nil))
                return
            }
            resumeThread(launch, in: id)
        case .attach(let session):
            if let undo = attachRow(id, toTmuxSession: session, host: host) {
                flow.undo = undo
                flow.notice = "\(sessionLabel(for: id)) now shows “\(session)”."
                cancelBringSession()
            } else {
                flow.phase = .message(.init(title: "Could not attach “\(session)”",
                                            text: "The session name or host cannot be passed on safely. Nothing was changed.",
                                            retryThread: nil, openThere: nil))
            }
        case .closeApp(let name, let canOpen):
            let url = canOpen ? URL(string: "codex://threads/" + thread) : nil
            flow.phase = .message(.init(
                title: "\(name) has “\(title)” open",
                text: "It is open in \(name) on \(machine). Close that conversation there, then Retry. "
                    + "AgentsMate does not quit \(name) or fork the conversation for you.",
                retryThread: thread, openThere: url))
        case .endProcess(let identity, let tty):
            // Never offer to end what cannot then be continued here.
            guard host == nil, resumeLaunch(thread: thread, in: id, host: nil) != nil else {
                flow.phase = .message(.init(title: "“\(title)” was left alone",
                                            text: "It could not be continued here afterwards, so nothing was ended.",
                                            retryThread: thread, openThere: nil))
                return
            }
            flow.phase = .confirming(.init(threadID: thread, title: title, identity: identity, tty: tty, machine: machine))
        case .wait(let why):
            flow.phase = .message(.init(title: "“\(title)” is in use",
                                        text: why + " Wait for it to finish, or attach to it where it runs, then Retry. Nothing was changed.",
                                        retryThread: thread, openThere: nil))
        case .refuse(let why):
            flow.phase = .message(.init(title: "“\(title)” was left alone", text: why,
                                        retryThread: thread, openThere: nil))
        }
    }

    /// The person confirmed ending the named process. It is checked again
    /// first, signalled only if it is still the same process and still idle,
    /// and the conversation is resumed here only once its lock is released.
    func confirmEndProcess(_ confirmation: BringSessionFlow.EndConfirmation, in id: AgentLane.ID) {
        guard let session = sessions[id] else { return }
        let flow = bringSession
        flow.phase = .working("Asking process \(confirmation.identity.pid) to exit…")
        guard let binding = flow.bound, binding.host == nil, bindHost(for: session) == binding,
              let launch = resumeLaunch(thread: confirmation.threadID, in: id, host: nil) else {
            flow.phase = .message(.init(title: "Nothing was ended",
                                        text: "This lane's Mac changed or the conversation could not be continued here afterwards. Nothing was changed.",
                                        retryThread: confirmation.threadID, openThere: nil))
            return
        }
        Task {
            guard let fresh = await snapshot(for: session, host: nil) else {
                flow.phase = .message(.init(title: "Nothing was ended", text: "This Mac could not be read. Nothing was changed.",
                                            retryThread: confirmation.threadID, openThere: nil))
                return
            }
            let again = CodexHolders.plan(thread: confirmation.threadID, snapshot: fresh, locallyEndable: true,
                                          idleEvidence: idleEvidence(for: confirmation.threadID, host: nil))
            guard again == .endProcess(confirmation.identity, tty: confirmation.tty) else {
                // It changed since the person was asked: decide again from what is there now.
                await carry(out: again, thread: confirmation.threadID, laneID: id, host: nil, snapshot: fresh)
                return
            }
            let status = await Self.run(AgentSessionStop.command(script: CodexHolders.terminateScript(confirmation.identity), host: nil))
            guard status == 0 else {
                flow.phase = .message(.init(title: "Nothing was ended",
                                            text: status == 3 ? "That process is no longer the one that was checked."
                                                : "The process could not be signalled.",
                                            retryThread: confirmation.threadID, openThere: nil))
                return
            }
            flow.phase = .working("Waiting for it to let go of the conversation…")
            for _ in 0..<15 {
                try? await Task.sleep(for: .seconds(1))
                guard let next = await snapshot(for: session, host: nil) else { continue }
                if let holder = CodexHolders.holder(of: confirmation.threadID, in: next) {
                    // Held by something that is not the process asked to exit: stop here.
                    if holder.pids != [confirmation.identity.pid] {
                        flow.phase = .message(.init(title: "Something else has it now",
                                                    text: "Another process opened the conversation. Nothing more was ended.",
                                                    retryThread: confirmation.threadID, openThere: nil))
                        return
                    }
                } else {
                    resumeThread(launch, in: id)
                    return
                }
            }
            flow.phase = .message(.init(title: "It is still open",
                                        text: "Process \(confirmation.identity.pid) was asked to exit and has not let go of the conversation. "
                                            + "Nothing stronger was tried.",
                                        retryThread: confirmation.threadID, openThere: nil))
        }
    }

    nonisolated static func run(_ command: (executable: String, arguments: [String])?) async -> Int32 {
        guard let command else { return -1 }
        return await Task.detached(priority: .userInitiated) { () -> Int32 in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: command.executable)
            process.arguments = command.arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return -1 }
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) { if process.isRunning { process.terminate() } }
            process.waitUntilExit()
            return process.terminationStatus
        }.value
    }

    /// Continue the conversation in the lane's terminal with a launch built and
    /// checked earlier, for the Mac the whole operation is bound to.
    func resumeThread(_ launch: TerminalLaunch, in id: AgentLane.ID) {
        guard let session = sessions[id] else { return }
        session.attachOnlyLaunch = launch
        cancelBringSession()
        reattach(id, origin: .person)   // Bring Session Here is the person's command
    }

    private func sessionLabel(for id: AgentLane.ID) -> String { sessions[id]?.title ?? "This row" }

    // MARK: Attaching a row to a tmux session

    /// Rows other than `id` that attach the tmux session `name` on `host`.
    func rows(attaching name: String, host: String?, except id: AgentLane.ID) -> [AgentLane.ID] {
        lanes.compactMap { lane in
            guard lane.id != id, let session = sessions[lane.id],
                  session.backend.sessionName(for: lane) == name else { return nil }
            let laneHost = lane.host.flatMap { isThisMac($0) ? nil : LaneRunsOn.bare($0) }
            return laneHost == host.map(LaneRunsOn.bare) ? lane.id : nil
        }
    }

    /// Point row `id` at tmux session `name` on `host` (nil for this Mac),
    /// keeping its section and place, and fold the other rows that attach the
    /// same session into it so one row remains. Nothing is stopped: the
    /// session the row showed before keeps running, and a row that cannot be
    /// closed stays. Returns what Undo needs, or nil when nothing was done.
    @discardableResult
    func attachRow(_ id: AgentLane.ID, toTmuxSession name: String, host: String?) -> BringUndo? {
        guard AgentSessionStop.isValidTmuxName(name), host.map(AgentSessionStop.isValidHost) ?? true,
              let session = sessions[id], lanes.contains(where: { $0.id == id }) else { return nil }
        let previous = lanes.first { $0.id == id }!
        let previousName = layout.names[id]
        var folded: [BringUndo.Folded] = []
        let others = rows(attaching: name, host: host, except: id)
        let order = displayOrder.map(\.id)
        let renameBefore = session.titleSync
        // What each row folded in had queued for its session, which is the one
        // brought here.
        let queuedOn = Dictionary(uniqueKeysWithValues: others.compactMap { other in
            sessions[other]?.titleSync.pending.map { (other, $0) }
        })
        for other in others {
            guard let lane = lanes.first(where: { $0.id == other }), lane.isClosable || isDetached(other) else { continue }
            let at = order.firstIndex(of: other)
            folded.append(.init(lane: lane, section: layout.section(of: lane),
                                after: at.flatMap { $0 > 0 ? order[$0 - 1] : nil },
                                name: layout.names[other], pinned: layout.pinned.contains(other),
                                wasDetached: isDetached(other)))
        }
        if isDetached(id) { adopt(id, into: layout.section(of: previous), attach: false) }
        guard let index = lanes.firstIndex(where: { $0.id == id }) else { return nil }
        var lane = lanes[index]
        lane.sessionName = name
        lane.host = host
        lane.agentSessionID = nil
        if let first = folded.first, layout.names[id] == nil {
            if let given = first.name { setName(id, to: given) }
            lane.title = first.lane.title
        }
        lanes[index] = lane
        session.update(lane: lane)
        rowSessionChanged(id)
        // A rename queued on a row folded in is not carried to this one: that the same name
        // and tmux program are the same session cannot be proved (another socket directory,
        // another user, a restarted server), so it is said to be dropped, as it always was
        // silently when the row closed.
        if !queuedOn.isEmpty { session.showRenameNotice("A rename queued on a row that was folded in was not kept") }
        // Rows folded into the one brought here are not the person closing them.
        for entry in folded { close(entry.lane.id, origin: .system) }
        // The row is now on that session, so closing the other rows must not leave it hidden.
        unhide(lane)
        launch(id, attaching: name, host: host)
        return BringUndo(rowID: id, previousLane: previous, previousName: previousName, folded: folded, sessionName: name,
                         renameState: renameBefore, bindingAfter: session.renameBinding, nameAfter: layout.names[id],
                         rowKey: session.runKey)
    }

    private func launch(_ id: AgentLane.ID, attaching name: String, host: String?) {
        guard let session = sessions[id], bringSession.startsTerminals else { return }
        var config = configuration.hostSessions ?? HostSessionsConfiguration()
        if let tmux = (session.backend as? CommandLaneBackend)?.tmuxSessions {
            config.tmux = host == nil ? tmux.tmux : tmux.remoteTmux
        }
        session.attachOnlyLaunch = HostSessions.launch(.tmux(name: name, host: host), lane: session.lane,
                                                      shell: AgentLaneSession.loginShell, config: config)
        reattach(id, origin: .person)
    }

    /// Put the rows back: the row shows what it did, and each folded row
    /// returns to its place, section and name.
    func undoBringHere() {
        guard let undo = bringSession.undo, let index = lanes.firstIndex(where: { $0.id == undo.rowID }) else {
            bringSession.undo = nil
            bringSession.notice = nil
            return
        }
        lanes[index] = undo.previousLane
        let row = sessions[undo.rowID]
        row?.update(lane: undo.previousLane)
        // Back to that session: its name and rename state come back with it, unless the
        // row was renamed or pointed elsewhere since, or is not the same row object,
        // in which case nothing queued for it is typed.
        let nameNow = layout.names[undo.rowID]
        let unchanged = row.map { $0.renameBinding == undo.bindingAfter && $0.runKey == undo.rowKey } == true
            && nameNow == undo.nameAfter
        rowSessionChanged(undo.rowID, unchanged ? .sameConversation : .another)
        setName(undo.rowID, to: undo.previousName)
        if !unchanged, undo.previousName != nameNow {
            row?.showRenameNotice("Undo put the earlier name back; a rename made since was not sent to it")
        }
        for entry in undo.folded where entry.wasDetached {
            // A found row comes back from the next look for sessions, once it is no longer hidden.
            unhide(entry.lane)
        }
        for entry in undo.folded where !entry.wasDetached && !lanes.contains(where: { $0.id == entry.lane.id }) {
            add(entry.lane, focus: false, open: false, after: entry.after, origin: .system)
            // Not layout.move, which would also pin the section's place in the list.
            if layout.section(of: entry.lane) != entry.section { layout.assignments[entry.lane.id] = entry.section ?? "" }
            if let name = entry.name { setName(entry.lane.id, to: name) }
            if entry.pinned { setPinned(entry.lane.id, true) }
        }
        if undo.folded.contains(where: \.wasDetached) { sweepForDetachedSessions() }
        if let old = undo.previousLane.sessionName {
            launch(undo.rowID, attaching: old, host: undo.previousLane.host)
        } else if bringSession.startsTerminals {
            reattach(undo.rowID, origin: .person)   // Undo is the person's command
        }
        // The queued rename comes back only once nothing is attached to the session
        // brought here: the terminal was replaced, or there was none. A terminal
        // left on the brought session would take it.
        if unchanged, let state = undo.renameState, let row {
            if row.isAttached && !bringSession.startsTerminals {
                row.showRenameNotice("Undo kept the name; its rename was not restored while this row shows the session brought here")
            } else {
                row.titleSync = state
                row.titleSync.resumedAfterUndo()
                limitLateTitlesWithoutARun(undo.rowID)
                saveTitleSync(undo.rowID)
            }
        }
        bringSession.undo = nil
        bringSession.notice = nil
    }
}

// MARK: Views

/// The sheet: scanning, then the held conversations to choose from, then
/// what was decided. A choice never skips the checks made when it is acted on.
struct BringSessionSheet: View {
    @ObservedObject var store: AgentLaneStore
    @ObservedObject var flow: BringSessionFlow
    let laneID: AgentLane.ID
    @State private var highlighted: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch flow.phase {
            case .scanning:
                header("Bring Session Here", detail: "Looking for the conversation on \(flow.machine)…")
                ProgressView().frame(maxWidth: .infinity)
                buttons { Button("Cancel", role: .cancel) { store.cancelBringSession() }.keyboardShortcut(.cancelAction) }
            case .working(let text):
                header("Bring Session Here", detail: text)
                ProgressView().frame(maxWidth: .infinity)
                buttons { Button("Close", role: .cancel) { store.cancelBringSession() }.keyboardShortcut(.cancelAction) }
            case .choosing(let candidates, let machine):
                choosing(candidates, machine: machine)
            case .confirming(let confirmation):
                confirming(confirmation)
            case .message(let message):
                self.message(message)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private func header(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func buttons<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack { Spacer(); content() }
    }

    private func choosing(_ candidates: [CodexHolders.Candidate], machine: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            header("Which conversation is it?",
                   detail: "The lock screen does not say which conversation it means, so these are the ones another process has open on \(machine). Choose yours.")
            List(selection: $highlighted) {
                ForEach(candidates) { candidate in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(candidate.title).lineLimit(1)
                        Text(Self.detail(candidate)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    .tag(candidate.threadID)
                    .accessibilityElement(children: .combine)
                }
            }
            .frame(height: 220)
            .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { ids in
                if let id = ids.first { store.bringThread(id, to: laneID) }
            }
            buttons {
                Button("Cancel", role: .cancel) { store.cancelBringSession() }.keyboardShortcut(.cancelAction)
                Button("Bring Here") { if let id = highlighted { store.bringThread(id, to: laneID) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(highlighted == nil)
            }
        }
    }

    static func detail(_ candidate: CodexHolders.Candidate) -> String {
        var parts: [String] = [holder(candidate.holder.holder)]
        if candidate.inLaneFolder { parts.append("this lane's folder") }
        parts += candidate.hints
        return parts.joined(separator: " · ")
    }

    static func holder(_ kind: CodexHolder) -> String {
        switch kind {
        case .tmux(let session): "Open in tmux session “\(session)”"
        case .app(let name): "Open in \(name)"
        case .terminal(let identity, let tty, _): "Open in a terminal (\(tty), process \(identity.pid))"
        case .unknown: "Held by a process that could not be identified"
        }
    }

    private func confirming(_ c: BringSessionFlow.EndConfirmation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            header("End process \(c.identity.pid)?",
                   detail: "“\(c.title)” is open in a Codex on \(c.machine) (terminal \(c.tty), started \(c.identity.started)). "
                       + "It has shown no activity for two minutes and its agent reported the turn finished. "
                       + "AgentsMate will ask it to exit with a normal terminate signal, check that it let go, "
                       + "then continue the conversation here. The conversation is kept; unsent text in that terminal is lost.")
            buttons {
                Button("Cancel", role: .cancel) { store.cancelBringSession() }.keyboardShortcut(.cancelAction)
                Button("End Process", role: .destructive) { store.confirmEndProcess(c, in: laneID) }
            }
        }
    }

    private func message(_ m: BringSessionFlow.Message) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            header(m.title, detail: m.text)
            buttons {
                Button("Close", role: .cancel) { store.cancelBringSession() }.keyboardShortcut(.cancelAction)
                if let url = m.openThere { Button("Open There") { NSWorkspace.shared.open(url) } }
                if let thread = m.retryThread {
                    Button("Retry") { store.bringThread(thread, to: laneID) }.keyboardShortcut(.defaultAction)
                }
            }
        }
    }
}

/// The button over a terminal that shows Codex's lock screen. It only
/// offers: the sheet always waits for a click.
struct BringSessionBanner: View {
    @ObservedObject var session: AgentLaneSession
    @ObservedObject var flow: BringSessionFlow
    let store: AgentLaneStore

    var body: some View {
        if session.showsCodexLock {
            bar {
                switch flow.takeOver.flatMap({ $0.laneID == session.id ? $0.phase : nil }) {
                case .working(let text):
                    ProgressView().controlSize(.small)
                    Text(text).font(.callout)
                    Spacer()
                case .stopped(let text):
                    Image(systemName: "lock").foregroundStyle(.secondary).accessibilityHidden(true)
                    Text(text).font(.callout).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    offers
                case nil:
                    Image(systemName: "lock").foregroundStyle(.secondary).accessibilityHidden(true)
                    Text("This conversation is open somewhere else.").font(.callout)
                    Spacer()
                    offers
                }
            }
        } else if let undo = flow.undo, undo.rowID == session.id, let notice = flow.notice {
            bar {
                Image(systemName: "checkmark.circle").foregroundStyle(.secondary).accessibilityHidden(true)
                Text(notice).font(.callout).lineLimit(2)
                Spacer()
                Button("Undo") { store.undoBringHere() }
                Button("Dismiss") { flow.notice = nil; flow.undo = nil }
            }
        }
    }

    /// Bring Session Here… finds the conversation for the person to choose; Take Over Here, the primary
    /// button, acts on the one this lane was started with, and the click is its confirmation.
    @ViewBuilder
    private var offers: some View {
        Button("Bring Session Here…") { store.startBringSession(session.id) }
            .help(LaneMenuCommand.bringSessionHere.help(for: LaneMenuState()) ?? "")
        Button("Take Over Here") { store.takeOverHere(session.id) }
            .buttonStyle(.borderedProminent)
            .help(LaneMenuCommand.takeOverHere.help(for: LaneMenuState()) ?? "")
    }

    private func bar<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) { content() }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.bar)
            Divider()
        }
    }
}

extension View {
    func agentLaneBringSession(_ store: AgentLaneStore) -> some View {
        modifier(BringSessionSheetModifier(store: store, flow: store.bringSession))
    }
}

private struct BringSessionSheetModifier: ViewModifier {
    let store: AgentLaneStore
    @ObservedObject var flow: BringSessionFlow

    func body(content: Content) -> some View {
        content.sheet(item: Binding(get: { flow.laneID.map(BringRequest.init) },
                                    set: { if $0 == nil { store.cancelBringSession() } })) { request in
            BringSessionSheet(store: store, flow: flow, laneID: request.id)
        }
    }
}

private struct BringRequest: Identifiable { let id: AgentLane.ID }
