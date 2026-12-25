import SwiftUI
import AgentsMateStatus

/// Where the lane in front runs, as far as an inspector is concerned.
public enum LaneInspectorHost: Equatable, Sendable {
    /// On this Mac, so its folder can be read here.
    case thisMac
    /// On another machine in the hosts registry, by its name there, which is
    /// also the ssh alias that reaches it. Its folders are not this Mac's.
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
    /// The registry's platform for a remote host, such as `mac` or `windows`.
    public var hostPlatform: String?
    public var branch: String?
    public var pullRequest: LaneRowMetadata.PullRequest?
    /// When the agent last ended a turn or stopped to ask. Changes only then,
    /// so an inspector can read again when the agent has finished writing.
    public var turnEndedAt: Date?
    /// Where the session has been working, read from its conversation here.
    /// Nil for a lane on another Mac, whose conversation is read there.
    public var workTrail: SessionWorkTrail? = nil
    /// How to find the session's conversation on its own Mac: the file its
    /// hooks named, a Codex thread, or a Claude session id.
    public var conversation: LaneConversation? = nil
}

/// Where a session's conversation file is, as its own Mac would find it.
public enum LaneConversation: Equatable, Hashable, Sendable {
    case path(String)
    case codexThread(String)
    case claudeSession(String)
}

/// The slot beside the terminal: it follows the lane in front and builds the
/// app's content for it. A lane on another Mac, or one on a Mac that is not
/// confirmed, gets a plain notice instead of the content.
public struct AgentLaneInspectorHost<Content: View>: View {
    @ObservedObject var store: AgentLaneStore
    let allowsRemote: Bool
    let content: (LaneInspectorContext) -> Content

    /// - Parameter allowsRemote: give the content lanes on another Mac in the
    ///   hosts registry too, for content that reads them there (over ssh) and
    ///   never from this Mac's disk. Off, those lanes get a notice.
    public init(store: AgentLaneStore, allowsRemote: Bool = false,
                @ViewBuilder content: @escaping (LaneInspectorContext) -> Content) {
        self.store = store
        self.allowsRemote = allowsRemote
        self.content = content
    }

    public var body: some View {
        if let session = store.selected {
            LaneInspectorBody(store: store, session: session, allowsRemote: allowsRemote, content: content)
        } else {
            ContentUnavailableView("No Lane in Front", systemImage: "terminal",
                                   description: Text("Choose a lane to see its changes."))
        }
    }
}

private struct LaneInspectorBody<Content: View>: View {
    let store: AgentLaneStore
    @ObservedObject var session: AgentLaneSession
    let allowsRemote: Bool
    let content: (LaneInspectorContext) -> Content
    @State private var lastTurnEnd: Date?

    var body: some View {
        let context = store.inspectorContext(for: session, turnEndedAt: lastTurnEnd)
        Group {
            switch context.host {
            case .thisMac:
                content(context)
            case .remote where allowsRemote && !Self.isWindows(context.hostPlatform):
                content(context)
            case .remote(let name) where allowsRemote:
                ContentUnavailableView("Changes Not Available", systemImage: "pc",
                                       description: Text("\(context.title) runs on \(name), which runs Windows. Its changes are not read from there yet."))
            case .remote(let name):
                ContentUnavailableView("Not Available for This Host", systemImage: "network",
                                       description: Text("\(context.title) runs on \(name). Its folders can only be read there."))
            case .unknown:
                ContentUnavailableView("Not Available for This Host", systemImage: "network",
                                       description: Text("It is not yet known which Mac \(context.title) runs on, so its folder is not read."))
            }
        }
        .onChange(of: Self.turnEnd(of: session), initial: true) { _, end in if let end { lastTurnEnd = end } }
    }

    static func isWindows(_ platform: String?) -> Bool {
        platform?.lowercased().hasPrefix("win") ?? false
    }

    static func turnEnd(of session: AgentLaneSession) -> Date? {
        guard let record = session.record, record.state != .running else { return nil }
        return record.updatedAt
    }
}

extension AgentLaneStore {
    func inspectorContext(for session: AgentLaneSession, turnEndedAt: Date?) -> LaneInspectorContext {
        let registry = inspectorRegistry
        let host = inspectorHost(for: session, registry: registry)
        var platform: String?
        if case .remote(let name) = host { platform = registry?.hosts.first { $0.name == name }?.platform }
        let reported = session.record?.directory.flatMap { $0.isEmpty ? nil : $0 }
        let folder = reported ?? (session.isStarted ? session.currentDirectory : session.lane.path)
        var conversation: LaneConversation?
        switch LaneTranscriptCache.Source(session.record) {
        case .path(let path): conversation = .path(path)
        case .codexThread(let thread): conversation = .codexThread(thread)
        case .claudeSession(let id, _): conversation = .claudeSession(id)
        case nil: conversation = nil
        }
        return LaneInspectorContext(
            laneID: session.id, title: session.title, folder: folder.isEmpty ? nil : folder, host: host,
            hostPlatform: platform, branch: session.rowMetadata.branch, pullRequest: session.rowMetadata.pullRequest, turnEndedAt: turnEndedAt,
            workTrail: host == .thisMac ? session.workTrail : nil, conversation: conversation)
    }
}

extension AgentLaneStore {
    var inspectorRegistry: AgentHosts? { agentHosts ?? listingHosts ?? AgentHosts.loadCached() }

    /// Where an inspector should read the lane from. A remote host is only
    /// ever a name the hosts registry lists, which is the ssh alias every Mac
    /// uses for it; any other name, or a place that cannot be confirmed, is
    /// unknown, and an unknown place is never read as this Mac.
    func inspectorHost(for session: AgentLaneSession, registry: AgentHosts?) -> LaneInspectorHost {
        func remote(_ name: String) -> LaneInspectorHost {
            guard AgentHosts.isValidName(name), registry?.hosts.contains(where: { $0.name == name }) == true else { return .unknown }
            return .remote(name)
        }
        func place(_ name: String) -> LaneInspectorHost { isThisMac(name) ? .thisMac : remote(name) }
        // A row found running on the hub is the hub's, whatever the lane says.
        if hubFoundRowIDs.contains(session.id) {
            guard let host = hubFoundHost(of: session.id) else { return .unknown }
            return place(host)
        }
        switch runPlace(of: session.lane) {
        case .host(let name):
            return place(name)
        case .thisMac:
            // A Claude background lane the hub started reaches a client with no host. The listing knows it runs
            // on the hub; reading this Mac's copy of the same path would show another checkout.
            if backends[session.lane.backendID] is ClaudeBackgroundLaneBackend, session.lane.host == nil,
               let host = sessionHost(for: session.lane), !isThisMac(host) {
                return remote(host)
            }
            return .thisMac
        case .unknown:
            // What the hosts' listings say, once they have answered.
            if let host = sessionHost(for: session.lane) { return place(host) }
            return .unknown
        }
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
