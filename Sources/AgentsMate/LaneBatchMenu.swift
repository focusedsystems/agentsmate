import SwiftUI
import AppKit

/// The menu for several selected rows, in the row menu's order and on its keys: the commands that make sense for all of
/// them at once. Each names how many rows it acts on ("Stop 3 Agents"); a command no selected row can take is left out
/// of a contextual menu and dimmed in the menu bar, as the one-row menu does.
struct LaneBatchMenu: View {
    @ObservedObject var store: AgentLaneStore
    let ids: [AgentLane.ID]
    var unavailable: LaneContextMenu.Unavailable = .hidden
    var reveal: () -> Void = {}

    var body: some View {
        let unread = ids.filter { store.sessions[$0]?.needsAttention == true }
        let unpinned = ids.filter { !store.layout.pinned.contains($0) }
        let movable = ids.filter { !store.isDetached($0) }
        let stoppable = store.stoppable(ids)
        let keepRunning = ids.allSatisfy { store.sessions[$0]?.backend.keepsRunningWhenDetached ?? true }

        if shows(!unread.isEmpty) {
            Button("Mark \(Self.agents(unread.count)) Read") { store.markRead(unread) }
                .disabled(unread.isEmpty)
        }
        // Pin while any is not pinned, as Finder's tags and Mail's flags do for a mixed selection.
        if unpinned.isEmpty {
            Button("Unpin \(Self.agents(ids.count))") { store.setPinned(ids, false) }
        } else {
            Button("Pin \(Self.agents(unpinned.count))") { store.setPinned(unpinned, true) }
        }
        if shows(!movable.isEmpty) {
            Menu("Move \(Self.agents(movable.count)) to Section") {
                Button("None") { store.move(movable, to: nil) }
                if !store.sectionNames.isEmpty { Divider() }
                ForEach(store.sectionNames, id: \.self) { name in
                    Button(name) { store.move(movable, to: name) }
                }
            }
            .disabled(movable.isEmpty)
        }
        Divider()
        Button(keepRunning ? "Close \(Self.agents(ids.count)) (Keep Running)" : "Close \(Self.agents(ids.count))") {
            reveal()
            store.closeLanes(ids, origin: .person)
        }
        .laneShortcut(store.menuBinding(for: .close))
        .help("Take the rows away and close their terminals here. Each agent that outlives its terminal keeps running.")
        if shows(!stoppable.isEmpty) {
            Button("Stop \(Self.agents(stoppable.count))") {
                reveal()
                store.stopLanes(stoppable)
            }
            .disabled(stoppable.isEmpty)
            .help("End these agents' processes. Their conversations are kept: Undo, or opening a lane again, resumes it.")
        }
    }

    private func shows(_ available: Bool) -> Bool { available || unavailable == .dimmed }

    static func agents(_ count: Int) -> String { count == 1 ? "1 Agent" : "\(count) Agents" }
}

/// What a Stop did, at the foot of the sidebar, with Undo. It sits in the window like Mail's undo bar and never takes
/// the keyboard; ⌘Z undoes the same stop.
struct LaneSidebarNoteBar: View {
    @ObservedObject var store: AgentLaneStore
    let note: LaneSidebarNote

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                Image(systemName: note.isWarning ? "exclamationmark.triangle.fill" : "stop.circle")
                    .foregroundStyle(note.isWarning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .accessibilityHidden(true)
                Text(note.text)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if note.canUndo {
                    Button("Undo") { store.undoNote() }
                        .controlSize(.small)
                        .help("Open what was stopped again, which resumes its conversation (⌘Z)")
                }
                Button {
                    store.dismissNote()
                } label: {
                    Label("Dismiss", systemImage: "xmark")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help("Dismiss")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(.bar)
        .accessibilityElement(children: .contain)
        .onAppear { AccessibilityNotification.Announcement(note.text).post() }
    }
}

/// The detail pane while several rows are selected: how many, as Mail and Finder say it.
struct LaneMultipleSelectionView: View {
    let count: Int
    let noun: String

    var body: some View {
        VStack(spacing: 6) {
            Text("\(count) \(noun)s selected")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("Close, Stop, Pin and Move to Section act on all of them.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}
