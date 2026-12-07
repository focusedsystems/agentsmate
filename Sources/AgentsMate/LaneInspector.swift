import SwiftUI
import AgentsMateStatus

/// Where the lane in front runs, as far as an inspector is concerned.
public enum LaneInspectorHost: Equatable, Sendable {
    /// On this Mac, so its folder can be read here.
    case thisMac
    /// On another Mac, whose folders this Mac cannot read.
    case remote(String)
    /// Not confirmed to be this Mac.
    case unknown
}

/// What an inspector beside the terminal needs to know about the lane in
/// front. AgentsMate knows nothing of what the inspector shows; an app puts
/// whatever it likes in the slot and reads this to follow the lane.
public struct LaneInspectorContext: Equatable, Sendable {
    public var laneID: String
    public var title: String
    /// The agent's folder: the one it reported itself, else the folder the
    /// terminal's shell is in, else the lane's own. Nil when none is known.
    public var folder: String?
    public var host: LaneInspectorHost
    public var branch: String?
    public var pullRequest: LaneRowMetadata.PullRequest?
    /// When the agent last ended a turn or stopped to ask. Changes only then,
    /// so an inspector can read again when the agent has finished writing.
    public var turnEndedAt: Date?
}

/// The slot beside the terminal: it follows the lane in front and builds the
/// app's content for it. A lane on another Mac, or one on a Mac that is not
/// confirmed, gets a plain notice instead of the content.
public struct AgentLaneInspectorHost<Content: View>: View {
    @ObservedObject var store: AgentLaneStore
    let content: (LaneInspectorContext) -> Content

    public init(store: AgentLaneStore, @ViewBuilder content: @escaping (LaneInspectorContext) -> Content) {
        self.store = store
        self.content = content
    }

    public var body: some View {
        if let session = store.selected {
            LaneInspectorBody(store: store, session: session, content: content)
        } else {
            ContentUnavailableView("No Lane in Front", systemImage: "terminal",
                                   description: Text("Choose a lane to see its changes."))
        }
    }
}

private struct LaneInspectorBody<Content: View>: View {
    let store: AgentLaneStore
    @ObservedObject var session: AgentLaneSession
    let content: (LaneInspectorContext) -> Content
    @State private var lastTurnEnd: Date?

    var body: some View {
        let context = store.inspectorContext(for: session, turnEndedAt: lastTurnEnd)
        Group {
            switch context.host {
            case .thisMac:
                content(context)
            case .remote(let name):
                ContentUnavailableView("Not Available for This Host", systemImage: "network",
                                       description: Text("\(context.title) runs on \(name). Its folders can only be read there."))
            case .unknown:
                ContentUnavailableView("Not Available for This Host", systemImage: "network",
                                       description: Text("It is not confirmed that \(context.title) runs on this Mac."))
            }
        }
        .onChange(of: Self.turnEnd(of: session), initial: true) { _, end in if let end { lastTurnEnd = end } }
    }

    static func turnEnd(of session: AgentLaneSession) -> Date? {
        guard let record = session.record, record.state != .running else { return nil }
        return record.updatedAt
    }
}

extension AgentLaneStore {
    func inspectorContext(for session: AgentLaneSession, turnEndedAt: Date?) -> LaneInspectorContext {
        let host: LaneInspectorHost
        switch runPlace(of: session.lane) {
        case .thisMac: host = .thisMac
        case .host(let name): host = .remote(name)
        case .unknown: host = .unknown
        }
        let reported = session.record?.directory.flatMap { $0.isEmpty ? nil : $0 }
        let folder = reported ?? (session.isStarted ? session.currentDirectory : session.lane.path)
        return LaneInspectorContext(
            laneID: session.id, title: session.title, folder: folder.isEmpty ? nil : folder, host: host,
            branch: session.rowMetadata.branch, pullRequest: session.rowMetadata.pullRequest, turnEndedAt: turnEndedAt)
    }
}

public extension View {
    /// Shows the lane inspector as the window's trailing inspector, about 40%
    /// of the window wide until the person drags it. The app owns whether it
    /// is shown and keeps that per window, for example in scene storage.
    func agentLaneInspector<Content: View>(store: AgentLaneStore, isPresented: Binding<Bool>, windowWidth: CGFloat,
                                           @ViewBuilder content: @escaping (LaneInspectorContext) -> Content) -> some View {
        inspector(isPresented: isPresented) {
            AgentLaneInspectorHost(store: store, content: content)
                .inspectorColumnWidth(min: 320, ideal: min(760, max(360, (windowWidth * 0.4).rounded())), max: 900)
        }
    }
}
