import Foundation
import AgentsMateStatus

/// Starting the default agent in the app's main folder.
///
/// The folder may already hold a session someone depends on, so this only ever
/// starts a new one. The row it adds has a lane id of its own, always starts
/// fresh, and carries a session name or variant that no row, running session
/// or listed session in the folder has, never the folder's plain name. It
/// never attaches, resumes, copies, renames or stops anything that exists, and
/// a start that reports no id leaves the row without one: nothing is looked up
/// by name or folder afterwards.
public extension AgentLaneStore {
    /// Whether the default agent can start in the main folder as a session of
    /// its own on the backend a new session there would use.
    var canStartInMainFolder: Bool {
        guard let folder = configuration.mainFolder else { return false }
        return independentLane(in: Self.canonicalFolder(folder), group: nil) != nil
    }

    /// Start the default agent in the main folder, in `group`'s section. `origin` is the person's when they chose the menu
    /// item or button, and the caller's to say; nothing here decides it.
    @discardableResult
    func newSessionInMainFolder(in group: LaneGroup? = nil, focus: Bool = true, origin: LaneChangeOrigin) -> AgentLaneSession? {
        guard let folder = configuration.mainFolder, group.map(canAddLane(to:)) ?? true,
              let lane = independentLane(in: Self.canonicalFolder(folder), group: group) else { return nil }
        let section = lane.section
        layout.move(lane.id, to: section)
        if group?.isPinned == true { layout.setPinned(lane.id, true) }
        let added = add(lane, focus: focus, open: true, after: nil, keepingVariant: true, origin: origin)
        if let added { claimOwnership(of: added, created: true) }
        return added
    }

    /// The lane that starts a session of its own in `folder`, or nil when the
    /// backend a new session would use cannot be told apart from one already
    /// there (a persistent command with no way to name a second session).
    internal func independentLane(in folder: URL, group: LaneGroup?) -> AgentLane? {
        let plan = newSessionPlan(in: folder)
        guard let backend = backend(id: plan.backendID) else { return nil }
        let section = group.flatMap { $0.isPinned ? nil : $0.section }
        let folderName = folder.lastPathComponent
        var lane = AgentLane(id: UUID().uuidString, title: "\(backend.displayName) · \(folderName)", directory: folder,
                             backendID: plan.backendID, isClosable: true, section: section)
        lane.host = nil
        lane.statusMatch = nil
        lane.sessionName = nil
        lane.agentSessionID = nil
        lane.variant = nil
        let taken = copyNamesTaken(in: folder.path)
        if let claude = backend as? ClaudeBackgroundLaneBackend {
            // Started by `claude --bg -n <name>`, bound only to the id that
            // prints. The folder's own name is never used.
            let name = claude.name(lane).nextCopyName(taken: taken)
            lane.sessionName = name
            lane.title = name
            lane.startsNewSession = true
            return lane
        }
        if let command = backend as? CommandLaneBackend {
            guard command.keepsRunningWhenDetached else { return lane }
            // A persistent wrapper attaches the folder's session unless it is
            // asked for a second one by name.
            guard command.variantFlag != nil else { return nil }
            lane.variant = unusedVariant(for: lane, backend: command, taken: taken)
            lane.startsNewSession = true
            lane.title += " \(lane.variant ?? "")"
            return lane
        }
        return backend.keepsRunningWhenDetached ? nil : lane
    }

    /// A variant no row in the folder (on any backend), no closed row, no
    /// discovered or listed session has, whose session name is also free. A
    /// number far outside the ordinary ones, so a name no list shows is no
    /// more likely to collide than the lists are to be complete.
    internal func unusedVariant(for lane: AgentLane, backend: CommandLaneBackend, taken: Set<String>) -> String {
        let path = LaneStatusMatch.normalizedPath(lane.path)
        var used = Set(lanes.filter { LaneStatusMatch.normalizedPath($0.path) == path }.map { $0.variant ?? "1" })
        for id in registeredBackendIDs { used.formUnion(retiredVariants(backendID: id, path: path)) }
        let takenNames = Set(taken.map { $0.lowercased() })
        var candidate = lane
        while true {
            let variant = String(Int.random(in: 1_000_000...999_999_999))
            candidate.variant = variant
            let session = backend.sessionName(for: candidate)?.lowercased()
            if !used.contains(variant), session.map({ !takenNames.contains($0) }) ?? true { return variant }
        }
    }
}
