import AgentsMateStatus
import AppKit
import UserNotifications

/// What a lane's notification says: the question the agent waits on or the last thing it said, and the plain name of
/// its state only when it said nothing that can be found.
struct LaneNotificationText: Sendable {
    static let maxLength = 240
    var record: LaneStatus?
    /// The record is about a session on this Mac, whose files can be read here.
    var isLocal = true
    var note: String?
    var summary: String?
    /// The state's own name, such as "Waiting for you".
    var state: String
    var environment: [String: String] = ProcessInfo.processInfo.environment

    /// The first of these that has text: what a hook said; the question in the background session's job file; the
    /// question the last reply in the conversation ends on, or the reply; the job file's line on where it stands; the
    /// agent's note; the summary. A hook says nothing for a turn that ended with a command still running in the
    /// background, so such a session is known only from Claude's own list, which has no words of its own. Shown as
    /// plain text, without markdown.
    func body() -> String {
        let text = record?.said.flatMap(RecapLine.spoken) ?? found().flatMap(RecapLine.spoken) ?? note.flatMap(RecapLine.spoken)
            ?? summary.flatMap(RecapLine.spoken) ?? state
        return RecapLine.cut(text, to: Self.maxLength)
    }

    private func found() -> String? {
        // A permission prompt is not what the last reply was about.
        guard isLocal, let record, record.state != .permissionRequested else { return nil }
        let job = record.agentID.map { ClaudeAgentsList.jobText(id: $0, environment: environment) }
        return job?.question ?? lastSaid(record) ?? job?.standing
    }

    private func lastSaid(_ record: LaneStatus) -> String? {
        let path: String?
        switch LaneTranscriptCache.Source(record) {
        case .path(let file): path = file
        case .claudeSession(let id, let directory):
            path = LaneTranscriptCache.claudeSessionFile(id: id, directory: directory, environment: environment)
        case .codexThread, nil: path = nil
        }
        // A reply followed by more work is not what the agent stopped on.
        guard let path, let transcript = LaneTranscript.tail(path: path), transcript.replyIsLast, let reply = transcript.lastReply
        else { return nil }
        return transcript.question ?? reply
    }
}

extension LaneNotificationText {
    @MainActor
    init(_ session: AgentLaneSession) {
        self.init(record: session.record, isLocal: session.remoteStatus == nil, note: session.note?.text,
                  summary: session.summary, state: session.status.title)
    }
}

/// Tells the person when a lane wants them while they are looking elsewhere:
/// a macOS notification (clicking it shows the lane), and a Dock badge with
/// the number of lanes waiting. Only for an app that turns it on; it asks
/// for permission the first time it is needed.
@MainActor
final class LaneNotifier: NSObject, UNUserNotificationCenterDelegate {
    weak var store: AgentLaneStore?
    private var authorized: Bool?

    /// UserNotifications needs a real app bundle; a test runner has none.
    static var isAvailable: Bool { Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app" }

    init(store: AgentLaneStore) {
        self.store = store
        super.init()
        guard Self.isAvailable else { return }
        let center = UNUserNotificationCenter.current()
        // An app with its own notification delegate keeps it and forwards
        // AgentsMate's responses through AgentLaneStore.handleNotification(_:).
        if center.delegate == nil { center.delegate = self }
    }

    func post(for session: AgentLaneSession) {
        guard Self.isAvailable else { return }
        let text = LaneNotificationText(session)
        // The files are read off the main thread, and the row may have been looked at by then.
        Task { [weak self, weak session] in
            let body = await Task.detached(priority: .userInitiated) { text.body() }.value
            guard let self, let session, session.needsAttention || session.isShown && !NSApp.isActive else { return }
            self.post(title: session.title, body: body, id: session.id)
        }
    }

    private func post(title: String, body: String, id: AgentLane.ID) {
        let send: @Sendable () -> Void = {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.threadIdentifier = "agentsmate.lane"
            content.userInfo = ["agentsmate.lane": id]
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "agentsmate.\(id)", content: content, trigger: nil))
        }
        if authorized == true { send(); return }
        if authorized == false { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            if granted { send() }
            Task { @MainActor [weak self] in self?.authorized = granted }
        }
    }

    func clear(_ id: AgentLane.ID) {
        guard Self.isAvailable else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["agentsmate.\(id)"])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["agentsmate.lane"] as? String
        let clicked = AgentLaneStore.isOwnNotificationClick(identifier: response.notification.request.identifier, action: response.actionIdentifier)
        completionHandler()
        guard let id else { return }
        // The system's click callback for a notification this app posted is the person's click; nothing else is.
        Task { @MainActor in self.store?.showFromNotification(id, origin: clicked ? .person : .system) }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }
}
