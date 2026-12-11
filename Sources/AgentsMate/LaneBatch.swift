import SwiftUI
import AppKit

/// What a click in the sidebar did to its selection.
public enum LaneSelectionChange: Equatable, Sendable {
    /// One row is selected: open it, as a click on a row always has.
    case single(AgentLane.ID)
    /// Several rows are selected together; nothing is opened or attached.
    case multiple
    /// Nothing the list knows was selected; the selection stays as it was.
    case unchanged
}

/// The note the sidebar shows after it stops agents: what happened, and Undo when it can be undone. It takes the place
/// of a dialog, so nothing waits on the person.
public struct LaneSidebarNote: Identifiable, Equatable {
    public let id = UUID()
    public var text: String
    /// A stop that was not confirmed, rather than one that was done.
    public var isWarning = false
    /// What Undo reopens, when anything can be.
    var undo: StoppedLanes?

    public var canUndo: Bool { undo != nil }

    public static func == (a: LaneSidebarNote, b: LaneSidebarNote) -> Bool { a.id == b.id }
}

/// The agents a Stop ended, as Undo reopens them: a row that stays is opened again, which resumes its conversation; a
/// found row goes with its session, so its conversation is resumed by id in a new row.
final class StoppedLanes: Equatable {
    let rows: [AgentLane.ID]
    let conversations: [String]
    let actionName: String

    init(rows: [AgentLane.ID], conversations: [String], actionName: String) {
        self.rows = rows
        self.conversations = conversations
        self.actionName = actionName
    }

    var isEmpty: Bool { rows.isEmpty && conversations.isEmpty }

    static func == (a: StoppedLanes, b: StoppedLanes) -> Bool { a === b }
}

extension AgentLaneStore {
    // MARK: Selection

    /// The rows the sidebar shows as selected: several, one, or none while All Agents is showing.
    public var selectedLaneIDs: Set<AgentLane.ID> {
        if isHomeShown { return [] }
        if multiSelection.count > 1 { return multiSelection }
        return selectedID.map { [$0] } ?? []
    }

    /// The rows a sidebar command acts on, in the order the list shows them: every selected row, or the one row.
    public var commandTargets: [AgentLane.ID] { orderedTargets(selectedLaneIDs) }

    /// `ids` in the order the list shows them, leaving out any the list no longer has.
    func orderedTargets(_ ids: Set<AgentLane.ID>) -> [AgentLane.ID] {
        guard ids.count > 1 else { return ids.filter { sessions[$0] != nil } }
        let shown = displayOrder.map(\.id).filter(ids.contains)
        let rest = ids.subtracting(shown).filter { sessions[$0] != nil }.sorted()
        return shown + rest
    }

    /// Take the list's selection. One row is opened by the caller, as a click always has; several are only selected,
    /// so ⌘-click, ⇧-click, ⌘A and ⇧↑/⇧↓ attach nothing and claim nothing on any Mac.
    @discardableResult
    public func selectRows(_ ids: Set<AgentLane.ID>) -> LaneSelectionChange {
        let known = ids.filter { sessions[$0] != nil }
        switch known.count {
        case 0:
            multiSelection = []
            return .unchanged
        case 1:
            multiSelection = []
            return .single(known.first!)
        default:
            // ⌘A from All Agents selects the rows: the detail pane leaves the board to say how many.
            if showingHome { showingHome = false }
            multiSelection = known
            return .multiple
        }
    }

    // MARK: Batches

    /// Run what the person did to several rows as one change to the lists other Macs read: the open-lane set is saved
    /// and synced once, and the shared lane list, which waits a second after the last change, is written once.
    func performLaneBatch(_ changes: () -> Void) {
        if let coordinator = openLaneCoordinator { coordinator.batch(changes) } else { changes() }
    }

    /// The rows of `ids` Stop can end.
    public func stoppable(_ ids: [AgentLane.ID]) -> [AgentLane.ID] { ids.filter(canStop) }

    /// The rows of `ids` the Delete key closes: a lane the person opened or a found row. A row the app lists only has
    /// its terminal ended by Close, which the Delete key never does.
    public func deletable(_ ids: [AgentLane.ID]) -> [AgentLane.ID] {
        ids.filter { id in sessions[id]?.lane.isClosable == true || isDetached(id) }
    }

    /// Stop every row of `ids` that can be stopped, at once and without asking: a stop keeps the conversation, and the
    /// note that says so has Undo, as ⌘Z does. Each row is stopped exactly as Stop on that row alone stops it.
    public func stopLanes(_ ids: [AgentLane.ID]) {
        let targets = stoppable(ids)
        guard !targets.isEmpty else { return }
        let titles = targets.map { sessions[$0]?.title ?? $0 }
        // A found row goes with its session; what resumes it is its conversation id, read before it goes.
        let conversations = Dictionary(uniqueKeysWithValues: targets.compactMap { id -> (AgentLane.ID, String)? in
            guard isDetached(id), let full = sessions[id]?.lane.agentConversationID,
                  ClaudeBackgroundLaneBackend.isValidConversationID(full) else { return nil }
            return (id, full)
        })
        LaneStopReport.reporter = self
        performLaneBatch {
            for id in targets { stop(id) }
        }
        let rows = targets.filter { sessions[$0] != nil }
        let resumed = targets.filter { sessions[$0] == nil }.compactMap { conversations[$0] }
        let name = targets.count == 1 ? "Stop \(titles[0])" : "Stop \(targets.count) Agents"
        let stopped = StoppedLanes(rows: rows, conversations: resumed, actionName: name)
        let text = targets.count == 1 ? "Stopped \(titles[0])" : "Stopped \(targets.count) agents"
        showNote(LaneSidebarNote(text: text, undo: stopped.isEmpty ? nil : stopped))
        if !stopped.isEmpty { registerUndo(stopped) }
    }

    private var windowUndoManager: UndoManager? {
        undoManager ?? NSApp?.keyWindow?.undoManager ?? NSApp?.mainWindow?.undoManager
    }

    private func registerUndo(_ stopped: StoppedLanes) {
        guard let manager = windowUndoManager else { return }
        // An undo manager does not keep its targets: the store does, for the stops still on the list.
        undoTargets.append(stopped)
        if undoTargets.count > Self.undoTargetLimit { undoTargets.removeFirst(undoTargets.count - Self.undoTargetLimit) }
        manager.registerUndo(withTarget: stopped) { [weak self] _ in
            guard let self else { return }
            self.reopenStopped(stopped)
            // Redo stops the rows again; a conversation resumed in a new row is that row's to stop.
            let rows = stopped.rows
            if !rows.isEmpty {
                manager.registerUndo(withTarget: stopped) { [weak self] _ in self?.stopLanes(rows) }
                manager.setActionName(stopped.actionName)
            }
        }
        manager.setActionName(stopped.actionName)
    }

    static let undoTargetLimit = 100

    /// Undo from the note's button: the same as ⌘Z for that stop, which is then taken off the undo list.
    public func undoNote() {
        guard let stopped = sidebarNote?.undo else { return }
        windowUndoManager?.removeAllActions(withTarget: stopped)
        reopenStopped(stopped)
    }

    /// Open the stopped rows again, which resumes their conversations, once each `claude stop` has answered, so a
    /// resume never races the stop it undoes. A row that was selected together stays selected together.
    @discardableResult
    func reopenStopped(_ stopped: StoppedLanes) -> Task<Void, Never> {
        if sidebarNote?.undo === stopped { sidebarNote = nil }
        let waiting = stopped.rows.compactMap { stopsInFlight[$0] }
        return Task { @MainActor [weak self] in
            for stop in waiting { await stop.value }
            guard let self else { return }
            let rows = stopped.rows.filter { self.sessions[$0] != nil }
            self.performLaneBatch {
                for id in rows { self.openAction(id, focus: rows.count == 1) }
            }
            for conversation in stopped.conversations { _ = self.openSession(id: conversation, in: nil) }
            if rows.count > 1 { self.selectRows(Set(rows)) }
        }
    }

    /// Close every row of `ids`, each as Close on that row alone closes it. Nothing is stopped, so nothing is asked.
    public func closeLanes(_ ids: [AgentLane.ID], origin: LaneChangeOrigin) {
        let targets = ids.filter { sessions[$0] != nil }
        guard !targets.isEmpty else { return }
        performLaneBatch {
            for id in targets { close(id, origin: origin) }
        }
        multiSelection = []
    }

    /// Pin or unpin every row of `ids`, as one change to the layout.
    public func setPinned(_ ids: [AgentLane.ID], _ pinned: Bool) {
        var changed = layout
        for id in ids { changed.setPinned(id, pinned) }
        if changed != layout { layout = changed }
    }

    /// Move every saved row of `ids` to `section`, as one change to the layout. A found row is kept in a section with
    /// Keep in Section instead, so it is left out.
    public func move(_ ids: [AgentLane.ID], to section: String?) {
        var changed = layout
        for id in ids where !isDetached(id) { changed.move(id, to: section) }
        if changed != layout { layout = changed }
    }

    public func markRead(_ ids: [AgentLane.ID]) {
        for id in ids { markRead(id) }
    }

    // MARK: The note

    /// Show `note` in the sidebar. It goes by itself after a while; ⌘Z still undoes the stop after it has gone.
    func showNote(_ note: LaneSidebarNote) {
        sidebarNote = note
        let id = note.id
        let seconds: Double = note.isWarning ? 20 : 10
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            MainActor.assumeIsolated {
                if self?.sidebarNote?.id == id { self?.sidebarNote = nil }
            }
        }
    }

    public func dismissNote() { sidebarNote = nil }

    /// A Stop that `claude stop` did not confirm. It does not say the session is still running: that is not known.
    func reportStopNotConfirmed(_ title: String, _ message: String?) {
        showNote(LaneSidebarNote(text: "Stop was not confirmed for \(title). "
            + (message ?? "It is not known whether the session is still running."), isWarning: true))
    }
}

/// Asks before something that cannot be undone, as a sheet on the window it concerns, never a free-floating alert.
@MainActor
enum WindowSheet {
    static func confirm(_ message: String, informativeText: String, button: String,
                        destructive: Bool = false, action: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = informativeText
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = destructive
        guard NSApp?.isRunning == true, let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { action() }
        }
    }
}
