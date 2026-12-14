import SwiftUI
import AppKit

/// What a sidebar reset does to the rows: the ones that close and the ones that stay. A reset closes every row that is
/// neither one of the app's own rows (a Repos workspace row, a registry row) nor active, the same Close (Keep Running)
/// a row's own Close is, so no session is stopped and every closed row can be opened again.
public struct SidebarResetPlan: Equatable, Sendable {
    /// The rows that leave the sidebar, in the order the list shows them.
    public var closing: [AgentLane.ID]
    /// The rows that stay: the app's own rows and every active one.
    public var staying: [AgentLane.ID]

    /// One row as the reset sees it: the same facts the status chips above the list count.
    struct Row: Sendable {
        var id: AgentLane.ID
        /// A row the app lists itself, which the reset loads rather than closes.
        var generated = false
        /// A row Close can take off the list: one the person opened, or a found session.
        var removable = true
        /// The agent is working (the bolt chip).
        var running = false
        /// The agent waits on input or approval (the hand chip).
        var needsYou = false
        /// The row has news not seen yet (the bell chip).
        var unread = false
        /// Pinned to the top of the list (the pin chip).
        var pinned = false
        /// The row whose terminal is on screen, selected or beside it in the split, where someone may be typing.
        var focused = false

        var isActive: Bool { running || needsYou || unread || pinned || focused }
    }

    /// Close the rows that are not the app's own and not active; keep the rest.
    static func make(_ rows: [Row]) -> SidebarResetPlan {
        var plan = SidebarResetPlan(closing: [], staying: [])
        for row in rows {
            if !row.generated, row.removable, !row.isActive { plan.closing.append(row.id) } else { plan.staying.append(row.id) }
        }
        return plan
    }
}

public extension AgentLaneStore {
    /// What a reset would close and keep now.
    func sidebarResetPlan() -> SidebarResetPlan {
        let generated = generatedRowIDs
        let pinned = layout.pinned
        let rows = displayOrder.filter { $0.accessory == nil }.map { lane -> SidebarResetPlan.Row in
            let session = sessions[lane.id]
            let status = session?.status ?? .notOpened
            return SidebarResetPlan.Row(
                id: lane.id, generated: generated.contains(lane.id),
                removable: lane.isClosable || isDetached(lane.id),
                running: status == .running, needsYou: LaneStatusFilter.wantsYou(status),
                unread: session?.needsAttention == true, pinned: pinned.contains(lane.id),
                focused: lane.id == selectedID || lane.id == splitID)
        }
        return SidebarResetPlan.make(rows)
    }

    /// Reset the sidebar to the app's own rows: run `regenerate` (which rebuilds and loads them), then close every row
    /// that is not one of them and not active. When rows would close, asks first in a sheet that says how many close
    /// and how many stay. A row that turned active while the sheet was up is kept.
    func resetSidebar(regenerate: @escaping () -> Void = {}) {
        let plan = sidebarResetPlan()
        guard !plan.closing.isEmpty else { return regenerate() }
        let closing = plan.closing.count, staying = plan.staying.count
        WindowSheet.confirm(
            "Close \(closing) \(closing == 1 ? "row" : "rows") and reset the sidebar?",
            informativeText: "\(staying) \(staying == 1 ? "row stays" : "rows stay"): the app's own rows, and those "
                + "working, waiting for you, unread, pinned or open in front of you. Closed sessions keep running; "
                + "open one again from Open Workspace or Go to Lane.",
            button: "Close \(closing) \(closing == 1 ? "Row" : "Rows")") { [weak self] in
                regenerate()
                self?.closeResetRows(confirmed: Set(plan.closing))
            }
    }

    /// Close the confirmed rows that are still neither the app's own nor active.
    internal func closeResetRows(confirmed: Set<AgentLane.ID>) {
        let now = sidebarResetPlan().closing.filter(confirmed.contains)
        closeLanes(now, origin: .person)
    }
}

/// The menu item that resets the sidebar, for a workspaces menu. `regenerate` rebuilds the app's own rows first, as
/// FleetMate's Repos workspace does; leave it out to keep the rows the app already lists.
public struct AgentSidebarResetButton: View {
    @ObservedObject var store: AgentLaneStore
    let title: String
    let help: String
    let regenerate: () -> Void

    public init(store: AgentLaneStore, title: String = "Reset Sidebar…",
                help: String = "Closes idle and stale rows and keeps the app's own; active, unread and pinned rows stay. "
                    + "Sessions keep running.",
                regenerate: @escaping () -> Void = {}) {
        self.store = store
        self.title = title
        self.help = help
        self.regenerate = regenerate
    }

    public var body: some View {
        Button(title) { store.resetSidebar(regenerate: regenerate) }
            .help(help)
    }
}
