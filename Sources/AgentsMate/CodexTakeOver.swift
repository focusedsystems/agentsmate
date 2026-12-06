import Foundation
import AgentsMateStatus

/// Take Over Here: the one click that makes a locked Codex conversation usable in a lane.
///
/// What holds the lock is a process: Codex keeps `thread-writer-locks/<thread id>.lock` open for as long as it
/// has the conversation (see ``CodexHolders``), and the lane's own Codex shows the lock screen
/// (``CodexLockScreen``) because that other process has it. A tmux client never holds a lock, so a client is
/// only ever detached from the tmux session whose Codex does.
///
/// Everything here decides and reads; nothing signals, detaches or attaches. The decision is exact or it is a
/// message: the conversation is the one the lane's own Codex was started with, the holder is the one process
/// that has that conversation's lock file open, and anything else changes nothing.
enum CodexTakeOver {
    // MARK: The lane's own conversation

    /// Which conversation the lane's own Codex is trying to open, or why that cannot be told.
    enum Own: Equatable, Sendable {
        case thread(String)
        case unknown(String)
    }

    /// The conversation named by the `resume <id>` the lane's own Codex was started with, found under
    /// `roots` (the lane's own tmux pane and its terminal's shell). The lock screen does not name its
    /// conversation, so this is the only exact source; the lane's last status record (`reported`) may only
    /// agree with it, never replace it. Unknown when it is missing, when two Codex processes disagree, when the
    /// record names another conversation, or when this lane's own Codex already holds a conversation (it moved
    /// on since it started, so the id it started with is not the one on screen).
    static func ownThread(roots: [Int32], snapshot: CodexHostSnapshot, reported: String?) -> Own {
        var ids: Set<String> = []
        var own: Set<Int32> = []
        for root in roots {
            own.insert(root)
            own.formUnion(CodexHolders.descendants(of: root, in: snapshot).map(\.pid))
            ids.formUnion(startedThreads(under: root, in: snapshot))
        }
        guard !roots.isEmpty else { return .unknown("This lane's Codex could not be found on this Mac.") }
        guard let id = ids.first else {
            return .unknown("This lane's Codex was not started with a conversation id, so which conversation it wants cannot be told.")
        }
        guard ids.count == 1 else { return .unknown("This lane has more than one Codex started with different conversations.") }
        if snapshot.holders.values.contains(where: { $0.contains(where: own.contains) }) {
            return .unknown("This lane's Codex already has a conversation open, so the lock screen may be about another one.")
        }
        if let reported, reported != id {
            return .unknown("This lane last reported another conversation than the one it was started with.")
        }
        return .thread(id)
    }

    /// Every conversation named by a `resume <id>` of a Codex at or under `pid`, so two that disagree are seen.
    static func startedThreads(under pid: Int32, in snapshot: CodexHostSnapshot) -> Set<String> {
        let all = [snapshot.processes[pid]].compactMap { $0 } + CodexHolders.descendants(of: pid, in: snapshot)
        var ids: Set<String> = []
        for process in all where CodexHolders.isInteractiveCodex(process.command) {
            let words = process.command.split(separator: " ").map(String.init)
            if let index = words.firstIndex(of: "resume"), index + 1 < words.count,
               let id = CodexThreadID.normalized(words[index + 1]) { ids.insert(id) }
        }
        return ids
    }

    // MARK: The plan

    /// What the click does, decided from one look at the Mac.
    enum Plan: Equatable, Sendable {
        /// Nothing has it open now: continue it in this lane.
        case resumeHere
        /// Another tmux session has it: detach that session's other clients when `detachOthers`, then show
        /// the session in this lane. The session and its Codex keep running.
        case attach(session: String, detachOthers: Bool)
        /// One Codex in a terminal has only this conversation open and is idle: ask that exact process to exit,
        /// then continue the conversation here.
        case end(CodexProcessIdentity)
        /// Nothing is changed; the plain reason.
        case message(String)
    }

    /// `ownSession`: the lane's own tmux session, which is never the holder. `reportedBusy`: the holder's own
    /// agent reports it mid-turn.
    static func plan(thread: String, snapshot: CodexHostSnapshot, ownSession: String?, reportedBusy: Bool) -> Plan {
        guard let holder = CodexHolders.holder(of: thread, in: snapshot) else { return .resumeHere }
        switch holder.holder {
        case .unknown(let reason):
            return .message("Who has it open could not be identified. \(reason) Nothing was changed.")
        case .app(let name):
            return .message("It is open in \(name). Close that conversation there; AgentsMate does not quit \(name). Nothing was changed.")
        case .tmux(let session):
            guard holder.pids.count == 1, let process = snapshot.processes[holder.pids[0]],
                  CodexHolders.isInteractiveCodex(process.command), CodexHolders.appName(for: process.command) == nil,
                  let pane = CodexHolders.pane(containing: process.pid, in: snapshot) else {
                return .message("The holder in tmux session “\(session)” is not a Codex of its own. Nothing was changed.")
            }
            guard session != ownSession else {
                return .message("This lane's own session has it, so another process is not what locks it. Nothing was changed.")
            }
            guard AgentSessionStop.isValidTmuxName(session) else {
                return .message("The tmux session's name cannot be passed on safely. Nothing was changed.")
            }
            // Grouped sessions share their panes, so a pane that more than one session lists is not tied to one
            // session's clients.
            let listing = Set(snapshot.panes.filter { $0.pid == pane.pid }.map(\.session))
            return .attach(session: session, detachOthers: listing == [session])
        case .terminal(let identity, _, let held):
            guard held == 1 else {
                return .message("That Codex has \(held) conversations open, so ending it would hit others. Nothing was changed.")
            }
            guard holder.pids == [identity.pid], CodexHolders.isInteractiveCodex(identity.command) else {
                return .message("The holder is not a Codex of its own. Nothing was changed.")
            }
            switch holder.activity {
            case .busy(let why): return .message("It is working. \(why) Nothing was changed.")
            case .unknown(let why): return .message("It cannot be shown to be idle. \(why) Nothing was changed.")
            case .quiet:
                if reportedBusy { return .message("Its agent reports it is in the middle of a turn. Nothing was changed.") }
                return .end(identity)
            }
        }
    }

    /// Whether a status record for `thread` says the agent is mid-turn or waiting on a permission.
    static func reportsBusy(_ records: [LaneStatus], thread: String) -> Bool {
        records.contains { record in
            record.sessionID.flatMap(CodexThreadID.normalized) == thread
                && (record.state == .running || record.state == .permissionRequested)
        }
    }

    // MARK: Detaching other clients

    /// The command that detaches every client of exactly the tmux session `name`, run with no shell. The
    /// session itself and everything running in it are untouched. Nil for a name tmux could read as a
    /// target pattern.
    static func detachCommand(tmux: String, session name: String) -> CodexHolders.LightCommand? {
        guard AgentSessionStop.isValidTmuxName(name) else { return nil }
        let arguments = ["-u", "detach-client", "-s", "=" + name]
        return tmux.hasPrefix("/") ? .init(executable: tmux, arguments: arguments)
            : .init(executable: "/usr/bin/env", arguments: [tmux] + arguments)
    }

    // MARK: Words

    static let workingText = "Checking who has it open…"
}
